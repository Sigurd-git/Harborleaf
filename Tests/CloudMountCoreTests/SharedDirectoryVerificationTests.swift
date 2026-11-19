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

    func testFailureExplainsMismatchWithoutExposingRemoteDiagnostics() {
        let privateDiagnostic = "secret-private-ssh-config-value"
        for (code, expected) in [("pending_writes", "未同步"), ("content_mismatch", "不一致"),
                                 ("insufficient_cache", "足够"), ("invalid_state", "仍在使用"),
                                 ("unavailable", "SSH")] {
            do {
                try SharedDirectoryVerification.check(.init(
                    output: "{\"ok\":false,\"code\":\"\(code)\",\"error\":\"\(privateDiagnostic)\"}",
                    error: privateDiagnostic, status: 1))
                XCTFail("failed verification accepted")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains(expected))
                XCTAssertFalse(error.localizedDescription.contains(privateDiagnostic))
            }
        }
        do {
            try SharedDirectoryVerification.check(.init(output: privateDiagnostic, error: privateDiagnostic, status: 1))
            XCTFail("invalid result accepted")
        } catch { XCTAssertFalse(error.localizedDescription.contains(privateDiagnostic)) }
    }
}
