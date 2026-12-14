import Foundation
import CryptoKit
import Darwin
import XCTest
@testable import HarborleafCore

final class OfflineEngineTests: XCTestCase {
    func testOldProfileDecodesNilVersionAndNewProfileDefaultsToTwo() throws {
        let profile = ConnectionProfile(name: "DAV", endpoint: "https://dav.example.org")
        XCTAssertEqual(profile.engineVersion, 2)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(profile)) as? [String: Any])
        object.removeValue(forKey: "engineVersion")
        let old = try JSONDecoder().decode(ConnectionProfile.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(old.engineVersion)
        XCTAssertEqual(old.id, profile.id)
    }

    func testLegacyFingerprintIsByteCompatibleWithPreVersionJSON() throws {
        var profile = ConnectionProfile(id: UUID(uuidString: "18BEBEAA-22DD-4CF0-90B0-688F087F3089")!, name: "DAV",
            endpoint: "https://dav.example.org", username: "alice", remotePath: "/archive")
        profile.name = ""; profile.autoConnect = false; profile.performance = .balanced
        profile.cacheGiB = 20; profile.directoryCacheSeconds = 30
        // An independent pre-0.2 JSON fixture, without either optional field.
        let oldJSON: [String: Any] = ["id": profile.id.uuidString, "name": "", "kind": "webdav",
            "endpoint": "https://dav.example.org", "username": "alice", "remotePath": "/archive",
            "privateKeyPath": "", "knownHostsPath": "", "hostKeys": "", "ftpTLS": false,
            "readOnly": false, "autoConnect": false, "performance": "balanced", "cacheGiB": 20, "directoryCacheSeconds": 30]
        let expected = SHA256.hash(data: try JSONSerialization.data(withJSONObject: oldJSON, options: .sortedKeys)).map { String(format: "%02x", $0) }.joined()
        for version: Int? in [nil, 1, 2] {
            profile.engineVersion = version
            XCTAssertEqual(try LegacyMountEngine.fingerprint(profile), expected)
        }
    }

    func testLegacyJournalWithoutVersionStillDecodes() throws {
        let profile = ConnectionProfile(name: "DAV", endpoint: "https://dav.example.org")
        let record = try legacyRecord(profile, paths: temporaryPaths())
        let data = try JSONEncoder().encode(record)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(object["engineVersion"])
        XCTAssertNil(try JSONDecoder().decode(EngineSession.self, from: data).engineVersion)
    }

    func testOfflineJournalContainsNoRemoteCredentialsAndUsesPrivateStorage() throws {
        let paths = temporaryPaths(); defer { try? FileManager.default.removeItem(at: paths.root) }
        let profile = ConnectionProfile(name: "DAV", endpoint: "https://dav.example.org")
        let record = offlineRecord(profile, paths: paths)
        let secret = "sentinel-password-do-not-store"
        let configuration = OfflineServiceConfiguration(volumeID: profile.id, identity: record.identity, storePath: record.storePath,
            mountPath: record.mountPath, token: record.token, readOnly: false, cacheBytes: 1024,
            directoryTTLSeconds: 30, transfers: 4, remote: .init(kind: "webdav", name: profile.remoteName, root: "", options: ["pass": secret]))
        XCTAssertTrue(String(decoding: try JSONEncoder().encode(configuration), as: UTF8.self).contains(secret))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(configuration)) as? [String: Any])
        XCTAssertNil((object["remote"] as? [String: Any])?["sshIdentity"])
        let data = try JSONEncoder().encode(record)
        try protectedAtomicWrite(data, to: paths.session(profile.id))
        let json = String(decoding: data, as: UTF8.self)
        for forbidden in [secret, "options", "password", "keyPassphrase", "dav.example.org"] { XCTAssertFalse(json.contains(forbidden)) }
        XCTAssertEqual(try JSONDecoder().decode(OfflineEngineSession.self, from: data).storePath, paths.offline(profile.id).path)
        let attributes = try FileManager.default.attributesOfItem(atPath: paths.session(profile.id).path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testStatusAcceptsNullGoCollectionsAndOmittedTransferError() throws {
        let id = UUID()
        var object = statusObject(id: id)
        object["transfers"] = NSNull(); object["badges"] = NSNull()
        let empty = try JSONDecoder().decode(OfflineStatus.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertTrue(empty.snapshot(mountPath: "/fixture", phase: .mounted).transferItems.isEmpty)
        object["transfers"] = [["id": UUID().uuidString, "path": "a", "kind": "put", "state": "queued", "bytes": 0, "total": 10, "tries": 0]]
        let populated = try JSONDecoder().decode(OfflineStatus.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(populated.transfers?.first?.error, "")
    }

    func testSnapshotRoundTripPreservesOfflineStateAndLegacyQueue() throws {
        let queue = [UploadItem(name: "a", id: 7, size: 10, expiry: 0, tries: 1, delay: 0, uploading: false)]
        let value = MountSnapshot(phase: .mounted, queue: queue, online: false, paused: true, initialized: true,
            identityBlocked: true, pinTotal: 3, pinReady: 2, conflicts: 1, conditionalWrites: true,
            transferItems: [.init(id: UUID().uuidString, path: "a", kind: "put", state: "conflict")],
            badges: ["a": "conflict"], engineVersion: 2, migrationMessage: "等待基线")
        let decoded = try JSONDecoder().decode(MountSnapshot.self, from: JSONEncoder().encode(value))
        XCTAssertEqual(decoded.queue, queue); XCTAssertEqual(decoded.transferItems, value.transferItems)
        XCTAssertEqual(decoded.badges, value.badges); XCTAssertTrue(decoded.paused); XCTAssertTrue(decoded.identityBlocked)
        XCTAssertTrue(decoded.hasPendingWrites); XCTAssertEqual(decoded.migrationMessage, "等待基线")
    }

    func testStatusKeepsAutomaticVerificationSeparateFromUserAttention() throws {
        var object = statusObject(id: UUID())
        object["online"] = true
        object["errors"] = 1
        object["queued"] = 1
        object["verifying"] = 1
        object["needsAttention"] = 0
        object["missingPins"] = ["sample"]
        let status = try JSONDecoder().decode(OfflineStatus.self, from: JSONSerialization.data(withJSONObject: object))
        var snapshot = status.snapshot(mountPath: "/fixture", phase: .mounted)
        XCTAssertEqual(snapshot.actionableTransfers, 0)
        XCTAssertEqual(snapshot.statusTitle, "正在确认服务器结果")
        XCTAssertTrue(snapshot.hasPendingWrites)
        XCTAssertEqual(snapshot.missingPins, ["sample"])
        snapshot.identityBlocked = true
        snapshot.paused = true
        XCTAssertEqual(snapshot.statusTitle, "同步已暂停")
    }

    func testTransferPresentationLeavesPendingWriteProtectionAndRawErrorIntact() throws {
        var object = statusObject(id: UUID())
        object["online"] = true
        object["queued"] = 5
        object["errors"] = 3
        object["needsAttention"] = 2
        object["verifying"] = 1
        object["nextAttemptAt"] = Int64(1_797_000_000)
        object["lastError"] = "MOVE HTTP 405"
        object["transfers"] = [["id": UUID().uuidString, "path": ".DS_Store", "kind": "upload",
                                "state": "verify", "bytes": 0, "total": 10, "tries": 2]]
        object["badges"] = ["nested": "online", "nested/.DS_Store": "error",
                            "work.txt": "error", "conflicted.txt": "conflict"]
        var presentation: [String: Any] = ["queued": 0, "uploading": 0, "errors": 0, "retrying": 0,
                                           "verifying": 0, "needsAttention": 0, "transfers": []]
        presentation["badgeOverrides"] = ["nested/.DS_Store": "online"]
        object["transferPresentation"] = presentation
        let status = try JSONDecoder().decode(OfflineStatus.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(status.queued, 5)
        XCTAssertEqual(status.errors, 3)
        XCTAssertEqual(status.transfers?.first?.path, ".DS_Store")
        let snapshot = status.snapshot(mountPath: "/fixture", phase: .mounted)
        XCTAssertEqual(snapshot.queued + snapshot.uploading + snapshot.errors, 0)
        XCTAssertEqual(snapshot.actionableTransfers, 0)
        XCTAssertEqual(snapshot.statusTitle, MountPhase.mounted.title)
        XCTAssertTrue(snapshot.transferItems.isEmpty)
        XCTAssertNil(snapshot.nextAttemptAt)
        XCTAssertEqual(snapshot.lastError, "MOVE HTTP 405")
        XCTAssertTrue(snapshot.hasLocalChanges)
        XCTAssertTrue(snapshot.hasPendingWrites)
        let saved = try JSONDecoder().decode(MountSnapshot.self, from: JSONEncoder().encode(snapshot))
        XCTAssertTrue(saved.hasPendingWrites)
        XCTAssertEqual(status.badges?["nested/.DS_Store"], "error")
        XCTAssertEqual(snapshot.badges, ["nested": "online", "nested/.DS_Store": "online",
                                         "work.txt": "error", "conflicted.txt": "conflict"])
        presentation.removeValue(forKey: "badgeOverrides")
        object["transferPresentation"] = presentation
        let legacy = try JSONDecoder().decode(OfflineStatus.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(legacy.snapshot(mountPath: "/fixture", phase: .mounted).badges["nested/.DS_Store"], "error")
    }

    func testStartupDiagnosticUsesApprovedCodesAndCurrentLogSegment() throws {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: log) }
        let previous = Data("HARBORLEAF_STARTUP authentication\n".utf8)
        let current = Data("Private details ignored\n2026/11/19 HARBORLEAF_STARTUP host_trust\n".utf8)
        try (previous + current).write(to: log)
        XCTAssertEqual(ConnectionDiagnosis.readStartup(at: log, since: UInt64(previous.count)), .hostTrust)
        try (previous + Data("nothing recognized\n".utf8)).write(to: log)
        XCTAssertNil(ConnectionDiagnosis.readStartup(at: log, since: UInt64(previous.count)))
    }

    func testOwnedServiceAcceptsSystemTemporaryPathAlias() throws {
        let directory = URL(fileURLWithPath: "/private/tmp/harborleaf-owned-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appendingPathComponent("sleep")
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: executable)
        let process = Process()
        process.executableURL = executable
        process.arguments = ["10"]
        try process.run()
        defer {
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
        }
        let pid = process.processIdentifier
        let birth = LegacyMountEngine.birth(pid)
        let alias = String(executable.path.dropFirst("/private".count))
        XCTAssertTrue(LegacyMountEngine.owned(pid: pid, birth: birth, binaryPath: alias))
        XCTAssertFalse(LegacyMountEngine.owned(pid: pid, birth: birth, binaryPath: "/bin/sleep"))
    }

    func testOfflineIdentityIgnoresPresentationAndTuningButTracksTarget() async throws {
        var profile = ConnectionProfile(name: "DAV", endpoint: "https://dav.example.org", username: "alice")
        let before = try await MountEngine.offlineIdentity(profile)
        profile.name = "Renamed"; profile.autoConnect = true; profile.cacheGiB = 1
        profile.performance = .throughput; profile.directoryCacheSeconds = 500; profile.engineVersion = nil
        let renamed = try await MountEngine.offlineIdentity(profile)
        XCTAssertEqual(before, renamed)
        profile.username = "bob"
        let differentAccount = try await MountEngine.offlineIdentity(profile)
        XCTAssertNotEqual(before, differentAccount)
        profile.username = "alice"; profile.remotePath = "/another-root"
        let differentRoot = try await MountEngine.offlineIdentity(profile)
        XCTAssertNotEqual(before, differentRoot)
    }

    func testSSHIncludeEffectiveTargetChangesIdentityWithoutNetwork() async throws {
        let paths = temporaryPaths(); defer { try? FileManager.default.removeItem(at: paths.root) }
        try paths.prepare()
        let config = paths.root.appendingPathComponent("ssh-config"), included = paths.root.appendingPathComponent("included")
        try Data("Include \(included.path)\nHost fixture\n IdentityFile /fixture/private/key\n ControlPath /fixture/control\n".utf8).write(to: config)
        try Data("Host fixture\n HostName first.example.invalid\n User alice\n Port 2222\n ProxyJump none\n".utf8).write(to: included)
        var profile = ConnectionProfile(name: "SSH", kind: .sftp, remotePath: "/research", openSSH: .init(host: "fixture", configFile: config.path))
        let before = try await MountEngine.offlineIdentity(profile)
        XCTAssertEqual(before.count, 64); XCTAssertFalse(before.contains("fixture"))
        try Data("Host fixture\n HostName second.example.invalid\n User bob\n Port 2222\n ProxyJump none\n".utf8).write(to: included)
        let after = try await MountEngine.offlineIdentity(profile)
        XCTAssertNotEqual(before, after)
        profile.openSSH?.controlPath = "/fixture/different-master"
        let differentMaster = try await MountEngine.offlineIdentity(profile)
        XCTAssertNotEqual(after, differentMaster)
    }

    func testSSHIdentitySnapshotIsSharedByFingerprintAndServiceInput() async throws {
        let paths = temporaryPaths(); defer { try? FileManager.default.removeItem(at: paths.root) }
        try paths.prepare()
        let config = paths.root.appendingPathComponent("identity-config")
        let contents = """
        Host fixture
          HostName 127.0.0.1
          User harborleaf-test
          Port 2222
          IdentityFile /fixture/key-one
          IdentityFile /fixture/key-two
          ProxyJump none
          ControlPath /fixture/control
          IdentityAgent /fixture/agent
          CertificateFile /fixture/certificate-one
          CertificateFile /fixture/certificate-two
        """
        try Data(contents.utf8).write(to: config)
        let profile = ConnectionProfile(name: "Snapshot", kind: .sftp, remotePath: "/research",
            openSSH: .init(host: "fixture", configFile: config.path))
        let inputs = try await MountEngine.offlineIdentityInputs(profile)
        let sshIdentity = try XCTUnwrap(inputs.sshIdentity)
        XCTAssertEqual(sshIdentity["hostname"], "127.0.0.1")
        XCTAssertEqual(sshIdentity["user"], "harborleaf-test")
        XCTAssertEqual(sshIdentity["port"], "2222")
        XCTAssertEqual(sshIdentity["identityfile"], "/fixture/key-one\n/fixture/key-two")
        XCTAssertEqual(sshIdentity["certificatefile"], "/fixture/certificate-one\n/fixture/certificate-two")
        var expectedTarget = sshIdentity
        expectedTarget["kind"] = "sftp"; expectedTarget["root"] = "/research"; expectedTarget["readOnly"] = "false"
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        let expectedHash = SHA256.hash(data: try encoder.encode(expectedTarget)).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(inputs.fingerprint, expectedHash)

        // A later config rewrite cannot change the already captured service input.
        try Data(contents.replacingOccurrences(of: "Port 2222", with: "Port 2223").utf8).write(to: config)
        let remote = OfflineServiceConfiguration.Remote(kind: "sftp", name: profile.remoteName, root: profile.remotePath,
            options: ["ssh": profile.openSSH!.rcloneCommand], sshIdentity: inputs.sshIdentity)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(remote)) as? [String: Any])
        XCTAssertEqual(object["sshIdentity"] as? [String: String], sshIdentity)
        let changedHash = try await MountEngine.offlineIdentity(profile)
        XCTAssertNotEqual(inputs.fingerprint, changedHash)
        var record = offlineRecord(profile, paths: paths); record.identity = inputs.fingerprint
        let journal = String(decoding: try encoder.encode(record), as: UTF8.self)
        for forbidden in ["sshIdentity", "/fixture/key", "/fixture/agent", "/fixture/certificate", "harborleaf-test"] {
            XCTAssertFalse(journal.contains(forbidden))
        }
    }

    func testAdditionalSSHIdentityFieldsAndPrivateDiagnostics() async throws {
        let paths = temporaryPaths(); defer { try? FileManager.default.removeItem(at: paths.root) }
        try paths.prepare()
        let config = paths.root.appendingPathComponent("ssh-config")
        let contents = """
        Host fixture
          HostName 127.0.0.1
          User harborleaf-test
          Port 2222
          IdentityFile /fixture/key
          ProxyCommand /usr/bin/false proxy-one
          IdentityAgent /fixture/agent-one
          CertificateFile /fixture/certificate-one
        """
        try Data(contents.utf8).write(to: config)
        let profile = ConnectionProfile(name: "Identity", kind: .sftp, openSSH: .init(host: "fixture", configFile: config.path))
        let initial = try await MountEngine.offlineIdentityInputs(profile)
        for (key, old, new) in [("proxycommand", "proxy-one", "proxy-two"),
                                ("identityagent", "agent-one", "agent-two"),
                                ("certificatefile", "certificate-one", "certificate-two")] {
            try Data(contents.replacingOccurrences(of: old, with: new).utf8).write(to: config)
            let changed = try await MountEngine.offlineIdentityInputs(profile)
            XCTAssertNotEqual(initial.fingerprint, changed.fingerprint, key)
            XCTAssertNotEqual(initial.sshIdentity?[key], changed.sshIdentity?[key], key)
        }
        try Data("Host fixture\n PrivatePathSentinel /fixture/private-secret\n".utf8).write(to: config)
        do {
            _ = try await MountEngine.offlineIdentity(profile)
            XCTFail("Invalid config must fail without exposing raw ssh diagnostics")
        } catch {
            XCTAssertFalse(error.localizedDescription.contains("PrivatePathSentinel"))
            XCTAssertFalse(error.localizedDescription.contains("private-secret"))
            XCTAssertFalse(error.localizedDescription.contains(config.path))
        }
    }

    func testControlRequestsUseOnlyLoopbackBearerAndBoundedTimeout() throws {
        let control = OfflineControl(port: 15577, token: String(repeating: "a", count: 44), volumeID: UUID(), pid: 42)
        let request = try control.request("status")
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:15577/v1/status")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer " + String(repeating: "a", count: 44))
        XCTAssertLessThanOrEqual(request.timeoutInterval, 10)
        XCTAssertThrowsError(try control.request("../action"))
        XCTAssertThrowsError(try control.request("action", body: Data(repeating: 0, count: 1_048_577)))
        XCTAssertThrowsError(try OfflineControl(port: 15577, token: String(repeating: "a", count: 32) + "\r\nInjected: x", volumeID: UUID(), pid: 42).request("status"))
    }

    func testControlRejectsTraversalAndRequiresLocalImportSource() throws {
        for path in ["/absolute", "..", "a/../b", "./a", "a/./b", "a\\..\\b", "a\0b", "a\nb", "a//b", "a/"] {
            XCTAssertThrowsError(try OfflineAction(action: "pin", path: path).validate(), path)
        }
        for path in ["", "a", "a/文件名 with spaces"] { XCTAssertNoThrow(try OfflineAction(action: "pin", path: path).validate()) }
        XCTAssertThrowsError(try OfflineAction(action: "import", path: "", source: "relative/file").validate())
        XCTAssertThrowsError(try OfflineAction(action: "import", path: "", source: "/tmp/../private").validate())
        XCTAssertThrowsError(try OfflineAction(action: "resolve", operationID: "invalid", resolution: "local").validate())
    }

    func testControlAuthenticatesStatusBeforeSendingAction() async throws {
        let id = UUID(), token = String(repeating: "a", count: 44)
        let recorder = RequestRecorder()
        OfflineURLProtocol.install { request in
            recorder.append(request)
            if request.url?.path == "/v1/status" { return (200, try JSONSerialization.data(withJSONObject: self.statusObject(id: id))) }
            return (200, Data("{\"ok\":true}".utf8))
        }
        let session = mockSession(); defer { session.invalidateAndCancel(); OfflineURLProtocol.clear() }
        let control = OfflineControl(port: 15577, token: token, volumeID: id, pid: 42, session: session)
        try await control.action(OfflineAction(action: "pin", path: "folder/file"))
        let requests = recorder.requests
        XCTAssertEqual(requests.map { $0.url?.path }, ["/v1/status", "/v1/action"])
        XCTAssertEqual(requests.first?.url?.query, "desktop=1&transfers=0")
        XCTAssertTrue(requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer " + token })
        XCTAssertEqual(requests.last?.httpMethod, "POST")
    }

    func testStorageActionsCheckIdentityAndPreserveInheritedRules() async throws {
        let id = UUID(), recorder = RequestRecorder()
        let status = try JSONSerialization.data(withJSONObject: statusObject(id: id))
        let report = Data(#"{"ok":true,"storage":{"bytesUsed":100,"offlineBytes":40,"cacheBytes":10,"protectedBytes":3,"deletedBytes":20,"databaseFreeBytes":15,"databaseBytes":10,"snapshotBytes":2,"snapshotCount":1,"rootPinned":true,"pinRules":1,"exclusions":6,"identityBlocked":false,"databaseDeferred":"busy","releasedBytes":0}}"#.utf8)
        OfflineURLProtocol.install { request in
            recorder.append(request)
            return (200, request.url?.path == "/v1/status" ? status : report)
        }
        let session = mockSession(); defer { session.invalidateAndCancel(); OfflineURLProtocol.clear() }
        let control = OfflineControl(port: 15577, token: String(repeating: "a", count: 44), volumeID: id, pid: 42, session: session)
        for action in [StorageAction.report, .reclaim, .releaseCache] {
            let result = try await control.storage(action)
            XCTAssertTrue(result.rootPinned)
            XCTAssertEqual(result.exclusions, 6)
            XCTAssertEqual(result.reclaimable, 20)
            XCTAssertEqual(result.cacheBytes, 10)
        }
        let requests = recorder.requests
        XCTAssertEqual(requests.compactMap(\.url?.path), Array(repeating: ["/v1/status", "/v1/action"], count: 3).flatMap { $0 })
        XCTAssertEqual(requests.map(\.timeoutInterval), [5, 30, 5, 180, 5, 180])
        XCTAssertTrue(requests.filter { $0.httpMethod == "GET" }.allSatisfy { $0.url?.query == "desktop=1&transfers=0" })
        XCTAssertThrowsError(try OfflineAction(action: "releaseCache", path: "folder").validate())
    }

    func testStorageRejectsInvalidTotalsAndBlockedCleanup() async throws {
        let id = UUID(), recorder = RequestRecorder()
        var blocked = statusObject(id: id)
        blocked["identityBlocked"] = true
        let status = try JSONSerialization.data(withJSONObject: blocked)
        OfflineURLProtocol.install { request in
            recorder.append(request)
            return (200, status)
        }
        let session = mockSession(); defer { session.invalidateAndCancel(); OfflineURLProtocol.clear() }
        let control = OfflineControl(port: 15577, token: String(repeating: "a", count: 44), volumeID: id, pid: 42, session: session)
        do {
            _ = try await control.storage(.releaseCache)
            XCTFail("a blocked volume cannot release files")
        } catch { XCTAssertEqual(recorder.requests.compactMap(\.url?.path), ["/v1/status"]) }
        for amount in [-1, 1, Int64.max] {
            let data = Data(#"{"bytesUsed":10,"offlineBytes":10,"cacheBytes":\#(amount),"protectedBytes":0,"deletedBytes":0,"databaseFreeBytes":0,"databaseBytes":0,"snapshotBytes":0,"snapshotCount":0,"rootPinned":false,"pinRules":0,"exclusions":0,"identityBlocked":false,"releasedBytes":0}"#.utf8)
            let report = try JSONDecoder().decode(StorageReport.self, from: data)
            XCTAssertThrowsError(try report.validate())
        }
    }

    func testActionsWaitForDirectoryChecksAndLargeConflictCopies() async throws {
        let id = UUID(), recorder = RequestRecorder()
        let status = try JSONSerialization.data(withJSONObject: statusObject(id: id))
        OfflineURLProtocol.install { request in
            recorder.append(request)
            return (200, request.url?.path == "/v1/status" ? status : Data(#"{"ok":true}"#.utf8))
        }
        let session = mockSession(); defer { session.invalidateAndCancel(); OfflineURLProtocol.clear() }
        let control = OfflineControl(port: 15577, token: String(repeating: "a", count: 44), volumeID: id, pid: 42, session: session)
        let operationID = UUID().uuidString
        try await control.action(OfflineAction(action: "sync", path: "folder"))
        try await control.action(OfflineAction(action: "resolve", operationID: operationID, resolution: "keepLocal"))
        try await control.action(OfflineAction(action: "resolve", operationID: operationID, resolution: "keepRemote"))
        let timeouts = recorder.requests.map(\.timeoutInterval)
        XCTAssertEqual(timeouts, [5, 30, 5, 1800, 5, 5])
    }

    func testFullStatusAcceptsLargeResponseAndPresentationStaysScopedOnAnOlderHelper() async throws {
        let id = UUID(), recorder = RequestRecorder()
        var object = statusObject(id: id)
        object["online"] = true
        object["queued"] = 1
        object["verifying"] = 1
        object["transfers"] = [["id": UUID().uuidString, "path": "upload", "kind": "upload", "state": "verify",
                                "bytes": 17, "total": 17, "tries": 1]]
        let compact = try JSONSerialization.data(withJSONObject: object)
        var large = compact
        large.append(Data(repeating: 0x20, count: 16_777_217))
        let fullResponse = large
        OfflineURLProtocol.install { request in
            recorder.append(request)
            return (200, request.url?.query == nil ? fullResponse : compact)
        }
        let session = mockSession(); defer { session.invalidateAndCancel(); OfflineURLProtocol.clear() }
        let control = OfflineControl(port: 15577, token: String(repeating: "a", count: 44), volumeID: id, pid: 42, session: session)
        let full = try await control.status()
        XCTAssertEqual(full.volumeID, id)
        let presentation = try await control.presentationStatus()
        XCTAssertEqual(recorder.requests.map { $0.url?.query }, [nil, "mac=1&desktop=1&transfers=1"])
        let snapshot = presentation.snapshot(mountPath: "/fixture", phase: .mounted)
        XCTAssertTrue(snapshot.online)
        XCTAssertEqual(snapshot.verifying, 1)
        XCTAssertEqual(snapshot.transferItems.map(\.path), ["upload"])
    }

    func testMismatchedServiceIdentityNeverReceivesAction() async throws {
        for field in ["version", "pid", "volumeID"] {
            let id = UUID(), recorder = RequestRecorder()
            var status = statusObject(id: id)
            status[field] = field == "volumeID" ? UUID().uuidString : 99
            let data = try JSONSerialization.data(withJSONObject: status)
            OfflineURLProtocol.install { request in recorder.append(request); return (200, data) }
            let session = mockSession()
            let control = OfflineControl(port: 15577, token: String(repeating: "a", count: 44), volumeID: id, pid: 42, session: session)
            do { try await control.action(OfflineAction(action: "pause")); XCTFail("must reject \(field)") } catch { }
            XCTAssertEqual(recorder.requests.count, 1)
            XCTAssertEqual(recorder.requests.first?.url?.path, "/v1/status")
            session.invalidateAndCancel(); OfflineURLProtocol.clear()
        }
    }

    func testControlAuthenticationFailureKeepsActionUnsent() async throws {
        let recorder = RequestRecorder()
        OfflineURLProtocol.install { request in recorder.append(request); return (401, Data("{\"error\":\"unauthorized\"}".utf8)) }
        let session = mockSession(); defer { session.invalidateAndCancel(); OfflineURLProtocol.clear() }
        let control = OfflineControl(port: 15577, token: String(repeating: "a", count: 44), volumeID: UUID(), pid: 42, session: session)
        do { try await control.action(OfflineAction(action: "resume")); XCTFail("must reject authentication") }
        catch { XCTAssertTrue(error.localizedDescription.contains("unauthorized")) }
        XCTAssertEqual(recorder.requests.count, 1)
    }

    func testIdentityResumeHasTimeToProbeAndExplainsRemainingBlock() async throws {
        let id = UUID(), recorder = RequestRecorder()
        OfflineURLProtocol.install { request in
            recorder.append(request)
            if request.url?.path == "/v1/status" { return (200, try JSONSerialization.data(withJSONObject: self.statusObject(id: id))) }
            return (409, Data(#"{"code":"identity_changed","error":"private SSH diagnostic"}"#.utf8))
        }
        let session = mockSession(); defer { session.invalidateAndCancel(); OfflineURLProtocol.clear() }
        let control = OfflineControl(port: 15577, token: String(repeating: "a", count: 44), volumeID: id, pid: 42, session: session)
        do {
            try await control.action(OfflineAction(action: "resume"))
            XCTFail("identity block must be reported")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("核对并恢复同步"))
            XCTAssertFalse(error.localizedDescription.contains("private SSH"))
        }
        XCTAssertEqual(recorder.requests.last?.timeoutInterval, 30)
    }

    func testColdStartupFailureSurvivesSnapshotAndRecovery() async throws {
        let paths = temporaryPaths(); defer { try? FileManager.default.removeItem(at: paths.root) }
        try paths.prepare()
        let binary = paths.root.appendingPathComponent("startup-fixture")
        // A native child has a verifiable executable path and never contacts the remote.
        let source = """
            #include <stdio.h>
            #include <string.h>
            int main(void) {
                char configuration[8192];
                if (fgets(configuration, sizeof(configuration), stdin) &&
                    strstr(configuration, "directory-failure.example.invalid")) {
                    fputs("HARBORLEAF_STARTUP directory\\n", stderr);
                }
                fputs("private-fixture-detail\\n", stderr);
                return 1;
            }
            """
        let compile = try await ProcessRunner.run(executable: URL(fileURLWithPath: "/usr/bin/clang"),
            arguments: ["-x", "c", "-", "-o", binary.path], input: Data(source.utf8))
        XCTAssertEqual(compile.status, 0, compile.error)
        let legacyBinary = URL(fileURLWithPath: "/bin/false")
        let engine = MountEngine(binaryURL: legacyBinary, offlineBinaryURL: binary, paths: paths, automaticMonitoring: false)
        var profile = ConnectionProfile(name: "Fixture", endpoint: "https://directory-failure.example.invalid")
        for (endpoint, diagnosis) in [("https://directory-failure.example.invalid", ConnectionDiagnosis.directory),
                                      ("https://no-startup-marker.example.invalid", .serviceStart)] {
            profile.endpoint = endpoint
            do {
                try await engine.connect(profile, secret: .init())
                XCTFail("The fixture exits before initializing")
            } catch {
                XCTAssertEqual(error.localizedDescription, diagnosis.message)
            }
            let first = await engine.snapshot(profile.id)
            XCTAssertEqual(first.phase, .failed)
            XCTAssertEqual(first.message, diagnosis.message)
            let journal = try Data(contentsOf: paths.session(profile.id))
            let saved = try JSONDecoder().decode(OfflineEngineSession.self, from: journal)
            XCTAssertEqual(saved.startupDiagnosisCode, diagnosis.rawValue)
            XCTAssertFalse(String(decoding: journal, as: UTF8.self).contains("private-fixture-detail"))

            let restarted = MountEngine(binaryURL: legacyBinary, offlineBinaryURL: binary, paths: paths, automaticMonitoring: false)
            await restarted.recover([profile])
            let recovered = await restarted.snapshot(profile.id)
            XCTAssertEqual(recovered.phase, .failed)
            XCTAssertEqual(recovered.message, diagnosis.message)
        }
    }

    func testDeadOfflineRecoveryRetainsStablePortsAndCanReconnectWithoutLaunch() async throws {
        let paths = temporaryPaths(); defer { try? FileManager.default.removeItem(at: paths.root) }
        let profile = ConnectionProfile(name: "Fixture", endpoint: "https://example.invalid")
        var record = offlineRecord(profile, paths: paths)
        record.exportName = "Fixture"
        let data = try JSONEncoder().encode(record)
        try protectedAtomicWrite(data, to: paths.session(profile.id))
        let engine = MountEngine(binaryURL: URL(fileURLWithPath: "/bin/false"), offlineBinaryURL: URL(fileURLWithPath: "/bin/sleep"), paths: paths, automaticMonitoring: false)
        await engine.recover([profile])
        let hasSession = await engine.hasSession(profile.id), canReconnect = await engine.canReconnect(profile.id)
        XCTAssertTrue(hasSession); XCTAssertTrue(canReconnect)
        let snapshot = await engine.snapshot(profile.id)
        XCTAssertEqual(snapshot.engineVersion, 2); XCTAssertEqual(snapshot.phase, .failed)
        XCTAssertEqual(snapshot.message, "离线服务已退出或 PID 身份改变；存储和原端口已保留。")
        let saved = try JSONDecoder().decode(OfflineEngineSession.self, from: Data(contentsOf: paths.session(profile.id)))
        XCTAssertEqual(saved.nfsPort, record.nfsPort); XCTAssertEqual(saved.controlPort, record.controlPort)
        XCTAssertEqual(saved.storePath, record.storePath); XCTAssertEqual(saved.pid, 0)
        XCTAssertEqual(saved.exportName, "Fixture")
    }

    func testPreviouslyRunningOfflineSessionIgnoresStaleStartupDiagnosis() async throws {
        let paths = temporaryPaths(); defer { try? FileManager.default.removeItem(at: paths.root) }
        let profile = ConnectionProfile(name: "Fixture", endpoint: "https://example.invalid")
        for (initialized, everMounted) in [(true, false), (false, true)] {
            var record = offlineRecord(profile, paths: paths)
            record.initialized = initialized; record.everMounted = everMounted
            record.startupDiagnosisCode = ConnectionDiagnosis.directory.rawValue
            try protectedAtomicWrite(JSONEncoder().encode(record), to: paths.session(profile.id))
            let engine = MountEngine(binaryURL: URL(fileURLWithPath: "/bin/false"),
                offlineBinaryURL: URL(fileURLWithPath: "/bin/sleep"), paths: paths, automaticMonitoring: false)
            await engine.recover([profile])
            let snapshot = await engine.snapshot(profile.id)
            XCTAssertEqual(snapshot.phase, .failed)
            XCTAssertEqual(snapshot.message, "离线服务已退出或 PID 身份改变；存储和原端口已保留。")
        }
    }

    func testOfflineJournalCannotBeHandedToLegacyOnlyWrapper() async throws {
        let paths = temporaryPaths(); defer { try? FileManager.default.removeItem(at: paths.root) }
        let profile = ConnectionProfile(name: "Fixture", endpoint: "https://example.invalid")
        let data = try JSONEncoder().encode(offlineRecord(profile, paths: paths))
        try protectedAtomicWrite(data, to: paths.session(profile.id))
        let engine = MountEngine(binaryURL: URL(fileURLWithPath: "/bin/false"), paths: paths, automaticMonitoring: false)
        await engine.recover([profile])
        let canReconnect = await engine.canReconnect(profile.id)
        XCTAssertFalse(canReconnect)
        XCTAssertEqual(try Data(contentsOf: paths.session(profile.id)), data)
    }

    func testUnknownSessionVersionAndUnsafeStoreArePreserved() async throws {
        for corruptVersion in [false, true] {
            let paths = temporaryPaths(); defer { try? FileManager.default.removeItem(at: paths.root) }
            let profile = ConnectionProfile(name: "Fixture", endpoint: "https://example.invalid")
            var record = offlineRecord(profile, paths: paths)
            if corruptVersion { record.engineVersion = 99 } else { record.storePath = "/unrelated/store" }
            let data = try JSONEncoder().encode(record)
            try protectedAtomicWrite(data, to: paths.session(profile.id))
            let engine = MountEngine(binaryURL: URL(fileURLWithPath: "/bin/false"), offlineBinaryURL: URL(fileURLWithPath: "/bin/sleep"), paths: paths, automaticMonitoring: false)
            await engine.recover([profile])
            let canReconnect = await engine.canReconnect(profile.id)
            XCTAssertFalse(canReconnect)
            do { try await engine.disconnect(profile.id); XCTFail("must preserve invalid journal") } catch { }
            XCTAssertEqual(try Data(contentsOf: paths.session(profile.id)), data)
        }
    }

    func testLegacyOnlyRecoveryStillAcceptsVersionlessJournal() async throws {
        let paths = temporaryPaths(); defer { try? FileManager.default.removeItem(at: paths.root) }
        let profile = ConnectionProfile(name: "Fixture", endpoint: "https://example.invalid")
        let record = try legacyRecord(profile, paths: paths)
        try protectedAtomicWrite(JSONEncoder().encode(record), to: paths.session(profile.id))
        let engine = MountEngine(binaryURL: URL(fileURLWithPath: "/bin/false"), paths: paths, automaticMonitoring: false)
        await engine.recover([profile])
        let canReconnect = await engine.canReconnect(profile.id), hasSession = await engine.hasSession(profile.id)
        XCTAssertTrue(canReconnect); XCTAssertTrue(hasSession)
        let snapshot = await engine.snapshot(profile.id)
        XCTAssertEqual(snapshot.engineVersion, 1)
    }

    func testLegacyMigrationReleaseRequiresDeadCleanCacheAndNoJobs() async throws {
        for protection in ["clean", "dirty", "job"] {
            let paths = temporaryPaths(); defer { try? FileManager.default.removeItem(at: paths.root) }
            let profile = ConnectionProfile(name: "Fixture", endpoint: "https://example.invalid")
            var record = try legacyRecord(profile, paths: paths)
            if protection == "job" { record.jobs = [42] }
            let original = try JSONEncoder().encode(record)
            try protectedAtomicWrite(original, to: paths.session(profile.id))
            if protection == "dirty" {
                let metadata = paths.cache(profile.id).appendingPathComponent("vfsMeta/remote/file")
                try protectedAtomicWrite(Data("{\"Dirty\":true}".utf8), to: metadata)
            }
            let engine = LegacyMountEngine(binaryURL: URL(fileURLWithPath: "/bin/false"), paths: paths, automaticMonitoring: false)
            await engine.recover([profile])
            let before = try Data(contentsOf: paths.session(profile.id))
            if protection == "clean" {
                try await engine.releaseForMigration(profile.id)
                let hasSession = await engine.hasSession(profile.id)
                XCTAssertFalse(hasSession)
            } else {
                do { try await engine.releaseForMigration(profile.id); XCTFail("must preserve \(protection)") } catch { }
                let hasSession = await engine.hasSession(profile.id)
                XCTAssertTrue(hasSession)
            }
            XCTAssertEqual(try Data(contentsOf: paths.session(profile.id)), before)
        }
    }

    func testLiveOwnedLegacyServiceIsNeverReplacedOrStoppedByConnect() async throws {
        let paths = temporaryPaths(); defer { try? FileManager.default.removeItem(at: paths.root) }
        let profile = ConnectionProfile(name: "Fixture", endpoint: "https://example.invalid")
        let child = Process(); child.executableURL = URL(fileURLWithPath: "/bin/sleep"); child.arguments = ["20"]
        try child.run()
        defer { if child.isRunning { child.terminate() } }
        var record = try legacyRecord(profile, paths: paths)
        record.binaryPath = child.executableURL!.resolvingSymlinksInPath().path
        record.pid = child.processIdentifier; record.processBirth = LegacyMountEngine.birth(record.pid)
        XCTAssertTrue(LegacyMountEngine.owned(record))
        let original = try JSONEncoder().encode(record)
        try protectedAtomicWrite(original, to: paths.session(profile.id))
        let engine = MountEngine(binaryURL: child.executableURL!, offlineBinaryURL: URL(fileURLWithPath: "/fixture/nonexistent-service"), paths: paths, automaticMonitoring: false)
        do { try await engine.connect(profile, secret: .init()); XCTFail("must retain live service") } catch { }
        XCTAssertTrue(child.isRunning)
        XCTAssertEqual(try Data(contentsOf: paths.session(profile.id)), original)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.legacySession(profile.id).path))
        let snapshot = await engine.snapshot(profile.id)
        XCTAssertEqual(snapshot.engineVersion, 1); XCTAssertFalse(snapshot.migrationMessage.isEmpty)
    }

    func testFailedMigrationBeforeSpawnKeepsLegacyCacheAndOriginalMountPath() async throws {
        let paths = temporaryPaths(); defer { try? FileManager.default.removeItem(at: paths.root) }
        var profile = ConnectionProfile(name: "Original", endpoint: "https://example.invalid", engineVersion: nil)
        let record = try legacyRecord(profile, paths: paths)
        try protectedAtomicWrite(JSONEncoder().encode(record), to: paths.session(profile.id))
        let cached = paths.cache(profile.id).appendingPathComponent("vfs/remote/file")
        let metadata = paths.cache(profile.id).appendingPathComponent("vfsMeta/remote/file")
        let contents = Data("preserved clean cached bytes".utf8)
        try protectedAtomicWrite(contents, to: cached)
        try protectedAtomicWrite(Data("{\"Dirty\":false}".utf8), to: metadata)
        XCTAssertFalse(try CacheInspector.hasPendingWrites(in: paths.cache(profile.id)))
        profile.name = "Renamed"
        let engine = MountEngine(binaryURL: URL(fileURLWithPath: "/bin/false"), offlineBinaryURL: URL(fileURLWithPath: "/fixture/nonexistent-service"), paths: paths, automaticMonitoring: false)
        do { try await engine.connect(profile, secret: .init()); XCTFail("fixture cannot connect") } catch { }
        XCTAssertEqual(try Data(contentsOf: cached), contents)
        let backup = try JSONDecoder().decode(EngineSession.self, from: Data(contentsOf: paths.legacySession(profile.id)))
        XCTAssertEqual(backup.mountPath, record.mountPath); XCTAssertEqual(backup.id, profile.id)
        let snapshot = await engine.snapshot(profile.id)
        XCTAssertFalse(snapshot.migrationMessage.isEmpty); XCTAssertEqual(snapshot.engineVersion, 1)
    }

    func testExplicitLegacyFallbackIsOnlyAvailableBeforeInitializationAndMount() async throws {
        for initialized in [false, true] {
            let paths = temporaryPaths(); defer { try? FileManager.default.removeItem(at: paths.root) }
            let profile = ConnectionProfile(name: "Fixture", endpoint: "https://example.invalid", engineVersion: 1)
            var record = offlineRecord(profile, paths: paths); record.initialized = initialized
            let original = try JSONEncoder().encode(record)
            try protectedAtomicWrite(original, to: paths.session(profile.id))
            try protectedAtomicWrite(JSONEncoder().encode(try legacyRecord(profile, paths: paths)), to: paths.legacySession(profile.id))
            let stored = paths.offline(profile.id).appendingPathComponent("preserved-fixture")
            let bytes = Data("never remove offline storage on fallback".utf8)
            try protectedAtomicWrite(bytes, to: stored)
            let engine = MountEngine(binaryURL: URL(fileURLWithPath: "/bin/false"), offlineBinaryURL: URL(fileURLWithPath: "/bin/sleep"), paths: paths, automaticMonitoring: false)
            await engine.recover([profile])
            do { try await engine.connect(profile, secret: .init()); XCTFail("fixture cannot connect") } catch { }
            XCTAssertEqual(try Data(contentsOf: stored), bytes)
            let afterAttempt = try? Data(contentsOf: paths.session(profile.id))
            let snapshot = await engine.snapshot(profile.id)
            if initialized {
                XCTAssertEqual(snapshot.engineVersion, 2)
                XCTAssertEqual(afterAttempt, original)
            } else {
                XCTAssertEqual(snapshot.engineVersion, 1)
                XCTAssertFalse(snapshot.migrationMessage.isEmpty)
            }
        }
    }

    func testDisconnectDeadSessionPreservesStoreAndSuppressesAutomaticReconnect() async throws {
        let paths = temporaryPaths(); defer { try? FileManager.default.removeItem(at: paths.root) }
        let profile = ConnectionProfile(name: "Fixture", endpoint: "https://example.invalid")
        let record = offlineRecord(profile, paths: paths)
        try protectedAtomicWrite(JSONEncoder().encode(record), to: paths.session(profile.id))
        let stored = paths.offline(profile.id).appendingPathComponent("preserved-fixture")
        let bytes = Data("persistent offline data".utf8)
        try protectedAtomicWrite(bytes, to: stored)
        let engine = MountEngine(binaryURL: URL(fileURLWithPath: "/bin/false"), offlineBinaryURL: URL(fileURLWithPath: "/bin/sleep"), paths: paths, automaticMonitoring: false)
        await engine.recover([profile])
        try await engine.disconnect(profile.id)
        let canReconnect = await engine.canReconnect(profile.id), hasSession = await engine.hasSession(profile.id)
        XCTAssertFalse(canReconnect); XCTAssertFalse(hasSession)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.session(profile.id).path))
        XCTAssertEqual(try Data(contentsOf: stored), bytes)
        let snapshot = await engine.snapshot(profile.id)
        XCTAssertEqual(snapshot.phase, .disconnected); XCTAssertEqual(snapshot.engineVersion, 2)
    }

    private func statusObject(id: UUID) -> [String: Any] {
        ["version": 2, "pid": 42, "volumeID": id.uuidString, "online": false, "paused": false,
         "initialized": true, "identityBlocked": false, "bytesUsed": 0, "queued": 0, "uploading": 0,
         "errors": 0, "outOfSpace": false, "speed": 0, "bytesTransferred": 0, "pinTotal": 0,
         "pinReady": 0, "conflicts": 0, "conditionalWrites": true, "lastError": "", "transfers": [], "badges": [:]]
    }
    private func temporaryPaths() -> AppPaths {
        let temporary = FileManager.default.temporaryDirectory
        // enumerator returns /private/var paths, while URL.resolvingSymlinksInPath
        // deliberately shortens them to /var on macOS. Use the filesystem spelling
        // so the unchanged legacy orphan-cache check sees matching fixture paths.
        let resolved = realpath(temporary.path, nil)
        defer { if let resolved { free(resolved) } }
        let parent = resolved.map { URL(fileURLWithPath: String(cString: $0)) } ?? temporary
        let root = parent.appendingPathComponent("HarborleafOfflineTests-" + UUID().uuidString)
        return AppPaths(root: root, mounts: root.appendingPathComponent("mounts"))
    }
    private func offlineRecord(_ profile: ConnectionProfile, paths: AppPaths) -> OfflineEngineSession {
        OfflineEngineSession(id: profile.id, nfsPort: 12049, controlPort: 15577, token: String(repeating: "a", count: 44),
            mountPath: paths.mount(profile).path, binaryPath: URL(fileURLWithPath: "/bin/sleep").resolvingSymlinksInPath().path,
            identity: String(repeating: "b", count: 64), storePath: paths.offline(profile.id).path, readOnly: false, initialized: true)
    }
    private func legacyRecord(_ profile: ConnectionProfile, paths: AppPaths) throws -> EngineSession {
        EngineSession(id: profile.id, nfsPort: 12049, rcPort: 15577, rcToken: String(repeating: "a", count: 44),
            mountPath: paths.mount(profile).path, binaryPath: URL(fileURLWithPath: "/bin/false").resolvingSymlinksInPath().path,
            fingerprint: try LegacyMountEngine.fingerprint(profile), remote: profile.remote, readOnly: false)
    }
    private func mockSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [OfflineURLProtocol.self]
        return URLSession(configuration: configuration)
    }
}

private final class RequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [URLRequest] = []
    var requests: [URLRequest] { lock.lock(); defer { lock.unlock() }; return values }
    func append(_ request: URLRequest) { lock.lock(); defer { lock.unlock() }; values.append(request) }
}

private final class OfflineURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    private static var handler: ((URLRequest) throws -> (Int, Data))?
    static func install(_ value: @escaping (URLRequest) throws -> (Int, Data)) { lock.lock(); defer { lock.unlock() }; handler = value }
    static func clear() { lock.lock(); defer { lock.unlock() }; handler = nil }
    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == "127.0.0.1" }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.lock.lock(); let handler = Self.handler; Self.lock.unlock()
        do {
            guard let handler else { throw URLError(.badServerResponse) }
            let (code, data) = try handler(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() { }
}
