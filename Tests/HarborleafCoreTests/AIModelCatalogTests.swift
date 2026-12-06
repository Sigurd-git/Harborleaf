import XCTest
@testable import HarborleafCore

final class AIModelCatalogTests: XCTestCase {
    private func helper(_ body: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("service")
        try Data(("#!/bin/sh\n" + body).utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    func testCatalogUsesSelectedExecutableAndEnvironment() async throws {
        let service = try helper(#"""
        test "$1" = 'model-catalog' && test "$2" = '--provider' && test "$3" = 'codex' && test "$4" = '--tool' && test "$5" = '/tmp/selected codex' && test "$CATALOG_TEST" = 'selected-env' || exit 4
        printf '%s' '{"models":[{"id":"model-new","name":"New model","description":"From CLI","isDefault":true}],"source":"cli"}'
        """#)
        let tool = AITool(executable: URL(fileURLWithPath: "/tmp/selected codex"), environment: ["CATALOG_TEST": "selected-env"])
        let catalog = try await AIModelCatalogService.load(service: service, provider: .chatgpt, tool: tool)
        XCTAssertEqual(catalog.models.map(\.id), ["model-new"])
        XCTAssertEqual(catalog.models.first?.isDefault, true)
    }

    func testRejectsFailedOrUntrustedCatalog() async throws {
        let tool = AITool(executable: URL(fileURLWithPath: "/tmp/claude"), environment: [:])
        for body in ["exit 1", #"printf '%s' '{"models":[],"source":"guessed"}'"#,
                     #"printf '%s' '{"models":[{"id":"x","name":"X"},{"id":"x","name":"Y"}],"source":"cli"}'"#] {
            do {
                _ = try await AIModelCatalogService.load(service: helper(body), provider: .claude, tool: tool)
                XCTFail("invalid or failed catalogs must not be offered")
            } catch { }
        }
    }
}
