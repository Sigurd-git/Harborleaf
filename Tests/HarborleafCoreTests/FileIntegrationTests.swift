import Foundation
import Darwin
import XCTest
@testable import HarborleafCore

final class FileIntegrationTests: XCTestCase {
    func testCachedAvailabilityIsIndependentOfBadgeAndFiltersPaths() {
        let cached = FileIntegration.integrationCached([
            "": true, "edited.ai": true, "partial.ai": false, "../private": true, "/etc/passwd": true
        ], paths: ["edited.ai", "partial.ai", "missing.ai", "../private", ""])
        XCTAssertEqual(cached, ["edited.ai": true, "partial.ai": false])
    }

    func testPluginBadgeSnapshotAllowsOnlyRelativePathsAndKnownStates() {
        let badges = FileIntegration.integrationBadges([
            "": "ready", "目录/文 件.txt": "pending", "a.txt": "online",
            "../private": "conflict", "/etc/passwd": "ready", "a//b": "ready",
            "secret": "password-sentinel", "bad\nname": "error", "a/../b": "ready"
        ])
        XCTAssertEqual(badges, ["": "ready", "目录/文 件.txt": "pending", "a.txt": "online"])
        XCTAssertEqual(FileIntegration.integrationBadges(badges, paths: ["a.txt", "unknown", "../private"]), ["a.txt": "online"])
        let id = UUID().uuidString
        XCTAssertNoThrow(try IntegrationRequest.decode(Data("{\"request\":\"status\",\"mountID\":\"\(id)\",\"paths\":[\"a.txt\",\"\"]}".utf8)).validate())
        for request in ["{\"request\":\"list\",\"paths\":[\"a\"]}",
                        "{\"request\":\"status\",\"mountID\":\"\(id)\",\"paths\":[]}",
                        "{\"request\":\"status\",\"mountID\":\"\(id)\",\"paths\":[\"../a\"]}"] {
            XCTAssertThrowsError(try IntegrationRequest.decode(Data(request.utf8)).validate())
        }
    }

    func testRequestSchemaAndBoundsRejectCredentialsAndDangerousActions() throws {
        let id = UUID().uuidString
        let invalid = [
            "{\"request\":\"list\",\"token\":\"secret\"}",
            "{\"request\":\"status\",\"mountID\":\"not-a-uuid\"}",
            "{\"request\":\"action\",\"mountID\":\"\(id)\",\"action\":\"shutdown\",\"path\":\"\"}",
            "{\"request\":\"action\",\"mountID\":\"\(id)\",\"action\":\"trash\",\"path\":\"\"}",
            "{\"request\":\"action\",\"mountID\":\"\(id)\",\"action\":\"trash\",\"path\":\"old-client.txt\"}",
            "{\"request\":\"action\",\"mountID\":\"\(id)\",\"action\":\"delete\",\"path\":\"\"}",
            "{\"request\":\"read\",\"mountID\":\"\(id)\",\"path\":\"a\",\"length\":1048577}",
            "{\"request\":\"read\",\"mountID\":\"\(id)\",\"path\":\"a\",\"offset\":-1}",
            "{\"request\":\"read\",\"mountID\":\"\(id)\",\"path\":\"a\",\"offset\":18446744073709551615}",
            "{\"request\":\"restore\",\"mountID\":\"\(id)\",\"operationID\":\"\(id)\",\"path\":\"a\"}",
            "{\"request\":\"list\",\"path\":\"a\"}",
            "{\"request\":\"trash-list\"}", "{}", "[]", "{} {}"
        ]
        for json in invalid {
            XCTAssertThrowsError(try IntegrationRequest.decode(Data(json.utf8)).validate(), json)
        }
        for json in ["{\"request\":\"list\"}",
                     "{\"request\":\"list\",\"mountID\":\"\(id)\",\"path\":\"\"}",
                     "{\"request\":\"action\",\"mountID\":\"\(id)\",\"action\":\"delete\",\"path\":\"a b/中文;$(echo)\",\"operationID\":\"\(id)\"}"] {
            XCTAssertNoThrow(try IntegrationRequest.decode(Data(json.utf8)).validate())
        }
        XCTAssertThrowsError(try IntegrationRequest.decode(Data(repeating: 32, count: 65_537)))
    }

    func testPathsAndSymlinksCannotEscapeMountOrDeleteRoot() throws {
        let root = fixtureRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let mount = root.appendingPathComponent("mount"), outside = root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("outside-secret".utf8).write(to: outside.appendingPathComponent("secret"))
        try Data("safe".utf8).write(to: mount.appendingPathComponent("safe"))
        try FileManager.default.createSymbolicLink(at: mount.appendingPathComponent("escape"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: mount.appendingPathComponent("inside-link"), withDestinationURL: mount.appendingPathComponent("safe"))
        try FileManager.default.createSymbolicLink(at: mount.appendingPathComponent("dangling"), withDestinationURL: outside.appendingPathComponent("missing"))
        for path in ["/etc/passwd", "..", "a/../b", "./a", "a//b", "a/", "a\\b", "a\n", "a\r", "a\0"] {
            XCTAssertThrowsError(try FilePathSafety.validate(path), path)
        }
        for path in ["escape/secret", "escape/new", "inside-link", "dangling"] {
            XCTAssertThrowsError(try FilePathSafety.check(path, root: mount, allowMissing: true), path)
        }
        XCTAssertNoThrow(try FilePathSafety.check("safe", root: mount))
        XCTAssertNoThrow(try FilePathSafety.check("new/sub/file", root: mount, allowMissing: true))
        XCTAssertNoThrow(try FilePathSafety.check("safe/former-child", root: mount, allowMissing: true))
        XCTAssertThrowsError(try FilePathSafety.relativePath(mount.path + "-other/safe", root: mount.path))
        XCTAssertEqual(try FilePathSafety.relativePath(mount.path + "/safe", root: mount.path), "safe")
        XCTAssertThrowsError(try OfflineAction(action: "trash", path: "").validate())
        XCTAssertThrowsError(try OfflineAction(action: "trash", path: "old-client.txt").validate())
        XCTAssertThrowsError(try OfflineAction(action: "delete", path: "", operationID: UUID().uuidString).validate())
        XCTAssertThrowsError(try OfflineAction(action: "delete", path: "a").validate())
    }

    func testSessionReaderRejectsPublicPermissionsSymlinksAndForgedRoots() throws {
        let root = fixtureRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths(root: root, mounts: root.appendingPathComponent("mounts"))
        try paths.prepare()
        let id = UUID()
        let mount = paths.mounts.appendingPathComponent("fixture")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        var record = OfflineEngineSession(id: id, pid: getpid(), processBirth: "fixture", nfsPort: 12049,
            controlPort: 15577, token: String(repeating: "T", count: 44), mountPath: mount.path,
            binaryPath: "/fixture/service", identity: String(repeating: "b", count: 64), storePath: paths.offline(id).path, readOnly: false)
        let reader = FileSessionReader(paths: paths)
        try protectedAtomicWrite(JSONEncoder().encode(record), to: paths.session(id))
        XCTAssertEqual(try reader.read(id).id, id)
        XCTAssertEqual(try reader.ids(), [id])
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: paths.session(id).path)
        XCTAssertThrowsError(try reader.read(id))
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: paths.session(id).path)
        record.mountPath = root.appendingPathComponent("outside").path
        try protectedAtomicWrite(JSONEncoder().encode(record), to: paths.session(id))
        XCTAssertThrowsError(try reader.read(id))
        record.mountPath = mount.path
        record.id = UUID()
        try protectedAtomicWrite(JSONEncoder().encode(record), to: paths.session(id))
        XCTAssertThrowsError(try reader.read(id))
        record.id = id
        let target = root.appendingPathComponent("private-journal")
        try protectedAtomicWrite(JSONEncoder().encode(record), to: target)
        try FileManager.default.removeItem(at: paths.session(id))
        try FileManager.default.createSymbolicLink(at: paths.session(id), withDestinationURL: target)
        XCTAssertThrowsError(try reader.read(id))
        try FileManager.default.removeItem(at: paths.session(id))
        XCTAssertEqual(link(target.path, paths.session(id).path), 0)
        XCTAssertThrowsError(try reader.read(id))
        try FileManager.default.removeItem(at: paths.session(id))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.appendingPathComponent("Sessions").path)
        XCTAssertThrowsError(try reader.ids())
    }

    func testErrorsAndMountResultsDoNotExposeSessionsOrDiagnostics() async throws {
        let sentinel = "password-and-token-sentinel"
        let output = FileIntegration.failure(NSError(domain: sentinel, code: 1, userInfo: [NSLocalizedDescriptionKey: sentinel]))
        XCTAssertFalse(String(decoding: output, as: UTF8.self).contains(sentinel))
        let root = fixtureRoot(); defer { try? FileManager.default.removeItem(at: root) }
        let paths = AppPaths(root: root, mounts: root.appendingPathComponent("mounts"))
        try paths.prepare()
        try Data(sentinel.utf8).write(to: paths.profiles)
        let integration = FileIntegration(paths: paths)
        let list = await integration.handle(Data("{\"request\":\"list\"}".utf8))
        XCTAssertEqual((try JSONSerialization.jsonObject(with: list) as? [String: Any])?["ok"] as? Bool, true)
        let unknown = await integration.handle(Data("{\"request\":\"status\",\"mountID\":\"\(UUID().uuidString)\"}".utf8))
        for data in [list, unknown] {
            let text = String(decoding: data, as: UTF8.self)
            for forbidden in [sentinel, "token", "password", "binaryPath", "identity", "controlPort"] { XCTAssertFalse(text.contains(forbidden)) }
        }
    }

    func testTrashHTTPContractAuthenticatesAndChecksIdentityBeforeAction() async throws {
        let id = UUID(), operationID = UUID(), token = String(repeating: "T", count: 44)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [IntegrationURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel(); IntegrationURLProtocol.handler = nil }
        let control = OfflineControl(port: 15577, token: token, volumeID: id, pid: 42, session: session)
        var endpoints: [String] = []
        IntegrationURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.host, "127.0.0.1")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + token)
            let endpoint = request.url!.path
            endpoints.append(endpoint)
            if endpoint == "/v1/status" { return (200, try self.status(id: id)) }
            if endpoint == "/v1/trash" {
                return (200, try JSONSerialization.data(withJSONObject: ["items": [["id": operationID.uuidString,
                    "originalPath": "a b/中文", "trashedPath": ".harborleaf-trash/\(operationID.uuidString)/中文",
                    "deletedAt": "2026-10-14T10:20:30.123456789Z", "size": 42, "isDirectory": false, "extra": "ignored"]]]))
            }
            let bytes: Data
            if let data = request.httpBody { bytes = data }
            else if let stream = request.httpBodyStream {
                stream.open(); defer { stream.close() }
                var data = Data(), buffer = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buffer, maxLength: buffer.count)
                    guard count >= 0 else { throw URLError(.cannotDecodeContentData) }
                    if count == 0 { break }
                    data.append(contentsOf: buffer.prefix(count))
                }
                bytes = data
            } else { throw URLError(.cannotDecodeContentData) }
            let body = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            XCTAssertEqual(body["action"] as? String, "restore")
            XCTAssertEqual(body["operationID"] as? String, operationID.uuidString)
            return (200, Data("{\"ok\":true,\"item\":{}}".utf8))
        }
        let items = try await control.trashList()
        XCTAssertEqual(items.first?.deletedAt, "2026-10-14T10:20:30.123456789Z")
        try await control.action(.init(action: "restore", operationID: operationID.uuidString))
        XCTAssertEqual(endpoints, ["/v1/status", "/v1/trash", "/v1/status", "/v1/action"])
        endpoints = []
        IntegrationURLProtocol.handler = { request in
            endpoints.append(request.url!.path)
            return (200, try self.status(id: UUID()))
        }
        do { try await control.action(.init(action: "delete", path: "a", operationID: operationID.uuidString)); XCTFail("Mismatched identity must fail") } catch {}
        XCTAssertEqual(endpoints, ["/v1/status"])
    }

    func testServerErrorsAreMappedWithoutEchoingRawMessage() async throws {
        let id = UUID(), token = String(repeating: "T", count: 44)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [IntegrationURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel(); IntegrationURLProtocol.handler = nil }
        let control = OfflineControl(port: 15577, token: token, volumeID: id, pid: 42, session: session)
        for (code, expected) in [("exists", FileIntegrationError.collision), ("needs_network", .needsNetwork), ("busy", .busy), ("forbidden", .forbidden), ("evict_pinned", .evictPinned), ("evict_pinned_children", .evictPinnedChildren), ("evict_pending", .evictPending), ("evict_conflict", .evictConflict), ("evict_in_use", .evictInUse), ("evict_protected", .evictProtected), ("evict_failed", .evictFailed), ("not_found", .notFound), ("private-token", .rejected)] {
            IntegrationURLProtocol.handler = { request in
                if request.url!.path == "/v1/status" { return (200, try self.status(id: id)) }
                return (409, try JSONSerialization.data(withJSONObject: ["code": code, "error": "password=\(token)"]))
            }
            do { try await control.action(.init(action: "delete", path: "a", operationID: UUID().uuidString)); XCTFail("Must fail") }
            catch {
                XCTAssertEqual(error as? FileIntegrationError, expected)
                XCTAssertFalse(error.localizedDescription.contains(token))
                XCTAssertFalse(error.localizedDescription.contains("password"))
            }
        }
    }

    private func status(id: UUID) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["version": 2, "pid": 42, "volumeID": id.uuidString,
            "online": false, "paused": false, "initialized": true, "identityBlocked": false, "bytesUsed": 0,
            "queued": 0, "uploading": 0, "errors": 0, "outOfSpace": false, "speed": 0, "bytesTransferred": 0,
            "pinTotal": 0, "pinReady": 0, "conflicts": 0, "conditionalWrites": true, "lastError": "secret-not-exposed"])
    }
    private func fixtureRoot() -> URL { FileManager.default.temporaryDirectory.appendingPathComponent("HarborleafIntegration-" + UUID().uuidString) }
}

private final class IntegrationURLProtocol: URLProtocol, @unchecked Sendable {
    static var handler: ((URLRequest) throws -> (Int, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            guard let handler = Self.handler else { throw URLError(.badServerResponse) }
            let (code, data) = try handler(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
