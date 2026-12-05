import Foundation
import Darwin
import XCTest
@testable import HarborleafCore

/// Optional acceptance run against a freshly built Go service and temporary
/// anonymous loopback WebDAV. No production sessions, Keychain, or CLI mutations.
final class FileIntegrationFixtureTests: XCTestCase {
    func testRealGoMountedPermanentDeleteAndJSONRead() async throws {
        guard let binaryPath = ProcessInfo.processInfo.environment["HARBORLEAF_INTEGRATION_SERVICE"] else {
            throw XCTSkip("Set HARBORLEAF_INTEGRATION_SERVICE to the isolated scratch Go build for acceptance.")
        }
        let repository = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        let scratch = repository.appendingPathComponent(".build/integration-0.2.1").resolvingSymlinksInPath()
        let binary = URL(fileURLWithPath: binaryPath).resolvingSymlinksInPath()
        guard binary.deletingLastPathComponent() == scratch, binary.lastPathComponent == "harborleaf-service" else {
            throw FileIntegrationError.invalidRequest
        }
        let temporary = FileManager.default.temporaryDirectory
        guard let spelling = realpath(temporary.path, nil) else { throw FileIntegrationError.unavailable }
        let canonicalTemporary = URL(fileURLWithPath: String(cString: spelling))
        free(spelling)
        let work = canonicalTemporary.appendingPathComponent("HarborleafIntegrationFixture-" + UUID().uuidString)
        let remote = work.appendingPathComponent("remote")
        try FileManager.default.createDirectory(at: remote, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let payload = Data("original fixture bytes\n".utf8)
        try payload.write(to: remote.appendingPathComponent("a b.txt"))
        let ready = work.appendingPathComponent("ready.json")
        let port = try freePort()
        let fixture = Process()
        fixture.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        fixture.arguments = [ProcessInfo.processInfo.environment["HARBORLEAF_UV"] ?? "uv", "run", "--locked", "python", repository.appendingPathComponent("scripts/protocol-fixture.py").path,
            "webdav", "--root", remote.path, "--port", String(port), "--ready", ready.path,
            "--key", work.appendingPathComponent("fixture-key").path, "--anonymous"]
        fixture.currentDirectoryURL = repository
        fixture.standardOutput = FileHandle.nullDevice
        fixture.standardError = FileHandle.nullDevice
        try fixture.run()
        var mountForCleanup: String?
        defer {
            // uv is a supervisor. Terminate only the PID written by our own
            // private fixture, then reap uv; terminating uv alone leaves Python.
            if let data = try? Data(contentsOf: ready),
               let values = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let pid = values["pid"] as? Int32, pid > 1 { kill(pid, SIGKILL) }
            if fixture.isRunning { fixture.terminate(); fixture.waitUntilExit() }
            // Never recurse through a still-mounted fixture if disconnect failed.
            if mountForCleanup.map({ !LegacyMountEngine.anyMount($0) }) ?? true {
                try? FileManager.default.removeItem(at: work)
            }
        }
        for _ in 0..<150 {
            if FileManager.default.fileExists(atPath: ready.path) { break }
            guard fixture.isRunning else { throw FileIntegrationError.unavailable }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: ready.path))
        let paths = AppPaths(root: work.appendingPathComponent("app"), mounts: work.appendingPathComponent("mounts"))
        let engine = MountEngine(binaryURL: repository.appendingPathComponent("Vendor/rclone/arm64/rclone"), offlineBinaryURL: binary, paths: paths, automaticMonitoring: false)
        let profile = ConnectionProfile(name: "Integration Fixture", endpoint: "http://127.0.0.1:\(port)")
        mountForCleanup = paths.mount(profile).path
        try await engine.connect(profile, secret: ConnectionSecret())
        do {
            try await engine.pause(profile.id)
            let integration = FileIntegration(paths: paths)
            let id = profile.id.uuidString
            let list = try await response(integration, ["request": "list", "mountID": id, "path": ""])
            XCTAssertEqual(list["ok"] as? Bool, true, String(describing: list))
            let result = try XCTUnwrap(list["result"] as? [String: Any])
            XCTAssertTrue((result["items"] as? [[String: Any]])?.contains(where: { $0["path"] as? String == "a b.txt" }) == true)
            let read = try await response(integration, ["request": "read", "mountID": id, "path": "a b.txt", "length": 1_048_576])
            let contents = try XCTUnwrap(read["result"] as? [String: Any])
            XCTAssertEqual(Data(base64Encoded: try XCTUnwrap(contents["dataBase64"] as? String)), payload)
            // Warm both the kernel directory listing and the file vnode. Control
            // API mutations must remain coherent without globally disabling cache.
            let mountedRoot = paths.mount(profile)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: mountedRoot.path).contains("a b.txt"))
            XCTAssertEqual(try Data(contentsOf: mountedRoot.appendingPathComponent("a b.txt")), payload)
            let operationID = UUID()
            let deletion: [String: Any] = ["request": "action", "mountID": id, "action": "delete", "path": "a b.txt", "operationID": operationID.uuidString]
            let deleted = try await response(integration, deletion)
            XCTAssertEqual(deleted["ok"] as? Bool, true, String(describing: deleted))
            let retried = try await response(integration, deletion)
            XCTAssertEqual(retried["ok"] as? Bool, true, String(describing: retried))
            XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: mountedRoot.path).contains("a b.txt"))
            let immediateReplacement = Data("replacement before any remount\n".utf8)
            try immediateReplacement.write(to: mountedRoot.appendingPathComponent("a b.txt"))
            let immediateRetry = try await response(integration, deletion)
            XCTAssertEqual(immediateRetry["ok"] as? Bool, true, String(describing: immediateRetry))
            XCTAssertEqual(try Data(contentsOf: mountedRoot.appendingPathComponent("a b.txt")), immediateReplacement)
            // Remove only the new fixture with a fresh operation ID, leaving the
            // original ID available for the restart/replay checks below.
            try await integration.delete(profile.id, path: "a b.txt", operationID: UUID())
            // Exercise a warm nested parent and same-name directory recreation.
            let nested = mountedRoot.appendingPathComponent("nested")
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            try payload.write(to: nested.appendingPathComponent("child.txt"))
            _ = try FileManager.default.contentsOfDirectory(atPath: nested.path)
            let childID = UUID()
            try await integration.delete(profile.id, path: "nested/child.txt", operationID: childID)
            try immediateReplacement.write(to: nested.appendingPathComponent("child.txt"))
            XCTAssertEqual(try Data(contentsOf: nested.appendingPathComponent("child.txt")), immediateReplacement)
            let directoryID = UUID()
            try await integration.delete(profile.id, path: "nested", operationID: directoryID)
            try await integration.delete(profile.id, path: "nested/child.txt", operationID: childID)
            try immediateReplacement.write(to: nested)
            try await integration.delete(profile.id, path: "nested/child.txt", operationID: childID)
            try await integration.delete(profile.id, path: "nested", operationID: directoryID)
            XCTAssertEqual(try Data(contentsOf: nested), immediateReplacement)
            try await integration.delete(profile.id, path: "nested", operationID: UUID())
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
            try immediateReplacement.write(to: nested.appendingPathComponent("keep.txt"))
            try await integration.delete(profile.id, path: "nested", operationID: directoryID)
            XCTAssertEqual(try Data(contentsOf: nested.appendingPathComponent("keep.txt")), immediateReplacement)
            let items = try await integration.trashList(profile.id)
            XCTAssertTrue(items.isEmpty)
            XCTAssertTrue(FileManager.default.fileExists(atPath: remote.appendingPathComponent("a b.txt").path), "Paused deletion must wait for sync")
            let oldRequest = try await response(integration, ["request": "action", "mountID": id, "action": "trash", "path": "a b.txt"])
            XCTAssertEqual((oldRequest["error"] as? [String: Any])?["code"] as? String, "invalidRequest")
            let rootDelete = try await response(integration, ["request": "action", "mountID": id, "action": "delete", "path": ""])
            XCTAssertEqual((rootDelete["error"] as? [String: Any])?["code"] as? String, "invalidPath")
            // A hidden terminal is still a cwd holder. Exercise the real macOS
            // refusal with a child we own, while local writes remain queued.
            let holder = Process()
            holder.executableURL = URL(fileURLWithPath: "/bin/sleep")
            holder.arguments = ["60"]
            holder.currentDirectoryURL = mountedRoot
            holder.standardInput = FileHandle.nullDevice
            holder.standardOutput = FileHandle.nullDevice
            holder.standardError = FileHandle.nullDevice
            try holder.run()
            defer { if holder.isRunning { holder.terminate() } }
            do {
                try await engine.disconnect(profile.id)
                XCTFail("a cwd holder must prevent ordinary unmount")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("sleep"), error.localizedDescription)
                XCTAssertTrue(error.localizedDescription.contains(String(holder.processIdentifier)), error.localizedDescription)
                XCTAssertTrue(error.localizedDescription.contains("cd ~"), error.localizedDescription)
            }
            XCTAssertTrue(LegacyMountEngine.anyMount(mountedRoot.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: paths.session(profile.id).path))
            XCTAssertEqual(try Data(contentsOf: nested.appendingPathComponent("keep.txt")), immediateReplacement)
            let retained = await engine.snapshot(profile.id)
            XCTAssertTrue(retained.hasPendingWrites, "failed unmount must retain queued writes")
            holder.terminate()
            while holder.isRunning { try await Task.sleep(nanoseconds: 20_000_000) }
            try await engine.disconnect(profile.id)
            try await engine.connect(profile, secret: ConnectionSecret())
            let afterRestart = try await response(integration, deletion)
            XCTAssertEqual(afterRestart["ok"] as? Bool, true, String(describing: afterRestart))
            try await engine.resume(profile.id)
            for _ in 0..<150 {
                let snapshot = await engine.snapshot(profile.id)
                if !snapshot.hasPendingWrites { break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            XCTAssertFalse(FileManager.default.fileExists(atPath: remote.appendingPathComponent("a b.txt").path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: remote.appendingPathComponent(".harborleaf-trash").path))
            // A delayed retry must never delete a new file created at the same name.
            let replacement = Data("new file survives stale delete retry\n".utf8)
            try replacement.write(to: mountedRoot.appendingPathComponent("a b.txt"))
            let delayed = try await response(integration, deletion)
            XCTAssertEqual(delayed["ok"] as? Bool, true, String(describing: delayed))
            for _ in 0..<150 {
                let snapshot = await engine.snapshot(profile.id)
                if !snapshot.hasPendingWrites { break }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            try await engine.disconnect(profile.id)
            try await engine.connect(profile, secret: ConnectionSecret())
            XCTAssertEqual(try Data(contentsOf: paths.mount(profile).appendingPathComponent("a b.txt")), replacement)
            XCTAssertEqual(try Data(contentsOf: remote.appendingPathComponent("a b.txt")), replacement)
            let reopened = try await integration.trashList(profile.id)
            XCTAssertTrue(reopened.isEmpty)
            let mounts = try await response(integration, ["request": "list"])
            XCTAssertEqual((mounts["result"] as? [[String: Any]])?.count, 1)
            try await engine.disconnect(profile.id)
        } catch {
            try? await engine.resume(profile.id)
            try? await engine.disconnect(profile.id)
            throw error
        }
    }

    private func response(_ integration: FileIntegration, _ input: [String: Any]) async throws -> [String: Any] {
        let bytes = await integration.handle(try JSONSerialization.data(withJSONObject: input))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let output = String(decoding: bytes, as: UTF8.self)
        for forbidden in ["Authorization", "token", "password", "controlPort", "binaryPath"] { XCTAssertFalse(output.contains(forbidden)) }
        return object
    }
    private func freePort() throws -> UInt16 {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { throw FileIntegrationError.unavailable }
        defer { close(descriptor) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0 else { throw FileIntegrationError.unavailable }
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &size) } }
        guard result == 0 else { throw FileIntegrationError.unavailable }
        return UInt16(bigEndian: address.sin_port)
    }
}
