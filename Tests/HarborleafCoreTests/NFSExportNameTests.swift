import Foundation
import XCTest
@testable import HarborleafCore

final class NFSExportNameTests: XCTestCase {
    private let id = UUID(uuidString: "01234567-0000-0000-0000-000000000001")!

    func testFriendlyExportAndJournalRoundTripLeaveIdentityAndPathsUntouched() throws {
        let profile = ConnectionProfile(id: id, name: "Demo", endpoint: "https://example.invalid")
        var record = fixture(profile)
        let original = record
        record.exportName = NFSExportName.forSession(previous: nil, profile: profile, mountPath: record.mountPath)
        XCTAssertEqual(record.exportName, "Demo")
        XCTAssertEqual(NFSExportName.source(record.exportName), "127.0.0.1:/Demo")
        let decoded = try JSONDecoder().decode(OfflineEngineSession.self, from: JSONEncoder().encode(record))
        XCTAssertEqual(decoded.exportName, "Demo")
        XCTAssertEqual(decoded.mountPath, original.mountPath)
        XCTAssertEqual(decoded.storePath, original.storePath)
        XCTAssertEqual(decoded.id, original.id)
        XCTAssertEqual(decoded.identity, original.identity)
        XCTAssertEqual(decoded.nfsPort, original.nfsPort)
        XCTAssertEqual(decoded.controlPort, original.controlPort)
    }

    func testOldJournalDecodesAndRenameKeepsOriginalExport() throws {
        let oldProfile = ConnectionProfile(id: id, name: "Demo", endpoint: "https://example.invalid")
        let old = fixture(oldProfile)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any])
        object.removeValue(forKey: "exportName")
        let decoded = try JSONDecoder().decode(OfflineEngineSession.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(decoded.exportName)
        XCTAssertEqual(NFSExportName.source(decoded.exportName), "127.0.0.1:/")
        var renamed = oldProfile; renamed.name = "New name"
        XCTAssertEqual(NFSExportName.forSession(previous: decoded, profile: renamed, mountPath: decoded.mountPath), "Demo")
        var named = decoded; named.exportName = "Stable name"
        XCTAssertEqual(NFSExportName.forSession(previous: named, profile: renamed, mountPath: named.mountPath), "Stable name")
    }

    func testMountRecognitionRejectsOtherAliasesHostsAndFilesystemTypes() {
        XCTAssertTrue(NFSExportName.matches(source: "127.0.0.1:/Demo", filesystem: "nfs", exportName: "Demo"))
        XCTAssertTrue(NFSExportName.matches(source: "127.0.0.1:/", filesystem: "nfs", exportName: "Demo"))
        XCTAssertTrue(NFSExportName.matches(source: "127.0.0.1:/", filesystem: "nfs", exportName: nil))
        for source in ["127.0.0.1:/Other", "127.0.0.1:/Demo/child", "127.0.0.1:/Demo/", "localhost:/Demo", "10.0.0.1:/Demo"] {
            XCTAssertFalse(NFSExportName.matches(source: source, filesystem: "nfs", exportName: "Demo"), source)
        }
        XCTAssertFalse(NFSExportName.matches(source: "127.0.0.1:/Demo", filesystem: "nfs", exportName: nil))
        XCTAssertFalse(NFSExportName.matches(source: "127.0.0.1:/Demo", filesystem: "apfs", exportName: "Demo"))
    }

    func testServiceJSONCarriesPersistedAliasAndBoundedOfflineBudgets() throws {
        for (mode, budget, legacy, readAheadMiB) in [(PerformanceMode.balanced, 8, 4, 32), (.throughput, 16, 8, 64), (.lowMemory, 2, 2, 8)] {
            let profile = ConnectionProfile(id: id, name: "Demo", endpoint: "https://example.invalid", performance: mode)
            let record = fixture(profile)
            let config = OfflineServiceConfiguration(volumeID: id, identity: record.identity, storePath: record.storePath,
                mountPath: record.mountPath, token: record.token, readOnly: false, cacheBytes: 1024,
                directoryTTLSeconds: 30, transfers: profile.performance.offlineTransfers,
                remote: .init(kind: "webdav", name: profile.remoteName, root: "", options: [:]), exportName: "Demo",
                readAheadBytes: Int64(profile.performance.readAheadMiB) * 1024 * 1024)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(config)) as? [String: Any])
            XCTAssertEqual(object["exportName"] as? String, "Demo")
            XCTAssertEqual(object["mountPath"] as? String, record.mountPath)
            XCTAssertEqual(object["transfers"] as? Int, budget)
            XCTAssertEqual(object["readAheadBytes"] as? Int64, Int64(readAheadMiB) * 1024 * 1024)
            XCTAssertEqual(mode.transfers, legacy)
            var oldProfile = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(profile)) as? [String: Any])
            oldProfile.removeValue(forKey: "engineVersion")
            let decoded = try JSONDecoder().decode(ConnectionProfile.self, from: JSONSerialization.data(withJSONObject: oldProfile))
            XCTAssertEqual(decoded.performance.offlineTransfers, budget)
            XCTAssertEqual(decoded.performance.transfers, legacy)
            XCTAssertEqual(decoded.performance.readAheadMiB, readAheadMiB)
        }
    }

    func testServiceConfigurationDefaultsToLegacyReadAheadBehavior() throws {
        let profile = ConnectionProfile(id: id, name: "Demo", endpoint: "https://example.invalid")
        let record = fixture(profile)
        let config = OfflineServiceConfiguration(volumeID: id, identity: record.identity, storePath: record.storePath,
            mountPath: record.mountPath, token: record.token, readOnly: false, cacheBytes: 1024,
            directoryTTLSeconds: 30, transfers: 8,
            remote: .init(kind: "webdav", name: profile.remoteName, root: "", options: [:]))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(config)) as? [String: Any])
        XCTAssertEqual(object["readAheadBytes"] as? Int64, 0)
    }

    func testAliasSanitizationAndByteLimit() {
        XCTAssertEqual(NFSExportName.make("Demo"), "Demo")
        XCTAssertEqual(NFSExportName.make(" Shared / figures:2026 "), "Shared _ figures_2026")
        XCTAssertEqual(NFSExportName.make("   "), "Harborleaf")
        for name in ["Demo", "Shared figures", "实验室_2026", String(repeating: "a", count: 255)] {
            XCTAssertTrue(NFSExportName.isValid(name), name)
        }
        for name in ["", "/", "..", "a/b", "host:name", "a%20b", "a\0b", " a", "a ", "a\nb", String(repeating: "a", count: 256)] {
            XCTAssertFalse(NFSExportName.isValid(name), name)
        }
        XCTAssertLessThanOrEqual(NFSExportName.make(String(repeating: "界", count: 300)).utf8.count, 255)
    }

    private func fixture(_ profile: ConnectionProfile) -> OfflineEngineSession {
        OfflineEngineSession(id: profile.id, nfsPort: 12049, controlPort: 15577,
            token: String(repeating: "a", count: 44), mountPath: "/test/mounts/" + profile.mountFolderName,
            binaryPath: "/test/harborleaf-service", identity: String(repeating: "b", count: 64),
            storePath: "/test/store", readOnly: false)
    }
}
