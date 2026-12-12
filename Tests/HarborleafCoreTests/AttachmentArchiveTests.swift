import Darwin
import Foundation
import XCTest
@testable import HarborleafCore

final class AttachmentArchiveTests: XCTestCase {
    private struct Fixture {
        let root: URL
        var home: URL { root.appendingPathComponent("home") }
        var rootStore: URL { root.appendingPathComponent("store") }
        let now = Date()
        let image = "test-account/msg/attach/test-chat/2026-01/Img/test.dat"
        let imageHD = "test-account/msg/attach/test-chat/2026-01/Img/test_h.dat"
        let video = "test-chat@lid/2/8/video.mp4"
        func file(_ source: ArchiveSource, _ path: String) -> URL { source.root(home).appendingPathComponent(path) }
        func legacy(_ name: String) -> URL {
            WeChatMessageTemp.root(home).appendingPathComponent("old-account/Message/MessageTemp/old-chat/File/" + name)
        }
        func link(_ source: URL, to alias: URL) throws {
            try FileManager.default.createDirectory(at: alias.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.linkItem(at: source, to: alias)
        }
        func make(_ source: ArchiveSource, _ path: String, _ bytes: String) throws {
            let file = file(source, path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(bytes.utf8).write(to: file)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-100 * 86_400)], ofItemAtPath: file.path)
        }
        func cleanup() { try? FileManager.default.removeItem(at: root) }
        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("HLArchiveTests-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        }
        func rule() -> ArchivePolicy {
            var rule = ArchivePolicy()
            rule.connectionID = UUID()
            rule.sources = [.wechat, .whatsapp]
            rule.minimumMiB = 0
            return rule
        }
    }

    func testScanGroupsOriginalsAndIgnoresDatabasesThumbnailsAndSymlinks() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.make(.wechat, f.image, "image bytes")
        try FileManager.default.linkItem(at: f.file(.wechat, f.image), to: f.file(.wechat, f.imageHD))
        try f.make(.wechat, "test-account/msg/attach/test-chat/2026-01/Img/test_t.dat", "thumb")
        try f.make(.wechat, "test-account/msg/db/store.sqlite", "database")
        try f.make(.whatsapp, f.video, "video bytes")
        try FileManager.default.createSymbolicLink(at: f.file(.whatsapp, "test-chat@lid/2/8/link.pdf"), withDestinationURL: f.file(.whatsapp, f.video))
        let lib = ArchiveLibrary(root: f.rootStore, home: f.home)
        let result = try await lib.scan(f.rule(), now: f.now)
        XCTAssertEqual(result.candidates.count, 2)
        XCTAssertEqual(result.candidates.first { $0.source == .wechat }?.paths, [f.image, f.imageHD])
        XCTAssertTrue(result.issues.isEmpty)
        var videoOnly = f.rule()
        videoOnly.media = [.video]
        let movies = try await lib.scan(videoOnly, now: f.now)
        XCTAssertEqual(movies.candidates.map(\.filename), ["video.mp4"])
    }

    func testIncrementalRebuildExpiryAndRestoreDoNotOverwrite() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.make(.wechat, f.image, "actual image bytes")
        try FileManager.default.linkItem(at: f.file(.wechat, f.image), to: f.file(.wechat, f.imageHD))
        try f.make(.whatsapp, f.video, "same bytes")
        try f.make(.whatsapp, "test-chat@lid/2/8/copy.mp4", "same bytes")
        let remote = FixtureArchiveRemote(root: f.root.appendingPathComponent("remote"))
        let lib = ArchiveLibrary(root: f.rootStore, home: f.home)
        let rule = f.rule()
        let first = try await lib.backup(rule, identity: "test-target", remote: remote, now: f.now)
        XCTAssertEqual(first.uploaded, 3)
        let count = await remote.objectCount()
        XCTAssertEqual(count, 2)
        let second = try await lib.backup(rule, identity: "test-target", remote: remote, now: f.now)
        XCTAssertEqual(second.uploaded, 0)
        XCTAssertEqual(second.unchanged, 3)
        let portable = ArchiveLibrary(root: f.root.appendingPathComponent("fresh"), home: f.home)
        let rebuilt = try await portable.rebuild(identity: "test-target", remote: remote)
        XCTAssertEqual(rebuilt, 3)
        let rows = try await portable.records()
        XCTAssertTrue(rows.contains { $0.matches("video whatsapp") })
        let image = try XCTUnwrap(rows.first { $0.source == .wechat })
        let download = try await portable.openTemporary(image, remote: remote, now: f.now)
        XCTAssertEqual(try Data(contentsOf: download), Data("actual image bytes".utf8))
        try await portable.trimCache(hours: 1, now: f.now.addingTimeInterval(3601))
        XCTAssertFalse(FileManager.default.fileExists(atPath: download.path))
        try FileManager.default.removeItem(at: f.file(.wechat, f.image))
        try FileManager.default.removeItem(at: f.file(.wechat, f.imageHD))
        try Data("different file".utf8).write(to: f.file(.wechat, f.imageHD))
        do { try await portable.restore(image, remote: remote); XCTFail("Must protect conflicting file") }
        catch ArchiveError.conflict {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.file(.wechat, f.image).path))
        XCTAssertEqual(try Data(contentsOf: f.file(.wechat, f.imageHD)), Data("different file".utf8))
        try FileManager.default.removeItem(at: f.file(.wechat, f.imageHD))
        try await portable.restore(image, remote: remote)
        let a = try XCTUnwrap(ArchiveFiles.file(f.file(.wechat, f.image)))
        let b = try XCTUnwrap(ArchiveFiles.file(f.file(.wechat, f.imageHD)))
        XCTAssertEqual(a.key, b.key)
        XCTAssertEqual(a.links, 2)
        XCTAssertEqual(try Data(contentsOf: f.file(.wechat, f.image)), Data("actual image bytes".utf8))
    }

    func testPreviewOfVerifiedRecordWhileAnotherObjectIsUploading() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.make(.whatsapp, f.video, "first backup")
        let remote = FixtureArchiveRemote(root: f.root.appendingPathComponent("remote"))
        let library = ArchiveLibrary(root: f.rootStore, home: f.home)
        let rule = f.rule()
        _ = try await library.backup(rule, identity: "test-target", remote: remote, now: f.now)
        let original = try await library.records()
        let row = try XCTUnwrap(original.first)
        try f.make(.whatsapp, "test-chat@lid/2/8/second.mp4", "second backup")

        let uploading = expectation(description: "The next object upload has started")
        let (permission, resume) = AsyncStream<Void>.makeStream()
        await remote.beforeNextObject {
            uploading.fulfill()
            for await _ in permission { break }
        }
        let backup = Task { try await library.backup(rule, identity: "test-target", remote: remote, now: f.now) }
        defer { resume.finish(); backup.cancel() }
        await fulfillment(of: [uploading], timeout: 5)

        let duringUpload = try await library.records()
        XCTAssertEqual(duringUpload, [row])
        let local = try await library.openTemporary(row, remote: remote)
        XCTAssertEqual(try Data(contentsOf: local), Data("first backup".utf8))
        resume.finish()
        let completed = try await backup.value
        XCTAssertEqual(completed.uploaded, 1)
        let records = try await library.records()
        XCTAssertEqual(records.map(\.bytes).reduce(0, +), Int64("first backupsecond backup".utf8.count))
    }

    func testReleaseRequiresHealthyCopiesNoUnknownLinksAndAQuietApp() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.make(.wechat, f.image, "original")
        let unknown = f.home.appendingPathComponent("outside-scan")
        try FileManager.default.linkItem(at: f.file(.wechat, f.image), to: unknown)
        try f.make(.whatsapp, f.video, "movie")
        let remote = FixtureArchiveRemote(root: f.root.appendingPathComponent("remote"))
        let lib = ArchiveLibrary(root: f.rootStore, home: f.home)
        _ = try await lib.backup(f.rule(), identity: "test-target", remote: remote, now: f.now)
        let rows = try await lib.records()
        let image = try XCTUnwrap(rows.first { $0.source == .wechat })
        let movie = try XCTUnwrap(rows.first { $0.source == .whatsapp })
        let external = f.root.appendingPathComponent("external-fixture")
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: false)
        do { _ = try await lib.release(image, remote: remote, external: external, canRelease: { true }, checkExternal: false); XCTFail("Unknown link") }
        catch ArchiveError.changed {}
        do { _ = try await lib.release(movie, remote: remote, external: external, canRelease: { false }, checkExternal: false); XCTFail("App still open") }
        catch ArchiveError.changed {}
        do { _ = try await lib.release(movie, remote: remote, external: external, canRelease: { true }); XCTFail("Not an independent drive") }
        catch ArchiveError.independentCopy {}
        await remote.corruptObject(movie.sha256)
        do { _ = try await lib.release(movie, remote: remote, external: external, canRelease: { true }, checkExternal: false); XCTFail("Remote is corrupt") }
        catch ArchiveError.checksum {}
        XCTAssertEqual(try Data(contentsOf: f.file(.whatsapp, f.video)), Data("movie".utf8))
        await remote.corruptObject(movie.sha256, with: "movie")
        _ = try await lib.release(movie, remote: remote, external: external, canRelease: { true }, checkExternal: false)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.file(.whatsapp, f.video).path))
        let backup = external.appendingPathComponent("Harborleaf-Archive/\(movie.id.uuidString)/attachment")
        XCTAssertEqual(try Data(contentsOf: backup), Data("movie".utf8))
        try await lib.restore(movie, remote: remote)
        XCTAssertEqual(try Data(contentsOf: f.file(.whatsapp, f.video)), Data("movie".utf8))
    }

    func testRestoreRecreatesMissingFoldersAndReportsSameSizeConflicts() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.make(.whatsapp, f.video, "original")
        let remote = FixtureArchiveRemote(root: f.root.appendingPathComponent("remote"))
        let lib = ArchiveLibrary(root: f.rootStore, home: f.home)
        _ = try await lib.backup(f.rule(), identity: "test-target", remote: remote, now: f.now)
        let rows = try await lib.records()
        let row = try XCTUnwrap(rows.first)
        let movie = f.file(.whatsapp, f.video)
        try Data("different".dropLast().utf8).write(to: movie)
        let collision = await lib.presence(row)
        guard case .changed = collision else { return XCTFail("Same-size rewrite was marked as present") }
        let folder = movie.deletingLastPathComponent()
        try FileManager.default.removeItem(at: folder)
        let absent = await lib.presence(row)
        guard case .missing = absent else { return XCTFail("Missing folder was marked inaccessible") }
        let other = f.root.appendingPathComponent("unrelated")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: other)
        do { try await lib.restore(row, remote: remote); XCTFail("Restore must reject a symlink parent") }
        catch ArchiveError.unavailable {}
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: other.path).isEmpty)
        try FileManager.default.removeItem(at: folder)
        try await lib.restore(row, remote: remote)
        XCTAssertEqual(try Data(contentsOf: movie), Data("original".utf8))
        let reopened = ArchiveLibrary(root: f.rootStore, home: f.home)
        let restored = await reopened.presence(row)
        guard case .restored = restored else { return XCTFail("Restore status was not retained") }
    }

    func testRetriesManifestCommittedBeforeLosingItsResponse() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.make(.whatsapp, f.video, "movie")
        let remote = FixtureArchiveRemote(root: f.root.appendingPathComponent("remote"))
        await remote.loseNextManifestResponse()
        let lib = ArchiveLibrary(root: f.rootStore, home: f.home)
        let first = try await lib.backup(f.rule(), identity: "test-target", remote: remote, now: f.now)
        XCTAssertEqual(first.uploaded, 0)
        XCTAssertTrue(first.issues.contains { $0.contains("video.mp4") })
        let retry = try await lib.backup(f.rule(), identity: "test-target", remote: remote, now: f.now.addingTimeInterval(60))
        XCTAssertEqual(retry.uploaded, 1)
        let rows = try await lib.records()
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.archived, f.now)
        XCTAssertEqual(try Data(contentsOf: f.file(.whatsapp, f.video)), Data("movie".utf8))
    }

    func testLateHardLinkPreventsReleaseAndPreservesOriginalPaths() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.make(.wechat, f.image, "original")
        let source = f.file(.wechat, f.image)
        let second = f.file(.wechat, f.imageHD)
        try FileManager.default.linkItem(at: source, to: second)
        let remote = FixtureArchiveRemote(root: f.root.appendingPathComponent("remote"))
        let lib = ArchiveLibrary(root: f.rootStore, home: f.home)
        _ = try await lib.backup(f.rule(), identity: "test-target", remote: remote, now: f.now)
        let rows = try await lib.records()
        let row = try XCTUnwrap(rows.first)
        let outside = f.root.appendingPathComponent("late-link")
        let held = source.deletingLastPathComponent().appendingPathComponent(".harborleaf-held-" + row.id.uuidString)
        let external = f.root.appendingPathComponent("external")
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: false)
        do {
            _ = try await lib.release(row, remote: remote, external: external, canRelease: {
                if FileManager.default.fileExists(atPath: held.path) {
                    try? FileManager.default.linkItem(at: held, to: outside)
                }
                return true
            }, checkExternal: false)
            XCTFail("Late hard link must prevent release")
        } catch ArchiveError.changed {}
        XCTAssertEqual(try ArchiveFiles.file(source)?.links, 3)
        XCTAssertEqual(try ArchiveFiles.file(second)?.key, try ArchiveFiles.file(outside)?.key)
        XCTAssertFalse(FileManager.default.fileExists(atPath: held.path))
    }

    func testExternalCopyDisappearingBeforeCommitRestoresTheLocalName() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.make(.whatsapp, f.video, "movie")
        let remote = FixtureArchiveRemote(root: f.root.appendingPathComponent("remote"))
        let lib = ArchiveLibrary(root: f.rootStore, home: f.home)
        _ = try await lib.backup(f.rule(), identity: "test-target", remote: remote, now: f.now)
        let rows = try await lib.records()
        let row = try XCTUnwrap(rows.first)
        let source = f.file(.whatsapp, f.video)
        let held = source.deletingLastPathComponent().appendingPathComponent(".harborleaf-held-" + row.id.uuidString)
        let external = f.root.appendingPathComponent("external")
        let disconnected = f.root.appendingPathComponent("disconnected")
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: false)
        do {
            _ = try await lib.release(row, remote: remote, external: external, canRelease: {
                if FileManager.default.fileExists(atPath: held.path) {
                    try? FileManager.default.moveItem(at: external, to: disconnected)
                }
                return true
            }, checkExternal: false)
            XCTFail("Release must recheck the independent copy before commit")
        } catch ArchiveError.unavailable {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: disconnected.path))
        XCTAssertEqual(try Data(contentsOf: source), Data("movie".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: held.path))
    }

    func testThumbnailUsesArchivedBytesAndKeepsItsOwnExpiringCache() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let path = "test-chat@lid/2/8/photo.jpg"
        try f.make(.whatsapp, path, "original")
        let profile = ConnectionProfile(name: "Thumbnail fixture", endpoint: "http://127.0.0.1:9/")
        var policy = f.rule()
        policy.connectionID = profile.id
        let identity = try ArchiveRemoteLocation(profile: profile, directory: policy.directory).identity
        let remote = FixtureArchiveRemote(root: f.root.appendingPathComponent("remote"))
        let lib = ArchiveLibrary(root: f.rootStore, home: f.home)
        _ = try await lib.backup(policy, identity: identity, remote: remote, now: f.now)
        let rows = try await lib.records()
        let row = try XCTUnwrap(rows.first)
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jOpcAAAAASUVORK5CYII="))
        let first = try await lib.thumbnail(row, policy: policy, profile: profile, secret: nil) { url in
            XCTAssertEqual(try Data(contentsOf: url), Data("original".utf8))
            return png
        }
        XCTAssertEqual(first, png)
        let file = f.file(.whatsapp, path)
        try Data("modified".utf8).write(to: file)
        let reuse = try await lib.thumbnail(row, policy: policy, profile: profile, secret: nil) { _ in
            XCTFail("Expected the generated thumbnail cache")
            return nil
        }
        XCTAssertEqual(reuse, png)
        try await lib.trimCache(hours: 1, now: f.now.addingTimeInterval(3700))
        let missing = try await lib.thumbnail(row, policy: policy, profile: profile, secret: nil) { _ in
            XCTFail("Local bytes no longer match the archive")
            return nil
        }
        XCTAssertNil(missing)
        XCTAssertEqual(try Data(contentsOf: file), Data("modified".utf8))
    }

    func testInterruptedReleaseReturnsItsHeldOriginalWithoutNetworkReads() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.make(.wechat, f.image, "original")
        try FileManager.default.linkItem(at: f.file(.wechat, f.image), to: f.file(.wechat, f.imageHD))
        let remote = FixtureArchiveRemote(root: f.root.appendingPathComponent("remote"))
        let lib = ArchiveLibrary(root: f.rootStore, home: f.home)
        _ = try await lib.backup(f.rule(), identity: "test-target", remote: remote, now: f.now)
        let rows = try await lib.records()
        let row = try XCTUnwrap(rows.first)
        let source = f.file(.wechat, f.image)
        let original = try XCTUnwrap(ArchiveFiles.file(source))
        struct FixtureJournal: Encodable { let entry: ArchiveRecord; let original: ArchiveStamp }
        let operation = f.rootStore.appendingPathComponent("releases/\(row.id.uuidString).json")
        try protectedAtomicWrite(JSONEncoder().encode(FixtureJournal(entry: row, original: original)), to: operation)
        let held = source.deletingLastPathComponent().appendingPathComponent(".harborleaf-held-" + row.id.uuidString)
        try FileManager.default.linkItem(at: source, to: held)
        try FileManager.default.moveItem(at: source, to: URL(fileURLWithPath: held.path + "-0"))
        await remote.corruptObject(row.sha256)
        try await lib.recoverRelease(row, remote: remote)
        XCTAssertFalse(FileManager.default.fileExists(atPath: operation.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: held.path))
        XCTAssertEqual(try ArchiveFiles.file(source)?.key, original.key)
        XCTAssertEqual(try ArchiveFiles.file(source)?.links, 2)
    }

    func testServerOnlyReleaseReadsBackThenRestoresAndRefusesCorruption() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.make(.whatsapp, f.video, "original")
        let remote = FixtureArchiveRemote(root: f.root.appendingPathComponent("remote"))
        let lib = ArchiveLibrary(root: f.rootStore, home: f.home)
        _ = try await lib.backup(f.rule(), identity: "test-target", remote: remote, now: f.now)
        let rows = try await lib.records()
        let row = try XCTUnwrap(rows.first)
        let original = f.file(.whatsapp, f.video)
        _ = try await lib.release(row, remote: remote, external: nil, canRelease: { true })
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        try await lib.restore(row, remote: remote)
        XCTAssertEqual(try Data(contentsOf: original), Data("original".utf8))
        await remote.corruptObject(row.sha256)
        do {
            _ = try await lib.release(row, remote: remote, external: nil, canRelease: { true })
            XCTFail("must refuse a corrupt server copy")
        } catch ArchiveError.checksum {}
        XCTAssertEqual(try Data(contentsOf: original), Data("original".utf8))
    }

    func testBatchReleaseRemovesVerifiedOriginalsAndContinuesAfterAFailedVerification() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let parent = "test-chat@lid/2/8/"
        let archived = ["first.txt", "second.txt", "edited.txt", "missing.txt", "corrupt.txt"]
        for name in archived { try f.make(.whatsapp, parent + name, "backup " + name) }
        try f.make(.wechat, f.image, "file in a running app")
        let remote = FixtureArchiveRemote(root: f.root.appendingPathComponent("remote"))
        let lib = ArchiveLibrary(root: f.rootStore, home: f.home)
        let identity = "test-target"
        _ = try await lib.backup(f.rule(), identity: identity, remote: remote, now: f.now)
        let rows = try await lib.records()
        let corrupt = try XCTUnwrap(rows.first { $0.filename == "corrupt.txt" })
        await remote.corruptObject(corrupt.sha256)
        try f.make(.whatsapp, parent + "edited.txt", "edited edited.txt")
        try f.make(.whatsapp, parent + "unarchived.txt", "never backed up")
        try FileManager.default.removeItem(at: f.file(.whatsapp, parent + "missing.txt"))

        let report = try await lib.releaseOriginals([corrupt] + rows.filter { $0.id != corrupt.id },
                                                    identity: identity, remote: remote, canRelease: { $0 == .whatsapp })

        let verified = rows.filter { ["first.txt", "second.txt"].contains($0.filename) }
        XCTAssertEqual(Set(report.released), Set(verified.map(\.id)))
        XCTAssertEqual(report.skipped, 3)
        XCTAssertEqual(report.failed, 1)
        XCTAssertEqual(report.openSources, [.wechat])
        XCTAssertTrue(report.issues.first?.contains("corrupt.txt") == true)
        XCTAssertFalse(report.cancelled)
        for row in verified {
            let local = f.file(.whatsapp, parent + row.filename)
            XCTAssertFalse(FileManager.default.fileExists(atPath: local.path))
            try await lib.restore(row, remote: remote)
            XCTAssertEqual(try String(contentsOf: local, encoding: .utf8), "backup " + row.filename)
        }
        for (name, value) in [("edited.txt", "edited edited.txt"), ("corrupt.txt", "backup corrupt.txt"),
                              ("unarchived.txt", "never backed up")] {
            XCTAssertEqual(try String(contentsOf: f.file(.whatsapp, parent + name), encoding: .utf8), value)
        }
        XCTAssertEqual(try String(contentsOf: f.file(.wechat, f.image), encoding: .utf8), "file in a running app")
        let remaining = try await lib.records()
        XCTAssertEqual(remaining, rows)
    }

    func testCancelledBatchLeavesTheNextOriginalInPlace() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let parent = "test-chat@lid/2/8/"
        try f.make(.whatsapp, parent + "first.txt", "verified first")
        try f.make(.whatsapp, parent + "second.txt", "verified second")
        let remote = FixtureArchiveRemote(root: f.root.appendingPathComponent("remote"))
        let lib = ArchiveLibrary(root: f.rootStore, home: f.home)
        let identity = "test-target"
        _ = try await lib.backup(f.rule(), identity: identity, remote: remote, now: f.now)
        let rows = try await lib.records().sorted { $0.filename < $1.filename }
        let (ready, waiting) = AsyncStream<Void>.makeStream()
        let (resume, unblock) = AsyncStream<Void>.makeStream()
        let task = Task {
            defer { waiting.finish() }
            return try await lib.releaseOriginals(rows, identity: identity, remote: remote, canRelease: { _ in true }) { index, _ in
                guard index == 2 else { return }
                waiting.yield(())
                var gate = resume.makeAsyncIterator()
                _ = await gate.next()
            }
        }
        var gate = ready.makeAsyncIterator()
        let atSecond: Void? = await gate.next()
        XCTAssertNotNil(atSecond)
        task.cancel()
        unblock.finish()
        let report = try await task.value
        XCTAssertTrue(report.cancelled)
        XCTAssertEqual(report.released, [rows[0].id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.file(.whatsapp, parent + "first.txt").path))
        XCTAssertEqual(try String(contentsOf: f.file(.whatsapp, parent + "second.txt"), encoding: .utf8), "verified second")
    }

    func testBatchReleaseRemovesWeChatMigrationLinksWithOtherOriginalsAndRestoresThem() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let identity = "test-target"
        let path = "new-account/msg/file/2026-01/report.pdf"
        let payload = Data("verified WeChat attachment".utf8)
        try f.make(.wechat, path, "verified WeChat attachment")
        try f.make(.whatsapp, f.video, "verified WhatsApp video")
        let local = f.file(.wechat, path), alias = f.legacy("original-report.pdf")
        let otherAlias = f.legacy("shared-report.pdf")
        let video = f.file(.whatsapp, f.video)
        let remoteRoot = f.root.appendingPathComponent("remote")
        let remote = FixtureArchiveRemote(root: remoteRoot)
        let lib = ArchiveLibrary(root: f.rootStore, home: f.home)
        _ = try await lib.backup(f.rule(), identity: identity, remote: remote, now: f.now)
        let originalRows = try await lib.records()
        let original = try XCTUnwrap(originalRows.first { $0.source == .wechat })
        let whatsapp = try XCTUnwrap(originalRows.first { $0.source == .whatsapp })
        let originalManifest = remoteRoot.appendingPathComponent("records/\(original.id.uuidString).json")
        let originalBytes = try Data(contentsOf: originalManifest)
        XCTAssertEqual(original.stamp.links, 1)
        // The migration can precede or follow the original backup.
        try f.link(local, to: alias)
        try f.link(local, to: otherAlias)
        let stamp = try XCTUnwrap(try ArchiveFiles.file(local))
        let stillOpen = try await lib.releaseOriginals([original], identity: identity, remote: remote, canRelease: { _ in false })
        XCTAssertEqual(stillOpen.openSources, [.wechat])
        XCTAssertEqual(stillOpen.released, [])
        XCTAssertEqual(try ArchiveFiles.file(alias), stamp)
        let report = try await lib.releaseOriginals(originalRows, identity: identity, remote: remote, canRelease: { _ in true })
        XCTAssertEqual(report.released.count, 2)
        XCTAssertTrue(report.released.contains(whatsapp.id))
        XCTAssertEqual(report.failed, 0)
        XCTAssertEqual(report.releasedWeChatMigrations, 1)
        XCTAssertEqual(report.estimatedReleasedBytes, (stamp.blocks + whatsapp.stamp.blocks) * 512)
        for file in [local, alias, otherAlias, video] { XCTAssertNil(try ArchiveFiles.file(file)) }
        XCTAssertEqual(try Data(contentsOf: originalManifest), originalBytes)
        let manifests = try await remote.manifests()
        XCTAssertEqual(manifests.count, 3)
        let objects = await remote.objectCount()
        XCTAssertEqual(objects, 2)
        let current = try await lib.records()
        XCTAssertEqual(current.count, 2)
        let migration = try XCTUnwrap(current.first { $0.source == .wechat })
        XCTAssertTrue(report.released.contains(migration.id))
        XCTAssertEqual(migration.wechatMigration?.originalID, original.id)

        let rebuilt = ArchiveLibrary(root: f.root.appendingPathComponent("rebuilt"), home: f.home)
        let recovered = try await rebuilt.rebuild(identity: identity, remote: remote)
        let repeated = try await rebuilt.rebuild(identity: identity, remote: remote)
        XCTAssertEqual(recovered, 2)
        XCTAssertEqual(repeated, 0)
        let restoredRows = try await rebuilt.records()
        XCTAssertEqual(restoredRows, current)
        let complete = try XCTUnwrap(restoredRows.first { $0.source == .wechat })

        let replacement = Data("written by WeChat after release".utf8)
        try replacement.write(to: alias)
        do {
            try await rebuilt.restore(complete, remote: remote)
            XCTFail("Restore must preserve newer contents in the legacy folder")
        } catch ArchiveError.conflict {}
        XCTAssertEqual(try Data(contentsOf: alias), replacement)
        XCTAssertNil(try ArchiveFiles.file(local))
        XCTAssertNil(try ArchiveFiles.file(otherAlias))
        try FileManager.default.removeItem(at: alias)
        XCTAssertEqual(rmdir(alias.deletingLastPathComponent().path), 0)

        try await rebuilt.restore(complete, remote: remote)
        let restored = try XCTUnwrap(try ArchiveFiles.file(local))
        XCTAssertEqual(restored.links, 3)
        for file in [local, alias, otherAlias] {
            XCTAssertEqual(try ArchiveFiles.file(file)?.key, restored.key)
            XCTAssertEqual(try Data(contentsOf: file), payload)
        }

        try FileManager.default.removeItem(at: local)
        try await rebuilt.restore(complete, remote: remote)
        XCTAssertEqual(try ArchiveFiles.file(local)?.key, restored.key)
        XCTAssertEqual(try ArchiveFiles.file(local)?.links, 3)
        let secondRelease = try await rebuilt.releaseOriginals([complete], identity: identity, remote: remote, canRelease: { _ in true })
        XCTAssertEqual(secondRelease.released, [complete.id])
        XCTAssertEqual(secondRelease.releasedWeChatMigrations, 1)
        for file in [local, alias, otherAlias] { XCTAssertNil(try ArchiveFiles.file(file)) }
        let finalManifests = try await remote.manifests()
        XCTAssertEqual(finalManifests.count, 3)
    }

    func testBatchReleaseSkipsUnlistedWeChatPathsAndRejectsNewLinksAfterScanning() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let identity = "test-target", parent = "account/msg/file/2026-01/"
        for name in ["rec.pdf", "migrate.pdf", "unknown.pdf", "new-link.pdf"] {
            try f.make(.wechat, parent + name, name)
            try f.link(f.file(.wechat, parent + name), to: f.legacy(name))
        }
        let rec = f.file(.wechat, "account/msg/attach/chat/2026-01/Rec/copy.pdf")
        let migration = f.file(.wechat, "account/business/migrate/copy.pdf")
        let outside = f.home.appendingPathComponent("outside/unsafe.pdf")
        try f.link(f.file(.wechat, parent + "rec.pdf"), to: rec)
        try f.link(f.file(.wechat, parent + "migrate.pdf"), to: migration)
        try f.link(f.file(.wechat, parent + "unknown.pdf"), to: outside)
        try FileManager.default.createSymbolicLink(at: f.legacy("directory"), withDestinationURL: outside.deletingLastPathComponent())
        let remote = FixtureArchiveRemote(root: f.root.appendingPathComponent("remote"))
        let lib = ArchiveLibrary(root: f.rootStore, home: f.home)
        _ = try await lib.backup(f.rule(), identity: identity, remote: remote, now: f.now)
        let rows = try await lib.records()
        let late = f.home.appendingPathComponent("outside/late.pdf")
        let report = try await lib.releaseOriginals(rows, identity: identity, remote: remote, canRelease: { _ in true }) { _, row in
            guard row.filename == "new-link.pdf" else { return }
            do { try f.link(f.file(.wechat, parent + "new-link.pdf"), to: late) }
            catch { XCTFail("Adding a link after the batch scanned it failed: \(error)") }
        }
        XCTAssertEqual(report.released, [])
        XCTAssertEqual(report.skipped, 3)
        XCTAssertEqual(report.skippedWeChatLinks, 3)
        XCTAssertEqual(report.failed, 1)
        for (url, name) in [(rec, "rec.pdf"), (migration, "migrate.pdf"), (outside, "unknown.pdf"), (late, "new-link.pdf")] {
            let stamp = try XCTUnwrap(try ArchiveFiles.file(url))
            XCTAssertEqual(stamp.links, 3)
            XCTAssertEqual(try ArchiveFiles.file(f.legacy(name))?.key, stamp.key)
            XCTAssertEqual(try ArchiveFiles.file(f.file(.wechat, parent + name))?.key, stamp.key)
        }
    }

    func testBatchReleaseVerifiesWeChatBackupAndRecoversTheCompanionAfterLostReply() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let identity = "test-target", path = "account/msg/file/2026-01/report.pdf"
        let payload = "original bytes"
        try f.make(.wechat, path, payload)
        let local = f.file(.wechat, path), alias = f.legacy("report.pdf")
        try f.link(local, to: alias)
        let remote = FixtureArchiveRemote(root: f.root.appendingPathComponent("remote"))
        let lib = ArchiveLibrary(root: f.rootStore, home: f.home)
        _ = try await lib.backup(f.rule(), identity: identity, remote: remote, now: f.now)
        let rows = try await lib.records()
        let original = try XCTUnwrap(rows.first)
        await remote.corruptObject(original.sha256)
        let rejected = try await lib.releaseOriginals(rows, identity: identity, remote: remote, canRelease: { _ in true })
        XCTAssertEqual(rejected.failed, 1)
        XCTAssertEqual(rejected.released, [])
        XCTAssertEqual(try ArchiveFiles.file(local)?.links, 2)
        XCTAssertEqual(try String(contentsOf: alias, encoding: .utf8), payload)
        let before = try await remote.manifests()
        XCTAssertEqual(before.count, 1)

        await remote.corruptObject(original.sha256, with: payload)
        await remote.loseNextManifestResponse()
        let released = try await lib.releaseOriginals(rows, identity: identity, remote: remote, canRelease: { _ in true })
        XCTAssertEqual(released.released.count, 1)
        XCTAssertNil(try ArchiveFiles.file(local))
        XCTAssertNil(try ArchiveFiles.file(alias))
        let after = try await remote.manifests()
        XCTAssertEqual(after.count, 2)
    }

    func testOnlyOneWeChatTargetPerMacIncludingOldPoliciesAndParallelSaves() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let paths = AppPaths(root: f.rootStore, mounts: f.root.appendingPathComponent("mounts"))
        let a = ConnectionProfile(name: "A", endpoint: "https://a.example/")
        let b = ConnectionProfile(name: "B", endpoint: "https://b.example/")
        try ProfileStore(paths: paths).save([a, b])
        let first = ArchiveLibrary(paths: paths, connectionID: a.id, home: f.home)
        let second = ArchiveLibrary(paths: paths, connectionID: b.id, home: f.home)
        var ruleA = f.rule()
        ruleA.connectionID = a.id
        ruleA.sources = [.wechat]
        var ruleB = ruleA
        ruleB.connectionID = b.id
        try await first.save(ruleA)
        do { try await second.save(ruleB); XCTFail("Conflicting WeChat destination") }
        catch ArchiveError.weChatTarget(let other) { XCTAssertEqual(other, "A") }
        let notSaved = try await second.policy()
        XCTAssertNil(notSaved)
        var allowed = ruleB
        allowed.sources = [.whatsapp]
        try await second.save(allowed)
        let file = paths.root.appendingPathComponent("AttachmentArchive/\(b.id.uuidString)/policy.json")
        // Simulate two policies written by a previous version, without calling a server.
        try protectedAtomicWrite(JSONEncoder().encode(ruleB), to: file)
        let remote = FixtureArchiveRemote(root: f.root.appendingPathComponent("remote"))
        let path = "a/msg/file/2026-01/receipts.pdf"
        try f.make(.wechat, path, "do not upload")
        do { _ = try await first.backup(ruleA, identity: "A", remote: remote); XCTFail("Legacy split") }
        catch ArchiveError.weChatTarget(let other) { XCTAssertEqual(other, "B") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.root.appendingPathComponent("remote").path))
        var off = ruleA
        off.sources = []
        try await first.save(off)
        let result = try await second.backup(ruleB, identity: "B", remote: remote)
        XCTAssertEqual(result.uploaded, 1)
        let stored = try await second.records()
        let row = try XCTUnwrap(stored.first)
        do {
            _ = try await second.release(row, policy: ruleB, profile: b, secret: .init(), external: f.root, canRelease: { true })
            XCTFail("Blocked second disk")
        } catch ArchiveError.weChatExternal {}
        try await second.save(allowed)
        let stillThere = try await second.records()
        XCTAssertEqual(stillThere, stored)
        XCTAssertEqual(try Data(contentsOf: f.file(.wechat, path)), Data("do not upload".utf8))
        let policies = [ruleA, ruleB]
        let wins = await withTaskGroup(of: Bool.self) { group in
            for (index, store) in [first, second].enumerated() {
                group.addTask { (try? await store.save(policies[index])) != nil }
            }
            var count = 0
            for await success in group where success { count += 1 }
            return count
        }
        XCTAssertEqual(wins, 1)
    }

    func testWeChatBindingIgnoresDisabledConnectionsAndProtectsUnreadableRules() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        let paths = AppPaths(root: f.rootStore, mounts: f.root.appendingPathComponent("mounts"))
        let profiles = ProfileStore(paths: paths)
        var a = ConnectionProfile(name: "A", endpoint: "https://a.example/")
        let b = ConnectionProfile(name: "B", endpoint: "https://b.example/")
        let first = ArchiveLibrary(paths: paths, connectionID: a.id, home: f.home)
        let second = ArchiveLibrary(paths: paths, connectionID: b.id, home: f.home)
        var rule = f.rule()
        rule.sources = [.wechat]
        rule.connectionID = a.id
        try await first.save(rule)
        let standalone = try await second.otherWeChatTarget()
        XCTAssertEqual(standalone, a.id.uuidString)
        a.readOnly = true
        try profiles.save([a, b])
        rule.connectionID = b.id
        try await second.save(rule)
        a.readOnly = false
        try profiles.save([a, b])
        let conflict = try await second.otherWeChatTarget()
        XCTAssertEqual(conflict, "A")
        let folder = paths.root.appendingPathComponent("AttachmentArchive/" + a.id.uuidString)
        try protectedAtomicWrite(Data("broken".utf8), to: folder.appendingPathComponent("policy.json"))
        do { try await second.save(rule); XCTFail("Unknown binding must block WeChat") }
        catch ArchiveError.unreadablePolicy(let name) { XCTAssertEqual(name, "A") }
        var other = rule
        other.sources = [.whatsapp]
        try await second.save(other)
        other.connectionID = a.id
        try await first.save(other)
        let saved = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        let preserved = try XCTUnwrap(saved.first { $0.hasPrefix(".damaged-policy-") })
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(preserved)), Data("broken".utf8))
        try await second.save(rule)
        try profiles.save([a])
        do { try await second.save(rule); XCTFail("Removed connections must stay inactive") }
        catch ArchiveError.weChatInactive {}
    }

    func testTwoMacsSharingArchiveKeepDistinctPathsAndVersionsAndFindMissingWeChatFiles() async throws {
        let a = try Fixture(), b = try Fixture()
        defer { a.cleanup(); b.cleanup() }
        let shared = "account/msg/file/2026-01/季度 Report.pdf"
        let different = "account/msg/file/2026-01/budget.pdf"
        let alias = "account/msg/file/2026-02/another.pdf"
        let remote = FixtureArchiveRemote(root: a.root.appendingPathComponent("remote"))
        let mac1 = ArchiveLibrary(root: a.rootStore, home: a.home)
        let mac2 = ArchiveLibrary(root: b.rootStore, home: b.home)
        for f in [a, b] { try f.make(.wechat, shared, "same") }
        try a.make(.wechat, different, "one")
        try b.make(.wechat, different, "two")
        try b.make(.wechat, alias, "same")
        var rule = a.rule()
        rule.sources = [.wechat]
        _ = try await mac1.backup(rule, identity: "shared", remote: remote)
        _ = try await mac2.backup(rule, identity: "shared", remote: remote)
        let count = await remote.objectCount()
        let manifests = try await remote.manifests()
        XCTAssertEqual(count, 3)
        XCTAssertEqual(manifests.count, 5)
        let extra = try await mac1.rebuild(identity: "shared", remote: remote)
        XCTAssertEqual(extra, 2)
        _ = try await mac2.rebuild(identity: "shared", remote: remote)
        let rows = try await mac1.records(), other = try await mac2.records()
        XCTAssertEqual(rows, other)
        XCTAssertEqual(rows.count, 4)
        let same = try XCTUnwrap(rows.first { $0.paths == [shared] })
        XCTAssertTrue(same.matches("微信 文档 ｒｅｐｏｒｔ"))
        XCTAssertTrue(same.matches("微信附件 Report"))
        XCTAssertTrue(same.matches(a.file(.wechat, shared).absoluteString))
        let copy = ArchiveRecord(id: UUID(), source: .wechat, paths: ["other/msg/file/2026-01/季度 Report.pdf"],
                                 bytes: same.bytes, sha256: same.sha256, archived: same.archived, stamp: same.stamp, target: same.target)
        let search = ArchiveSearch(a.file(.wechat, shared).absoluteString)
        XCTAssertEqual(try search.results([copy, same]).map(\.id), [same.id, copy.id])
        XCTAssertTrue(same.matches(String(same.sha256.prefix(12))))
        XCTAssertEqual(try ArchiveSearch("微信", media: .document).results(rows).count, 4)
        XCTAssertTrue(try ArchiveSearch("微信", source: .whatsapp).results(rows).isEmpty)
        let missing = try await mac1.missingOriginals(rows)
        XCTAssertEqual(missing.map(\.paths), [[alias]])
        let differentVersions = rows.filter { $0.paths == [different] }
        XCTAssertEqual(differentVersions.count, 2)
        let theirs = try XCTUnwrap(differentVersions.first { $0.sha256 == ArchiveFiles.key(Data("two".utf8)) })
        do { try await mac1.restore(theirs, remote: remote); XCTFail("Must not overwrite a different version") }
        catch ArchiveError.conflict {}
        XCTAssertEqual(try Data(contentsOf: a.file(.wechat, different)), Data("one".utf8))
        let repeated = try await mac1.backup(rule, identity: "shared", remote: remote)
        XCTAssertEqual(repeated.unchanged, 2)
        XCTAssertEqual(repeated.uploaded, 0)
    }

    func testIncrementalRepairsReplacedTargetAndRecoversAroundBrokenManifests() async throws {
        let f = try Fixture()
        defer { f.cleanup() }
        try f.make(.whatsapp, f.video, "movie")
        let server = f.root.appendingPathComponent("remote")
        let remote = FixtureArchiveRemote(root: server)
        let lib = ArchiveLibrary(root: f.rootStore, home: f.home)
        let profile = ConnectionProfile(name: "local", endpoint: "https://example.test/")
        var policy = f.rule()
        policy.sources = [.whatsapp]
        policy.connectionID = profile.id
        let identity = try ArchiveRemoteLocation(profile: profile, directory: policy.directory).identity
        _ = try await lib.backup(policy, identity: identity, remote: remote, now: f.now)
        let previous = try await lib.records()
        let row = try XCTUnwrap(previous.first)
        let index = ArchiveDAVIndex()
        let xml = """
        <multistatus xmlns="DAV:">
        <response><href>/root/objects/\(row.sha256).bin</href><propstat><prop><getcontentlength>1</getcontentlength></prop></propstat></response>
        <response><href>/root/objects/\(String(repeating: "a", count: 64)).bin</href><propstat><prop><resourcetype><collection/></resourcetype></prop></propstat></response>
        <response><href>/root/records/\(row.manifest.filename)</href></response>
        </multistatus>
        """
        let parser = XMLParser(data: Data(xml.utf8))
        parser.shouldProcessNamespaces = true
        parser.delegate = index
        XCTAssertTrue(parser.parse())
        XCTAssertEqual(index.objects, [row.sha256])
        XCTAssertEqual(index.manifests, [row.manifest])
        XCTAssertFalse(ArchiveInventory(manifests: index.manifests, objects: index.objects, objectSizes: index.sizes).contains(row))
        let attempt = try await lib.lastAttempt(policy: policy, profile: profile)
        XCTAssertEqual(attempt, f.now)
        var other = policy
        other.directory = "another"
        let newAttempt = try await lib.lastAttempt(policy: other, profile: profile)
        XCTAssertNil(newAttempt)
        let object = server.appendingPathComponent("objects/" + row.sha256 + ".bin")
        let manifest = server.appendingPathComponent(row.manifest.remotePath)
        let originalManifest = try Data(contentsOf: manifest)
        try FileManager.default.removeItem(at: object)
        let repaired = try await lib.backup(policy, identity: identity, remote: remote, now: f.now.addingTimeInterval(60))
        XCTAssertTrue(repaired.issues.isEmpty)
        XCTAssertEqual(try Data(contentsOf: object), Data("movie".utf8))
        try FileManager.default.moveItem(at: server, to: f.root.appendingPathComponent("retired"))
        let newDrive = try await lib.backup(policy, identity: identity, remote: remote, now: f.now.addingTimeInterval(120))
        XCTAssertEqual(newDrive.uploaded, 1)
        XCTAssertTrue(newDrive.issues.isEmpty)
        XCTAssertEqual(try Data(contentsOf: manifest), originalManifest)
        let bad = server.appendingPathComponent("records/" + UUID().uuidString + ".json")
        try Data("broken".utf8).write(to: bad)
        let fresh = ArchiveLibrary(root: f.root.appendingPathComponent("fresh"), home: f.home)
        let report = try await fresh.recoverGallery(identity: identity, remote: remote)
        XCTAssertEqual(report.added, 1)
        XCTAssertEqual(report.skipped, 1)
        let recovered = try await fresh.records()
        XCTAssertEqual(recovered, previous)
        let local = f.root.appendingPathComponent("fresh/" + row.manifest.remotePath)
        try Data("unreadable".utf8).write(to: local)
        let readable = try await fresh.records()
        XCTAssertTrue(readable.isEmpty)
        let fixed = try await fresh.recoverGallery(identity: identity, remote: remote)
        XCTAssertEqual(fixed.added, 1)
        let reloaded = try await fresh.records()
        XCTAssertEqual(reloaded, previous)
        let preserved = try FileManager.default.contentsOfDirectory(at: local.deletingLastPathComponent(), includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(".damaged-") }
        XCTAssertEqual(try Data(contentsOf: XCTUnwrap(preserved.first)), Data("unreadable".utf8))
    }

    func testScheduleIsOptInAndCatchUpChecksLastAttempt() throws {
        let f = try Fixture()
        defer { f.cleanup() }
        var rule = f.rule()
        XCTAssertFalse(rule.due(after: nil, now: f.now))
        rule.scheduled = true
        XCTAssertTrue(rule.due(after: nil, now: f.now))
        XCTAssertFalse(rule.due(after: f.now.addingTimeInterval(-60), now: f.now))
        XCTAssertTrue(rule.due(after: f.now.addingTimeInterval(-86_400), now: f.now))
    }

    func testLiveWebDAVArchiveRoundTrip() async throws {
        let env = ProcessInfo.processInfo.environment
        let profile: ConnectionProfile
        let secret: ConnectionSecret
        if let name = env["HL_ARCHIVE_SMOKE_PROFILE"] {
            profile = try XCTUnwrap(ProfileStore().load().first { $0.name == name && $0.kind == .webdav })
            secret = try SecretStore().read(profile.id)
        } else if let address = env["HL_ARCHIVE_SMOKE_ENDPOINT"] {
            profile = ConnectionProfile(name: "Local test", endpoint: address)
            secret = ConnectionSecret()
        } else {
            throw XCTSkip("Set HL_ARCHIVE_SMOKE_ENDPOINT for an isolated WebDAV server")
        }
        let f = try Fixture()
        defer { f.cleanup() }
        let path = "test-account/msg/file/2026-01/归档 smoke #1.pdf"
        let payload = "%PDF-1.4 synthetic archive fixture" + String(repeating: "x", count: 2 * 1024 * 1024)
        try f.make(.wechat, path, payload)
        var rule = f.rule()
        rule.connectionID = profile.id
        rule.sources = [.wechat]
        rule.directory = "Harborleaf-Archive-Smoke-" + UUID().uuidString
        let lib = ArchiveLibrary(root: f.rootStore, home: f.home)
        try await lib.save(rule)
        final class Phases: @unchecked Sendable {
            let lock = NSLock()
            var values = Set<String>()
            func record(_ event: ArchiveProgress) {
                if case .fileBytes(_, _, _, let phase, let done, _) = event, done > 0 {
                    lock.withLock { _ = values.insert(phase.rawValue) }
                }
            }
        }
        let phases = Phases()
        let report = try await lib.backup(rule, profile: profile, secret: secret, progress: { phases.record($0) })
        XCTAssertTrue(["upload", "verifyStaged", "verifyFinal"].allSatisfy(phases.values.contains), "\(phases.values)")
        XCTAssertEqual(report.uploaded, 1, report.issues.joined(separator: "; "))
        let local = f.file(.wechat, path), alias = f.legacy("归档 smoke #1.pdf")
        try f.link(local, to: alias)
        let archived = try await lib.records(policy: rule, profile: profile)
        let released = try await lib.releaseOriginals(archived, policy: rule, profile: profile, secret: secret,
                                                       canRelease: { _ in true }, progress: { _, _ in })
        XCTAssertEqual(released.releasedWeChatMigrations, 1, released.issues.joined(separator: "; "))
        XCTAssertNil(try ArchiveFiles.file(local))
        XCTAssertNil(try ArchiveFiles.file(alias))
        let fresh = ArchiveLibrary(root: f.root.appendingPathComponent("fresh"), home: f.home)
        let rebuilt = try await fresh.rebuild(rule, profile: profile, secret: secret)
        XCTAssertEqual(rebuilt, 1)
        let rows = try await fresh.records(policy: rule, profile: profile)
        let record = try XCTUnwrap(rows.first)
        XCTAssertEqual(released.released, [record.id])
        try await fresh.restore(record, policy: rule, profile: profile, secret: secret)
        let stamp = try XCTUnwrap(ArchiveFiles.file(local))
        XCTAssertEqual(stamp.links, 2)
        XCTAssertEqual(try ArchiveFiles.file(alias)?.key, stamp.key)
        for file in [local, alias] { XCTAssertEqual(try Data(contentsOf: file), Data(payload.utf8)) }
        let repeatRun = try await lib.backup(rule, profile: profile, secret: secret)
        XCTAssertTrue(repeatRun.issues.isEmpty, repeatRun.issues.joined(separator: "; "))
        XCTAssertEqual(repeatRun.uploaded, 0)
        XCTAssertEqual(repeatRun.unchanged, 1)
        // A dedicated fixture namespace only. The test never deletes remotely.
    }
}

actor FixtureArchiveRemote: ArchiveRemote {
    let root: URL
    private var dropManifestResponse = false
    private var objectHook: (@Sendable () async -> Void)?
    init(root: URL) { self.root = root }
    func prepare() throws {
        for name in ["objects", "records"] {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true)
        }
    }
    func put(_ source: URL, at path: String, sha: String, size: Int64) async throws {
        if path.hasPrefix("objects/"), let hook = objectHook {
            objectHook = nil
            await hook()
        }
        let url = root.appendingPathComponent(path)
        if !FileManager.default.fileExists(atPath: url.path) { try FileManager.default.copyItem(at: source, to: url) }
        guard try ArchiveFiles.digest(url) == (sha, size) else { throw ArchiveError.checksum }
        if dropManifestResponse, path.hasPrefix("records/") {
            dropManifestResponse = false
            throw URLError(.networkConnectionLost)
        }
    }
    func fetch(_ path: String, into directory: URL) throws -> URL {
        let file = root.appendingPathComponent(path)
        guard FileManager.default.fileExists(atPath: file.path) else { throw ArchiveError.response("GET", 404) }
        let copy = directory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.copyItem(at: file, to: copy)
        return copy
    }
    func manifests() throws -> [ArchiveManifestFile] {
        try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("records").path)
            .compactMap(ArchiveManifestFile.init(filename:))
    }
    func inventory() throws -> ArchiveInventory {
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("records").path) else { throw ArchiveError.missing }
        let files = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("objects").path)
        return try ArchiveInventory(manifests: Set(manifests()), objects: Set(files.map { String($0.dropLast(4)) }))
    }
    func objectCount() -> Int { (try? FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("objects").path).count) ?? 0 }
    func loseNextManifestResponse() { dropManifestResponse = true }
    func beforeNextObject(_ hook: @escaping @Sendable () async -> Void) { objectHook = hook }
    func corruptObject(_ sha: String, with text: String = "corrupt") {
        try? Data(text.utf8).write(to: root.appendingPathComponent("objects/" + sha + ".bin"))
    }
}
