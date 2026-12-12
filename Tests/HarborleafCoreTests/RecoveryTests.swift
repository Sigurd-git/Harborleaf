import Foundation
import Darwin
import XCTest
@testable import HarborleafCore

final class RecoveryTests: XCTestCase {
    func testUnknownCacheMetadataCannotBeTreatedAsClean() throws {
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cache) }
        let meta = cache.appendingPathComponent("vfsMeta/remote")
        try FileManager.default.createDirectory(at: meta, withIntermediateDirectories: true)
        try Data("{\"Size\":42}".utf8).write(to: meta.appendingPathComponent("file.txt"))
        XCTAssertThrowsError(try CacheInspector.hasPendingWrites(in: cache))
    }
    func testPrivateConfigurationInputIsSeekableAndHasNoFilesystemLink() throws {
        let bytes = Data("private fixture configuration".utf8)
        let handle = try ProcessRunner.privateInput(bytes)
        defer { try? handle.close() }
        var info = stat()
        XCTAssertEqual(fstat(handle.fileDescriptor, &info), 0)
        XCTAssertEqual(info.st_nlink, 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o600)
        XCTAssertEqual(try handle.readToEnd(), bytes)
        try handle.seek(toOffset: 0)
        XCTAssertEqual(try handle.readToEnd(), bytes)
    }
    func testAnOrphanCachedFileCountsAsPendingEvenWhenOtherMetadataExists() throws {
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cache) }
        let data = cache.appendingPathComponent("vfs/remote")
        let meta = cache.appendingPathComponent("vfsMeta/remote")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: meta, withIntermediateDirectories: true)
        try Data("recoverable bytes".utf8).write(to: data.appendingPathComponent("lost-metadata.txt"))
        try Data("{\"Dirty\":false}".utf8).write(to: meta.appendingPathComponent("another.txt"))
        XCTAssertTrue(try CacheInspector.hasPendingWrites(in: cache))
    }

    func testProcessRunnerTimesOutItsOwnChild() async throws {
        let start = ProcessInfo.processInfo.systemUptime
        do {
            _ = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/sleep"), arguments: ["10"], timeout: 0.1)
            XCTFail("The child must time out")
        } catch { XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 3) }
    }

    func testCancelledProcessRunnerDoesNotLaunchChild() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = directory.appendingPathComponent("launched")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/touch"),
                                            arguments: [marker.path])
        }
        do {
            try await task.value
            XCTFail("A cancelled caller must not launch a child")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testProcessRunnerDeliversFinalStandardErrorProgress() async throws {
        let progress = ProgressRecorder()
        let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "/bin/sleep 0.1; printf 'files=3 bytes=25\\n' >&2"],
            errorProgress: { progress.chunks.append($0) })
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.error, "files=3 bytes=25\n")
        XCTAssertEqual(progress.chunks.joined(), result.error)
    }

    func testProcessRunnerStopsGrandchildrenWhenAskedToKillTheTree() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let pidFile = folder.appendingPathComponent("grandchild.pid")
        // The shell exits on SIGTERM; its background sleep would not.
        let script = "/bin/sleep 60 & echo $! > '\(pidFile.path)'; wait"
        do {
            _ = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/bin/sh"), arguments: ["-c", script],
                                            timeout: 1, killTree: true)
            XCTFail("The child must time out")
        } catch {}
        let text = try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let grandchild = try XCTUnwrap(pid_t(text))
        defer { kill(grandchild, SIGKILL) }
        let deadline = ProcessInfo.processInfo.systemUptime + 3
        while kill(grandchild, 0) == 0 && ProcessInfo.processInfo.systemUptime < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertNotEqual(kill(grandchild, 0), 0, "The grandchild must not outlive the timed-out call")
    }

    func testProcessRunnerDrainsLargeOutputWithoutPipeDeadlock() async throws {
        let result = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/seq"), arguments: ["1", "20000"], timeout: 5)
        XCTAssertEqual(result.status, 0)
        XCTAssertTrue(result.output.hasPrefix("1\n"))
        XCTAssertTrue(result.output.hasSuffix("20000\n"))
    }

    func testManyFastConcurrentProcessesFinishWithoutRunLoopWaits() async throws {
        let results = try await withThrowingTaskGroup(of: ProcessOutput.self, returning: [ProcessOutput].self) { group in
            for _ in 0..<48 {
                group.addTask {
                    try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/true"), arguments: [], timeout: 3)
                }
            }
            var values: [ProcessOutput] = []
            for try await result in group { values.append(result) }
            return values
        }
        XCTAssertEqual(results.count, 48)
        XCTAssertTrue(results.allSatisfy { $0.status == 0 })
    }

    func testConnectionOverridesCannotBeChangedByInheritedRcloneEnvironment() {
        let values = ProcessRunner.cleanEnvironment(["RCLONE_CONFIG_TEST_TYPE": "sftp", "RCLONE_RC_PASS": "test-token"])
        XCTAssertEqual(values["RCLONE_CONFIG_TEST_TYPE"], "sftp")
        XCTAssertEqual(values["RCLONE_RC_PASS"], "test-token")
        XCTAssertEqual(values["PATH"], "/usr/bin:/bin:/usr/sbin:/sbin")
        let inherited = ProcessInfo.processInfo.environment.keys.filter { $0.uppercased().hasPrefix("RCLONE_") }
        for key in inherited where !["RCLONE_CONFIG_TEST_TYPE", "RCLONE_RC_PASS"].contains(key) { XCTAssertNil(values[key]) }
    }
}

// ProcessRunner calls this from its worker and the test reads it after the worker returns.
private final class ProgressRecorder: @unchecked Sendable {
    var chunks: [String] = []
}
