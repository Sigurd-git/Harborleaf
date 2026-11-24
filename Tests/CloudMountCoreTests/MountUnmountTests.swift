import Foundation
import XCTest
@testable import CloudMountCore

final class MountUnmountTests: XCTestCase {
    func testAlreadyUnmountedIsIdempotentAndDoesNotRunCommands() async throws {
        var calls = 0
        try await MountUnmount.unmount(mountPath: "/fixture/mount", isMounted: { false }) { _, _, _ in
            calls += 1
            return ProcessOutput(output: "", error: "", status: 0)
        }
        XCTAssertEqual(calls, 0)
    }

    func testOrdinaryUnmountUsesOnlyDiskutilAndAcceptsDetachedNonzeroResult() async throws {
        var mounted = true
        var invocation: (String, [String])?
        try await MountUnmount.unmount(mountPath: "/fixture/mount", isMounted: { mounted }) { executable, arguments, _ in
            invocation = (executable.path, arguments)
            mounted = false
            return ProcessOutput(output: "", error: "busy", status: 1)
        }
        XCTAssertEqual(invocation?.0, "/usr/sbin/diskutil")
        XCTAssertEqual(invocation?.1, ["unmount", "/fixture/mount"])
        XCTAssertFalse(mounted)
    }

    func testOccupiedUnmountShowsOnlyDeduplicatedSafeProcessDetails() async throws {
        let secretPath = "/Users/example/Private Document.ai"
        let lsofOutput = """
        p80222
        cfish
        f3
        n\(secretPath)
        p80222
        cfish
        fcwd
        p17
        cTextEdit
        fcwd
        pnot-a-pid
        cBad
        fcwd
        p18
        cBad Name
        fcwd
        """
        let mounted = true
        var commands: [[String]] = []
        do {
            try await MountUnmount.unmount(mountPath: "/fixture/mount", isMounted: { mounted }) { executable, arguments, _ in
                commands.append([executable.path] + arguments)
                if executable.path.hasSuffix("diskutil") {
                    return ProcessOutput(output: "", error: "Resource busy: \(secretPath)", status: 1)
                }
                return ProcessOutput(output: lsofOutput, error: "stderr \(secretPath)", status: 0)
            }
            XCTFail("mounted busy volume must reject shutdown")
        } catch {
            let message = error.localizedDescription
            XCTAssertTrue(message.contains("还有应用正在使用这个文件夹"))
            XCTAssertTrue(message.contains("fish (PID 80222，它的当前文件夹在这里面)"))
            XCTAssertTrue(message.contains("TextEdit (PID 17，它的当前文件夹在这里面)"))
            XCTAssertFalse(message.contains(secretPath))
            XCTAssertTrue(message.contains("Bad Name (PID 18，它的当前文件夹在这里面)"))
            XCTAssertEqual(commands.count, 2)
            XCTAssertEqual(commands[0], ["/usr/sbin/diskutil", "unmount", "/fixture/mount"])
            XCTAssertEqual(commands[1], ["/usr/sbin/lsof", "-nP", "-Fpcf", "+f", "--", "/fixture/mount"])
        }
        XCTAssertTrue(mounted, "failure must leave mount ownership to caller; no shutdown occurs here")
    }

    func testQuitPreflightReportsOccupantWithoutCallingUnmount() async {
        var commands: [String] = []
        do {
            try await MountUnmount.checkOccupancy(mountPath: "/fixture/mount") { executable, _, _ in
                commands.append(executable.path)
                return ProcessOutput(output: "p17\ncfish\nfcwd\n", error: "", status: 0)
            }
            XCTFail("quit preflight must surface an active occupant")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("fish (PID 17"))
        }
        XCTAssertEqual(commands, ["/usr/sbin/lsof"])
    }

    func testDiagnosticFailureKeepsSanitizedOriginalUnmountReason() async throws {
        let secretPath = "/Users/example/private"
        let mounted = true
        do {
            try await MountUnmount.unmount(mountPath: "/fixture/mount", isMounted: { mounted }) { executable, _, _ in
                if executable.path.hasSuffix("diskutil") {
                    return ProcessOutput(output: "", error: "Resource busy: \(secretPath)", status: 1)
                }
                throw NSError(domain: "lsof", code: 1, userInfo: [NSLocalizedDescriptionKey: "failed \(secretPath)"])
            }
            XCTFail("unmount failure must propagate")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("Resource busy"))
            XCTAssertFalse(error.localizedDescription.contains(secretPath))
            XCTAssertTrue(error.localizedDescription.contains("没能查出是哪个应用在使用它"))
        }
        XCTAssertTrue(mounted)
    }

    func testCancellationFromRunnerPropagatesWithoutRunningDiagnostics() async {
        var calls = 0
        do {
            try await MountUnmount.unmount(mountPath: "/fixture/mount", isMounted: { true }) { _, _, _ in
                calls += 1
                throw CancellationError()
            }
            XCTFail("cancellation must propagate")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(calls, 1)
    }

    func testCancellationAfterSuccessfulRunnerResultPropagates() async {
        do {
            try await MountUnmount.unmount(mountPath: "/fixture/mount", isMounted: { true }) { _, _, _ in
                withUnsafeCurrentTask { $0?.cancel() }
                return ProcessOutput(output: "", error: "", status: 0)
            }
            XCTFail("cancellation after process completion must still propagate")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testTimedOutUnmountStillAttemptsBoundedOccupantDiagnostics() async {
        var calls: [String] = []
        do {
            try await MountUnmount.unmount(mountPath: "/fixture/mount", isMounted: { true }) { executable, _, timeout in
                calls.append(executable.path)
                if executable.path.hasSuffix("diskutil") {
                    XCTAssertEqual(timeout, 15)
                    throw NSError(domain: "ProcessRunner", code: 1, userInfo: [NSLocalizedDescriptionKey: "timed out at /Users/private/mount"])
                }
                XCTAssertEqual(timeout, 3)
                return ProcessOutput(output: "p42\ncfish\nfcwd\n", error: "", status: 0)
            }
            XCTFail("timed-out unmount with a live mount must be reported")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("fish (PID 42，它的当前文件夹在这里面)"))
            XCTAssertFalse(error.localizedDescription.contains("/Users/private"))
        }
        XCTAssertEqual(calls, ["/usr/sbin/diskutil", "/usr/sbin/lsof"])
    }

    func testVolumeUnmountedDuringOccupantDiagnosticsMakesOperationSucceed() async throws {
        var mounted = true
        try await MountUnmount.unmount(mountPath: "/fixture/mount", isMounted: { mounted }) { executable, _, _ in
            if executable.path.hasSuffix("diskutil") {
                return ProcessOutput(output: "", error: "busy", status: 1)
            }
            mounted = false
            return ProcessOutput(output: "p42\ncfish\nfcwd\n", error: "", status: 0)
        }
        XCTAssertFalse(mounted)
    }

    func testDiagnosticParserIgnoresNamesAndRejectsMalformedPIDAndFields() {
        let parsed = MountUnmount.parseOccupants("""
        p9
        cnotes
        f3
        n/Users/secret/path
        p9
        cnotes
        fcwd
        p 10
        cTerminal
        fcwd
        pbad
        cInvalid
        fcwd
        p11
        c
        fcwd
        """)
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed.first?.pid, 9)
        XCTAssertEqual(parsed.first?.command, "notes")
        XCTAssertEqual(parsed.first?.hasWorkingDirectory, true)

        let appName = MountUnmount.parseOccupants("p12\ncVisual Studio Code\u{7}\nf3")
        XCTAssertEqual(appName.first?.command, "Visual Studio Code")

        let many = (1...30).map { "p\($0)\ncproc\($0)\nf3" }.joined(separator: "\n")
        XCTAssertEqual(MountUnmount.parseOccupants(many).count, 9)
    }
}
