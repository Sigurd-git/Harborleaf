import Foundation
import XCTest
@testable import HarborleafCore

final class HarborleafCoreTests: XCTestCase {
    func testProfileValidationAcceptsSafeWebDAVConfiguration() throws {
        var profile = ConnectionProfile(name: "Research", kind: .webdav, endpoint: "https://dav.example.org/root", username: "test-user")
        profile.remotePath = "/archive"

        XCTAssertNoThrow(try profile.validate())
    }

    func testProfileValidationRejectsCredentialsEmbeddedInURL() {
        let profiles = [
            ConnectionProfile(name: "Embedded user", kind: .webdav, endpoint: "https://alice@dav.example.org/"),
            ConnectionProfile(name: "Embedded password", kind: .webdav, endpoint: "https://alice:secret@dav.example.org/")
        ]

        for profile in profiles {
            XCTAssertThrowsError(try profile.validate(), profile.name)
        }
    }

    func testProfileValidationRejectsMismatchedSchemes() {
        let profiles = [
            ConnectionProfile(name: "Wrong WebDAV scheme", kind: .webdav, endpoint: "ftp://dav.example.org/"),
            ConnectionProfile(name: "Wrong FTP scheme", kind: .ftp, endpoint: "https://ftp.example.org"),
            ConnectionProfile(name: "Wrong SFTP scheme", kind: .sftp, endpoint: "ftp://ssh.example.org", username: "alice")
        ]

        for profile in profiles {
            XCTAssertThrowsError(try profile.validate(), profile.name)
        }
    }

    func testProfileValidationRejectsNewlinesInRemotePathAndCredentials() {
        var profile = ConnectionProfile(name: "Safe", endpoint: "https://dav.example.org", username: "alice")
        profile.remotePath = "/folder\nother"
        XCTAssertThrowsError(try profile.validate())

        profile.remotePath = "/folder"
        profile.username = "alice\nother"
        XCTAssertThrowsError(try profile.validate())
    }

    func testSFTPRequiresTrustAndAcceptsVerifiedKeyOrExistingKnownHostsFile() throws {
        var profile = ConnectionProfile(name: "SSH", kind: .sftp, endpoint: "sftp://ssh.example.org", username: "alice")
        XCTAssertThrowsError(try profile.validate())
        profile.hostKeys = "ssh-ed25519 AAAAverified"
        XCTAssertNoThrow(try profile.validate())
        profile.hostKeys = ""

        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let knownHosts = directory.appendingPathComponent("known_hosts")
        try Data("ssh-ed25519 AAAAexample".utf8).write(to: knownHosts)
        profile.knownHostsPath = knownHosts.path
        XCTAssertNoThrow(try profile.validate())
    }

    func testRemoteIdentitySurvivesProfileRename() {
        let id = UUID()
        let original = ConnectionProfile(id: id, name: "Old name", endpoint: "https://dav.example.org")
        let renamed = ConnectionProfile(id: id, name: "New name", endpoint: "https://dav.example.org")

        XCTAssertEqual(original.remoteName, renamed.remoteName)
        XCTAssertEqual(original.remote, renamed.remote)
        XCTAssertNotEqual(original.mountFolderName, renamed.mountFolderName)
    }

    func testWebDAVEnvironmentUsesRemoteScopedBackendOptions() throws {
        let profile = ConnectionProfile(name: "DAV", kind: .webdav, endpoint: "https://dav.example.org/base", username: "alice")
        let environment = try RemoteConfiguration.environment(profile: profile, obscuredPassword: "obscured-password", obscuredKeyPassphrase: "")
        let prefix = "RCLONE_CONFIG_\(profile.remoteName.uppercased())_"

        XCTAssertEqual(environment[prefix + "TYPE"], "webdav")
        XCTAssertEqual(environment[prefix + "URL"], "https://dav.example.org/base")
        XCTAssertEqual(environment[prefix + "USER"], "alice")
        XCTAssertEqual(environment[prefix + "PASS"], "obscured-password")
        XCTAssertEqual(environment[prefix + "VENDOR"], "other")
    }

    func testFTPEnvironmentIncludesHostPortTLSAndConcurrency() throws {
        let profile = ConnectionProfile(name: "FTP", kind: .ftp, endpoint: "ftp://ftp.example.org:2121", username: "alice", ftpTLS: true)
        let environment = try RemoteConfiguration.environment(profile: profile, obscuredPassword: "", obscuredKeyPassphrase: "")
        let prefix = "RCLONE_CONFIG_\(profile.remoteName.uppercased())_"

        XCTAssertEqual(environment[prefix + "TYPE"], "ftp")
        XCTAssertEqual(environment[prefix + "HOST"], "ftp.example.org")
        XCTAssertEqual(environment[prefix + "PORT"], "2121")
        XCTAssertEqual(environment[prefix + "EXPLICIT_TLS"], "true")
        XCTAssertEqual(environment[prefix + "CONCURRENCY"], "0")
        XCTAssertNil(environment[prefix + "PASS"])
    }

    func testSFTPEnvironmentIncludesTrustAndSSHOptions() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let knownHosts = directory.appendingPathComponent("known_hosts")
        let privateKey = directory.appendingPathComponent("id_ed25519")
        try Data("ssh-ed25519 AAAAknown".utf8).write(to: knownHosts)
        try Data("test-key".utf8).write(to: privateKey)
        let profile = ConnectionProfile(name: "SSH", kind: .sftp, endpoint: "sftp://ssh.example.org:2222", username: "alice", privateKeyPath: privateKey.path, knownHostsPath: knownHosts.path, hostKeys: "ssh-ed25519 AAAAverified")
        let environment = try RemoteConfiguration.environment(profile: profile, obscuredPassword: "", obscuredKeyPassphrase: "obscured-key-passphrase")
        let prefix = "RCLONE_CONFIG_\(profile.remoteName.uppercased())_"

        XCTAssertEqual(environment[prefix + "TYPE"], "sftp")
        XCTAssertEqual(environment[prefix + "HOST"], "ssh.example.org")
        XCTAssertEqual(environment[prefix + "PORT"], "2222")
        XCTAssertEqual(environment[prefix + "KNOWN_HOSTS_FILE"], knownHosts.path)
        XCTAssertNil(environment[prefix + "HOST_KEYS"])
        XCTAssertEqual(environment[prefix + "KEY_FILE"], privateKey.path)
        XCTAssertEqual(environment[prefix + "KEY_FILE_PASS"], "obscured-key-passphrase")
        XCTAssertEqual(environment[prefix + "DISABLE_HASHCHECK"], "true")
        XCTAssertEqual(environment[prefix + "CHUNK_SIZE"], "32Ki")
        XCTAssertEqual(environment[prefix + "CONNECTIONS"], "0")
        XCTAssertEqual(environment[prefix + "CONCURRENCY"], "64")
    }

    func testServeArgumentsKeepFullCacheLoopbackWritebackAndDiskCache() {
        let profile = ConnectionProfile(name: "DAV", endpoint: "https://dav.example.org")
        let paths = temporaryPaths()
        let arguments = RemoteConfiguration.serveArguments(profile: profile, paths: paths, nfsPort: 12049, rcPort: 15577)

        XCTAssertEqual(value(after: "--vfs-cache-mode", in: arguments), "full")
        XCTAssertEqual(value(after: "--vfs-write-back", in: arguments), "2s")
        XCTAssertEqual(value(after: "--nfs-cache-type", in: arguments), "disk")
        XCTAssertEqual(value(after: "--addr", in: arguments), "127.0.0.1:12049")
        XCTAssertEqual(value(after: "--rc-addr", in: arguments), "127.0.0.1:15577")
        XCTAssertTrue(arguments.contains(paths.cache(profile.id).path))
        XCTAssertFalse(arguments.contains("--read-only"))

        var readOnly = profile
        readOnly.readOnly = true
        XCTAssertTrue(RemoteConfiguration.serveArguments(profile: readOnly, paths: paths, nfsPort: 1, rcPort: 2).contains("--read-only"))
    }

    func testServeArgumentsReflectEachPerformanceMode() {
        let expected: [(PerformanceMode, String, String, String)] = [
            (.balanced, "4", "2", "4M"),
            (.throughput, "8", "4", "8M"),
            (.lowMemory, "2", "1", "2M")
        ]

        for (mode, transfers, streams, buffer) in expected {
            var profile = ConnectionProfile(name: mode.rawValue, endpoint: "https://dav.example.org")
            profile.performance = mode
            let arguments = RemoteConfiguration.serveArguments(profile: profile, paths: temporaryPaths(), nfsPort: 1, rcPort: 2)

            XCTAssertEqual(value(after: "--transfers", in: arguments), transfers, mode.rawValue)
            XCTAssertEqual(value(after: "--vfs-read-chunk-streams", in: arguments), streams, mode.rawValue)
            XCTAssertEqual(value(after: "--buffer-size", in: arguments), buffer, mode.rawValue)
        }
    }

    func testCacheInspectorFindsTopLevelDirtyMetadata() throws {
        let cache = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: cache) }
        try writeMetadata("{\"dirty\":true}", in: cache, named: "entry.json")

        XCTAssertTrue(try CacheInspector.hasPendingWrites(in: cache))
    }

    func testCacheInspectorFindsNestedDirtyMetadata() throws {
        let cache = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: cache) }
        try writeMetadata("{\"state\":{\"items\":[{\"Dirty\":true}]}}", in: cache, named: "nested.json")

        XCTAssertTrue(try CacheInspector.hasPendingWrites(in: cache))
    }

    func testCacheInspectorAllowsCleanMetadata() throws {
        let cache = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: cache) }
        try writeMetadata("{\"dirty\":false,\"size\":12}", in: cache, named: "clean.json")

        XCTAssertFalse(try CacheInspector.hasPendingWrites(in: cache))
    }

    func testCacheInspectorBlocksCorruptMetadata() throws {
        let cache = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: cache) }
        try writeMetadata("{broken json", in: cache, named: "corrupt.json")

        XCTAssertThrowsError(try CacheInspector.hasPendingWrites(in: cache))
    }

    func testCacheInspectorBlocksDataWithoutMetadata() throws {
        let cache = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: cache) }
        let data = cache.appendingPathComponent("vfs", isDirectory: true)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        try Data("pending contents".utf8).write(to: data.appendingPathComponent("cached-file"))

        XCTAssertTrue(try CacheInspector.hasPendingWrites(in: cache))
    }

    func testProfileStoreRoundTripsWithoutPersistingSecretsAndWritesPrivatePermissions() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let paths = AppPaths(root: directory.appendingPathComponent("support"), mounts: directory.appendingPathComponent("mounts"))
        let store = ProfileStore(paths: paths)
        let expected = [ConnectionProfile(name: "DAV", endpoint: "https://dav.example.org", username: "alice", remotePath: "/archive")]

        try store.save(expected)

        XCTAssertEqual(try store.load(), expected)
        let attributes = try FileManager.default.attributesOfItem(atPath: paths.profiles.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        let json = try String(contentsOf: paths.profiles, encoding: .utf8)

        XCTAssertFalse(json.localizedCaseInsensitiveContains("password"))
        XCTAssertFalse(json.localizedCaseInsensitiveContains("keyPassphrase"))
        XCTAssertFalse(json.localizedCaseInsensitiveContains("secret-value"))
    }

    func testProfileStoreRejectsDuplicateIDs() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let paths = AppPaths(root: directory.appendingPathComponent("support"), mounts: directory.appendingPathComponent("mounts"))
        let id = UUID()
        let duplicates = [
            ConnectionProfile(id: id, name: "First", endpoint: "https://one.example.org"),
            ConnectionProfile(id: id, name: "Second", endpoint: "https://two.example.org")
        ]
        try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
        try JSONEncoder().encode(duplicates).write(to: paths.profiles)

        XCTAssertThrowsError(try ProfileStore(paths: paths).load())
    }

    private func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("HarborleafCoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func temporaryPaths() -> AppPaths {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("HarborleafPaths-\(UUID().uuidString)", isDirectory: true)
        return AppPaths(root: root, mounts: root.appendingPathComponent("mounts", isDirectory: true))
    }

    private func writeMetadata(_ json: String, in cache: URL, named name: String) throws {
        let metadata = cache.appendingPathComponent("vfsMeta", isDirectory: true)
        try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: true)
        try Data(json.utf8).write(to: metadata.appendingPathComponent(name))
    }

    private func value(after flag: String, in arguments: [String]) -> String? {
        guard let index = arguments.firstIndex(of: flag), arguments.indices.contains(index + 1) else { return nil }
        return arguments[index + 1]
    }
}
