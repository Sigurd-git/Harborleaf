import Foundation
import XCTest
@testable import HarborleafCore

final class MountConfigurationTests: XCTestCase {
    func testSafetyPathComparisonNormalizesSystemAliasesCaseAndUnicodeWithoutFilesystemAccess() {
        for (first, second) in [
            ("/var/Harborleaf/Files", "/private/VAR/harborleaf/files/"),
            ("/TMP/Harborleaf/Files", "/private/tmp/harborleaf/Files"),
            ("/etc/Harborleaf/Files", "/PRIVATE/ETC/harborleaf/files"),
            ("/Volumes/Café", "/volumes/Cafe\u{301}"),
            ("/Volumes//Disk/./Files", "/volumes/Disk/Temporary/../Files")
        ] {
            XCTAssertTrue(MountPathSafety.samePath(first, second), "\(first) / \(second)")
        }
        for (first, second) in [
            ("/tmp-other/Files", "/private/tmp-other/Files"),
            ("/Volumes/Files", "/Volumes/Files-other"),
            ("/Volumes/Files", "/Volumes/Files/child")
        ] {
            XCTAssertFalse(MountPathSafety.samePath(first, second), "\(first) / \(second)")
        }
    }

    func testSafetyDescendantComparisonHonorsComponentBoundaries() {
        XCTAssertTrue(MountPathSafety.isSameOrDescendant("/PRIVATE/TMP/Files", of: "/tmp/files"))
        XCTAssertTrue(MountPathSafety.isSameOrDescendant("/private/tmp/Files/child", of: "/TMP/files"))
        XCTAssertFalse(MountPathSafety.isSameOrDescendant("/tmp/Files-other", of: "/private/tmp/Files"))
        XCTAssertFalse(MountPathSafety.isSameOrDescendant("/tmp/Files", of: "/private/tmp/Files/child"))
    }

    func testAncestorInspectionNeverIncludesMountedLeafDespiteAliasesCaseOrUnicode() throws {
        let mounts: [(path: String, filesystem: String)] = [("/private/tmp/Harborleaf/Café", "nfs")]
        for requested in ["/tmp/Harborleaf/Café", "/TMP/harborleaf/café", "/private/TMP/Harborleaf/Cafe\u{301}"] {
            for includeLeaf in [true, false] {
                let inspected = try MountPathSafety.ancestorInspectionPaths(requested, includeLeaf: includeLeaf, mounts: mounts)
                XCTAssertFalse(inspected.contains { MountPathSafety.isSameOrDescendant($0, of: mounts[0].path) }, "\(inspected)")
                XCTAssertEqual(inspected.last.map(MountPathSafety.comparisonKey), "/private/tmp/harborleaf")
            }
        }
        // Unknown mounted filesystems must also keep their leaf out of lstat.
        let other = try MountPathSafety.ancestorInspectionPaths("/Volumes/Other", includeLeaf: true,
            mounts: [(path: "/volumes/OTHER", filesystem: "unknown")])
        XCTAssertEqual(other, ["/Volumes"])
    }

    func testAncestorInspectionRejectsNFSDescendantsBeforePlanningAnyStat() throws {
        let mounts: [(path: String, filesystem: String)] = [("/private/tmp/Harborleaf/Files", "nfs")]
        for requested in ["/tmp/harborleaf/files/child", "/PRIVATE/TMP/Harborleaf/FILES/child"] {
            XCTAssertThrowsError(try MountPathSafety.ancestorInspectionPaths(requested, includeLeaf: false, mounts: mounts))
        }
        XCTAssertEqual(try MountPathSafety.ancestorInspectionPaths("/tmp/Harborleaf/Files-other", includeLeaf: true, mounts: mounts).last,
                       "/private/tmp/Harborleaf/Files-other")
        XCTAssertEqual(try MountPathSafety.ancestorInspectionPaths("/tmp/Harborleaf/Files", includeLeaf: true, mounts: []).last,
                       "/private/tmp/Harborleaf/Files")
        XCTAssertThrowsError(try MountPathSafety.ancestorInspectionPaths("/tmp/../Files", includeLeaf: true, mounts: []))
    }

    func testStrictSessionMountRecognitionDoesNotUseBroaderSafetyComparison() {
        let kernelPath = "/private/tmp/Harborleaf/Files"
        XCTAssertTrue(LegacyMountEngine.matchesMountedPath(kernelPath, kernelPath: kernelPath,
            source: "127.0.0.1:/Files", filesystem: "nfs", exportName: "Files"))
        for requested in ["/tmp/Harborleaf/Files", "/private/tmp/harborleaf/files"] {
            XCTAssertTrue(MountPathSafety.samePath(requested, kernelPath))
            XCTAssertFalse(LegacyMountEngine.matchesMountedPath(requested, kernelPath: kernelPath,
                source: "127.0.0.1:/Files", filesystem: "nfs", exportName: "Files"))
        }
        XCTAssertFalse(LegacyMountEngine.matchesMountedPath(kernelPath, kernelPath: kernelPath,
            source: "127.0.0.1:/Other", filesystem: "nfs", exportName: "Files"))
        XCTAssertFalse(LegacyMountEngine.matchesMountedPath(kernelPath, kernelPath: kernelPath,
            source: "127.0.0.1:/Files", filesystem: "apfs", exportName: "Files"))
    }

    func testOldStoredProfilePrefersExistingJournalPathOverRenamedDisplayName() throws {
        let fixture = try makeFixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let profile = ConnectionProfile(name: "Already renamed", endpoint: "https://example.invalid")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(profile)) as? [String: Any])
        object.removeValue(forKey: "mountName"); object.removeValue(forKey: "localMountPath")
        try protectedAtomicWrite(JSONSerialization.data(withJSONObject: [object]), to: fixture.paths.profiles)
        let mountPath = fixture.paths.mounts.appendingPathComponent("Original-" + profile.id.uuidString.prefix(6)).path
        try protectedAtomicWrite(JSONEncoder().encode(session(profile, paths: fixture.paths, mountPath: mountPath)), to: fixture.paths.session(profile.id))
        let loaded = try XCTUnwrap(ProfileStore(paths: fixture.paths).load().first)
        XCTAssertEqual(fixture.paths.mount(loaded).path, mountPath)
        XCTAssertEqual(try FileSessionReader(paths: fixture.paths).read(profile.id).mountPath, mountPath)
    }

    func testOldStoredProfileFreezesOriginalPathWithoutSessionAndRenameDoesNotMoveIt() throws {
        let fixture = try makeFixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let profile = ConnectionProfile(name: "Old / figures", endpoint: "https://example.invalid")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(profile)) as? [String: Any])
        object.removeValue(forKey: "mountName"); object.removeValue(forKey: "localMountPath")
        let originalData = try JSONSerialization.data(withJSONObject: [object])
        try protectedAtomicWrite(originalData, to: fixture.paths.profiles)
        let store = ProfileStore(paths: fixture.paths)
        var loaded = try XCTUnwrap(store.load().first)
        let originalPath = fixture.paths.mounts.appendingPathComponent(profile.legacyMountFolderName).path
        XCTAssertEqual(fixture.paths.mount(loaded).path, originalPath)
        XCTAssertEqual(try Data(contentsOf: fixture.paths.profiles), originalData)
        loaded.name = "Renamed connection"
        try store.save([loaded])
        XCTAssertEqual(fixture.paths.mount(try XCTUnwrap(store.load().first)).path, originalPath)
        XCTAssertEqual(loaded.id, profile.id)
        // Clearing both settings on a new schema profile must stay default,
        // rather than being mistaken for another legacy profile on reload.
        loaded.mountName = ""; loaded.localMountPath = ""
        try store.save([loaded])
        XCTAssertEqual(fixture.paths.mount(try XCTUnwrap(store.load().first)).lastPathComponent, "Renamed connection")
    }

    func testNewProfileHasReadableNameAndIndependentMountSettings() throws {
        var profile = ConnectionProfile(name: "工作文件", endpoint: "https://example.invalid", remotePath: "/remote/archive")
        XCTAssertEqual(profile.mountFolderName, "工作文件")
        XCTAssertEqual(NFSExportName.forSession(previous: nil, profile: profile, mountPath: "/unused"), "工作文件")
        profile.mountName = "Shared figures"
        profile.name = "连接显示名称"
        XCTAssertEqual(profile.mountFolderName, "Shared figures")
        XCTAssertEqual(NFSExportName.forSession(previous: nil, profile: profile, mountPath: "/unused"), "Shared figures")
        let paths = AppPaths(root: URL(fileURLWithPath: "/test/support"), mounts: URL(fileURLWithPath: "/test/mounts"))
        XCTAssertEqual(paths.mount(profile).path, "/test/mounts/Shared figures")
        profile.localMountPath = "/test/custom/local-directory"
        XCTAssertEqual(paths.mount(profile).path, "/test/custom/local-directory")
        XCTAssertEqual(profile.remotePath, "/remote/archive")
        XCTAssertNoThrow(try profile.validate())
    }

    func testOldProfileWithoutNewFieldsDecodesAndRoundTrips() throws {
        let profile = ConnectionProfile(name: "Old connection", endpoint: "https://example.invalid")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(profile)) as? [String: Any])
        object.removeValue(forKey: "mountName"); object.removeValue(forKey: "localMountPath")
        let decoded = try JSONDecoder().decode(ConnectionProfile.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(decoded.mountName); XCTAssertNil(decoded.localMountPath)
        var customized = decoded
        customized.mountName = "My files"; customized.localMountPath = "/test/My files"
        XCTAssertEqual(try JSONDecoder().decode(ConnectionProfile.self, from: JSONEncoder().encode(customized)), customized)
    }

    func testMountChangesDoNotChangeEitherEngineIdentityOrCachePaths() async throws {
        let original = ConnectionProfile(name: "Original", endpoint: "https://example.invalid", remotePath: "/remote")
        var changed = original
        changed.name = "Renamed"; changed.mountName = "Volume"; changed.localMountPath = "/test/local"
        XCTAssertEqual(try LegacyMountEngine.fingerprint(original), try LegacyMountEngine.fingerprint(changed))
        let before = try await MountEngine.offlineIdentity(original)
        let after = try await MountEngine.offlineIdentity(changed)
        XCTAssertEqual(before, after)
        let paths = AppPaths()
        XCTAssertEqual(paths.cache(original.id), paths.cache(changed.id))
        XCTAssertEqual(paths.offline(original.id), paths.offline(changed.id))
        XCTAssertEqual(original.remote, changed.remote)
    }

    func testInvalidNamesAndUnnormalizedLocalPathsAreRejectedBeforeURLNormalization() {
        for name in ["../escape", ".", "..", "a/b", "a\\b", "a\n", " leading", "trailing ", String(repeating: "界", count: 86)] {
            let profile = ConnectionProfile(name: "Safe", endpoint: "https://example.invalid", mountName: name)
            XCTAssertThrowsError(try profile.validate(), name)
        }
        for path in ["relative", "/", "/test/../escape", "/test/./file", "/test/a\0b", "/test/a\nb"] {
            let profile = ConnectionProfile(name: "Safe", endpoint: "https://example.invalid", localMountPath: path)
            XCTAssertThrowsError(try profile.validate(), path)
        }
        let tilde = ConnectionProfile(name: "Safe", endpoint: "https://example.invalid", localMountPath: "~/Harborleaf/Test")
        XCTAssertNoThrow(try tilde.validate())
        XCTAssertTrue(AppPaths().mount(tilde).path.hasPrefix("/"))
    }

    func testConflictingNamesAndNestedDestinationsGiveExplicitErrors() throws {
        let fixture = try makeFixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let store = ProfileStore(paths: fixture.paths)
        let first = ConnectionProfile(name: "Same", endpoint: "https://example.invalid")
        var second = ConnectionProfile(name: "Same", endpoint: "https://example.invalid")
        XCTAssertThrowsError(try store.save([first, second])) { XCTAssertTrue($0.localizedDescription.contains("在 Finder 中的位置相同")) }
        second.mountName = "same"
        XCTAssertThrowsError(try store.save([first, second]))
        second.mountName = "Separate"
        XCTAssertNoThrow(try store.save([first, second]))
        second.localMountPath = fixture.paths.mount(first).appendingPathComponent("nested").path
        XCTAssertThrowsError(try store.save([first, second]))
    }

    func testPrepareAllowsOnlyEmptyDirectoryOrMissingLeafAndDoesNotModifyExistingPermissions() throws {
        let fixture = try makeFixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let id = UUID(), mount = fixture.root.appendingPathComponent("local")
        try fixture.paths.prepareMountDirectory(mount.path, id: id)
        XCTAssertTrue(FileManager.default.fileExists(atPath: mount.path))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: mount.path)
        try fixture.paths.prepareMountDirectory(mount.path, id: id)
        let attributes = try FileManager.default.attributesOfItem(atPath: mount.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o755)
        let file = mount.appendingPathComponent("keep.txt")
        let contents = Data("never cover this".utf8)
        try contents.write(to: file)
        XCTAssertThrowsError(try fixture.paths.prepareMountDirectory(mount.path, id: id))
        XCTAssertThrowsError(try fixture.paths.prepareMountDirectory(file.path, id: id))
        XCTAssertEqual(try Data(contentsOf: file), contents)
        XCTAssertThrowsError(try fixture.paths.prepareMountDirectory(fixture.root.appendingPathComponent("missing/leaf").path, id: id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("missing").path))
    }

    func testSymlinksIncludingDanglingLeafAndParentAreRejected() throws {
        let fixture = try makeFixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let real = fixture.root.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: real, withIntermediateDirectories: false)
        let link = fixture.root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let dangling = fixture.root.appendingPathComponent("dangling")
        try FileManager.default.createSymbolicLink(at: dangling, withDestinationURL: fixture.root.appendingPathComponent("absent"))
        for path in [link.path, link.appendingPathComponent("child").path, dangling.path] {
            XCTAssertThrowsError(try fixture.paths.prepareMountDirectory(path, id: UUID()), path)
            let profile = ConnectionProfile(name: "Custom", endpoint: "https://example.invalid", localMountPath: path)
            XCTAssertThrowsError(try ProfileStore(paths: fixture.paths).save([profile]), path)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: real.path), [])
    }

    func testSensitiveLocationsCannotBecomeMountPoints() throws {
        let fixture = try makeFixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        for url in [fixture.paths.root, fixture.paths.root.appendingPathComponent("Cache/test"), fixture.paths.mounts,
                    FileManager.default.homeDirectoryForCurrentUser, URL(fileURLWithPath: "/")] {
            XCTAssertThrowsError(try fixture.paths.prepareMountDirectory(url.path, id: UUID()), url.path)
        }
    }

    func testCustomSessionRequiresMatchingSavedProfileAndIntegrationStillRequiresLiveMount() async throws {
        let fixture = try makeFixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let custom = fixture.root.appendingPathComponent("custom")
        let profile = ConnectionProfile(name: "Custom", endpoint: "https://example.invalid", mountName: "Visible volume", localMountPath: custom.path)
        let record = session(profile, paths: fixture.paths, mountPath: custom.path)
        try protectedAtomicWrite(JSONEncoder().encode(record), to: fixture.paths.session(profile.id))
        let reader = FileSessionReader(paths: fixture.paths)
        XCTAssertThrowsError(try reader.read(profile.id))
        // Write the authorized profile independently so a deliberately forged
        // session cannot influence ProfileStore validation in this test.
        try protectedAtomicWrite(JSONEncoder().encode([profile]), to: fixture.paths.profiles)
        XCTAssertEqual(try reader.read(profile.id).mountPath, custom.path)
        XCTAssertFalse(fixture.paths.validSessionMountPath(custom.path + "/other", id: profile.id))
        XCTAssertFalse(fixture.paths.validSessionMountPath(custom.path, id: UUID()))
        let watchMounts = try await LocalIntegrationWatchProvider(paths: fixture.paths).mounts()
        XCTAssertEqual(watchMounts, []) // valid journal alone never publishes a root
        let response = await FileIntegration(paths: fixture.paths).handle(Data("{\"request\":\"list\"}".utf8))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: response) as? [String: Any])
        XCTAssertEqual((object["result"] as? [Any])?.count, 0)
    }

    func testOldJournalRetainsUUIDPathAndAliasAcrossRenameAndConfigurationEditRequiresEject() throws {
        let fixture = try makeFixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let profile = ConnectionProfile(name: "Original", endpoint: "https://example.invalid")
        let store = ProfileStore(paths: fixture.paths)
        try store.save([profile])
        let oldPath = fixture.paths.mounts.appendingPathComponent("Original-" + profile.id.uuidString.prefix(6)).path
        var record = session(profile, paths: fixture.paths, mountPath: oldPath)
        record.exportName = nil
        let journal = try JSONEncoder().encode(record)
        try protectedAtomicWrite(journal, to: fixture.paths.session(profile.id))
        var changed = profile; changed.name = "Changed"; changed.mountName = "New volume"
        XCTAssertEqual(try fixture.paths.sessionMountPath(profile.id), oldPath)
        XCTAssertEqual(NFSExportName.forSession(previous: record, profile: changed, mountPath: oldPath), "Original")
        XCTAssertThrowsError(try store.save([changed]))
        XCTAssertEqual(try Data(contentsOf: fixture.paths.session(profile.id)), journal)
        try FileManager.default.removeItem(at: fixture.paths.session(profile.id))
        try store.save([changed])
        XCTAssertEqual(fixture.paths.mount(try XCTUnwrap(store.load().first)).lastPathComponent, "New volume")
    }

    func testOtherSessionReservesItsOriginalPathEvenAfterDisplayNameChanged() throws {
        let fixture = try makeFixture(); defer { try? FileManager.default.removeItem(at: fixture.root) }
        let profile = ConnectionProfile(name: "Renamed", endpoint: "https://example.invalid")
        let oldPath = fixture.paths.mounts.appendingPathComponent("Old volume").path
        try protectedAtomicWrite(JSONEncoder().encode(session(profile, paths: fixture.paths, mountPath: oldPath)), to: fixture.paths.session(profile.id))
        let second = ConnectionProfile(name: "Old volume", endpoint: "https://example.invalid")
        XCTAssertThrowsError(try ProfileStore(paths: fixture.paths).save([profile, second]))
        XCTAssertThrowsError(try fixture.paths.prepareMountDirectory(oldPath, id: second.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldPath))
    }

    private func makeFixture() throws -> (root: URL, paths: AppPaths) {
        let root = MountPathSafety.localURL(FileManager.default.temporaryDirectory.path).appendingPathComponent("HarborleafConfig-" + UUID().uuidString)
        let paths = AppPaths(root: root.appendingPathComponent("support"), mounts: root.appendingPathComponent("mounts"))
        try paths.prepare()
        return (root, paths)
    }

    private func session(_ profile: ConnectionProfile, paths: AppPaths, mountPath: String) -> OfflineEngineSession {
        OfflineEngineSession(id: profile.id, pid: getpid(), processBirth: "fixture", nfsPort: 12049,
            controlPort: 15577, token: String(repeating: "T", count: 44), mountPath: mountPath,
            binaryPath: "/fixture/service", identity: String(repeating: "b", count: 64), storePath: paths.offline(profile.id).path, readOnly: false)
    }
}
