import Foundation
import XCTest
@testable import HarborleafCore

final class ArchiveSessionTests: XCTestCase {
    private struct Fixture {
        let directory: URL
        let now = Date()
        let codexID = "4d3ccc1e-a2d0-409a-a556-bd7faa2569ae"
        let claudeID = "665ffe37-602d-44b9-830e-5dc428484791"
        let orphanID = "c9284dc8-7d61-4963-92d7-6ebc0a9b1a2d"
        var home: URL { directory.appendingPathComponent("home") }
        var codex: String { "sessions/2025/01/02/rollout-2025-01-02T03-04-05-\(codexID).jsonl" }
        var claude: String { "projects/-workspace-ocean/\(claudeID).jsonl" }
        var codexImage: String { "generated_images/\(codexID)/result.png" }
        var claudeTool: String { "projects/-workspace-ocean/\(claudeID)/tool-results/toolu_sample.txt" }

        init() throws {
            directory = FileManager.default.temporaryDirectory.appendingPathComponent("HLArchiveSessions-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        }

        func file(_ source: ArchiveSource, _ path: String) -> URL { source.root(home).appendingPathComponent(path) }
        @discardableResult
        func write(_ source: ArchiveSource, _ path: String, data: Data, daysAgo: Int = 120) throws -> URL {
            let url = file(source, path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-Double(daysAgo) * 86_400)], ofItemAtPath: url.path)
            return url
        }
        func transcripts() throws -> (Data, Data) {
            let codexJSON = Data("""
                {"timestamp":"2025-01-02T03:04:05.100Z","type":"session_meta","payload":{"id":"\(codexID)","cwd":"/workspace/harbor","timestamp":"2025-01-02T03:04:05.100Z"}}
                {"type":"response_item","payload":{"role":"user","content":[{"type":"input_text","text":"<environment_context>ignored</environment_context>"}]}}
                {"type":"event_msg","payload":{"type":"user_message","message":"Review Harborleaf history"}}
                """.utf8)
            let claudeJSON = Data("""
                {"type":"user","sessionId":"\(claudeID)","cwd":"/workspace/ocean","timestamp":"2025-06-10T02:30:45Z","message":{"role":"user","content":[{"type":"text","text":"Check ocean data"}]}}
                {"type":"custom-title","sessionId":"\(claudeID)","customTitle":"Ocean project history"}
                """.utf8)
            try write(.codex, codex, data: codexJSON)
            try write(.claudeCode, claude, data: claudeJSON)
            return (codexJSON, claudeJSON)
        }
        func cleanup() { try? FileManager.default.removeItem(at: directory) }
        func policy() -> ArchivePolicy {
            var policy = ArchivePolicy()
            policy.connectionID = UUID()
            policy.sources = [.codex, .claudeCode]
            return policy
        }
    }

    func testOnlyRecognizedOldSessionsAndTheirEligibleResourcesAreSelected() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let (codexJSON, claudeJSON) = try f.transcripts()
        let codexIndex = Data("""
            {"id":"\(f.codexID)","thread_name":"First title"}
            {"id":"\(f.codexID)","thread_name":"Harbor release planning"}
            """.utf8)
        let large = Data(repeating: 0x21, count: 1_048_576)
        try f.write(.codex, "session_index.jsonl", data: codexIndex)
        try f.write(.codex, f.codexImage, data: large)
        try f.write(.codex, "generated_images/\(f.orphanID)/orphan.png", data: large)
        try f.write(.codex, "sessions/rollout-2025-01-02T03-04-05-\(f.codexID).jsonl", data: codexJSON)
        try f.write(.codex, "state_5.sqlite", data: large)
        try f.write(.codex, "auth.json", data: large)
        try f.write(.claudeCode, f.claudeTool, data: large)
        try f.write(.claudeCode, "projects/-workspace-ocean/\(f.claudeID)/subagents/agent-small.jsonl", data: Data("small".utf8))
        try f.write(.claudeCode, "projects/-unrelated/\(f.claudeID)/tool-results/toolu_unrelated.txt", data: large)
        try f.write(.claudeCode, "projects/-workspace-ocean/\(f.orphanID).jsonl", data: claudeJSON)
        try f.write(.claudeCode, "projects/-workspace-ocean/\(f.claudeID)/tool-results/toolu_active.txt", data: large, daysAgo: 0)
        try FileManager.default.createSymbolicLink(
            at: f.file(.claudeCode, "projects/-workspace-ocean/\(f.claudeID)/tool-results/toolu_link.txt"),
            withDestinationURL: f.file(.codex, "auth.json"))

        let store = ArchiveLibrary(root: f.directory.appendingPathComponent("index"), home: f.home)
        let listing = try await store.scan(f.policy(), now: f.now)
        XCTAssertTrue(listing.issues.isEmpty)
        XCTAssertEqual(Set(listing.candidates.flatMap(\.paths)), Set([f.codex, f.claude, f.codexImage, f.claudeTool]))
        XCTAssertTrue(listing.candidates.allSatisfy { $0.estimatedRelease == 0 })
        let codex = try XCTUnwrap(listing.candidates.first { $0.paths == [f.codex] })
        XCTAssertEqual(codex.session?.title, "Harbor release planning")
        XCTAssertEqual(codex.session?.project, "/workspace/harbor")
        XCTAssertEqual(codex.session?.sessionID, f.codexID)
        XCTAssertNotNil(codex.session?.started)
        let resource = try XCTUnwrap(listing.candidates.first { $0.paths == [f.claudeTool] })
        XCTAssertEqual(resource.media, .resource)
        XCTAssertEqual(resource.session?.title, "Ocean project history")
        XCTAssertEqual(resource.session?.sessionID, f.claudeID)
        var sessionsOnly = f.policy()
        sessionsOnly.media = [.session]
        let transcripts = try await store.scan(sessionsOnly, now: f.now)
        XCTAssertEqual(Set(transcripts.candidates.flatMap(\.paths)), Set([f.codex, f.claude]))
    }

    func testSessionArchivesRebuildSearchAndRestoreWithoutChangingNativeIndexes() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let (codexJSON, claudeJSON) = try f.transcripts()
        let index = Data("{\"id\":\"\(f.codexID)\",\"thread_name\":\"Harbor original\"}\n".utf8)
        let codexIndex = try f.write(.codex, "session_index.jsonl", data: index)
        let remote = FixtureArchiveRemote(root: f.directory.appendingPathComponent("remote"))
        let original = ArchiveLibrary(root: f.directory.appendingPathComponent("index"), home: f.home)
        let rule = f.policy()
        let backup = try await original.backup(rule, identity: "archive", remote: remote, now: f.now)
        XCTAssertEqual(backup.uploaded, 2, backup.issues.joined(separator: "\n"))
        let repeatRun = try await original.backup(rule, identity: "archive", remote: remote, now: f.now)
        XCTAssertEqual(repeatRun.unchanged, 2)
        let fresh = ArchiveLibrary(root: f.directory.appendingPathComponent("fresh"), home: f.home)
        let count = try await fresh.rebuild(identity: "archive", remote: remote)
        XCTAssertEqual(count, 2)
        let records = try await fresh.records()
        let codex = try XCTUnwrap(records.first { $0.matches("Harbor original 4d3ccc1e 2025-01-02") })
        let claude = try XCTUnwrap(records.first { $0.matches("Claude Ocean history 665ffe37") })
        XCTAssertEqual(codex.media, .session)
        XCTAssertEqual(claude.session?.project, "/workspace/ocean")
        let preview = try await fresh.openTemporary(claude, remote: remote, now: f.now)
        XCTAssertEqual(try Data(contentsOf: preview), claudeJSON)

        let codexFile = f.file(.codex, f.codex)
        try FileManager.default.removeItem(at: codexFile)
        try await fresh.restore(codex, remote: remote)
        XCTAssertEqual(try Data(contentsOf: codexFile), codexJSON)
        XCTAssertEqual(try Data(contentsOf: codexIndex), index)
        let different = Data("Existing native file".utf8)
        try different.write(to: codexFile)
        do { try await fresh.restore(codex, remote: remote); XCTFail("Native session replacement must be refused") }
        catch ArchiveError.conflict {}
        XCTAssertEqual(try Data(contentsOf: codexFile), different)
    }

    func testCodexArchivesBothHeadersAndPreservesCompressedOriginals() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let modern = "archived_sessions/rollout-2025-01-02T03-04-05-\(f.orphanID).jsonl"
        let legacyHeader = Data("""
            {"id":"\(f.codexID)","timestamp":"2025-01-02T03:04:05Z","cwd":"/workspace/harbor"}
            """.utf8)
        let modernHeader = Data("""
            {"type":"session_meta","payload":{"id":"\(f.orphanID)","timestamp":"2025-01-02T03:04:05Z","cwd":"/workspace/compressed"}}
            """.utf8)
        // Zstandard frames generated from these headers and a synthetic user message.
        let legacyFrame = try XCTUnwrap(Data(base64Encoded: "KLUv/SCvrQQAMgoiIGBHrANRrJh2DzEMuKtVUiJEGARy/wkjbMNbKHEIPKwTReKHCKd8zmh98BzHNR5uB3D2WehZgPzjsaVBAYwEK2VDZ+/oMI8oEo/QieuQ5o3kE6EBMfCPCyxlizJFA5SmRNNSqs4eQTtlQ2/+eG/DLLU7QGhOYtbatI0uSZva1AkzK205e3tHBAMEATTH4KcpmAE="))
        let modernFrame = try XCTUnwrap(Data(base64Encoded: "KLUv/SDVXQUAgswnIVCHVgfIFDdqT7UFWGxyJUHnEY1jqyleH2mhV0jGDERYA4PnjoSzHUNoXOCYlUpgLDOKs8+GZwP36JKb4OzcgPLoPKDd/AbP88bdLOODW+DV2AwJHQXHHj3goFiimEEBLJUQlQ5LrbPHp7P5uXn0thRZLKp2wUpCtLUkg7IkCVEaIiW2JYm17Nmb+4O9KWw4Go+uk59AA10399k5OvOPAgBRrAY9BSEK"))
        try f.write(.codex, f.codex, data: legacyHeader)
        try f.write(.codex, modern, data: modernHeader)
        let compressedPath = f.codex + ".zst"
        let local = try f.write(.codex, compressedPath, data: legacyFrame)
        try f.write(.codex, modern + ".zst", data: modernFrame)
        let invalid = "archived_sessions/rollout-2025-01-03T03-04-05-\(f.codexID).jsonl.zst"
        try f.write(.codex, invalid, data: modernFrame)
        try f.write(.codex, "archived_sessions/rollout-2025-01-04T03-04-05-\(f.codexID).jsonl.zst", data: Data("broken frame".utf8))
        try f.write(.codex, "archived_sessions/rollout-2025-01-05T03-04-05-\(f.codexID).jsonl.zst", data: legacyFrame, daysAgo: 1)

        var policy = f.policy()
        policy.sources = [.codex]
        let store = ArchiveLibrary(root: f.directory.appendingPathComponent("local"), home: f.home)
        let listing = try await store.scan(policy, now: f.now)
        XCTAssertEqual(Set(listing.candidates.flatMap(\.paths)), Set([f.codex, modern, compressedPath, modern + ".zst"]))
        let parsed = try XCTUnwrap(listing.candidates.first { $0.paths == [compressedPath] })
        XCTAssertEqual(parsed.session?.project, "/workspace/harbor")
        XCTAssertEqual(parsed.session?.title, "Check archived history")
        XCTAssertNotNil(parsed.session?.started)

        let server = f.directory.appendingPathComponent("remote")
        let remote = FixtureArchiveRemote(root: server)
        let backup = try await store.backup(policy, identity: "codex", remote: remote, now: f.now)
        XCTAssertEqual(backup.uploaded, 4)
        let manifests = try await remote.manifests()
        XCTAssertEqual(manifests.filter { $0.filename.hasSuffix(".json") }.count, 2)
        let recovered = ArchiveLibrary(root: f.directory.appendingPathComponent("recovered"), home: f.home)
        let added = try await recovered.rebuild(identity: "codex", remote: remote)
        XCTAssertEqual(added, 4)
        let rows = try await recovered.records()
        let row = try XCTUnwrap(rows.first { $0.paths == [compressedPath] })
        let url = try await recovered.openTemporary(row, remote: remote)
        XCTAssertEqual(try Data(contentsOf: url), legacyFrame)
        XCTAssertTrue(String(decoding: try ArchiveSessions.previewPrefix(url, bytes: 512), as: UTF8.self).contains("Check archived history"))
        try FileManager.default.removeItem(at: local)
        try await recovered.restore(row, remote: remote)
        XCTAssertEqual(try Data(contentsOf: local), legacyFrame)
    }
}
