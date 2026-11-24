import AppKit
import Darwin
import ObjectiveC

enum NativePathAction: String {
    case copyPath = "copyPath:"
    case revealInFinder = "revealInFinder:"
}

/// Unlike Open, these operations accept files, directories and the mount root.
/// A capture only reads node fields and a MNT_NOWAIT mount snapshot. It must
/// never call the CLI, stat a selected path, or ask Launch Services for metadata.
enum NativePathCapture {
    enum Result { case native, rejected(String), items([NativeOpenItem]) }

    static func valid(_ items: [NativeOpenItem]) -> Bool {
        guard !items.isEmpty, items.count <= 256, Set(items.map(\.key)).count == items.count else { return false }
        var mounts: [NativeMount] = []
        for item in items {
            if !mounts.contains(item.mount) { mounts.append(item.mount) }
            guard !item.generation.isEmpty, NativeSelection.relativePath(item.path) == item.path,
                  item.path.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
                  item.mount.root.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
                  !item.path.isEmpty || item.isDirectory else { return false }
        }
        return nativeValidMounts(mounts) && mounts.allSatisfy { mount in
            Set(items.filter { $0.mount == mount }.map(\.generation)).count == 1
        }
    }

    static func capture(_ nodes: [Any], mounts: [NativeMount], roots: [String],
                        generations: [String: String],
                        isRemote: (Any) -> Bool = { String(reflecting: type(of: $0)) == "Sheru.RemoteNode" }) -> Result {
        func owns(_ node: Any) -> Bool { NativeOpenCapture.owns(node, roots: roots, isRemote: isRemote) }
        guard nodes.contains(where: owns) else { return .native }
        guard !nodes.isEmpty, nodes.count <= 256, nodes.allSatisfy(owns), nativeValidMounts(mounts) else {
            return .rejected("请单独选择最多 256 个 CloudMount 项目；不能混入其他连接或本机项目。")
        }
        var items: [NativeOpenItem] = []
        for node in nodes {
            guard let directory = nativeField(node, "isDirectory") as? Bool else {
                return .rejected("无法确认 CloudMount 项目类型，请重新选择项目。")
            }
            let target: (NativeMount, String)?
            if isRemote(node) {
                guard let provider = nativeField(node, "provider"), let id = nativeField(provider, "id") as? String,
                      let path = nativeField(node, "path") as? String else {
                    return .rejected("CloudMount 连接或项目路径无效。")
                }
                target = NativeSelection.remote(provider: id, path: path, mounts: mounts)
            } else if let url = (nativeField(node, "localURL") ?? nativeField(node, "url")) as? URL {
                guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost",
                      url.query == nil, url.fragment == nil,
                      url.path == url.standardizedFileURL.path else {
                    return .rejected("路径包含非本机地址或非规范组件，已停止操作。")
                }
                target = NativeSelection.local(url: url, mounts: mounts)
            } else { target = nil }
            guard let (mount, path) = target, let generation = generations[mount.root], !generation.isEmpty else {
                return .rejected("CloudMount 连接已断开、重新连接过，或路径已失效，请重新选择项目。")
            }
            let item = NativeOpenItem(mount: mount, path: path, generation: generation, isDirectory: directory)
            if let existing = items.first(where: { $0.key == item.key }) {
                guard existing == item else { return .rejected("同一路径的项目类型不一致，请刷新后重新选择。") }
            } else { items.append(item) }
        }
        guard valid(items) else { return .rejected("路径包含不安全组件、控制字符或无效的根目录类型，已停止操作。") }
        return .items(items)
    }
}

protocol NativePathResolving {
    func generations() -> [String: String]
    func mounts() throws -> [NativeMount]
    func status(_ mount: NativeMount) throws -> NativeOpenStatus
    func validate(_ item: NativeOpenItem) throws
}

struct NativePathResolver: NativePathResolving {
    func generations() -> [String: String] { nativeMountGenerations() }
    func mounts() throws -> [NativeMount] { try NativeCLI.mounts() }
    func status(_ mount: NativeMount) throws -> NativeOpenStatus {
        // Status authenticates the session and export without listing or
        // downloading remote content. The mount-root path keeps a multi-select bounded.
        let reply = try NativeCLI.call(["request": "status", "mountID": mount.mountID.uuidString, "paths": [""]])
        return try JSONDecoder().decode(NativeOpenStatus.self, from: JSONSerialization.data(withJSONObject: reply))
    }

    func validate(_ item: NativeOpenItem) throws {
        guard NativePathCapture.valid([item]) else { throw bridgeError("CloudMount 项目路径无效。") }
        if !item.path.isEmpty {
            // The Open validator already walks descriptor-relative components,
            // rejects symlinks/special files and checks fsid at every step.
            try NativeOpenResolver().validateFile(item)
            return
        }
        let descriptor = Darwin.open(item.mount.root, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw bridgeError("这个 CloudMount 连接的文件夹打不开。") }
        defer { close(descriptor) }
        var metadata = stat(), filesystem = statfs()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR,
              fstatfs(descriptor, &filesystem) == 0,
              "\(filesystem.f_fsid.val.0):\(filesystem.f_fsid.val.1)" == item.generation else {
            throw bridgeError("连接已经变化，请重新连接并选择项目。")
        }
    }
}

protocol NativePathOutputting {
    func perform(_ action: NativePathAction, urls: [URL]) throws
}

struct NativePathOutput: NativePathOutputting {
    var pasteboard: () -> NSPasteboard = { .general }
    var reveal: ([URL]) -> Void = { NSWorkspace.shared.activateFileViewerSelecting($0) }

    func perform(_ action: NativePathAction, urls: [URL]) throws {
        precondition(Thread.isMainThread)
        switch action {
        case .copyPath:
            let board = pasteboard()
            board.clearContents()
            guard board.setString(urls.map(\.path).joined(separator: "\n"), forType: .string) else {
                throw bridgeError("未能写入剪贴板，请重试复制路径。")
            }
        case .revealInFinder: reveal(urls)
        }
    }
}

/// No side effects until the entire selection passes. Work that may touch NFS
/// metadata runs off main. Selection and kernel identity are rechecked on main
/// immediately before the single pasteboard/Finder handoff.
final class NativePathPipeline {
    private let resolver: NativePathResolving
    private let output: NativePathOutputting
    private let worker = DispatchQueue(label: "com.sigurd.cloudmount.sheru-path-actions", qos: .userInitiated)
    private var busy = false
    var report: (String) -> Void
    var didFinish: (() -> Void)?

    init(resolver: NativePathResolving = NativePathResolver(), output: NativePathOutputting = NativePathOutput(),
         report: @escaping (String) -> Void) {
        self.resolver = resolver; self.output = output; self.report = report
    }

    func submit(_ action: NativePathAction, items: [NativeOpenItem], isCurrent: @escaping () -> Bool) {
        precondition(Thread.isMainThread)
        guard NativePathCapture.valid(items) else { report("CloudMount 选择或路径无效，请重新选择最多 256 个项目。"); return }
        guard !busy else { report("正在验证 CloudMount 路径，请等待当前操作完成。"); return }
        busy = true
        worker.async {
            do {
                try Self.check(items, generations: self.resolver.generations())
                let mounts = try self.resolver.mounts()
                guard nativeValidMounts(mounts), items.allSatisfy({ mounts.contains($0.mount) }) else {
                    throw bridgeError("CloudMount 连接已变化，请重新选择项目。")
                }
                var checked = Set<UUID>()
                for item in items where checked.insert(item.mount.mountID).inserted {
                    let status = try self.resolver.status(item.mount)
                    // Copy Path and Reveal in Finder only use the local mount
                    // path, so a paused identity does not affect them.
                    guard status.mountID == item.mount.mountID, status.root == item.mount.root,
                          status.initialized else {
                        throw bridgeError("无法确认 CloudMount 连接的状态，请检查连接。")
                    }
                }
                for item in items {
                    try Self.check(items, generations: self.resolver.generations())
                    try self.resolver.validate(item)
                }
                try Self.check(items, generations: self.resolver.generations())
                DispatchQueue.main.async {
                    defer { self.finish() }
                    do {
                        guard isCurrent() else { throw bridgeError("CloudMount 选择已变化，已停止路径操作。") }
                        try Self.check(items, generations: self.resolver.generations())
                        // Do not use provider URLs, cache URLs, shell escaping,
                        // URL descriptions or appendingPathComponent for root.
                        let urls = items.map { item in
                            URL(fileURLWithPath: item.path.isEmpty ? item.mount.root : item.mount.root + "/" + item.path,
                                isDirectory: item.isDirectory)
                        }
                        try self.output.perform(action, urls: urls)
                    } catch { self.report(error.localizedDescription) }
                }
            } catch {
                DispatchQueue.main.async { self.report(error.localizedDescription); self.finish() }
            }
        }
    }

    private static func check(_ items: [NativeOpenItem], generations: [String: String]) throws {
        guard items.allSatisfy({ generations[$0.mount.root] == $0.generation }) else {
            throw bridgeError("CloudMount 连接已断开或重新连接过，操作没有执行，请重新选择项目。")
        }
    }

    private func finish() { busy = false; didFinish?() }
}

/// Bridge wiring: remember every accepted mount snapshot (including [] on
/// disconnect); for these two selectors return menuValidation if non-nil from
/// the host validator, and call handle before the original action. A nil
/// menu result or a false handle preserves unrelated host behavior. No
/// swizzles are installed here.
final class NativePathActions {
    static let shared = NativePathActions()
    private var mounts: [NativeMount] = []
    private var roots: [String] = []
    private lazy var pipeline = NativePathPipeline { [weak self] message in self?.report(message) }
    var report: (String) -> Void = { message in
        let alert = NSAlert(); alert.alertStyle = .warning
        alert.messageText = "CloudMount 路径操作未完成"; alert.informativeText = message
        alert.addButton(withTitle: "好")
        if let window = NSApp.keyWindow, window.attachedSheet == nil { alert.beginSheetModal(for: window) }
    }

    func remember(_ next: [NativeMount]) {
        precondition(Thread.isMainThread)
        guard nativeValidMounts(next) else { mounts = []; return }
        mounts = next
        for mount in next where !roots.contains(mount.root) { roots.append(mount.root) }
        if roots.count > 512 { roots = Array(roots.suffix(512)) }
    }

    /// nil = leave Sheru validation alone; false = owned but unsafe selection.
    /// Caller checks NativePathAction(rawValue: NSStringFromSelector(action)).
    func menuValidation(_ controller: NSViewController) -> Bool? {
        precondition(Thread.isMainThread)
        // A blank-area context menu can retain an earlier row selection.
        // Match the bridge's positive right-click admission, not that stale row.
        guard nativeField(controller, "menuTargetsEmptyArea") as? Bool == false else { return nil }
        switch capture(controller) {
        case .native: return nil
        case .rejected: return false
        case .items: return true
        }
    }

    @discardableResult
    func handle(_ action: NativePathAction, controller: NSViewController) -> Bool {
        precondition(Thread.isMainThread)
        switch capture(controller) {
        case .native: return false
        case .rejected(let message): report(message)
        case .items(let items):
            pipeline.submit(action, items: items) { [weak self, weak controller] in
                guard let self, let controller, controller.view.window != nil,
                      case .items(let current) = self.capture(controller) else { return false }
                return current == items
            }
        }
        return true
    }

    private func capture(_ controller: NSViewController) -> NativePathCapture.Result {
        guard !NativeDeleteShortcut.isEditing(in: controller) else { return .native }
        guard let nodes = NativeOpenCapture.selectedNodes(in: controller) else {
            if let root = nativeField(controller, "root"), NativeOpenCapture.owns(root, roots: roots) {
                return .rejected("无法确认 CloudMount 选区，请切换视图后重新选择项目。")
            }
            return .native
        }
        if let outline = nativeDescendants(controller.view, as: NSOutlineView.self).first(where: { !$0.isHiddenOrHasHiddenAncestor }),
           outline.selectedRowIndexes.count != nodes.count {
            // selectedNodes uses compactMap for an outline. Never turn a row
            // removed during refresh into a partial clipboard/Finder request.
            let ownsRoot = nativeField(controller, "root").map { NativeOpenCapture.owns($0, roots: roots) } ?? false
            if ownsRoot || nodes.contains(where: { NativeOpenCapture.owns($0, roots: roots) }) {
                return .rejected("CloudMount 选区在刷新期间发生变化，请重新选择全部项目。")
            }
            return .native
        }
        return NativePathCapture.capture(nodes, mounts: mounts, roots: roots, generations: nativeMountGenerations())
    }
}


enum NativePathHooks {
    static func install(on cls: AnyClass) {
        let validator = NSSelectorFromString("validateMenuItem:")
        if let inherited = class_getInstanceMethod(cls, validator), let encoding = method_getTypeEncoding(inherited),
           String(cString: encoding) == "B24@0:8@16" {
            class_addMethod(cls, validator, method_getImplementation(inherited), encoding)
            if let method = class_getInstanceMethod(cls, validator) {
                typealias Validate = @convention(c) (AnyObject, Selector, NSMenuItem) -> Bool
                let original = unsafeBitCast(method_getImplementation(method), to: Validate.self)
                let hook: @convention(block) (AnyObject, NSMenuItem) -> Bool = { object, item in
                    if let controller = object as? NSViewController, let action = item.action,
                       NativePathAction(rawValue: NSStringFromSelector(action)) != nil,
                       let enabled = NativePathActions.shared.menuValidation(controller) { return enabled }
                    return original(object, validator, item)
                }
                method_setImplementation(method, imp_implementationWithBlock(hook))
            }
        }
        for action in [NativePathAction.copyPath, .revealInFinder] {
            let selector = NSSelectorFromString(action.rawValue)
            guard let inherited = class_getInstanceMethod(cls, selector), let encoding = method_getTypeEncoding(inherited),
                  String(cString: encoding) == "v24@0:8@16" else { continue }
            class_addMethod(cls, selector, method_getImplementation(inherited), encoding)
            guard let method = class_getInstanceMethod(cls, selector) else { continue }
            typealias Action = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
            let original = unsafeBitCast(method_getImplementation(method), to: Action.self)
            let hook: @convention(block) (AnyObject, AnyObject?) -> Void = { object, sender in
                if let controller = object as? NSViewController, NativePathActions.shared.handle(action, controller: controller) { return }
                original(object, selector, sender)
            }
            method_setImplementation(method, imp_implementationWithBlock(hook))
        }
    }
}
