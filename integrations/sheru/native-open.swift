import AppKit
import ObjectiveC
import Darwin

struct NativeOpenItem: Equatable {
    let mount: NativeMount
    let path: String
    let generation: String
    var isDirectory: Bool = false
    var url: URL { URL(fileURLWithPath: mount.root, isDirectory: true).appendingPathComponent(path, isDirectory: false) }
    var key: String { mount.mountID.uuidString + ":" + generation + ":" + path }
}

struct NativeOpenStatus: Decodable {
    let mountID: UUID
    let root: String
    let online: Bool
    let initialized: Bool
    let identityBlocked: Bool
    let badges: [String: String]
    var cached: [String: Bool]? = nil
}

/// All calls on this interface run on the open worker, including Launch Services
/// queries. No contents, connector downloads, cache databases or blobs are used.
protocol NativeOpenResolving {
    func status(_ item: NativeOpenItem) throws -> NativeOpenStatus
    func generation(_ root: String) -> String?
    func validateFile(_ item: NativeOpenItem) throws
    func application(for url: URL) throws -> URL
}

struct NativeOpenResolver: NativeOpenResolving {
    func generation(_ root: String) -> String? { nativeMountGeneration(root) }
    func status(_ item: NativeOpenItem) throws -> NativeOpenStatus {
        let reply = try NativeCLI.call(["request": "status", "mountID": item.mount.mountID.uuidString, "paths": [item.path]])
        return try JSONDecoder().decode(NativeOpenStatus.self, from: JSONSerialization.data(withJSONObject: reply))
    }

    /// Descriptor-relative metadata checks reject *all* symlink components and
    /// special files. O_EVTONLY never reads/prefetches contents or requests write
    /// access. Checking the opened root's fsid also rejects an unmount fallback.
    func validateFile(_ item: NativeOpenItem) throws {
        guard nativeValidMounts([item.mount]), NativeSelection.relativePath(item.path) == item.path,
              !item.path.isEmpty else { throw bridgeError("文件路径无效，或不在这个连接的文件夹里。") }
        var descriptor = Darwin.open(item.mount.root, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw bridgeError("这个连接的文件夹打不开，请重新连接后再打开。") }
        defer { close(descriptor) }
        var filesystem = statfs()
        guard fstatfs(descriptor, &filesystem) == 0,
              "\(filesystem.f_fsid.val.0):\(filesystem.f_fsid.val.1)" == item.generation else {
            throw bridgeError("连接已断开或重新连接过，请重新选择文件。")
        }
        let components = item.path.split(separator: "/").map(String.init)
        for (index, component) in components.enumerated() {
            var metadata = stat()
            guard fstatat(descriptor, component, &metadata, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw bridgeError("无法访问「\(item.path)」：文件可能已移动、删除或当前离线。")
            }
            let directory = index < components.count - 1 || item.isDirectory
            guard metadata.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG) else {
                throw bridgeError("「\(item.path)」不是普通文件，或路径包含符号链接；已停止打开。")
            }
            let next = openat(descriptor, component, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC | (directory ? O_DIRECTORY : 0))
            guard next >= 0 else { throw bridgeError("无法访问「\(item.path)」：请检查文件权限和连接状态。") }
            close(descriptor); descriptor = next
            guard fstat(descriptor, &metadata) == 0,
                  metadata.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
                  fstatfs(descriptor, &filesystem) == 0,
                  "\(filesystem.f_fsid.val.0):\(filesystem.f_fsid.val.1)" == item.generation else {
                throw bridgeError("打开过程中文件路径或连接发生了变化，请重新选择文件。")
            }
        }
    }

    func application(for url: URL) throws -> URL {
        if url.pathExtension.lowercased() == "ai" {
            let installed = URL(fileURLWithPath: "/Applications/VectorCraft.app", isDirectory: true)
            let application = Bundle(url: installed)?.bundleIdentifier == "ai.storyteller.vectorcraft" ? installed :
                NSWorkspace.shared.urlForApplication(withBundleIdentifier: "ai.storyteller.vectorcraft")
            guard let application, Bundle(url: application)?.bundleIdentifier == "ai.storyteller.vectorcraft" else {
                throw bridgeError("打开 .ai 文件需要 VectorCraft（ai.storyteller.vectorcraft），请先安装 VectorCraft。")
            }
            return application
        }
        guard let application = NSWorkspace.shared.urlForApplication(toOpen: url) else {
            throw bridgeError("「\(url.lastPathComponent)」没有默认打开应用，请先在系统中选择可打开此文件的应用。")
        }
        return application
    }
}

protocol NativeOpenLaunching {
    func open(_ urls: [URL], application: URL, completion: @escaping (Error?) -> Void)
}

struct NativeOpenLauncher: NativeOpenLaunching {
    func open(_ urls: [URL], application: URL, completion: @escaping (Error?) -> Void) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.promptsUserIfNeeded = false
        NSWorkspace.shared.open(urls, withApplicationAt: application, configuration: configuration) { app, error in
            completion(error ?? (app == nil ? bridgeError("应用未确认接收文件。") : nil))
        }
    }
}

/// Main-thread admission and deduplication; bounded serial work in the background.
/// An overlapping request is consumed as a whole, never sent to Sheru's exporter.
final class NativeOpenPipeline {
    let resolver: NativeOpenResolving
    let launcher: NativeOpenLaunching
    private let worker = DispatchQueue(label: "com.sigurd.cloudmount.sheru-open", qos: .userInitiated)
    private var pending = Set<String>()
    private var recent: [String: TimeInterval] = [:]
    var report: (String) -> Void
    var didFinish: (() -> Void)?

    init(resolver: NativeOpenResolving, launcher: NativeOpenLaunching, report: @escaping (String) -> Void) {
        self.resolver = resolver; self.launcher = launcher; self.report = report
    }

    func submit(_ items: [NativeOpenItem], application: URL? = nil) {
        precondition(Thread.isMainThread)
        guard !items.isEmpty, items.count <= 256,
              Set(items.map(\.key)).count == items.count,
              items.allSatisfy({ nativeValidMounts([$0.mount]) && !$0.path.isEmpty && NativeSelection.relativePath($0.path) == $0.path && !$0.generation.isEmpty }) else {
            report("打开选择无效；请选择最多 256 个 CloudMount 普通文件。"); return
        }
        let now = ProcessInfo.processInfo.systemUptime
        recent = recent.filter { now - $0.value < 0.8 }
        guard pending.count + items.count <= 256 else { report("打开队列已满，请等待当前文件完成。"); return }
        guard !items.contains(where: { pending.contains($0.key) || recent[$0.key] != nil }) else { return }
        pending.formUnion(items.map(\.key))
        worker.async { self.prepare(items, application: application) }
    }

    private func checkGeneration(_ items: [NativeOpenItem]) throws {
        for item in items where resolver.generation(item.mount.root) != item.generation {
            throw bridgeError("连接已断开或重新连接过，没有打开「\(item.path)」。请重新选择文件。")
        }
    }

    private func prepare(_ items: [NativeOpenItem], application explicitApplication: URL?) {
        do {
            try checkGeneration(items)
            var groups: [URL: [NativeOpenItem]] = [:]
            for item in items {
                let status = try resolver.status(item)
                guard status.mountID == item.mount.mountID, status.root == item.mount.root,
                      status.initialized else {
                    throw bridgeError("无法确认「\(item.path)」所在连接或文件的状态，请检查 CloudMount 连接。")
                }
                // New services report complete ordinary-file bytes separately
                // from sync badges. Old services only prove this through ready.
                let complete = status.cached.map { $0[item.path] == true } ?? (status.badges[item.path] == "ready")
                // An identity block pauses sync and remote reads, while the same
                // mount keeps serving its local cache. Treat it like offline.
                if status.identityBlocked && !complete {
                    throw bridgeError("这个连接的同步暂停了，「\(item.path)」还没有完整下载到这台 Mac，暂时打不开。请打开 CloudMount，点“查看怎么恢复”。")
                }
                if !status.online && !complete {
                    throw bridgeError("现在没有网络，「\(item.path)」还没有完整下载到这台 Mac，暂时打不开。请联网后再试；以后可以先把它设为“断网也能用”。")
                }
                try resolver.validateFile(item)
                let application: URL
                if let explicitApplication {
                    guard explicitApplication.isFileURL, explicitApplication.pathExtension == "app",
                          Bundle(url: explicitApplication)?.executableURL != nil else {
                        throw bridgeError("所选项目不是可运行的 macOS 应用。")
                    }
                    application = explicitApplication
                } else { application = try resolver.application(for: item.url) }
                groups[application, default: []].append(item)
            }
            try checkGeneration(items)
            let ordered = groups.keys.sorted { $0.path < $1.path }
            launch(ordered, groups: groups, all: items, index: 0)
        } catch { finish(items, error: error) }
    }

    private func launch(_ apps: [URL], groups: [URL: [NativeOpenItem]], all: [NativeOpenItem], index: Int) {
        guard index < apps.count else { finish(all, error: nil); return }
        do {
            try checkGeneration(all)
            let group = groups[apps[index]]!
            launcher.open(group.map(\.url), application: apps[index]) { error in
                self.worker.async {
                    do {
                        // Completion cannot retract a document already delivered
                        // by Launch Services, but must reject a stale success and
                        // stop every remaining app group.
                        try self.checkGeneration(all)
                        if let error { throw bridgeError("应用未能打开文件：\(error.localizedDescription)") }
                        self.launch(apps, groups: groups, all: all, index: index + 1)
                    } catch { self.finish(all, error: error) }
                }
            }
        } catch { finish(all, error: error) }
    }

    private func finish(_ items: [NativeOpenItem], error: Error?) {
        DispatchQueue.main.async {
            for item in items { self.pending.remove(item.key); self.recent[item.key] = ProcessInfo.processInfo.systemUptime }
            if let error { self.report(error.localizedDescription) }
            self.didFinish?()
        }
    }
}

/// Reflection is restricted to the existing named node fields. Capture UI
/// identity here; neither URL construction nor classification touches the disk.
enum NativeOpenCapture {
    enum Result { case native, rejected(String), files([NativeOpenItem]) }

    static func owns(_ node: Any, roots: [String],
                     isRemote: (Any) -> Bool = { String(reflecting: type(of: $0)) == "Sheru.RemoteNode" }) -> Bool {
        if isRemote(node), let provider = nativeField(node, "provider"), let id = nativeField(provider, "id") as? String {
            return id == "cloudmount" || id.hasPrefix("cloudmount/")
        }
        guard let url = (nativeField(node, "localURL") ?? nativeField(node, "url")) as? URL, url.isFileURL else { return false }
        return roots.contains { url.path == $0 || url.path.hasPrefix($0 + "/") }
    }

    static func capture(_ nodes: [Any], mounts: [NativeMount], roots: [String]? = nil, generation: (String) -> String?,
                        isRemote: (Any) -> Bool = { String(reflecting: type(of: $0)) == "Sheru.RemoteNode" }) -> Result {
        func claimed(_ node: Any) -> Bool {
            owns(node, roots: roots ?? mounts.map(\.root), isRemote: isRemote)
        }
        guard nodes.contains(where: claimed) else { return .native }
        // Directory navigation belongs to Sheru, including remote directories.
        if nodes.allSatisfy({ claimed($0) && nativeField($0, "isDirectory") as? Bool == true }) { return .native }
        guard !nodes.isEmpty, nodes.count <= 256, nodes.allSatisfy(claimed) else {
            return .rejected("选择中混有 CloudMount 与其他项目，或项目超过 256 个。请单独选择 CloudMount 文件。")
        }
        var files: [NativeOpenItem] = []
        for node in nodes {
            guard nativeField(node, "isDirectory") as? Bool == false else {
                return .rejected("选择中含文件夹或未知项目；请单独选择要打开的文件。")
            }
            let target: (NativeMount, String)?
            if isRemote(node), let provider = nativeField(node, "provider"), let id = nativeField(provider, "id") as? String,
               let path = nativeField(node, "path") as? String {
                target = NativeSelection.remote(provider: id, path: path, mounts: mounts)
            } else if let url = (nativeField(node, "localURL") ?? nativeField(node, "url")) as? URL {
                // Do not standardize away traversal before validating it.
                guard url.path == url.standardizedFileURL.path else { return .rejected("文件路径包含越界或非规范组件。") }
                target = NativeSelection.local(url: url, mounts: mounts)
            } else { target = nil }
            guard let (mount, path) = target, !path.isEmpty, let identity = generation(mount.root) else {
                return .rejected("CloudMount 文件路径或连接不可用，请重新连接并选择文件。")
            }
            let item = NativeOpenItem(mount: mount, path: path, generation: identity)
            if !files.contains(item) { files.append(item) }
        }
        return .files(files)
    }

    static func selectedNodes(in controller: NSViewController) -> [Any]? {
        if let outline = nativeDescendants(controller.view, as: NSOutlineView.self).first(where: { !$0.isHiddenOrHasHiddenAncestor }) {
            let rows = outline.selectedRowIndexes
            guard !rows.isEmpty else { return [] }
            return rows.prefix(257).compactMap { outline.item(atRow: $0) }
        }
        if let grid = nativeDescendants(controller.view, as: NSCollectionView.self).first(where: { !$0.isHiddenOrHasHiddenAncestor }),
           let owner = grid.delegate as? NSViewController, let values = nativeField(owner, "nodes") {
            let indexes = grid.selectionIndexPaths.sorted { ($0.section, $0.item) < ($1.section, $1.item) }
            guard indexes.allSatisfy({ $0.section == 0 }), indexes.count <= 256 else { return nil }
            let values = nativeIndexedValues(values, indexes: indexes.map(\.item))
            guard values.count == indexes.count else { return nil }
            return indexes.compactMap { values[$0.item] }
        }
        return nil
    }

    /// The point is in window coordinates. Use public AppKit hit tests and
    /// row/index-path APIs; never assume icon geometry or selected-row identity.
    static func hit(in root: NSView, point: NSPoint) -> (NSViewController, Any)? {
        guard let hit = root.hitTest(root.superview?.convert(point, from: nil) ?? root.convert(point, from: nil)),
              !(hit is NSButton), !(hit is NSTextView) else { return nil }
        var view: NSView? = hit
        for _ in 0..<32 {
            guard let current = view else { return nil }
            if current is NSButton || current is NSTextView { return nil }
            if let outline = current as? NSOutlineView, let owner = outline.delegate as? NSViewController {
                let row = outline.row(at: outline.convert(point, from: nil))
                guard row >= 0, let node = outline.item(atRow: row) else { return nil }
                return (owner, node)
            }
            if let grid = current as? NSCollectionView, let owner = grid.delegate as? NSViewController,
               let index = gridIndex(grid, point: grid.convert(point, from: nil)), index.section == 0,
               let values = nativeField(owner, "nodes"), let node = nativeIndexedValues(values, indexes: [index.item])[index.item] {
                return (owner, node)
            }
            view = current.superview
        }
        return nil
    }

    static func gridIndex(_ grid: NSCollectionView, point: NSPoint) -> IndexPath? {
        if let index = grid.indexPathForItem(at: point) { return index }
        // AppKit can have layout attributes before instantiating an item view
        // (including a freshly scrolled grid). Still use the public layout's
        // exact item frame, excluding headers and inter-item blank space.
        let rect = NSRect(x: point.x, y: point.y, width: 0.1, height: 0.1)
        let hits = grid.collectionViewLayout?.layoutAttributesForElements(in: rect).filter {
            $0.representedElementCategory == .item && $0.frame.contains(point)
        } ?? []
        return hits.count == 1 ? hits[0].indexPath : nil
    }
}

final class NativeOpen {
    static let shared = NativeOpen()
    private var mounts: [NativeMount] = []
    private var roots: [String] = []
    private var monitor: Any?
    private var consumedClick: (window: Int, timestamp: TimeInterval)?
    private lazy var pipeline = NativeOpenPipeline(resolver: NativeOpenResolver(), launcher: NativeOpenLauncher(), report: Self.showError)

    // Keep disconnected roots as ownership hints so a stale local FileNode
    // cannot fall through to Sheru. Only CLI status can authorize an open.
    func remember(_ next: [NativeMount]) {
        for mount in next {
            if !roots.contains(mount.root) { roots.append(mount.root) }
            mounts.removeAll { $0.mountID == mount.mountID || $0.root == mount.root }
            mounts.append(mount)
        }
        if mounts.count > 256 { mounts = Array(mounts.suffix(256)) }
        if roots.count > 512 { roots = Array(roots.suffix(512)) }
    }

    @discardableResult
    func handle(_ controller: NSViewController, nodes: [Any]? = nil, repeatedKey: Bool = false) -> Bool {
        guard !NativeDeleteShortcut.isEditing(in: controller) else { return false }
        guard let nodes = nodes ?? NativeOpenCapture.selectedNodes(in: controller) else {
            // Unknown host layouts only fail closed when the browser root is
            // positively identified as CloudMount.
            if let root = nativeField(controller, "root"), NativeOpenCapture.owns(root, roots: roots) {
                Self.showError("无法确认当前 CloudMount 选择，请切换视图后重新选择文件。"); return true
            }
            return false
        }
        switch NativeOpenCapture.capture(nodes, mounts: mounts, roots: roots, generation: nativeMountGeneration) {
        case .native: return false
        case .rejected(let message): Self.showError(message)
        case .files(let files): if !repeatedKey { pipeline.submit(files) }
        }
        return true
    }

    func submit(_ items: [NativeOpenItem], application: URL?) { pipeline.submit(items, application: application) }

    static func isHost(_ controller: NSViewController) -> Bool {
        ["Sheru.FileListViewController", "Sheru.IconGridViewController", "Sheru.FileBrowserViewController"].contains(String(reflecting: type(of: controller)))
    }

    func start() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .keyDown]) { [weak self] event in
            guard let self else { return event }
            if NativePreview.shared.handle(event: event) { return nil }
            if event.type == .leftMouseUp, let click = self.consumedClick {
                self.consumedClick = nil
                if event.windowNumber == click.window && event.timestamp - click.timestamp < 2 { return nil }
            }
            if event.type == .leftMouseDown { self.consumedClick = nil }
            // Finder uses Command-Down to open. Sheru otherwise interprets it
            // as jump-to-last-row; scope this alias to CloudMount selections.
            if event.type == .keyDown, event.keyCode == 125,
               event.modifierFlags.intersection([.command, .shift, .control, .option]) == .command,
               let controller = NativeDeleteShortcut.controller(in: event.window ?? NSApp.keyWindow),
               !NativeDeleteShortcut.isEditing(in: controller),
               let nodes = NativeOpenCapture.selectedNodes(in: controller), !nodes.isEmpty,
               nodes.allSatisfy({ NativeOpenCapture.owns($0, roots: self.roots) }) {
                if event.isARepeat { return nil }
                if self.handle(controller, nodes: nodes) { return nil }
                if NSApp.sendAction(NSSelectorFromString("openSelection:"), to: nil, from: nil) { return nil }
            }
            if event.type == .keyDown, event.keyCode == 31,
               event.modifierFlags.intersection([.command, .shift, .control, .option]) == .command,
               let controller = NativeDeleteShortcut.controller(in: event.window ?? NSApp.keyWindow),
               !NativeDeleteShortcut.isEditing(in: controller) {
                return self.handle(controller, repeatedKey: event.isARepeat) ? nil : event
            }
            if event.type == .leftMouseDown, event.clickCount >= 2,
               event.modifierFlags.intersection([.command, .shift, .control, .option]).isEmpty,
               let content = event.window?.contentView,
               let (controller, node) = NativeOpenCapture.hit(in: content, point: event.locationInWindow), Self.isHost(controller),
               self.handle(controller, nodes: [node]) {
                self.consumedClick = (event.windowNumber, event.timestamp)
                return nil
            }
            return event
        }
    }

    static func install(on cls: AnyClass) {
        let selector = NSSelectorFromString("openSelection:")
        guard let method = class_getInstanceMethod(cls, selector), method_getNumberOfArguments(method) == 3,
              let encoding = method_getTypeEncoding(method), String(cString: encoding).hasPrefix("v") else { return }
        typealias Action = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
        let original = unsafeBitCast(method_getImplementation(method), to: Action.self)
        let hook: @convention(block) (AnyObject, AnyObject?) -> Void = { object, sender in
            if let controller = object as? NSViewController, NativeOpen.shared.handle(controller) { return }
            original(object, selector, sender)
        }
        // Add an override if inherited; never mutate another controller class.
        if !class_addMethod(cls, selector, imp_implementationWithBlock(hook), encoding) {
            method_setImplementation(method, imp_implementationWithBlock(hook))
        }
    }

    private static func showError(_ message: String) {
        DispatchQueue.main.async {
            let alert = NSAlert(); alert.alertStyle = .warning
            alert.messageText = "CloudMount 文件未打开"; alert.informativeText = message
            alert.addButton(withTitle: "好")
            if let window = NSApp.keyWindow, window.attachedSheet == nil { alert.beginSheetModal(for: window) }
            else { alert.runModal() }
        }
    }
}
