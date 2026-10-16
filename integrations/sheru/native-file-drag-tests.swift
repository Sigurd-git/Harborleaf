import AppKit
import ObjectiveC
import Darwin

// Build with -module-name Sheru, just like favorites-drag-tests.
private struct DragProvider { let id: String }
struct RemoteNode {
    fileprivate let provider: DragProvider
    let path: String
    let isDirectory: Bool
}
private final class TestResolver: NativePathResolving {
    let mount: NativeMount
    var generation: String?
    var list: [NativeMount]
    var statusValue: NativeOpenStatus
    var validated: [String] = []
    var calls = 0
    var offMain = true
    var failPath: String?
    var validateReal = true
    init(_ mount: NativeMount, _ generation: String) {
        self.mount = mount; self.generation = generation; list = [mount]
        statusValue = NativeOpenStatus(mountID: mount.mountID, root: mount.root, online: false,
                                      initialized: true, identityBlocked: false, badges: [:])
    }
    func generations() -> [String: String] { generation.map { [mount.root: $0] } ?? [:] }
    func mounts() throws -> [NativeMount] { offMain = offMain && !Thread.isMainThread; calls += 1; return list }
    func status(_ mount: NativeMount) throws -> NativeOpenStatus { offMain = offMain && !Thread.isMainThread; calls += 1; return statusValue }
    func validate(_ item: NativeOpenItem) throws {
        offMain = offMain && !Thread.isMainThread; validated.append(item.path)
        if failPath == item.path { throw bridgeError("fixture invalid path") }
        if validateReal { try NativePathResolver().validate(item) }
    }
}
private final class TestMover: NativeFileDragMoving {
    let real = NativeFileDragMover()
    var moves = 0
    var offMain = true
    var failAt: Int?
    var afterMove: (() -> Void)?
    func preflight(_ plan: NativeFileDragPlan) throws { offMain = offMain && !Thread.isMainThread; try real.preflight(plan) }
    func move(_ source: NativeOpenItem, to target: NativeOpenItem) throws {
        offMain = offMain && !Thread.isMainThread
        if failAt == moves + 1 { throw bridgeError("fixture move failure") }
        try real.move(source, to: target); moves += 1; afterMove?()
    }
}
private final class OriginalWriter: NSObject, NSPasteboardWriting {
    func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] { [NativeFavoritesDragTickets.type, .string, .fileURL, .URL] }
    func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        type == NativeFavoritesDragTickets.type ? "existing-favorites-token" : "existing-original-value"
    }
    func writingOptions(forType type: NSPasteboard.PasteboardType, pasteboard: NSPasteboard) -> NSPasteboard.WritingOptions { .promised }
}
private class HookBase: NSViewController {
    var originalCalls = 0
    @objc func outlineView(_ view: NSOutlineView, pasteboardWriterForItem item: AnyObject) -> AnyObject? { originalCalls += 1; return nil }
    @objc func outlineView(_ view: NSOutlineView, validateDrop info: AnyObject, proposedItem item: AnyObject?, proposedChildIndex index: Int) -> UInt { originalCalls += 1; return 17 }
    @objc func outlineView(_ view: NSOutlineView, acceptDrop info: AnyObject, item: AnyObject?, childIndex index: Int) -> Bool { originalCalls += 1; return true }
}
private final class HookChild: HookBase {}
private final class BadHook: NSObject {}

@main
struct NativeFileDragTests {
    static func main() throws {
        var checks = 0
        func check(_ value: @autoclosure () throws -> Bool, _ message: String) throws {
            guard try value() else { throw bridgeError("FAIL: " + message) }; checks += 1
        }
        func rejects(_ body: () throws -> Void, _ message: String) throws {
            do { try body() } catch { checks += 1; return }
            throw bridgeError("FAIL: " + message)
        }
        // Use an ephemeral repository fixture: /var and /tmp are symlinks,
        // while Foundation standardizes /private/tmp back to /tmp on this host.
        // Production requires both a canonical root and no symlink ancestors.
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let root = repository.appendingPathComponent(".test-work/cloudmount-file-drag-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var filesystem = statfs()
        try check(statfs(root.path, &filesystem) == 0, "local fixture fsid")
        let generation = "\(filesystem.f_fsid.val.0):\(filesystem.f_fsid.val.1)"
        let mount = NativeMount(mountID: UUID(), root: root.path, readOnly: false, state: "mounted")
        func item(_ path: String, directory: Bool = false, mount value: NativeMount? = nil, generation stamp: String? = nil) -> NativeOpenItem {
            NativeOpenItem(mount: value ?? mount, path: path, generation: stamp ?? generation, isDirectory: directory)
        }
        func plan(_ sources: [NativeOpenItem], _ destination: NativeOpenItem? = nil) -> NativeFileDragPlan {
            NativeFileDragPlan(sources: sources, destination: destination ?? item("Deep", directory: true))
        }
        let file = item("drag-proof.txt"), folder = item("folder", directory: true)
        try check(plan([file, folder]).valid, "file/folder same-connection plan accepted")
        try check(plan([file]).targets.map(\.path) == ["Deep/drag-proof.txt"], "target uses destination plus basename")
        try check(plan([item("parent/file")], item("", directory: true)).valid, "mount root destination accepted")
        let other = NativeMount(mountID: UUID(), root: root.path + "-other", readOnly: false, state: "mounted")
        let readonly = NativeMount(mountID: mount.mountID, root: mount.root, readOnly: true, state: "mounted")
        for invalid in [plan([]), plan([item("", directory: true)]), plan([file], item("Deep")),
                        plan([file], item("Deep", directory: true, mount: other)), plan([file], item("Deep", directory: true, generation: "stale")),
                        plan([item("a", mount: readonly)], item("Deep", directory: true, mount: readonly)),
                        plan([folder], folder), plan([folder], item("folder/child", directory: true)),
                        plan([file], item("", directory: true)), plan([folder, item("folder/child")]),
                        plan([item("a/name"), item("b/name")]), plan([file, file]), plan([item("../escape")]),
                        plan([item("a\\b")]), plan([item("a\nb")]), plan([item(".cloudmount-secret")]),
                        plan([file], item("../Deep", directory: true)), plan(Array(repeating: file, count: 257))] {
            try check(!invalid.valid, "invalid plan rejected before any I/O")
        }
        try check(NativeFileDragPlan.operation(mask: [.generic, .move], option: false) == .move, "native move mask admitted")
        try check(NativeFileDragPlan.operation(mask: [.copy, .move], option: true) == .copy, "Option forces copy")
        try check(NativeFileDragPlan.operation(mask: [.copy], option: false) == .copy, "copy-only source accepted as copy")
        try check(NativeFileDragPlan.operation(mask: [.generic], option: false).isEmpty, "generic-only source rejected")

        let tickets = NativeFileDragTickets(), source = NSObject(), foreign = NSObject()
        guard let token = tickets.issue(file, source: source, now: 100), let directoryToken = tickets.issue(folder, source: source, now: 100) else { throw bridgeError("token issue failed") }
        func resolve(_ tokens: [String], source value: AnyObject? = source, now: TimeInterval = 101, stamp: String? = generation,
                     mounts: [NativeMount]? = nil) -> [NativeOpenItem]? {
            tickets.resolve(tokens, source: value, mounts: mounts ?? [mount], generations: stamp.map { [mount.root: $0] } ?? [:], now: now)
        }
        try check(resolve([token, directoryToken]) == [file, folder], "private file/folder tokens resolve source identity")
        try check(resolve([token], source: nil) == nil && resolve([token], source: foreign) == nil, "external and foreign source cannot replay")
        try check(resolve([UUID().uuidString]) == nil && resolve([file.url.path]) == nil, "unissued or absolute path payload rejected")
        try check(resolve([token, token]) == nil && resolve([]) == nil, "duplicate/empty token batch rejected")
        try check(resolve([token], now: 145) == nil && resolve([token], now: 99) == nil, "TTL and backwards clock rejected")
        try check(resolve([token], stamp: "stale") == nil && resolve([token], stamp: nil) == nil, "remount/unmount invalidates tickets")
        try check(resolve([token], mounts: []) == nil, "disconnected snapshots rejected")
        try check(tickets.issue(item("", directory: true), source: source, now: 101) == nil, "cannot issue root move")
        try check(tickets.issue(item("x", mount: readonly), source: source, now: 101) != nil, "readonly source may issue copy ticket")
        try check(tickets.issue(item("../escape"), source: source, now: 101) == nil, "cannot issue traversal ticket")
        tickets.consume([token]); try check(resolve([token]) == nil, "accepted token consumed once")
        tickets.clear(); try check(resolve([directoryToken]) == nil, "snapshot clear invalidates every ticket")
        var weakSource: NSObject? = NSObject()
        let weakToken = tickets.issue(file, source: weakSource!, now: 101)!
        weakSource = nil
        try check(resolve([weakToken]) == nil, "tickets do not retain dragging view")

        // Writer APIs can be exercised without writing to any pasteboard.
        let board = NSPasteboard(name: NSPasteboard.Name("CloudMountFileDragTest-" + UUID().uuidString))
        let privateWriter = NativeFileDragWriter(original: nil, token: "private")
        try check(privateWriter.writableTypes(for: board) == [NativeFileDragTickets.type], "remote writer exposes no fileURL or filesystem paths")
        try check(privateWriter.pasteboardPropertyList(forType: NativeFileDragTickets.type) as? String == "private", "only opaque token payload")
        let combined = NativeFileDragWriter(original: OriginalWriter(), token: "private")
        try check(combined.writableTypes(for: board) == [NativeFileDragTickets.type, NativeFavoritesDragTickets.type, .string], "preserve original and favorites types")
        try check(combined.pasteboardPropertyList(forType: NativeFavoritesDragTickets.type) as? String == "existing-favorites-token", "favorites token survives wrapping")
        try check(combined.pasteboardPropertyList(forType: .fileURL) == nil && combined.pasteboardPropertyList(forType: .URL) == nil, "no external fileURL even if original writer supplies one")
        try check(combined.writingOptions(forType: .string, pasteboard: board) == .promised && combined.writingOptions(forType: NativeFileDragTickets.type, pasteboard: board).isEmpty, "original writing options survive")
        let remote = RemoteNode(provider: DragProvider(id: "cloudmount/" + mount.mountID.uuidString), path: file.path, isDirectory: false)
        try check(String(reflecting: type(of: remote)) == "Sheru.RemoteNode", "real reflected remote type used")
        guard case .items(let captured) = NativePathCapture.capture([remote], mounts: [mount], roots: [mount.root], generations: [mount.root: generation]) else { throw bridgeError("remote capture failed") }
        try check(captured == [file], "remote source maps to original mount item without exporter")
        let snapshot = NativeFileDrag()
        snapshot.remember([mount], generations: [mount.mountID: generation])
        try check(snapshot.verifiedGenerations([mount.root: generation]) == [mount.root: generation], "same watch-event identity matches kernel")
        try check(snapshot.verifiedGenerations([mount.root: "remounted"]).isEmpty, "old mount snapshot never binds to new kernel generation")
        snapshot.remember([mount], generations: [:])
        try check(snapshot.verifiedGenerations([mount.root: generation]).isEmpty, "missing watch-event generation fails closed")
        snapshot.remember([mount], generations: [UUID(): generation])
        try check(snapshot.verifiedGenerations([mount.root: generation]).isEmpty, "generation must belong to mount UUID from same event")
        snapshot.remember([mount], generations: [mount.mountID: "event-new"])
        try check(snapshot.verifiedGenerations([mount.root: generation]).isEmpty, "old kernel cannot authorize newer event snapshot")
        try check(snapshot.verifiedGenerations([mount.root: "event-new"]) == [mount.root: "event-new"], "new authenticated event identity can authorize matching kernel")
        snapshot.remember([])
        try check(snapshot.verifiedGenerations([mount.root: "event-new"]).isEmpty, "disconnect invalidates event-bound identity")

        func create(_ name: String, contents: String = "proof") throws { try Data(contents.utf8).write(to: root.appendingPathComponent(name)) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Deep"), withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("folder/child"), withIntermediateDirectories: true)
        try create("drag-proof.txt"); try create("folder/child/keep.txt")
        func run(_ value: NativeFileDragPlan, configure: (TestResolver, TestMover) -> Void = { _, _ in }, current: @escaping () -> Bool = { true },
                 moved: Int, refreshed: Bool, error expected: String? = nil) throws {
            let resolver = TestResolver(mount, generation), mover = TestMover()
            var messages: [String] = [], events: [String] = [], done = false
            let pipeline = NativeFileDragPipeline(resolver: resolver, mover: mover) { messages.append($0) }
            pipeline.didFinish = { done = true }
            configure(resolver, mover)
            let accepted = pipeline.submit(value, isCurrent: current, refresh: {
                precondition(Thread.isMainThread); events.append("begin"); events.append("refresh")
            }, cancel: { events.append("cancel") })
            try check(accepted, "valid drop starts async job")
            try check(!pipeline.submit(value, isCurrent: { true }, refresh: {}, cancel: {}), "busy pipeline cannot enqueue duplicate move")
            let deadline = ProcessInfo.processInfo.systemUptime + 5
            while !done && ProcessInfo.processInfo.systemUptime < deadline { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.005)) }
            try check(done && !pipeline.busy, "async job finishes")
            try check(mover.moves == moved, "expected \(moved) real local moves, got \(mover.moves): \(messages)")
            try check(resolver.offMain && mover.offMain, "CLI validation/metadata/move all off main")
            try check(events == (refreshed ? ["begin", "refresh"] : ["cancel"]), "single guarded begin before refresh")
            if let expected { try check(messages.count == 1 && messages[0].contains(expected), "explicit failure count and reason") }
            else { try check(messages.isEmpty, "successful move has no error") }
        }
        try run(plan([file, folder]), moved: 2, refreshed: true)
        try check(!FileManager.default.fileExists(atPath: file.url.path) && !FileManager.default.fileExists(atPath: folder.url.path), "sources actually removed after local move")
        try check(try String(contentsOf: root.appendingPathComponent("Deep/drag-proof.txt"), encoding: .utf8) == "proof", "file bytes preserved")
        try check(FileManager.default.fileExists(atPath: root.appendingPathComponent("Deep/folder/child/keep.txt").path), "folder subtree preserved")
        try create("collision.txt", contents: "source"); try create("Deep/collision.txt", contents: "existing")
        try create("safe.txt")
        try run(plan([item("safe.txt"), item("collision.txt")]), moved: 0, refreshed: false, error: "同名")
        try check(try String(contentsOf: root.appendingPathComponent("Deep/collision.txt"), encoding: .utf8) == "existing", "collision never overwritten")
        try check(FileManager.default.fileExists(atPath: root.appendingPathComponent("safe.txt").path), "entire batch preflight before first mutation")
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("symlink").path, withDestinationPath: "safe.txt")
        try FileManager.default.createSymbolicLink(atPath: root.appendingPathComponent("dirlink").path, withDestinationPath: "Deep")
        try run(plan([item("symlink")]), moved: 0, refreshed: false, error: "符号链接")
        try run(plan([item("safe.txt")], item("dirlink", directory: true)), moved: 0, refreshed: false, error: "符号链接")
        try run(plan([item("safe.txt")]), configure: { resolver, _ in resolver.generation = "stale" }, moved: 0, refreshed: false, error: "重新挂载")
        try run(plan([item("safe.txt")]), configure: { resolver, _ in resolver.list = [] }, moved: 0, refreshed: false, error: "连接已变化")
        try run(plan([item("safe.txt")]), configure: { resolver, _ in
            resolver.statusValue = NativeOpenStatus(mountID: UUID(), root: mount.root, online: true, initialized: true, identityBlocked: false, badges: [:])
        }, moved: 0, refreshed: false, error: "身份或状态")
        try run(plan([item("safe.txt")]), configure: { resolver, _ in resolver.failPath = "safe.txt" }, moved: 0, refreshed: false, error: "invalid path")
        try create("partial1.txt"); try create("partial2.txt")
        try run(plan([item("partial1.txt"), item("partial2.txt")]), configure: { _, mover in mover.failAt = 2 }, moved: 1, refreshed: true, error: "1/2")
        try create("remount1.txt"); try create("remount2.txt")
        try run(plan([item("remount1.txt"), item("remount2.txt")]), configure: { resolver, mover in mover.afterMove = { resolver.generation = "changed" } }, moved: 1, refreshed: false, error: "1/2")
        try create("navigated.txt")
        try run(plan([item("navigated.txt")]), current: { false }, moved: 1, refreshed: false)

        // Install only on inert test classes: no real Sheru instance or window.
        let selector = NSSelectorFromString("outlineView:acceptDrop:item:childIndex:")
        let baseMethod = class_getInstanceMethod(HookBase.self, selector)!
        let baseIMP = method_getImplementation(baseMethod)
        try check(!NativeFileDrag.install(on: BadHook.self, prepare: { _ in nil }), "missing ABI rejects installation")
        try check(NativeFileDrag.install(on: HookChild.self, prepare: { _ in nil }), "list ABI verified and hooks installed")
        try check(method_getImplementation(baseMethod) == baseIMP, "inherited superclass implementation untouched")
        let childIMP = method_getImplementation(class_getInstanceMethod(HookChild.self, selector)!)
        try check(NativeFileDrag.install(on: HookChild.self, prepare: { _ in nil }), "hook installation idempotent")
        try check(method_getImplementation(class_getInstanceMethod(HookChild.self, selector)!) == childIMP, "no double wrapper")
        print("Native file drag: \(checks) checks passed (real temporary file moves; mock CLI/generation; no UI or remote access).")
    }
}
