import Foundation
import XCTest
@testable import HarborleafCore

private final class WatchEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [[String: Any]] = []
    func append(_ data: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        lock.lock(); defer { lock.unlock() }; values.append(object)
    }
    var all: [[String: Any]] { lock.lock(); defer { lock.unlock() }; return values }
}

private actor WatchProviderFixture: IntegrationWatchProviding {
    var calls: [(UUID, [String])] = []
    var continuations: [Int: AsyncThrowingStream<IntegrationWatchFrame, Error>.Continuation] = [:]
    let discovered: [IntegrationWatchMount]
    init(_ discovered: [IntegrationWatchMount]) { self.discovered = discovered }
    func mounts() async throws -> [IntegrationWatchMount] { discovered }
    func frames(mountID: UUID, paths: [String]) async throws -> AsyncThrowingStream<IntegrationWatchFrame, Error> {
        let index = calls.count; calls.append((mountID, paths))
        return AsyncThrowingStream { continuations[index] = $0 }
    }
    var count: Int { calls.count }
    func yield(_ frame: IntegrationWatchFrame, to index: Int) { continuations[index]?.yield(frame) }
    func finish(_ index: Int) { continuations[index]?.finish(throwing: FileIntegrationError.unavailable) }
}

final class IntegrationWatchTests: XCTestCase {
    private let flags = IntegrationWatchFlags(online: true, paused: false, initialized: true, identityBlocked: false,
        outOfSpace: false, queued: 0, uploading: 0, errors: 0, conflicts: 0)
    private func command(_ key: String, id: UUID, paths: [String]) throws -> Data {
        try JSONSerialization.data(withJSONObject: ["request": "watch", "subscription": key, "mountID": id.uuidString, "paths": paths])
    }
    private func mount() -> IntegrationWatchMount { .init(mountID: UUID(), root: "/fixture/mount", readOnly: false, generation: "1:2") }
    private func frame(_ mount: IntegrationWatchMount, revision: UInt64 = 1, reset: Bool = true,
                       badges: [String: String] = [:], removed: [String] = [], heartbeat: Bool = false) -> IntegrationWatchFrame {
        .init(mount: mount, revision: revision, reset: reset, heartbeat: heartbeat, badges: badges, removed: removed, flags: flags)
    }
    private func eventually(_ predicate: () async -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<200 { if await predicate() { return }; try? await Task.sleep(nanoseconds: 5_000_000) }
        XCTFail("timed out waiting for watch event", file: file, line: line)
    }

    func testCommandsStrictlyBoundKeysActionsPathsAndSubscriptions() throws {
        let id = UUID()
        XCTAssertNoThrow(try IntegrationWatchCommand.decode(command("s_1", id: id, paths: ["", "目录/quote \".txt"])))
        let invalid: [[String: Any]] = [
            ["request": "watch", "subscription": "s", "mountID": id.uuidString, "paths": []],
            ["request": "watch", "subscription": "s", "mountID": id.uuidString, "paths": ["../secret"]],
            ["request": "watch", "subscription": "s", "mountID": id.uuidString, "paths": ["a", "a"]],
            ["request": "watch", "subscription": "s", "mountID": id.uuidString, "paths": Array(0..<257).map(String.init)],
            ["request": "watch", "subscription": "s\n", "mountID": id.uuidString, "paths": ["a"]],
            ["request": "watch", "subscription": String(repeating: "x", count: 81), "mountID": id.uuidString, "paths": ["a"]],
            ["request": "watch", "subscription": "s", "mountID": "bad", "paths": ["a"]],
            ["request": "refresh", "token": "credential-sentinel"],
            ["request": "refresh", "paths": ["a"]], ["request": "unwatch", "subscription": "s", "mountID": id.uuidString],
            ["request": "action", "action": "delete"], ["request": "shutdown"]
        ]
        for value in invalid { XCTAssertThrowsError(try IntegrationWatchCommand.decode(JSONSerialization.data(withJSONObject: value))) }
        XCTAssertThrowsError(try IntegrationWatchCommand.decode(Data(repeating: 32, count: 65_537)))
        XCTAssertNoThrow(try IntegrationWatchCommand.decode(Data("{\"request\":\"unwatch\",\"subscription\":\"s\"}".utf8)))
        XCTAssertNoThrow(try IntegrationWatchCommand.decode(Data("{\"request\":\"close\"}".utf8)))
    }

    func testFramerHandlesSplitUnicodeMultipleLinesAndRejectsUnterminatedOverflow() throws {
        var framer = IntegrationWatchLines(limit: 8)
        let bytes = Data("中文\nx\n".utf8)
        XCTAssertTrue(try framer.append(bytes.prefix(2)).isEmpty)
        XCTAssertEqual(try framer.append(bytes.dropFirst(2)), [Data("中文".utf8), Data("x".utf8)])
        XCTAssertFalse(framer.hasPartialLine)
        XCTAssertTrue(try framer.append(Data(repeating: 65, count: 8)).isEmpty)
        XCTAssertTrue(framer.hasPartialLine)
        XCTAssertThrowsError(try framer.append(Data([65])))
        var empty = IntegrationWatchLines()
        XCTAssertThrowsError(try empty.append(Data([10])))
    }

    func testServiceFrameRejectsIdentityUnknownStatesAndUnrequestedPaths() throws {
        let mount = mount()
        var object: [String: Any] = ["version": 2, "pid": 123, "volumeID": mount.mountID.uuidString, "revision": 1, "reset": true,
            "badges": ["a": "ready"], "removed": [], "online": true, "paused": false, "initialized": true, "identityBlocked": false,
            "outOfSpace": false, "queued": 0, "uploading": 0, "errors": 0, "conflicts": 0,
            "token": "credential-sentinel", "lastError": "private-server-sentinel"]
        func decode() throws -> IntegrationWatchFrame {
            try LocalIntegrationWatchProvider.decodeFrame(JSONSerialization.data(withJSONObject: object), mount: mount, pid: 123, paths: ["a"])
        }
        XCTAssertEqual(try decode().badges, ["a": "ready"])
        for (key, bad) in [("version", 1 as Any), ("pid", 124), ("volumeID", UUID().uuidString), ("revision", -1),
                           ("badges", ["outside": "ready"]), ("badges", ["a": "credential-sentinel"]),
                           ("removed", ["outside"]), ("removed", ["a"]), ("queued", -1)] {
            let old = object[key]; object[key] = bad
            XCTAssertThrowsError(try decode(), key)
            object[key] = old
        }
    }

    func testOneCoordinatorKeepsTwoMountsAndDoesNotRestartIdenticalSubscriptions() async throws {
        let first = mount(), second = mount(), events = WatchEvents()
        let fixture = WatchProviderFixture([first, second]), watch = IntegrationWatch(provider: fixture, output: { events.append($0) })
        await watch.refresh()
        _ = await watch.handle(try command("a", id: first.mountID, paths: ["one"]))
        _ = await watch.handle(try command("b", id: second.mountID, paths: ["two"]))
        await eventually { await fixture.count == 2 }
        _ = await watch.handle(try command("a", id: first.mountID, paths: ["one"]))
        try? await Task.sleep(nanoseconds: 20_000_000)
        let count = await fixture.count
        XCTAssertEqual(count, 2)
        let mounts = events.all.first?["mounts"] as? [[String: Any]]
        XCTAssertEqual(mounts?.count, 2)
        await watch.shutdown()
    }

    func testSnapshotDeltaRemovalAndHeartbeatNeverEchoUnchangedBadge() async throws {
        let mount = mount(), events = WatchEvents(), fixture = WatchProviderFixture([])
        let watch = IntegrationWatch(provider: fixture, output: { events.append($0) })
        _ = await watch.handle(try command("a", id: mount.mountID, paths: ["one", "two"]))
        await eventually { await fixture.count == 1 }
        await fixture.yield(frame(mount, badges: ["one": "ready", "two": "online"]), to: 0)
        await eventually { events.all.count == 1 }
        await fixture.yield(frame(mount, revision: 2, reset: false, badges: ["one": "pending"]), to: 0)
        await eventually { events.all.count == 2 }
        XCTAssertEqual(events.all[1]["badges"] as? [String: String], ["one": "pending"])
        await fixture.yield(frame(mount, revision: 3, reset: false, removed: ["one"]), to: 0)
        await eventually { events.all.count == 3 }
        XCTAssertEqual(events.all[2]["removed"] as? [String], ["one"])
        await fixture.yield(frame(mount, revision: 3, reset: false, heartbeat: true), to: 0)
        await eventually { events.all.count == 4 }
        XCTAssertEqual(events.all[3]["event"] as? String, "heartbeat")
        XCTAssertEqual(events.all[3]["badges"] as? [String: String], [:])
        await watch.shutdown()
    }

    func testReplaceAndUnwatchRejectLateCallbacksFromPreviousInterest() async throws {
        let mount = mount(), events = WatchEvents(), fixture = WatchProviderFixture([])
        let watch = IntegrationWatch(provider: fixture, output: { events.append($0) })
        _ = await watch.handle(try command("a", id: mount.mountID, paths: ["old"]))
        await eventually { await fixture.count == 1 }
        _ = await watch.handle(try command("a", id: mount.mountID, paths: ["new"]))
        await eventually { await fixture.count == 2 }
        await fixture.yield(frame(mount, badges: ["old": "ready"]), to: 0)
        await fixture.yield(frame(mount, badges: ["new": "pending"]), to: 1)
        await eventually { events.all.count == 1 }
        XCTAssertEqual(events.all.first?["badges"] as? [String: String], ["new": "pending"])
        _ = await watch.handle(Data("{\"request\":\"unwatch\",\"subscription\":\"a\"}".utf8))
        await fixture.yield(frame(mount, badges: ["new": "ready"]), to: 1)
        try? await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertEqual(events.all.count, 1)
        await watch.shutdown()
    }

    func testDisconnectImmediatelyInvalidatesCachedSuccess() async throws {
        let mount = mount(), events = WatchEvents(), fixture = WatchProviderFixture([])
        let watch = IntegrationWatch(provider: fixture, output: { events.append($0) })
        _ = await watch.handle(try command("a", id: mount.mountID, paths: ["one"]))
        await eventually { await fixture.count == 1 }
        await fixture.yield(frame(mount, badges: ["one": "ready"]), to: 0)
        await eventually { events.all.count == 1 }
        await fixture.finish(0)
        await eventually { events.all.count == 2 }
        XCTAssertEqual(events.all.last?["event"] as? String, "unavailable")
        await watch.shutdown()
    }

    func testGenerationChangeRequiresFullResetAndNeverCarriesOldSuccess() async throws {
        let first = mount(), events = WatchEvents(), fixture = WatchProviderFixture([])
        let next = IntegrationWatchMount(mountID: first.mountID, root: first.root, readOnly: false, generation: "new")
        let watch = IntegrationWatch(provider: fixture, output: { events.append($0) })
        _ = await watch.handle(try command("a", id: first.mountID, paths: ["one", "two"]))
        await eventually { await fixture.count == 1 }
        await fixture.yield(frame(first, badges: ["one": "ready"]), to: 0)
        await eventually { events.all.count == 1 }
        await fixture.yield(frame(next, reset: true, badges: ["two": "online"]), to: 0)
        await eventually { events.all.count == 2 }
        XCTAssertEqual(events.all[1]["event"] as? String, "snapshot")
        XCTAssertEqual(events.all[1]["badges"] as? [String: String], ["two": "online"])
        XCTAssertEqual(events.all[1]["removed"] as? [String], ["one"])
        await watch.shutdown()
    }

    func testInvalidInputReturnsOnlyFixedErrorAndCloseEndsSession() async {
        let events = WatchEvents(), fixture = WatchProviderFixture([])
        let watch = IntegrationWatch(provider: fixture, output: { events.append($0) })
        _ = await watch.handle(Data("{\"request\":\"credential-sentinel\",\"token\":\"secret\"}".utf8))
        XCTAssertEqual(events.all.count, 1)
        XCTAssertEqual(events.all.first?["code"] as? String, "invalidRequest")
        XCTAssertEqual(Set(events.all[0].keys), ["version", "event", "code"])
        let keepGoing = await watch.handle(Data("{\"request\":\"close\"}".utf8))
        XCTAssertFalse(keepGoing)
    }
}
