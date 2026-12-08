import Foundation
import XCTest
@testable import HarborleafCore

final class ArchiveTransferTests: XCTestCase {
    private struct Fixture: Decodable {
        let endpoint: String
        let kind: RemoteProtocol
        let username: String
        let password: String
        let remotePath: String
        let ftpTLS: Bool
        let knownHostsPath: String
        let openSSH: OpenSSHOptions?

        var profile: ConnectionProfile {
            ConnectionProfile(name: "Archive transfer fixture", kind: kind, endpoint: endpoint,
                              username: username, remotePath: remotePath, knownHostsPath: knownHostsPath,
                              ftpTLS: ftpTLS, openSSH: openSSH)
        }
    }

    func testTransferLocationsRequireAppropriateTrustAndAWriteableProfile() throws {
        var profile = ConnectionProfile(name: "Archive fixture", kind: .ftp, endpoint: "ftp://public.example")
        XCTAssertThrowsError(try ArchiveRemoteLocation(profile: profile, directory: "Archive"))
        profile.ftpTLS = true
        XCTAssertNoThrow(try ArchiveRemoteLocation(profile: profile, directory: "Archive"))
        profile.ftpTLS = false
        profile.endpoint = "ftp://192.168.1.20"
        XCTAssertNoThrow(try ArchiveRemoteLocation(profile: profile, directory: "Archive"))
        profile.readOnly = true
        XCTAssertThrowsError(try ArchiveRemoteLocation(profile: profile, directory: "Archive"))
        profile = ConnectionProfile(name: "Archive fixture", kind: .sftp, endpoint: "sftp://127.0.0.1", username: "fixture")
        XCTAssertThrowsError(try ArchiveRemoteLocation(profile: profile, directory: "Archive"))
    }

    // Opt-in. Configure disposable, writable servers only. FTPS uses a certificate
    // trusted by the service; SFTP uses the isolated fixture's known_hosts file.
    func testPublicLibraryArchiveAndRestoreThroughTransferService() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let configPath = environment["HARBORLEAF_ARCHIVE_TRANSFER_FIXTURES"],
              let servicePath = environment["HARBORLEAF_ARCHIVE_TRANSFER_SERVICE"] else {
            throw XCTSkip("Provide HARBORLEAF_ARCHIVE_TRANSFER_FIXTURES and HARBORLEAF_ARCHIVE_TRANSFER_SERVICE")
        }
        let configs = try JSONDecoder().decode([Fixture].self, from: Data(contentsOf: URL(fileURLWithPath: configPath)))
        XCTAssertFalse(configs.isEmpty)
        for fixture in configs {
            try await check(fixture, service: URL(fileURLWithPath: servicePath))
        }
    }

    private func check(_ fixture: Fixture, service: URL) async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appendingPathComponent("HLArchiveTransfer-" + UUID().uuidString)
        let home = root.appendingPathComponent("home", isDirectory: true)
        let source = ArchiveSource.whatsapp.root(home).appendingPathComponent("fixture@lid/2/8/test.pdf")
        try manager.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let bytes = Data(repeating: 0xFA, count: 2_098_752)
        try bytes.write(to: source)
        try manager.setAttributes([.modificationDate: Date().addingTimeInterval(-100 * 86_400)], ofItemAtPath: source.path)

        let profile = fixture.profile, secret = ConnectionSecret(password: fixture.password)
        var policy = ArchivePolicy()
        policy.connectionID = profile.id
        policy.directory = "Archive Test " + UUID().uuidString
        policy.sources = [.whatsapp]
        policy.minimumMiB = 0
        let library = ArchiveLibrary(paths: AppPaths(root: root.appendingPathComponent("local")), connectionID: profile.id,
                                     home: home, archiveService: service)
        let archived = try await library.backup(policy, profile: profile, secret: secret)
        XCTAssertEqual(archived.uploaded, 1, archived.issues.joined(separator: "\n"))
        let incremental = try await library.backup(policy, profile: profile, secret: secret)
        XCTAssertEqual(incremental.unchanged, 1)

        let fresh = ArchiveLibrary(paths: AppPaths(root: root.appendingPathComponent("fresh")), connectionID: profile.id,
                                   home: home, archiveService: service)
        let count = try await fresh.rebuild(policy, profile: profile, secret: secret)
        XCTAssertEqual(count, 1)
        let records = try await fresh.records(policy: policy, profile: profile)
        let row = try XCTUnwrap(records.first)
        let temporary = try await fresh.openTemporary(row, policy: policy, profile: profile, secret: secret)
        XCTAssertEqual(try Data(contentsOf: temporary), bytes)

        let other = Data("distinct local original".utf8)
        try other.write(to: source)
        do {
            try await fresh.restore(row, policy: policy, profile: profile, secret: secret)
            XCTFail("Restoration replaced different contents")
        } catch ArchiveError.conflict {}
        XCTAssertEqual(try Data(contentsOf: source), other)
        try manager.removeItem(at: source)
        try await fresh.restore(row, policy: policy, profile: profile, secret: secret)
        XCTAssertEqual(try Data(contentsOf: source), bytes)
    }
}
