import Foundation
import Network
import XCTest
@testable import HarborleafCore

final class MountEngineLifecycleTests: XCTestCase {
    func testCustomMountJournalRecoversAndDisconnectsWithoutMovingStore() async throws {
        let fixture = try await LifecycleFixture.make(customMount: true)
        defer { fixture.close() }
        let engine = fixture.engine()
        await engine.recover([fixture.profile])
        let recovered = await engine.snapshot(fixture.profile.id)
        XCTAssertEqual(recovered.mountPath, fixture.profile.localMountPath)
        XCTAssertTrue(fixture.record.owned)
        try await engine.disconnect(fixture.profile.id)
        XCTAssertFalse(fixture.record.owned)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.paths.session(fixture.profile.id).path))
        XCTAssertEqual(try Data(contentsOf: fixture.preservedStore), fixture.storeBytes)
        XCTAssertEqual(fixture.server.actions, ["flush", "shutdown"])
    }

    func testDisconnectWaitsForHTTPObservationAndCoalescesCallers() async throws {
        let fixture = try await LifecycleFixture.make()
        defer { fixture.close() }
        let engine = fixture.engine()
        await engine.recover([fixture.profile])
        let gate = fixture.server.holdNext("status")
        let observation = Task { await engine.snapshot(fixture.profile.id) }
        await fulfillment(of: [gate.received], timeout: 2)

        let finished = expectation(description: "disconnects must wait for status")
        finished.isInverted = true
        let first = Task {
            defer { finished.fulfill() }
            try await engine.disconnect(fixture.profile.id)
        }
        let second = Task { try await engine.disconnect(fixture.profile.id) }
        await fulfillment(of: [finished], timeout: 0.1)
        // Neither a new UI snapshot nor the monitor may start another request
        // while disconnect has reserved teardown behind the held observation.
        _ = await engine.snapshot(fixture.profile.id)
        XCTAssertEqual(fixture.server.statusCount, 2) // recovery + held snapshot
        XCTAssertTrue(fixture.record.owned)
        XCTAssertEqual(fixture.server.actions, [])
        gate.release()
        _ = await observation.value
        try await first.value
        try await second.value

        XCTAssertEqual(fixture.server.actions, ["flush", "shutdown"])
        XCTAssertFalse(fixture.record.owned)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.paths.session(fixture.profile.id).path))
        XCTAssertEqual(try Data(contentsOf: fixture.preservedStore), fixture.storeBytes)
        let snapshot = await engine.snapshot(fixture.profile.id)
        XCTAssertEqual(snapshot.phase, .disconnected)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.paths.session(fixture.profile.id).path))
    }

    func testDisconnectObservationWaitTimesOutWithoutTeardownAndCanRetry() async throws {
        let fixture = try await LifecycleFixture.make()
        defer { fixture.close() }
        let engine = fixture.engine()
        await engine.recover([fixture.profile])
        let gate = fixture.server.holdNext("status")
        let observation = Task { await engine.snapshot(fixture.profile.id) }
        await fulfillment(of: [gate.received], timeout: 2)
        let journal = try Data(contentsOf: fixture.paths.session(fixture.profile.id))
        let start = ProcessInfo.processInfo.systemUptime
        do {
            try await engine.disconnect(fixture.profile.id, timeout: 0.05)
            XCTFail("held observation must time out")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("状态请求结束超时"), "\(error)")
        }
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 1)
        XCTAssertEqual(fixture.server.actions, [])
        XCTAssertTrue(fixture.record.owned)
        XCTAssertEqual(try Data(contentsOf: fixture.paths.session(fixture.profile.id)), journal)
        gate.release()
        _ = await observation.value
        try await engine.disconnect(fixture.profile.id)
        XCTAssertEqual(fixture.server.actions, ["flush", "shutdown"])
    }

    func testCancellingSnapshotDoesNotPersistAConnectionFailure() async throws {
        let fixture = try await LifecycleFixture.make()
        defer { fixture.close() }
        let engine = fixture.engine()
        await engine.recover([fixture.profile])
        let journal = try Data(contentsOf: fixture.paths.session(fixture.profile.id))
        let gate = fixture.server.holdNext("status")
        let observation = Task { await engine.snapshot(fixture.profile.id) }
        await fulfillment(of: [gate.received], timeout: 2)
        observation.cancel()
        let result = await observation.value
        gate.release()
        XCTAssertEqual(result.phase, .mounted)
        XCTAssertEqual(try Data(contentsOf: fixture.paths.session(fixture.profile.id)), journal)
    }

    func testConflictRejectionPreservesTheConnectionJournal() async throws {
        let fixture = try await LifecycleFixture.make()
        defer { fixture.close() }
        let engine = fixture.engine()
        await engine.recover([fixture.profile])
        let journal = try Data(contentsOf: fixture.paths.session(fixture.profile.id))
        fixture.server.rejectNextAction("resolve", code: "folder_not_empty")
        do {
            try await engine.resolveConflict(fixture.profile.id, operationID: UUID(), resolution: "keepLocal")
            XCTFail("The service must reject a nonempty folder")
        } catch DeleteRemainderError.folderNotEmpty {}
        XCTAssertEqual(try Data(contentsOf: fixture.paths.session(fixture.profile.id)), journal)
        XCTAssertEqual(fixture.server.actions, ["resolve"])
    }

    func testKeepLocalCanCompleteAfterFiveSecondsWithoutRepeatingTheRequest() async throws {
        let fixture = try await LifecycleFixture.make()
        defer { fixture.close() }
        let engine = fixture.engine()
        await engine.recover([fixture.profile])
        let gate = fixture.server.holdNext("resolve")
        let resolve = Task {
            try await engine.resolveConflict(fixture.profile.id, operationID: UUID(), resolution: "keepLocal")
        }
        await fulfillment(of: [gate.received], timeout: 2)
        try await Task.sleep(nanoseconds: 5_500_000_000)
        gate.release()
        try await resolve.value
        XCTAssertEqual(fixture.server.actions, ["resolve"])
    }

    func testCancellingDisconnectCancelsSharedObservationWaitAndAllowsRetry() async throws {
        let fixture = try await LifecycleFixture.make()
        defer { fixture.close() }
        let engine = fixture.engine()
        await engine.recover([fixture.profile])
        let gate = fixture.server.holdNext("status")
        let observation = Task { await engine.snapshot(fixture.profile.id) }
        await fulfillment(of: [gate.received], timeout: 2)
        let journal = try Data(contentsOf: fixture.paths.session(fixture.profile.id))
        let finished = expectation(description: "disconnect is waiting")
        finished.isInverted = true
        let disconnect = Task {
            defer { finished.fulfill() }
            try await engine.disconnect(fixture.profile.id)
        }
        await fulfillment(of: [finished], timeout: 0.1)
        disconnect.cancel()
        do { try await disconnect.value; XCTFail("cancelled wait must throw") }
        catch { XCTAssertTrue(error is CancellationError, "\(error)") }
        XCTAssertEqual(fixture.server.actions, [])
        XCTAssertTrue(fixture.record.owned)
        XCTAssertEqual(try Data(contentsOf: fixture.paths.session(fixture.profile.id)), journal)
        gate.release()
        _ = await observation.value
        try await engine.disconnect(fixture.profile.id)
    }

    func testPinAndPauseWaitForObservationAndStillExcludeOtherMutations() async throws {
        for action in ["pin", "pause"] {
            let fixture = try await LifecycleFixture.make()
            defer { fixture.close() }
            let engine = fixture.engine()
            await engine.recover([fixture.profile])
            let gate = fixture.server.holdNext("status")
            let observation = Task { await engine.snapshot(fixture.profile.id) }
            await fulfillment(of: [gate.received], timeout: 2)
            let finished = expectation(description: "\(action) waits for status")
            finished.isInverted = true
            let mutation = Task {
                defer { finished.fulfill() }
                if action == "pin" { try await engine.pin(fixture.profile.id, path: "folder") }
                else { try await engine.pause(fixture.profile.id) }
            }
            await fulfillment(of: [finished], timeout: 0.1)
            do { try await engine.disconnect(fixture.profile.id); XCTFail("action owns mutation reservation") }
            catch { XCTAssertTrue(error.localizedDescription.contains("执行操作"), "\(error)") }
            XCTAssertEqual(fixture.server.actions, [])
            gate.release()
            _ = await observation.value
            try await mutation.value
            XCTAssertEqual(fixture.server.actions, [action])
            try await engine.disconnect(fixture.profile.id)
        }
    }

    func testDisconnectCannotOvertakeImportHTTPMutation() async throws {
        let fixture = try await LifecycleFixture.make()
        defer { fixture.close() }
        let engine = fixture.engine()
        await engine.recover([fixture.profile])
        let gate = fixture.server.holdNext("import")
        let upload = Task { try await engine.upload(fixture.profile.id, source: fixture.preservedStore) }
        await fulfillment(of: [gate.received], timeout: 2)
        let statusCount = fixture.server.statusCount
        _ = await engine.snapshot(fixture.profile.id)
        XCTAssertEqual(fixture.server.statusCount, statusCount)
        do { try await engine.disconnect(fixture.profile.id); XCTFail("import must retain exclusive ownership") }
        catch { XCTAssertTrue(error.localizedDescription.contains("执行操作"), "\(error)") }
        do { try await engine.pause(fixture.profile.id); XCTFail("pause cannot overtake import") }
        catch { XCTAssertTrue(error.localizedDescription.contains("执行操作"), "\(error)") }
        XCTAssertTrue(fixture.record.owned)
        XCTAssertEqual(fixture.server.actions, ["import"])
        gate.release()
        try await upload.value
        try await engine.disconnect(fixture.profile.id)
        XCTAssertEqual(fixture.server.actions, ["import", "flush", "shutdown"])
    }

    func testAutomaticMonitorObservationAlsoAllowsDisconnectToWait() async throws {
        let fixture = try await LifecycleFixture.make()
        defer { fixture.close() }
        let engine = fixture.engine(automaticMonitoring: true)
        await engine.recover([fixture.profile])
        let gate = fixture.server.holdNext("status")
        await fulfillment(of: [gate.received], timeout: 3)
        let finished = expectation(description: "monitor observation holds disconnect")
        finished.isInverted = true
        let disconnect = Task {
            defer { finished.fulfill() }
            try await engine.disconnect(fixture.profile.id)
        }
        await fulfillment(of: [finished], timeout: 0.1)
        XCTAssertEqual(fixture.server.actions, [])
        gate.release()
        try await disconnect.value
        XCTAssertEqual(fixture.server.actions, ["flush", "shutdown"])
        XCTAssertFalse(fixture.record.owned)
    }
}

/// Each test owns one sleep child and a separate authenticated HTTP listener.
/// No mount or remote connection is created. Only this child is terminated.
private final class LifecycleFixture {
    let profile: ConnectionProfile
    let paths: AppPaths
    let child: Process
    let record: OfflineEngineSession
    let server: LifecycleHTTPServer
    let cleanupRoot: URL
    let storeBytes = Data("offline data must survive teardown".utf8)
    var preservedStore: URL { paths.offline(profile.id).appendingPathComponent("preserved") }

    private init(profile: ConnectionProfile, paths: AppPaths, child: Process,
                 record: OfflineEngineSession, server: LifecycleHTTPServer, cleanupRoot: URL) {
        self.profile = profile; self.paths = paths; self.child = child
        self.record = record; self.server = server; self.cleanupRoot = cleanupRoot
    }

    static func make(customMount: Bool = false) async throws -> LifecycleFixture {
        var profile = ConnectionProfile(name: "Lifecycle fixture", endpoint: "https://example.invalid")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("HarborleafLifecycle-" + UUID().uuidString)
        let paths = AppPaths(root: customMount ? root.appendingPathComponent("support") : root, mounts: root.appendingPathComponent("mounts"))
        if customMount {
            profile.mountName = "Custom volume"
            profile.localMountPath = root.appendingPathComponent("custom-local").path
            try ProfileStore(paths: paths).save([profile])
            profile.localMountPath = paths.mount(profile).path
        }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["60"]
        try child.run()
        do {
            let token = String(repeating: "a", count: 44)
            let server = try LifecycleHTTPServer(id: profile.id, child: child, token: token)
            let port = try await server.start()
            let record = OfflineEngineSession(id: profile.id, pid: child.processIdentifier,
                processBirth: LegacyMountEngine.birth(child.processIdentifier), nfsPort: port == 12049 ? 12050 : 12049,
                controlPort: port, token: token, mountPath: paths.mount(profile).path,
                binaryPath: child.executableURL!.resolvingSymlinksInPath().path,
                identity: String(repeating: "b", count: 64), storePath: paths.offline(profile.id).path,
                readOnly: false, initialized: true, phase: .mounted)
            XCTAssertTrue(record.owned, "fixture must pass real PID, executable and process birth ownership checks")
            try protectedAtomicWrite(JSONEncoder().encode(record), to: paths.session(profile.id))
            let fixture = LifecycleFixture(profile: profile, paths: paths, child: child, record: record, server: server, cleanupRoot: root)
            try protectedAtomicWrite(fixture.storeBytes, to: fixture.preservedStore)
            return fixture
        } catch {
            if child.isRunning { child.terminate() }
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    func engine(automaticMonitoring: Bool = false) -> MountEngine {
        MountEngine(binaryURL: URL(fileURLWithPath: "/bin/false"), offlineBinaryURL: child.executableURL!,
                    paths: paths, automaticMonitoring: automaticMonitoring)
    }
    func close() {
        server.stop()
        // The sleep placeholder owns no fixture files. Foundation reaps it.
        // waitUntilExit can stall a cooperative worker even after the child exits.
        if child.isRunning { child.terminate() }
        try? FileManager.default.removeItem(at: cleanupRoot)
    }
}

/// HTTP/1.1 on an ephemeral IPv4 loopback port. A gate retains a response
/// continuation without blocking the listener queue or unrelated requests.
private final class LifecycleHTTPServer: @unchecked Sendable {
    struct Gate {
        let received: XCTestExpectation
        let release: () -> Void
    }
    private let queue = DispatchQueue(label: "Harborleaf.lifecycle-http")
    private let listener: NWListener
    private let id: UUID
    private let child: Process
    private let token: String
    private var connections: [NWConnection] = []
    private var pendingKey: String?
    private var received: XCTestExpectation?
    private var heldResponse: (() -> Void)?
    private var rejectedAction: (action: String, code: String)?
    private var observedActions: [String] = []
    private var observedStatusCount = 0
    var actions: [String] { queue.sync { observedActions } }
    var statusCount: Int { queue.sync { observedStatusCount } }

    init(id: UUID, child: Process, token: String) throws {
        self.id = id; self.child = child; self.token = token
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }
    func start() async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [self] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    continuation.resume(returning: listener.port!.rawValue)
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { connection.cancel(); return }
                self.connections.append(connection)
                connection.start(queue: self.queue)
                self.receive(connection, data: Data())
            }
            listener.start(queue: queue)
        }
    }
    func holdNext(_ key: String) -> Gate {
        let expectation = XCTestExpectation(description: "HTTP \(key) received and held")
        queue.sync { pendingKey = key; received = expectation }
        return Gate(received: expectation, release: { [self] in
            queue.sync {
                let response = heldResponse
                heldResponse = nil
                response?()
            }
        })
    }
    func stop() {
        queue.sync {
            heldResponse = nil
            connections.forEach { $0.cancel() }
            connections.removeAll()
            listener.cancel()
        }
    }
    func rejectNextAction(_ action: String, code: String) {
        queue.sync { rejectedAction = (action, code) }
    }
    private func receive(_ connection: NWConnection, data: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1_048_576) { [weak self] bytes, _, complete, error in
            guard let self else { return }
            var buffer = data
            if let bytes { buffer.append(bytes) }
            if let headerRange = buffer.range(of: Data("\r\n\r\n".utf8)),
               let header = String(data: buffer[..<headerRange.lowerBound], encoding: .utf8) {
                let lines = header.components(separatedBy: "\r\n")
                let length = lines.first { $0.lowercased().hasPrefix("content-length:") }
                    .flatMap { Int($0.split(separator: ":", maxSplits: 1)[1].trimmingCharacters(in: .whitespaces)) } ?? 0
                if buffer.count >= headerRange.upperBound + length {
                    self.handle(connection, header: header,
                                body: Data(buffer[headerRange.upperBound..<(headerRange.upperBound + length)]))
                    return
                }
            }
            if complete || error != nil { connection.cancel() }
            else { self.receive(connection, data: buffer) }
        }
    }
    private func handle(_ connection: NWConnection, header: String, body: Data) {
        guard header.components(separatedBy: "\r\n").contains(where: { $0.lowercased() == "authorization: bearer \(token)" }) else {
            respond(connection, object: ["error": "missing fixture authentication"], code: 401)
            return
        }
        let key: String
        let object: [String: Any]
        let requestLine = header.components(separatedBy: "\r\n").first?.split(separator: " ") ?? []
        if requestLine.count == 3, requestLine[0] == "GET",
           URLComponents(string: String(requestLine[1]))?.path == "/v1/status" {
            observedStatusCount += 1
            key = "status"
            object = ["version": 2, "pid": child.processIdentifier, "volumeID": id.uuidString,
                "online": false, "paused": false, "initialized": true, "identityBlocked": false,
                "bytesUsed": 0, "queued": 0, "uploading": 0, "errors": 0, "outOfSpace": false,
                "speed": 0, "bytesTransferred": 0, "pinTotal": 0, "pinReady": 0, "conflicts": 0,
                "conditionalWrites": true, "lastError": "", "transfers": [], "badges": [:]]
        } else if header.hasPrefix("POST /v1/action "),
                  let action = try? JSONDecoder().decode(OfflineAction.self, from: body) {
            key = action.action
            observedActions.append(key)
            if let rejection = rejectedAction, rejection.action == key {
                rejectedAction = nil
                respond(connection, object: ["code": rejection.code], code: 409)
                return
            }
            object = ["ok": true]
        } else {
            respond(connection, object: ["error": "unexpected fixture request"], code: 400)
            return
        }
        let response = { [self] in respond(connection, object: object, shutdown: key == "shutdown") }
        if key == pendingKey {
            pendingKey = nil
            heldResponse = response
            received?.fulfill()
            received = nil
        } else { response() }
    }
    private func respond(_ connection: NWConnection, object: [String: Any], code: Int = 200, shutdown: Bool = false) {
        let body = try! JSONSerialization.data(withJSONObject: object)
        var bytes = Data("HTTP/1.1 \(code) OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
        bytes.append(body)
        connection.send(content: bytes, completion: .contentProcessed { [child] _ in
            if shutdown, child.isRunning { child.terminate() }
            connection.cancel()
        })
    }
}
