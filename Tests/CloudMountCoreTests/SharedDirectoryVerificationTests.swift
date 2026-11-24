import XCTest
@testable import CloudMountCore

final class SharedDirectoryVerificationTests: XCTestCase {
    func testAcceptsOnlySuccessfulNonemptyContentVerification() throws {
        XCTAssertNoThrow(try SharedDirectoryVerification.check(.init(
            output: #"{"ok":true,"verifiedFiles":919,"verifiedBytes":256538927}"#, error: "", status: 0)))
        for response in [#"{"ok":true}"#, #"{"ok":true,"verifiedFiles":0,"verifiedBytes":0}"#,
                         #"{"ok":true,"verifiedFiles":1,"verifiedBytes":0}"#, #"{"ok":false}"#] {
            XCTAssertThrowsError(try SharedDirectoryVerification.check(.init(output: response, error: "", status: 0)))
        }
        XCTAssertThrowsError(try SharedDirectoryVerification.check(.init(
            output: #"{"ok":true,"verifiedFiles":1,"verifiedBytes":20}"#, error: "", status: 1)))
    }

    func testReportsRemoteUpdatesAndRemovals() throws {
        let result = try SharedDirectoryVerification.check(.init(
            output: #"{"ok":true,"verifiedFiles":1482,"verifiedBytes":672843418,"remoteUpdatedFiles":56,"remoteRemovedItems":2}"#,
            error: "", status: 0))
        XCTAssertEqual(result, SharedDirectoryVerification(verifiedFiles: 1482, verifiedBytes: 672_843_418, remoteUpdatedFiles: 56, remoteRemovedItems: 2))
        // Results from a service that predates these counters still decode.
        let legacy = try SharedDirectoryVerification.check(.init(
            output: #"{"ok":true,"verifiedFiles":3,"verifiedBytes":9,"remoteRemovedItems":-4}"#, error: "", status: 0))
        XCTAssertEqual(legacy.remoteUpdatedFiles, 0)
        XCTAssertEqual(legacy.remoteRemovedItems, 0)
    }

    func testFailureExplainsMismatchWithoutExposingRemoteDiagnostics() {
        let privateDiagnostic = "secret-private-ssh-config-value"
        for (code, expected) in [("pending_writes", "没同步"), ("content_mismatch", "不一样"),
                                 ("mostly_missing", "一半以上"), ("insufficient_cache", "不足以"),
                                 ("invalid_state", "正在被使用"), ("unavailable", "SSH")] {
            do {
                try SharedDirectoryVerification.check(.init(
                    output: "{\"ok\":false,\"code\":\"\(code)\",\"error\":\"\(privateDiagnostic)\"}",
                    error: privateDiagnostic, status: 1))
                XCTFail("failed verification accepted")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(expected), error.localizedDescription)
                XCTAssertFalse(error.localizedDescription.contains(privateDiagnostic))
            }
        }
        do {
            try SharedDirectoryVerification.check(.init(output: privateDiagnostic, error: privateDiagnostic, status: 1))
            XCTFail("invalid result accepted")
        } catch { XCTAssertFalse(error.localizedDescription.contains(privateDiagnostic)) }
    }

    func testMismatchNamesTheFileAndSaysWhetherToRetry() {
        func message(_ reason: String, path: String = "previews/Fig4.png") -> String {
            let payload = try! JSONSerialization.data(withJSONObject: ["ok": false, "code": "content_mismatch", "reason": reason, "path": path])
            do {
                try SharedDirectoryVerification.check(.init(output: String(decoding: payload, as: UTF8.self), error: "", status: 1))
                return ""
            } catch { return error.localizedDescription }
        }
        XCTAssertTrue(message("different_content").contains("「previews/Fig4.png」"))
        XCTAssertTrue(message("different_content").contains("不一样"))
        // A file being written during the check is a reason to try again, not a different folder.
        XCTAssertTrue(message("changed_during_check").contains("「previews/Fig4.png」正在被修改"))
        XCTAssertTrue(message("changed_during_check").contains("再点一次"))
        XCTAssertTrue(message("local_cache").contains("读不出来"))
        // A file name is shown as one line of plain text.
        let hostile = message("different_content", path: "a\u{1B}[31m\nb")
        XCTAssertTrue(hostile.contains("「a[31mb」"), hostile)
    }

    func testProgressReadsTheLatestCompleteLine() {
        let log = """
        2026/11/23 14:50:47 共享目录核验进度 files=1000 bytes=314951600
        2026/11/23 14:50:48 INFO No host key validation is being performed.
        2026/11/23 14:50:49 共享目录核验进度 files=1050 bytes=318049696
        2026/11/23 14:50:51 共享目录核验进度 files=1100 byt
        """
        XCTAssertEqual(SharedDirectoryVerification.Progress.latest(in: log), .init(files: 1050, bytes: 318_049_696))
        XCTAssertNil(SharedDirectoryVerification.Progress.latest(in: "no progress here\nfiles=x bytes=1"))
    }
}
