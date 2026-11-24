import AppKit
import ObjectiveC
import Darwin

private struct Provider { let id: String }
private struct RemoteNode {
    let provider: Provider
    let path: String
    let isDirectory: Bool
}
private final class LocalNode {
    let localURL: URL
    let isDirectory: Bool
    init(_ url: URL, directory: Bool = false) { localURL = url; isDirectory = directory }
}
private final class OutlineFixture: NSViewController, NSOutlineViewDataSource, NSOutlineViewDelegate {
    var nodes: [LocalNode] = []
    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { item == nil ? nodes.count : 0 }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { nodes[index] }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { false }
}
private final class GridFixture: NSViewController, NSCollectionViewDelegate, NSCollectionViewDataSource {
    var nodes: [LocalNode] = []
    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { nodes.count }
    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        collectionView.makeItem(withIdentifier: NSUserInterfaceItemIdentifier("item"), for: indexPath)
    }
}
private final class GridItem: NSCollectionViewItem {
    override func loadView() { view = NSView(frame: NSRect(x: 0, y: 0, width: 80, height: 70)) }
}
// Offscreen collection views do not realize flow-layout items. A deterministic
// AppKit layout exercises the same public attributes without opening a window.
private final class FixtureLayout: NSCollectionViewLayout {
    override var collectionViewContentSize: NSSize { NSSize(width: 300, height: 200) }
    override func layoutAttributesForItem(at indexPath: IndexPath) -> NSCollectionViewLayoutAttributes? {
        let value = NSCollectionViewLayoutAttributes(forItemWith: indexPath)
        value.frame = NSRect(x: indexPath.item * 90, y: 0, width: 80, height: 70)
        return value
    }
    override func layoutAttributesForElements(in rect: NSRect) -> [NSCollectionViewLayoutAttributes] {
        (0..<2).compactMap { layoutAttributesForItem(at: IndexPath(item: $0, section: 0)) }.filter { $0.frame.intersects(rect) }
    }
}
private class HookBase: NSViewController {
    var calls = 0
    @objc func openSelection(_ sender: Any?) { calls += 1 }
}
private final class HookChild: HookBase {}

private final class MockResolver: NativeOpenResolving {
    var statusValue: NativeOpenStatus
    var identity: String? = "g1"
    var statusCalls = 0
    var fileCalls = 0
    var appCalls = 0
    var allBackground = true
    var failFile = false
    var failApplication = false
    var afterApplication: (() -> Void)?
    init(_ status: NativeOpenStatus) { statusValue = status }
    func generation(_ root: String) -> String? { allBackground = allBackground && !Thread.isMainThread; return identity }
    func status(_ item: NativeOpenItem) throws -> NativeOpenStatus {
        allBackground = allBackground && !Thread.isMainThread; statusCalls += 1
        return statusValue
    }
    func validateFile(_ item: NativeOpenItem) throws {
        allBackground = allBackground && !Thread.isMainThread; fileCalls += 1
        if failFile { throw bridgeError("不是普通文件") }
    }
    func application(for url: URL) throws -> URL {
        allBackground = allBackground && !Thread.isMainThread; appCalls += 1
        if failApplication { throw bridgeError("没有默认打开应用") }
        afterApplication?()
        return URL(fileURLWithPath: url.pathExtension.lowercased() == "ai" ? "/Applications/VectorCraft.app" : "/Applications/TextEdit.app")
    }
}
private final class MockLauncher: NativeOpenLaunching {
    var calls: [([URL], URL)] = []
    var completions: [(Error?) -> Void] = []
    var automatic = true
    var allBackground = true
    var failure: Error?
    var beforeCompletion: (() -> Void)?
    func open(_ urls: [URL], application: URL, completion: @escaping (Error?) -> Void) {
        allBackground = allBackground && !Thread.isMainThread
        calls.append((urls, application)); completions.append(completion)
        beforeCompletion?()
        if automatic { completion(failure) }
    }
}

@main
struct NativeOpenTests {
    static func main() throws {
        var checks = 0
        func check(_ condition: @autoclosure () -> Bool, _ message: String) throws {
            guard condition() else { throw bridgeError("FAIL: " + message) }; checks += 1
        }
        func wait(_ condition: () -> Bool) throws {
            let deadline = ProcessInfo.processInfo.systemUptime + 4
            while !condition(), ProcessInfo.processInfo.systemUptime < deadline {
                RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.005))
            }
            try check(condition(), "asynchronous worker finished within deadline")
        }
        let id = UUID()
        let mount = NativeMount(mountID: id, root: "/tmp/cloudmount-open-fixture", readOnly: true, state: "mounted")
        let item = NativeOpenItem(mount: mount, path: "目录 空格/figure #1.AI", generation: "g1")
        func status(online: Bool = false, badge: String = "ready", cached: [String: Bool]? = nil,
                    root: String? = nil, mountID: UUID? = nil, initialized: Bool = true, blocked: Bool = false) -> NativeOpenStatus {
            NativeOpenStatus(mountID: mountID ?? id, root: root ?? mount.root, online: online,
                             initialized: initialized, identityBlocked: blocked, badges: [item.path: badge], cached: cached)
        }
        func capture(_ nodes: [Any], generation: String? = "g1") -> NativeOpenCapture.Result {
            NativeOpenCapture.capture(nodes, mounts: [mount], generation: { _ in generation }, isRemote: { $0 is RemoteNode })
        }
        func isNative(_ value: NativeOpenCapture.Result) -> Bool { if case .native = value { return true }; return false }
        func isRejected(_ value: NativeOpenCapture.Result) -> Bool { if case .rejected = value { return true }; return false }
        let remote = RemoteNode(provider: Provider(id: "cloudmount/" + id.uuidString), path: item.path, isDirectory: false)
        let local = LocalNode(item.url)
        if case .files(let files) = capture([remote]) {
            try check(files == [item], "RemoteNode opens original mounted URL")
        } else { throw bridgeError("remote capture failed") }
        if case .files(let files) = capture([remote, local]) {
            try check(files == [item], "duplicate remote and local identities collapse")
        } else { throw bridgeError("local capture failed") }
        let aggregate = RemoteNode(provider: Provider(id: "cloudmount"), path: id.uuidString + "/" + item.path, isDirectory: false)
        if case .files(let files) = capture([aggregate]) { try check(files == [item], "aggregate provider uses UUID prefix") }
        else { throw bridgeError("aggregate capture failed") }
        let folder = RemoteNode(provider: remote.provider, path: "directory", isDirectory: true)
        try check(isNative(capture([folder])), "CloudMount directories retain native navigation")
        try check(isNative(capture([LocalNode(URL(fileURLWithPath: "/tmp/unrelated.txt"))])), "other files retain native behavior")
        try check(isNative(capture([RemoteNode(provider: Provider(id: "sftp"), path: "a", isDirectory: false)])), "other connectors retain native behavior")
        try check(isRejected(capture([folder, remote])), "files mixed with folders fail closed")
        try check(isRejected(capture([remote, LocalNode(URL(fileURLWithPath: "/tmp/unrelated.txt"))])), "mixed providers cannot fall back to export")
        try check(isRejected(capture([remote], generation: nil)), "unmounted CloudMount file consumed")
        try check(isRejected(capture(Array(repeating: remote, count: 257))), "bound selection before deduplication")
        for path in ["../x", "a/../b", "/etc/passwd", ".cloudmount-status.json", ".cloudmount-trash/a", "a//b", "a\0b"] {
            try check(isRejected(capture([RemoteNode(provider: remote.provider, path: path, isDirectory: false)])), "reject unsafe path \(path)")
        }
        try check(item.url.path == mount.root + "/" + item.path && item.url.isFileURL, "URL preserves unicode, spaces, # and original namespace")
        let staleNode = LocalNode(URL(fileURLWithPath: mount.root + "-old/a"))
        try check(NativeOpenCapture.owns(staleNode, roots: [mount.root + "-old"]), "old root is an ownership hint after relocation")

        let json = try JSONSerialization.data(withJSONObject: ["mountID": id.uuidString, "root": mount.root, "online": false,
            "initialized": true, "identityBlocked": false, "badges": [:], "cached": [item.path: true]])
        let decoded = try JSONDecoder().decode(NativeOpenStatus.self, from: json)
        try check(decoded.cached?[item.path] == true, "decode new complete cache evidence")
        func run(_ value: NativeOpenStatus, mutate: ((MockResolver, MockLauncher) -> Void)? = nil,
                 expectedLaunches: Int, errorContains: String? = nil) throws {
            let resolver = MockResolver(value), launcher = MockLauncher()
            var messages: [String] = [], finished = false
            let pipeline = NativeOpenPipeline(resolver: resolver, launcher: launcher) { messages.append($0) }
            pipeline.didFinish = { finished = true }
            mutate?(resolver, launcher)
            pipeline.submit([item]); pipeline.submit([item])
            try wait { finished }
            try check(launcher.calls.count == expectedLaunches, "launch count for \(value.badges[item.path] ?? "missing")")
            try check(resolver.allBackground && launcher.allBackground, "status, metadata, app query and launch run off main thread")
            if let errorContains { try check(messages.count == 1 && messages[0].contains(errorContains), "specific error: \(errorContains)") }
            else { try check(messages.isEmpty, "successful open has no error") }
            if expectedLaunches == 1 {
                try check(launcher.calls[0].0 == [item.url], "launcher receives persistent original URL only")
                try check(launcher.calls[0].1.path == "/Applications/VectorCraft.app", "AI routing uses explicit app")
                try check(resolver.fileCalls == 1 && resolver.appCalls == 1, "duplicate open does not repeat file checks or app queries")
            }
            pipeline.submit([item])
            try check(launcher.calls.count == expectedLaunches, "immediate repeated double click is deduplicated")
        }
        try run(status(), expectedLaunches: 1)
        for badge in ["ready", "online", "pending", "conflict", "error", "downloading"] {
            try run(status(badge: badge, cached: [item.path: true]), expectedLaunches: 1)
        }
        try run(status(badge: "ready", cached: [item.path: false]), expectedLaunches: 0, errorContains: "完整下载到这台 Mac")
        try run(status(badge: "ready", cached: [:]), expectedLaunches: 0, errorContains: "完整下载到这台 Mac")
        try run(status(badge: "online"), expectedLaunches: 0, errorContains: "现在没有网络")
        try run(status(online: true, badge: "online", cached: [item.path: false]), expectedLaunches: 1)
        try run(status(root: "/different"), expectedLaunches: 0, errorContains: "所在连接或文件的状态")
        try run(status(mountID: UUID()), expectedLaunches: 0, errorContains: "所在连接或文件的状态")
        try run(status(initialized: false), expectedLaunches: 0, errorContains: "所在连接或文件的状态")
        // An identity block pauses sync, but complete cached bytes stay usable.
        try run(status(blocked: true), expectedLaunches: 1)
        try run(status(badge: "downloading", cached: [item.path: true], blocked: true), expectedLaunches: 1)
        try run(status(online: true, badge: "downloading", cached: [item.path: false], blocked: true),
                expectedLaunches: 0, errorContains: "同步暂停了")
        try run(status(badge: "online", blocked: true), expectedLaunches: 0, errorContains: "同步暂停了")
        try run(status(), mutate: { r, _ in r.identity = nil }, expectedLaunches: 0, errorContains: "断开")
        try run(status(), mutate: { r, _ in r.failFile = true }, expectedLaunches: 0, errorContains: "普通文件")
        try run(status(), mutate: { r, _ in r.failApplication = true }, expectedLaunches: 0, errorContains: "默认打开应用")
        try run(status(), mutate: { r, _ in r.afterApplication = { r.identity = "g2" } }, expectedLaunches: 0, errorContains: "重新连接")
        try run(status(), mutate: { r, l in l.beforeCompletion = { r.identity = "g2" } }, expectedLaunches: 1, errorContains: "重新连接")
        try run(status(), mutate: { _, l in l.failure = bridgeError("mock app unavailable") }, expectedLaunches: 1, errorContains: "mock app unavailable")

        let textItem = NativeOpenItem(mount: mount, path: "linked resource.txt", generation: "g1")
        for application in [URL(fileURLWithPath: "/System/Applications/TextEdit.app"), URL(fileURLWithPath: "/tmp/not-an-application.txt")] {
            let resolver = MockResolver(status(online: true)), launcher = MockLauncher()
            var finished = false, errors: [String] = []
            let pipeline = NativeOpenPipeline(resolver: resolver, launcher: launcher) { errors.append($0) }
            pipeline.didFinish = { finished = true }
            pipeline.submit([item, textItem], application: application)
            try wait { finished }
            if application.pathExtension == "app" {
                try check(errors.isEmpty && launcher.calls.count == 1, "Open With groups mixed file types in the chosen application")
                try check(launcher.calls[0].0 == [item.url, textItem.url] && launcher.calls[0].1 == application, "Open With uses original URLs and explicit app")
                try check(resolver.appCalls == 0 && resolver.fileCalls == 2, "Open With bypasses default handler but retains file validation")
            } else {
                try check(launcher.calls.isEmpty && errors.first?.contains("macOS 应用") == true, "Open With rejects non-application selection")
            }
        }
        do {
            let resolver = MockResolver(status(online: true)), launcher = MockLauncher()
            var finished = false, errors: [String] = []
            let pipeline = NativeOpenPipeline(resolver: resolver, launcher: launcher) { errors.append($0) }
            pipeline.didFinish = { finished = true }
            pipeline.submit([item, textItem])
            try wait { finished }
            try check(errors.isEmpty && launcher.calls.count == 2, "different extensions launch in their resolved app groups")
            try check(launcher.calls.contains { $0.0 == [textItem.url] && $0.1.path == "/Applications/TextEdit.app" }, "non-AI uses resolved system-default app")
            try check(launcher.calls.flatMap { $0.0 }.allSatisfy { $0.path.hasPrefix(mount.root + "/") }, "all app groups keep original namespace")
        }
        do {
            let resolver = MockResolver(status(online: true)), launcher = MockLauncher()
            launcher.automatic = false
            var finished = false, errors: [String] = []
            let pipeline = NativeOpenPipeline(resolver: resolver, launcher: launcher) { errors.append($0) }
            pipeline.didFinish = { finished = true }
            // Let the worker post a main-queue marker, without reading mutable
            // mock state concurrently with the worker.
            var launched = false
            launcher.beforeCompletion = { DispatchQueue.main.async { launched = true } }
            pipeline.submit([item, textItem])
            try wait { launched }
            pipeline.submit([item])
            try check(launcher.calls.count == 1, "pending asynchronous launch consumes overlapping double click")
            resolver.identity = "g2"
            launcher.completions[0](nil)
            try wait { finished }
            try check(launcher.calls.count == 1 && errors.first?.contains("重新连接") == true, "remount during first app prevents all remaining app launches")
        }
        do {
            let resolver = MockResolver(status(badge: "pending", cached: [item.path: true])), launcher = MockLauncher()
            var finished = false, errors: [String] = []
            let pipeline = NativeOpenPipeline(resolver: resolver, launcher: launcher) { errors.append($0) }
            pipeline.didFinish = { finished = true }
            pipeline.submit([item, textItem])
            try wait { finished }
            try check(launcher.calls.isEmpty && errors.first?.contains("完整下载到这台 Mac") == true, "one unavailable file stops entire selection before any app opens")
        }

        // Exercise the real metadata-only resolver on disposable local fixtures.
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("cloudmount-open-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let file = temporary.appendingPathComponent("read-only.txt")
        try Data("local fixture".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path)
        var fs = statfs()
        guard statfs(temporary.path, &fs) == 0 else { throw bridgeError("fixture statfs failed") }
        let generation = "\(fs.f_fsid.val.0):\(fs.f_fsid.val.1)"
        let testMount = NativeMount(mountID: id, root: temporary.path, readOnly: true, state: "mounted")
        let actual = NativeOpenResolver()
        try actual.validateFile(NativeOpenItem(mount: testMount, path: "read-only.txt", generation: generation))
        try check(true, "real O_EVTONLY metadata validation permits read-only file")
        try FileManager.default.createSymbolicLink(atPath: temporary.appendingPathComponent("link").path, withDestinationPath: file.path)
        try FileManager.default.createSymbolicLink(atPath: temporary.appendingPathComponent("parent-link").path, withDestinationPath: temporary.path)
        try FileManager.default.createDirectory(at: temporary.appendingPathComponent("directory"), withIntermediateDirectories: false)
        for (path, gen) in [("link", generation), ("parent-link/read-only.txt", generation), ("directory", generation),
                            ("missing", generation), ("../escape", generation), ("read-only.txt", "stale")] {
            do { try actual.validateFile(NativeOpenItem(mount: testMount, path: path, generation: gen)); throw bridgeError("FAIL accepted \(path)") }
            catch { try check(!error.localizedDescription.hasPrefix("FAIL"), "reject link, non-file, missing or stale identity: \(path)") }
        }

        // In-memory AppKit fixtures only: no windows, event injection or apps.
        let outlineOwner = OutlineFixture()
        outlineOwner.view = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        let outline = NSOutlineView(frame: outlineOwner.view.bounds)
        outline.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name")))
        outline.headerView = nil; outline.rowHeight = 24
        outlineOwner.nodes = [local, LocalNode(URL(fileURLWithPath: mount.root + "/second.txt"))]
        outline.dataSource = outlineOwner; outline.delegate = outlineOwner
        outlineOwner.view.addSubview(outline); outline.reloadData()
        outline.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        let firstRowPoint = outline.convert(NSPoint(x: 30, y: outline.rect(ofRow: 0).midY), to: nil)
        try check((NativeOpenCapture.hit(in: outlineOwner.view, point: firstRowPoint)?.1 as? LocalNode) === local, "outline double click targets hit row, not stale selection")
        try check(NativeOpenCapture.selectedNodes(in: outlineOwner)?.first as? LocalNode === outlineOwner.nodes[1], "native action uses selected outline row")
        try check(NativeOpenCapture.hit(in: outlineOwner.view, point: NSPoint(x: 290, y: 190)) == nil, "outline blank area is native")
        let button = NSButton(frame: NSRect(x: 0, y: 0, width: 30, height: 20))
        outline.addSubview(button)
        try check(NativeOpenCapture.hit(in: outlineOwner.view, point: button.convert(NSPoint(x: 10, y: 10), to: nil)) == nil, "disclosure/control hit is native")

        let gridOwner = GridFixture()
        gridOwner.nodes = [local, LocalNode(URL(fileURLWithPath: mount.root + "/second.txt"))]
        gridOwner.view = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        let grid = NSCollectionView(frame: gridOwner.view.bounds)
        let layout = FixtureLayout()
        grid.collectionViewLayout = layout; grid.isSelectable = true
        grid.register(GridItem.self, forItemWithIdentifier: NSUserInterfaceItemIdentifier("item"))
        grid.dataSource = gridOwner; grid.delegate = gridOwner
        gridOwner.view.addSubview(grid); grid.reloadData(); grid.layoutSubtreeIfNeeded()
        grid.prepareContent(in: grid.bounds)
        let index = IndexPath(item: 0, section: 0)
        guard let attributes = layout.layoutAttributesForItem(at: index) else { throw bridgeError("grid layout missing") }
        let gridPoint = grid.convert(NSPoint(x: attributes.frame.midX, y: attributes.frame.midY), to: nil)
        try check((NativeOpenCapture.hit(in: gridOwner.view, point: gridPoint)?.1 as? LocalNode) === local, "grid public indexPath hit resolves node")
        grid.selectionIndexPaths = [IndexPath(item: 1, section: 0)]
        try check(NativeOpenCapture.selectedNodes(in: gridOwner)?.first as? LocalNode === gridOwner.nodes[1], "grid selection uses its delegate nodes")

        let editor = NSTextView(frame: NSRect(x: 0, y: 0, width: 100, height: 24))
        outlineOwner.view.addSubview(editor)
        try check(NativeOpenCapture.hit(in: outlineOwner.view, point: editor.convert(NSPoint(x: 10, y: 10), to: nil)) == nil, "text editor double click remains native")
        NativeOpen.install(on: HookChild.self)
        let base = HookBase(), child = HookChild()
        base.view = NSView(); child.view = NSView()
        base.openSelection(nil); child.openSelection(nil)
        try check(base.calls == 1 && child.calls == 1, "public action hook preserves unrelated behavior and superclass implementation")
        print("Native open: \(checks) checks passed; no real application launched")
    }
}
