import Foundation
import XCTest
@testable import CloudMountCore

final class ConnectionRemovalTests: XCTestCase {
    func testRemoveDetachedConnectionKeepsUnverifiedOfflineStoreAndLegacyWrites() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let paths = fixture.store.paths
        let state = paths.offline(fixture.profile.id).appendingPathComponent("state.sqlite")
        let wal = paths.offline(fixture.profile.id).appendingPathComponent("state.sqlite-wal")
        let pending = paths.cache(fixture.profile.id).appendingPathComponent("vfs/remote/pending.txt")
        let localData = Data("unverified but recoverable".utf8)
        for url in [state, wal, pending] { try protectedAtomicWrite(localData, to: url) }
        XCTAssertTrue(try CacheInspector.hasPendingWrites(in: paths.cache(fixture.profile.id)))

        var deletedCredentials = false
        let updated = try fixture.store.removeDetached(fixture.profile, deleteCredentials: { deletedCredentials = true },
                                                       restoreCredentials: { XCTFail("Unexpected rollback") })

        XCTAssertTrue(deletedCredentials)
        XCTAssertEqual(updated, [fixture.other])
        XCTAssertEqual(try fixture.store.load(), [fixture.other])
        for url in [state, wal, pending] { XCTAssertEqual(try Data(contentsOf: url), localData) }
    }

    func testRemoveDetachedConnectionRefusesExistingJournal() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let journal = fixture.store.paths.session(fixture.profile.id)
        try protectedAtomicWrite(Data("unverified journal".utf8), to: journal)

        XCTAssertThrowsError(try fixture.store.removeDetached(fixture.profile, deleteCredentials: {
            XCTFail("A remaining session must block credential removal")
        }, restoreCredentials: {}))
        XCTAssertEqual(try fixture.store.load(), [fixture.profile, fixture.other])
        XCTAssertTrue(FileManager.default.fileExists(atPath: journal.path))
    }

    func testTrashIsLimitedToSelectedCacheAndReportsPartialFailure() throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let paths = fixture.store.paths
        let offline = paths.offline(fixture.profile.id)
        let legacy = paths.cache(fixture.profile.id)
        let otherCache = paths.offline(fixture.other.id)
        let localMount = paths.mount(fixture.profile)
        for folder in [offline, legacy, otherCache, localMount] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let moved = fixture.root.appendingPathComponent("fixture-trash")
        let premature = paths.trashConnectionCache(fixture.profile) { _ in XCTFail("Profile is still present") }
        XCTAssertFalse(premature.isEmpty)
        _ = try fixture.store.removeDetached(fixture.profile, deleteCredentials: {}, restoreCredentials: {})

        let failures = paths.trashConnectionCache(fixture.profile) { url in
            if url == legacy { throw CocoaError(.fileWriteNoPermission) }
            XCTAssertEqual(url, offline)
            try FileManager.default.moveItem(at: url, to: moved)
        }

        XCTAssertEqual(failures.count, 1)
        XCTAssertTrue(failures.first?.contains(legacy.path) == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: offline.path))
        for url in [moved, legacy, otherCache, localMount] { XCTAssertTrue(FileManager.default.fileExists(atPath: url.path)) }
        XCTAssertEqual(try fixture.store.load(), [fixture.other])
    }

    private func makeFixture() throws -> (root: URL, store: ProfileStore, profile: ConnectionProfile, other: ConnectionProfile) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let paths = AppPaths(root: root.appendingPathComponent("support"), mounts: root.appendingPathComponent("mounts"))
        let store = ProfileStore(paths: paths)
        let profile = ConnectionProfile(name: "Detached", endpoint: "https://example.invalid")
        let other = ConnectionProfile(name: "Other", endpoint: "https://example.invalid")
        try store.save([profile, other])
        return (root, store, profile, other)
    }
}
