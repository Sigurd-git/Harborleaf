import Foundation
import Darwin
import XCTest
@testable import CloudMountCore

final class SheruCompatibilityTests: XCTestCase {
    private func directory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("Sheru-contract-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return root
    }
    private func makeBundle(_ url: URL, content: String) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data(content.utf8).write(to: url.appendingPathComponent("fixture"))
    }
    private func fakeVerify(_ url: URL, official: Bool) async throws -> SheruBundleIdentity {
        let content = try String(contentsOf: url.appendingPathComponent("fixture"), encoding: .utf8)
        guard official ? content == "official" : content.hasPrefix("patched") else { throw SheruCompatibilityError.verification }
        return .init(executable: url.appendingPathComponent("fixture"), executableSHA256: content,
            bridgeSHA256: official ? nil : "bridge-hash", bridgeVersion: official ? nil : "0.2.17")
    }
    private func paths(_ root: URL) -> SheruCompatibilityPaths {
        .init(application: root.appendingPathComponent("Sheru.app"), officialBackup: root.appendingPathComponent("backup/Sheru.app"), runtimeDirectory: root.appendingPathComponent("runtime"))
    }
    private func discoveryPaths(_ root: URL) -> SheruCompatibilityPaths {
        .init(application: root.appendingPathComponent("Sheru.app"), backupDirectory: root.appendingPathComponent("Sheru-backups"),
            runtimeDirectory: root.appendingPathComponent("runtime"))
    }

    func testDefaultBackupDiscoveryPrefersStableThenNewestVerifiedTimestamp() async throws {
        let defaults = SheruCompatibilityPaths()
        XCTAssertEqual(defaults.officialBackup.path, AppPaths().root.appendingPathComponent("Sheru-backups/Sheru.app").path)
        XCTAssertTrue(defaults.discoversOfficialBackup)
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let paths = discoveryPaths(root)
        let newest = paths.backupDirectory.appendingPathComponent("20271002-100000/Sheru.app")
        let older = paths.backupDirectory.appendingPathComponent("20261015-012638/Sheru.app")
        let ignored = paths.backupDirectory.appendingPathComponent("unrelated/20990101-000000/Sheru.app")
        try makeBundle(paths.officialBackup, content: "official")
        try makeBundle(newest, content: "official"); try makeBundle(older, content: "official")
        try makeBundle(ignored, content: "official")
        var checked: [String] = []
        let verifier: (URL, Bool) async throws -> SheruBundleIdentity = { url, official in
            XCTAssertTrue(official); checked.append(url.path)
            return try await self.fakeVerify(url, official: official)
        }
        let stable = try await SheruCompatibility.selectOfficialBackup(paths: paths, verify: verifier)
        XCTAssertEqual(stable.url.path, paths.officialBackup.path); XCTAssertEqual(checked, [paths.officialBackup.path])
        try makeBundle(paths.officialBackup, content: "patched-not-official")
        checked.removeAll()
        let recent = try await SheruCompatibility.selectOfficialBackup(paths: paths, verify: verifier)
        XCTAssertEqual(recent.url.path, newest.path); XCTAssertEqual(checked, [paths.officialBackup.path, newest.path])
        try makeBundle(newest, content: "damaged")
        checked.removeAll()
        let fallback = try await SheruCompatibility.selectOfficialBackup(paths: paths, verify: verifier)
        XCTAssertEqual(fallback.url.path, older.path); XCTAssertEqual(checked, [paths.officialBackup.path, newest.path, older.path])
        XCTAssertEqual(try String(contentsOf: newest.appendingPathComponent("fixture"), encoding: .utf8), "damaged")
        XCTAssertFalse(checked.contains(ignored.path))
    }

    func testExplicitBackupNeverFallsBackAndSymlinkCandidatesAreIgnored() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let defaults = discoveryPaths(root)
        let missing = await SheruCompatibility.inspectLocal(paths: defaults, verify: fakeVerify, processIsRunning: { _ in false })
        XCTAssertFalse(missing.canRestore); XCTAssertTrue(missing.detail.contains("Sheru-backups"))
        try makeBundle(defaults.officialBackup, content: "official")
        let explicit = SheruCompatibilityPaths(application: defaults.application, officialBackup: root.appendingPathComponent("only-this/Sheru.app"),
            backupDirectory: defaults.backupDirectory, runtimeDirectory: defaults.runtimeDirectory)
        XCTAssertFalse(explicit.discoversOfficialBackup)
        for content in [nil, "patched-wrong-backup"] as [String?] {
            if let content { try makeBundle(explicit.officialBackup, content: content) }
            let result = await SheruCompatibility.inspectLocal(paths: explicit, verify: fakeVerify, processIsRunning: { _ in false })
            XCTAssertFalse(result.canRestore); XCTAssertTrue(result.detail.contains("不会搜索其他备份"))
            do { _ = try await SheruCompatibility.restore(paths: explicit, verify: fakeVerify, running: { false }); XCTFail("explicit path must not fall back") }
            catch { }
            XCTAssertFalse(FileManager.default.fileExists(atPath: defaults.application.path))
        }
        let outside = root.appendingPathComponent("outside/Sheru.app")
        try makeBundle(outside, content: "official")
        try FileManager.default.removeItem(at: defaults.officialBackup)
        try FileManager.default.createSymbolicLink(at: defaults.officialBackup, withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: defaults.backupDirectory.appendingPathComponent("20990101-000000"),
            withDestinationURL: outside.deletingLastPathComponent())
        let leaf = defaults.backupDirectory.appendingPathComponent("20980101-000000/Sheru.app")
        try FileManager.default.createDirectory(at: leaf.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: leaf, withDestinationURL: outside)
        var checks = 0
        do {
            _ = try await SheruCompatibility.selectOfficialBackup(paths: defaults, verify: { url, official in
                checks += 1; return try await self.fakeVerify(url, official: official)
            })
            XCTFail("must not follow stable, timestamp-parent or app symlinks")
        } catch { }
        XCTAssertEqual(checks, 0)
        let alias = root.appendingPathComponent("backup-alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: defaults.backupDirectory)
        let aliased = SheruCompatibilityPaths(application: defaults.application, backupDirectory: alias, runtimeDirectory: defaults.runtimeDirectory)
        let result = await SheruCompatibility.inspectLocal(paths: aliased, verify: fakeVerify, processIsRunning: { _ in false })
        XCTAssertFalse(result.canRestore); XCTAssertTrue(result.detail.contains("符号链接"))
    }

    func testBackupDiscoveryEnforcesCandidateAndDirectoryEntryBudgets() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let paths = discoveryPaths(root)
        try makeBundle(paths.officialBackup, content: "damaged")
        for index in 0..<(SheruCompatibility.maximumBackupCandidates + 2) {
            let name = String(format: "20271015-%06d", index)
            try makeBundle(paths.backupDirectory.appendingPathComponent(name + "/Sheru.app"), content: index == 0 ? "official" : "damaged")
        }
        var checks = 0
        do {
            _ = try await SheruCompatibility.selectOfficialBackup(paths: paths, verify: { url, official in
                checks += 1; return try await self.fakeVerify(url, official: official)
            })
            XCTFail("valid old backup is outside the deterministic candidate budget")
        } catch { XCTAssertTrue(error.localizedDescription.contains("候选")) }
        XCTAssertEqual(checks, SheruCompatibility.maximumBackupCandidates)
        let crowdedRoot = root.appendingPathComponent("crowded")
        let crowded = discoveryPaths(crowdedRoot)
        try FileManager.default.createDirectory(at: crowded.backupDirectory, withIntermediateDirectories: true)
        for index in 0...SheruCompatibility.maximumBackupEntries {
            try Data().write(to: crowded.backupDirectory.appendingPathComponent("entry-\(index)"))
        }
        let crowdedResult = await SheruCompatibility.inspectLocal(paths: crowded, verify: fakeVerify, processIsRunning: { _ in false })
        XCTAssertFalse(crowdedResult.canRestore); XCTAssertTrue(crowdedResult.detail.contains("扫描上限"))
        try makeBundle(crowded.officialBackup, content: "official")
        let stable = try await SheruCompatibility.selectOfficialBackup(paths: crowded, verify: fakeVerify)
        XCTAssertEqual(stable.url.path, crowded.officialBackup.path)
    }

    func testInspectAndRestoreShareTheSameVerifiedDefaultBackupSelection() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let paths = discoveryPaths(root)
        let newest = paths.backupDirectory.appendingPathComponent("20271015-120000/Sheru.app")
        let valid = paths.backupDirectory.appendingPathComponent("20261015-012638/Sheru.app")
        try makeBundle(paths.application, content: "patched-original")
        try makeBundle(paths.officialBackup, content: "damaged"); try makeBundle(newest, content: "patched-backup")
        try makeBundle(valid, content: "official")
        var selected: [String] = []
        let verifier: (URL, Bool) async throws -> SheruBundleIdentity = { url, official in
            let identity = try await self.fakeVerify(url, official: official)
            if official && url.path == valid.path { selected.append(url.path) }
            return identity
        }
        let inspected = await SheruCompatibility.inspectLocal(paths: paths, verify: verifier, processIsRunning: { _ in false })
        XCTAssertTrue(inspected.canRestore); XCTAssertEqual(selected, [valid.path])
        selected.removeAll()
        let restored = try await SheruCompatibility.restore(paths: paths, verify: verifier, running: { false })
        XCTAssertEqual(selected, [valid.path])
        XCTAssertEqual(try String(contentsOf: paths.application.appendingPathComponent("fixture"), encoding: .utf8), "official")
        XCTAssertEqual(try String(contentsOf: XCTUnwrap(restored.preservedApplication).appendingPathComponent("fixture"), encoding: .utf8), "patched-original")
        try makeBundle(valid, content: "damaged")
        let unavailable = await SheruCompatibility.inspectLocal(paths: paths, verify: verifier, processIsRunning: { _ in false })
        XCTAssertFalse(unavailable.canRestore); XCTAssertTrue(unavailable.detail.contains("SHA256"))
        do { _ = try await SheruCompatibility.restore(paths: paths, verify: verifier, running: { false }); XCTFail("no valid official backup") }
        catch { }
        XCTAssertEqual(try String(contentsOf: paths.application.appendingPathComponent("fixture"), encoding: .utf8), "official")
    }

    func testMarkerChecksPIDBirthExecutableVersionAndBothDigests() {
        let exe = URL(fileURLWithPath: "/fixture/Sheru.app/Contents/MacOS/Sheru")
        let identity = SheruBundleIdentity(executable: exe, executableSHA256: "exe", bridgeSHA256: "lib", bridgeVersion: "0.2.17")
        let process = SheruProcessIdentity(executablePath: exe.path, startSeconds: 100, startMicroseconds: 9)
        func marker(pid: Int32 = 12, version: String = "0.2.17", executable: String? = nil, digest: String = "exe", bridge: String = "lib", seconds: UInt64 = 100, microseconds: UInt64 = 9) -> SheruLoadedMarker {
            .init(version: 1, bridgeVersion: version, executablePath: executable ?? exe.path, executableSHA256: digest,
                bridgeSHA256: bridge, pid: pid, startSeconds: seconds, startMicroseconds: microseconds)
        }
        func matches(_ value: SheruLoadedMarker) -> Bool { SheruCompatibility.markerMatches(value, identity: identity, process: { $0 == 12 ? process : nil }) }
        XCTAssertTrue(matches(marker()))
        for stale in [marker(pid: 13), marker(version: "0.2.5"), marker(executable: "/other"), marker(digest: "changed"),
                      marker(bridge: "changed"), marker(seconds: 99), marker(microseconds: 8)] { XCTAssertFalse(matches(stale)) }
        XCTAssertFalse(SheruCompatibility.markerMatches(marker(), identity: identity, process: { _ in nil }))
    }

    func testMalformedPublicSymlinkAndDeadProcessMarkersFailClosed() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let identity = SheruBundleIdentity(executable: URL(fileURLWithPath: "/fixture"), executableSHA256: "exe", bridgeSHA256: "lib", bridgeVersion: "0.2.17")
        let markerURL = root.appendingPathComponent("999999.json")
        try Data("bad-json".utf8).write(to: markerURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: markerURL.path)
        XCTAssertFalse(SheruCompatibility.validMarker(directory: root, identity: identity))
        let dead = SheruLoadedMarker(version: 1, bridgeVersion: "0.2.17", executablePath: "/fixture", executableSHA256: "exe", bridgeSHA256: "lib", pid: 999999, startSeconds: 1, startMicroseconds: 0)
        try JSONEncoder().encode(dead).write(to: markerURL)
        XCTAssertFalse(SheruCompatibility.validMarker(directory: root, identity: identity))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: markerURL.path)
        XCTAssertThrowsError(try SheruCompatibility.boundedRead(markerURL, limit: 16_384, privateFile: true))
        let link = root.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: markerURL)
        XCTAssertThrowsError(try SheruCompatibility.boundedRead(link, limit: 16_384, privateFile: true))
    }

    func testValidCurrentProcessMarkerRequiresPrivateDirectoryAndMatchingFilename() throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let process = try XCTUnwrap(SheruCompatibility.processIdentity(getpid()))
        let identity = SheruBundleIdentity(executable: URL(fileURLWithPath: process.executablePath), executableSHA256: "exe", bridgeSHA256: "lib", bridgeVersion: "0.2.17")
        let marker = SheruLoadedMarker(version: 1, bridgeVersion: "0.2.17", executablePath: process.executablePath, executableSHA256: "exe", bridgeSHA256: "lib", pid: getpid(), startSeconds: process.startSeconds, startMicroseconds: process.startMicroseconds)
        let url = root.appendingPathComponent("\(getpid()).json")
        try protectedAtomicWrite(JSONEncoder().encode(marker), to: url)
        XCTAssertTrue(SheruCompatibility.validMarker(directory: root, identity: identity))
        try FileManager.default.moveItem(at: url, to: root.appendingPathComponent("1.json"))
        XCTAssertFalse(SheruCompatibility.validMarker(directory: root, identity: identity))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
        XCTAssertFalse(SheruCompatibility.validMarker(directory: root, identity: identity))
    }

    func testInspectMissingAndUnknownBundleNeverClaimsLoaded() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let paths = paths(root)
        let missing = await SheruCompatibility.inspect(paths: paths)
        XCTAssertEqual(missing.state, .missing); XCTAssertFalse(missing.canRestore)
        try makeBundle(paths.application, content: "unknown")
        let unknown = await SheruCompatibility.inspect(paths: paths)
        XCTAssertEqual(unknown.state, .unsupported); XCTAssertFalse(unknown.canRestore)
        XCTAssertEqual(try String(contentsOf: paths.application.appendingPathComponent("fixture"), encoding: .utf8), "unknown")
    }

    func testSuccessfulRestoreOnlyTouchesTemporaryAppPreservesPreviousAndBackup() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let paths = paths(root)
        try makeBundle(paths.application, content: "patched-original"); try makeBundle(paths.officialBackup, content: "official")
        let result = try await SheruCompatibility.restore(paths: paths, verify: fakeVerify, running: { false })
        XCTAssertEqual(try String(contentsOf: paths.application.appendingPathComponent("fixture"), encoding: .utf8), "official")
        XCTAssertEqual(try String(contentsOf: paths.officialBackup.appendingPathComponent("fixture"), encoding: .utf8), "official")
        let preserved = try XCTUnwrap(result.preservedApplication)
        XCTAssertEqual(try String(contentsOf: preserved.appendingPathComponent("fixture"), encoding: .utf8), "patched-original")
    }

    func testRunningSheruAndInvalidBackupLeaveTargetUnchanged() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let paths = paths(root)
        try makeBundle(paths.application, content: "patched-original"); try makeBundle(paths.officialBackup, content: "bad-backup")
        for running in [true, false] {
            do { _ = try await SheruCompatibility.restore(paths: paths, verify: fakeVerify, running: { running }); XCTFail("must reject") }
            catch { }
            XCTAssertEqual(try String(contentsOf: paths.application.appendingPathComponent("fixture"), encoding: .utf8), "patched-original")
        }
    }

    func testFailedStagingVerificationDoesNotReplaceInstalledApp() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let paths = paths(root)
        try makeBundle(paths.application, content: "patched-original"); try makeBundle(paths.officialBackup, content: "official")
        do {
            _ = try await SheruCompatibility.restore(paths: paths, verify: { url, official in
                if url.lastPathComponent.hasPrefix(".CloudMount-Sheru-") { throw SheruCompatibilityError.verification }
                return try await self.fakeVerify(url, official: official)
            }, running: { false })
            XCTFail("must reject staging failure")
        } catch { }
        XCTAssertEqual(try String(contentsOf: paths.application.appendingPathComponent("fixture"), encoding: .utf8), "patched-original")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).count, 2)
    }

    func testUnknownTargetAndSymlinkDestinationCannotBeOverwritten() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let paths = paths(root)
        try makeBundle(paths.application, content: "unknown"); try makeBundle(paths.officialBackup, content: "official")
        do { _ = try await SheruCompatibility.restore(paths: paths, verify: fakeVerify, running: { false }); XCTFail("unknown target") } catch { }
        try FileManager.default.removeItem(at: paths.application)
        try FileManager.default.createSymbolicLink(at: paths.application, withDestinationURL: paths.officialBackup)
        do { _ = try await SheruCompatibility.restore(paths: paths, verify: fakeVerify, running: { false }); XCTFail("symlink target") } catch { }
        XCTAssertEqual(try String(contentsOf: paths.officialBackup.appendingPathComponent("fixture"), encoding: .utf8), "official")
    }

    func testInstallIntoMissingTemporaryDestinationIsExclusive() async throws {
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let paths = paths(root); try makeBundle(paths.officialBackup, content: "official")
        let result = try await SheruCompatibility.restore(paths: paths, verify: fakeVerify, running: { false })
        XCTAssertNil(result.preservedApplication)
        XCTAssertEqual(try String(contentsOf: paths.application.appendingPathComponent("fixture"), encoding: .utf8), "official")
    }

    func testProvidedStagedBundleMatchesOfficialPayloadAndBridgeDigest() async throws {
        guard let path = ProcessInfo.processInfo.environment["CLOUDMOUNT_SHERU_TEST_STAGE"] else {
            throw XCTSkip("Optional signed staging-copy verification; no installed application is mutated")
        }
        let identity = try await SheruCompatibility.verifiedBundle(URL(fileURLWithPath: path), official: false)
        XCTAssertEqual(identity.bridgeVersion, "0.2.17")
        XCTAssertNotNil(identity.bridgeSHA256)
    }

    func testRealVerifiedOfficialBackupAndTemporaryRestorePreserveBothApps() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let stagePath = environment["CLOUDMOUNT_SHERU_TEST_STAGE"], let backupPath = environment["CLOUDMOUNT_SHERU_TEST_BACKUP"] else {
            throw XCTSkip("Optional real signed backup/staging restore, confined to temporary app directories")
        }
        let officialSource = URL(fileURLWithPath: backupPath), patchedSource = URL(fileURLWithPath: stagePath)
        let officialIdentity = try await SheruCompatibility.verifiedBundle(officialSource, official: true)
        let patchedIdentity = try await SheruCompatibility.verifiedBundle(patchedSource, official: false)
        XCTAssertEqual(officialIdentity.executableSHA256, SheruCompatibility.officialExecutableSHA256)
        XCTAssertEqual(patchedIdentity.bridgeVersion, "0.2.17")
        let root = try directory(); defer { try? FileManager.default.removeItem(at: root) }
        let paths = discoveryPaths(root)
        let historicalBackup = paths.backupDirectory.appendingPathComponent("20300102-030405/Sheru.app")
        try FileManager.default.createDirectory(at: historicalBackup.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: officialSource, to: historicalBackup)
        try FileManager.default.copyItem(at: patchedSource, to: paths.application)
        // These unique temporary app copies are never launched. The verifier
        // is the production implementation, not a fixture or signature bypass.
        let result = try await SheruCompatibility.restore(paths: paths,
            verify: { try await SheruCompatibility.verifiedBundle($0, official: $1) }, running: { false })
        let restored = try await SheruCompatibility.verifiedBundle(paths.application, official: true)
        let preserved = try await SheruCompatibility.verifiedBundle(XCTUnwrap(result.preservedApplication), official: false)
        let backupAfter = try await SheruCompatibility.verifiedBundle(historicalBackup, official: true)
        XCTAssertEqual(restored.executableSHA256, officialIdentity.executableSHA256)
        XCTAssertEqual(backupAfter.executableSHA256, officialIdentity.executableSHA256)
        XCTAssertEqual(preserved.executableSHA256, patchedIdentity.executableSHA256)
        XCTAssertEqual(preserved.bridgeSHA256, patchedIdentity.bridgeSHA256)
    }
}
