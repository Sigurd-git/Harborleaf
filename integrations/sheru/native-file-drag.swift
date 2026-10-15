import AppKit
import ObjectiveC
import Darwin

/// Only an opaque key leaves this process. Node paths, flags and mount identity
/// are retained here and bound to the exact originating outline view.
final class NativeFileDragTickets {
    static let type = NSPasteboard.PasteboardType("com.sigurd.cloudmount.private-file-move")
    private struct Ticket {
        weak var source: AnyObject?
        let item: NativeOpenItem
        let created: TimeInterval
    }
    private var entries: [String: Ticket] = [:]
    let lifetime: TimeInterval = 45

    func issue(_ item: NativeOpenItem, source: AnyObject, now: TimeInterval) -> String? {
        entries = entries.filter { $0.value.source != nil && now >= $0.value.created && now - $0.value.created < lifetime }
        guard now.isFinite, entries.count < 512, NativeFileDragPlan.safe(item), !item.path.isEmpty,
              !item.mount.readOnly else { return nil }
        let token = UUID().uuidString
        entries[token] = Ticket(source: source, item: item, created: now)
        return token
    }

    func resolve(_ tokens: [String], source: AnyObject?, mounts: [NativeMount], generations: [String: String],
                 now: TimeInterval) -> [NativeOpenItem]? {
        guard let source, now.isFinite, nativeValidMounts(mounts), !tokens.isEmpty, tokens.count <= 256,
              Set(tokens).count == tokens.count else { return nil }
        var items: [NativeOpenItem] = []
        for token in tokens {
            guard token.utf8.count == 36, let entry = entries[token], entry.source === source,
                  now >= entry.created, now - entry.created < lifetime, mounts.contains(entry.item.mount),
                  generations[entry.item.mount.root] == entry.item.generation else { return nil }
            items.append(entry.item)
        }
        guard NativePathCapture.valid(items), let first = items.first,
              items.allSatisfy({ $0.mount == first.mount && $0.generation == first.generation }) else { return nil }
        return items
    }

    func consume(_ tokens: [String]) { for token in tokens { entries.removeValue(forKey: token) } }
    func clear() { entries.removeAll() }
}

final class NativeFileDragWriter: NSObject, NSPasteboardWriting {
    private let original: NSPasteboardWriting?
    private let token: String
    private static let externalURLs: Set<NSPasteboard.PasteboardType> = [
        .fileURL, .URL, NSPasteboard.PasteboardType("NSFilenamesPboardType"),
        NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-url"),
        NSPasteboard.PasteboardType("NSFilesPromisePboardType")
    ]
    init(original: NSPasteboardWriting?, token: String) { self.original = original; self.token = token }
    func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        [NativeFileDragTickets.type] + (original?.writableTypes(for: pasteboard) ?? []).filter {
            $0 != NativeFileDragTickets.type && !Self.externalURLs.contains($0)
        }
    }
    func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        if Self.externalURLs.contains(type) { return nil }
        return type == NativeFileDragTickets.type ? token : original?.pasteboardPropertyList(forType: type)
    }
    func writingOptions(forType type: NSPasteboard.PasteboardType, pasteboard: NSPasteboard) -> NSPasteboard.WritingOptions {
        type == NativeFileDragTickets.type ? [] : original?.writingOptions?(forType: type, pasteboard: pasteboard) ?? []
    }
}

struct NativeFileDragPlan {
    let sources: [NativeOpenItem]
    let destination: NativeOpenItem

    static func safe(_ item: NativeOpenItem) -> Bool {
        NativePathCapture.valid([item]) && !item.path.contains("\\")
    }
    var targets: [NativeOpenItem] {
        sources.map {
            let name = $0.path.split(separator: "/").last.map(String.init) ?? ""
            return NativeOpenItem(mount: destination.mount, path: destination.path.isEmpty ? name : destination.path + "/" + name,
                                  generation: destination.generation, isDirectory: $0.isDirectory)
        }
    }
    var valid: Bool {
        guard NativePathCapture.valid(sources), Self.safe(destination), destination.isDirectory,
              !destination.mount.readOnly, sources.allSatisfy({
                  Self.safe($0) && !$0.path.isEmpty && $0.mount == destination.mount && $0.generation == destination.generation
              }) else { return false }
        for source in sources {
            // Reject root moves, same-parent no-ops, self/descendant drops and
            // overlapping sources rather than silently moving only a subset.
            if destination.path == source.path || destination.path.hasPrefix(source.path + "/") { return false }
            if sources.contains(where: { $0.path != source.path && $0.path.hasPrefix(source.path + "/") }) { return false }
        }
        let next = targets
        return next.allSatisfy(Self.safe) && Set(next.map(\.path)).count == next.count &&
            !zip(sources, next).contains(where: { $0.path == $1.path })
    }

    static func operation(mask: NSDragOperation, option: Bool) -> NSDragOperation {
        !option && mask.contains(.move) ? .move : []
    }
}

protocol NativeFileDragMoving {
    func preflight(_ plan: NativeFileDragPlan) throws
    func move(_ source: NativeOpenItem, to target: NativeOpenItem) throws
}

struct NativeFileDragMover: NativeFileDragMoving {
    private func directory(_ item: NativeOpenItem) throws {
        var selection = NativeSelection(mount: item.mount, paths: [item.path])
        selection.generation = item.generation; selection.directoriesOnly = true
        // This validator walks from / and rejects symlinks even in root
        // ancestors. The ordinary Open validator starts at the mount root.
        try NativeFavoritesDragDirectory.validate(selection, generation: { _ in item.generation })
    }
    private func absent(_ item: NativeOpenItem) throws {
        var metadata = stat()
        if lstat(item.url.path, &metadata) == 0 { throw bridgeError("目标已存在同名项目，未覆盖任何文件。") }
        guard errno == ENOENT else { throw bridgeError("无法确认目标路径是否存在，已停止移动。") }
    }
    func preflight(_ plan: NativeFileDragPlan) throws {
        guard plan.valid else { throw bridgeError("拖放路径无效或不允许移动。") }
        try directory(plan.destination)
        for source in plan.sources {
            let parent = source.path.split(separator: "/").dropLast().joined(separator: "/")
            try directory(NativeOpenItem(mount: source.mount, path: parent, generation: source.generation, isDirectory: true))
            try NativePathResolver().validate(source)
        }
        for target in plan.targets { try absent(target) }
    }
    func move(_ source: NativeOpenItem, to target: NativeOpenItem) throws {
        // FileManager.moveItem refuses an existing destination; never remove
        // it, replace it or fall back to copy+delete in application code.
        try absent(target)
        try FileManager.default.moveItem(at: source.url, to: target.url)
    }
}

/// A multi-file move has no filesystem transaction. Preflight every item before
/// the first write; if a later move fails, stop and report the completed count.
/// Never roll back against paths another process may already have changed.
final class NativeFileDragPipeline {
    let resolver: NativePathResolving
    let mover: NativeFileDragMoving
    private let worker = DispatchQueue(label: "com.sigurd.cloudmount.sheru-file-drag", qos: .userInitiated)
    private(set) var busy = false
    var didFinish: (() -> Void)?
    var report: (String) -> Void
    init(resolver: NativePathResolving = NativePathResolver(), mover: NativeFileDragMoving = NativeFileDragMover(),
         report: @escaping (String) -> Void) {
        self.resolver = resolver; self.mover = mover; self.report = report
    }
    @discardableResult
    func submit(_ plan: NativeFileDragPlan, isCurrent: @escaping () -> Bool,
                refresh: @escaping () -> Void, cancel: @escaping () -> Void) -> Bool {
        precondition(Thread.isMainThread)
        guard !busy, plan.valid else { return false }
        busy = true
        worker.async {
            var completed = 0
            var failure: Error?
            do {
                try self.identity(plan)
                let mounts = try self.resolver.mounts()
                guard nativeValidMounts(mounts), mounts.contains(plan.destination.mount) else { throw bridgeError("CloudMount 连接已变化。") }
                let status = try self.resolver.status(plan.destination.mount)
                guard status.mountID == plan.destination.mount.mountID, status.root == plan.destination.mount.root,
                      status.initialized, !status.identityBlocked else { throw bridgeError("CloudMount 挂载身份或状态无法确认。") }
                try self.resolver.validate(plan.destination)
                for source in plan.sources { try self.resolver.validate(source) }
                try self.mover.preflight(plan)
                try self.identity(plan)
                for (source, target) in zip(plan.sources, plan.targets) {
                    try self.identity(plan)
                    // Recheck paths after preflight and immediately before
                    // each move. No overwrite or remote exporter fallback.
                    try self.resolver.validate(plan.destination)
                    try self.resolver.validate(source)
                    try self.identity(plan)
                    try self.mover.move(source, to: target)
                    completed += 1
                    try self.identity(plan)
                }
            } catch { failure = error }
            let count = completed, error = failure
            DispatchQueue.main.async {
                defer { self.busy = false; self.didFinish?() }
                let current = isCurrent() && self.resolver.generations()[plan.destination.mount.root] == plan.destination.generation
                if count > 0 && current { refresh() } else { cancel() }
                if let error { self.report("已移动 \(count)/\(plan.sources.count) 个项目；已停止剩余移动。\n" + error.localizedDescription) }
            }
        }
        return true
    }
    private func identity(_ plan: NativeFileDragPlan) throws {
        guard resolver.generations()[plan.destination.mount.root] == plan.destination.generation else {
            throw bridgeError("CloudMount 已卸载或重新挂载，请重新拖动项目。")
        }
    }
}

final class NativeFileDrag {
    static let shared = NativeFileDrag()
    private let tickets = NativeFileDragTickets()
    private var mounts: [NativeMount] = []
    private var roots: [String] = []
    private var eventGenerations: [String: String] = [:]
    private var sampled = -Double.infinity
    private lazy var pipeline = NativeFileDragPipeline { [weak self] in self?.report($0) }
    var prepare: ((NSViewController) -> NativeOutlineRefresh?)?
    var report: (String) -> Void = { message in
        let alert = NSAlert(); alert.messageText = "CloudMount 移动未完成"; alert.informativeText = message
        alert.addButton(withTitle: "好")
        if let window = NSApp.keyWindow, window.attachedSheet == nil { alert.beginSheetModal(for: window) }
    }

    /// Pass nextGenerations from the SAME authenticated watch event as next.
    /// Never mint a generation by reading the kernel for an older mount list.
    func remember(_ next: [NativeMount], generations: [UUID: String] = [:]) {
        precondition(Thread.isMainThread)
        guard nativeValidMounts(next) else {
            mounts = []; eventGenerations = [:]; tickets.clear(); sampled = -.infinity; return
        }
        for mount in next where !roots.contains(mount.root) { roots.append(mount.root) }
        if roots.count > 512 { roots = Array(roots.suffix(512)) }
        guard generations.count == next.count,
              next.allSatisfy({ generations[$0.mountID].map { !$0.isEmpty && $0.utf8.count <= 80 } == true }) else {
            mounts = []; eventGenerations = [:]; tickets.clear(); sampled = -.infinity; return
        }
        let expected = Dictionary(uniqueKeysWithValues: next.map { ($0.root, generations[$0.mountID]!) })
        if mounts != next || eventGenerations != expected { tickets.clear() }
        mounts = next; eventGenerations = expected; sampled = ProcessInfo.processInfo.systemUptime
    }

    /// Intersect an event-bound identity with MNT_NOWAIT; a remount cannot
    /// authorize an old mount UUID/root simply because a new fsid exists there.
    func verifiedGenerations(_ current: [String: String]) -> [String: String] {
        guard nativeSnapshotIsFresh(sampled, maximumAge: 35) else { return [:] }
        return eventGenerations.filter { current[$0.key] == $0.value }
    }

    func writer(node: Any, source: NSOutlineView, original: NSPasteboardWriting?) -> NSPasteboardWriting? {
        guard nativeSnapshotIsFresh(sampled, maximumAge: 35),
              case .items(let items) = NativePathCapture.capture([node], mounts: mounts, roots: roots, generations: verifiedGenerations(nativeMountGenerations())),
              let item = items.first, let key = tickets.issue(item, source: source, now: ProcessInfo.processInfo.systemUptime) else { return original }
        return NativeFileDragWriter(original: original, token: key)
    }

    static func tokens(_ pasteboard: NSPasteboard) -> [String]? {
        guard let items = pasteboard.pasteboardItems, !items.isEmpty, items.count <= 256 else { return nil }
        var values: [String] = []
        for item in items {
            guard let value = item.string(forType: NativeFileDragTickets.type), value.utf8.count == 36 else { return nil }
            values.append(value)
        }
        return values
    }

    private func claimed(_ info: NSDraggingInfo, controller: NSViewController, item: AnyObject?) -> Bool {
        if info.draggingPasteboard.types?.contains(NativeFileDragTickets.type) == true { return true }
        if let item, NativeOpenCapture.owns(item, roots: roots) { return true }
        if let root = nativeField(controller, "root"), NativeOpenCapture.owns(root, roots: roots) { return true }
        return false
    }

    private func plan(_ info: NSDraggingInfo, controller: NSViewController, item: AnyObject?, index: Int,
                      option: Bool) -> NativeFileDragPlan? {
        guard !pipeline.busy, nativeSnapshotIsFresh(sampled, maximumAge: 35), index == NSOutlineViewDropOnItemIndex,
              NativeFileDragPlan.operation(mask: info.draggingSourceOperationMask, option: option) == .move,
              !NativeDeleteShortcut.isEditing(in: controller), let source = info.draggingSource as? NSOutlineView,
              let tokens = Self.tokens(info.draggingPasteboard) else { return nil }
        let generations = verifiedGenerations(nativeMountGenerations())
        guard let sources = tickets.resolve(tokens, source: source, mounts: mounts, generations: generations,
                                            now: ProcessInfo.processInfo.systemUptime),
              let target = item ?? nativeField(controller, "root") as AnyObject?,
              case .items(let values) = NativePathCapture.capture([target], mounts: mounts, roots: roots, generations: generations),
              let destination = values.first else { return nil }
        let result = NativeFileDragPlan(sources: sources, destination: destination)
        return result.valid ? result : nil
    }

    /// nil means native/unrelated; an empty operation means owned and rejected.
    func validate(_ info: NSDraggingInfo, controller: NSViewController, item: AnyObject?, index: Int, option: Bool) -> NSDragOperation? {
        guard claimed(info, controller: controller, item: item) else { return nil }
        return plan(info, controller: controller, item: item, index: index, option: option) == nil ? [] : .move
    }

    /// nil preserves the original acceptDrop, false rejects, true acknowledges
    /// an asynchronous in-process job. No original acceptDrop runs for our job.
    func accept(_ info: NSDraggingInfo, controller: NSViewController, item: AnyObject?, index: Int, option: Bool) -> Bool? {
        guard claimed(info, controller: controller, item: item) else { return nil }
        if option { report("暂不支持按住 Option 复制；未移动任何项目。请松开 Option 后拖动以移动。"); return false }
        guard let plan = plan(info, controller: controller, item: item, index: index, option: option),
              let tokens = Self.tokens(info.draggingPasteboard),
              let root = nativeField(controller, "root"), let identity = NativeOutlineRoot(root, mounts: mounts),
              let callback = nativeField(controller, "onRefresh") as? (() -> Void),
              let restoration = prepare?(controller) else { return false }
        let view = controller.view
        let window = view.window
        guard window != nil else { restoration.stop(); return false }
        let accepted = pipeline.submit(plan, isCurrent: { [weak self, weak controller, weak view, weak window] in
            guard let self, let controller, let view, let window, controller.view === view, view.window === window,
                  self.mounts.contains(plan.destination.mount), self.eventGenerations[plan.destination.mount.root] == plan.destination.generation,
                  let root = nativeField(controller, "root"), NativeOutlineRoot(root, mounts: self.mounts) == identity else { return false }
            return true
        }, refresh: {
            restoration.begin() // capture was before mutation; arm before callback
            callback()
        }, cancel: { restoration.stop() })
        if accepted { tickets.consume(tokens) } else { restoration.stop() }
        return accepted
    }

    private static var installed: UInt8 = 0

    /// Install AFTER favorites and NativeOutlineHooks.installMutations. Being
    /// outermost avoids the native synchronous wrapper's second restoration.
    /// List only: 0.1.17 has no grid acceptDrop implementation to wrap.
    @discardableResult
    static func install(on cls: AnyClass, prepare: @escaping (NSViewController) -> NativeOutlineRefresh?) -> Bool {
        if objc_getAssociatedObject(cls, &installed) != nil { return true }
        let writer = NSSelectorFromString("outlineView:pasteboardWriterForItem:")
        let validate = NSSelectorFromString("outlineView:validateDrop:proposedItem:proposedChildIndex:")
        let accept = NSSelectorFromString("outlineView:acceptDrop:item:childIndex:")
        let loaded = NSSelectorFromString("viewDidLoad")
        // Metadata/nm: writer @32, validate Q48, accept B48; NSInteger is q.
        guard let wm = class_getInstanceMethod(cls, writer), NativeFavoritesDrag.signature(wm, result: "@", arguments: ["@", "@"]),
              let vm = class_getInstanceMethod(cls, validate), NativeFavoritesDrag.signature(vm, result: "Q", arguments: ["@", "@", "@", "q"]),
              let am = class_getInstanceMethod(cls, accept), NativeFavoritesDrag.signature(am, result: "B", arguments: ["@", "@", "@", "q"]),
              let lm = class_getInstanceMethod(cls, loaded), NativeFavoritesDrag.signature(lm, result: "v", arguments: []) else { return false }
        shared.prepare = prepare
        typealias Writer = @convention(c) (AnyObject, Selector, NSOutlineView, AnyObject) -> AnyObject?
        typealias Validate = @convention(c) (AnyObject, Selector, NSOutlineView, AnyObject, AnyObject?, Int) -> UInt
        typealias Accept = @convention(c) (AnyObject, Selector, NSOutlineView, AnyObject, AnyObject?, Int) -> Bool
        typealias Load = @convention(c) (AnyObject, Selector) -> Void
        let oldWriter = unsafeBitCast(method_getImplementation(wm), to: Writer.self)
        let oldValidate = unsafeBitCast(method_getImplementation(vm), to: Validate.self)
        let oldAccept = unsafeBitCast(method_getImplementation(am), to: Accept.self)
        let oldLoad = unsafeBitCast(method_getImplementation(lm), to: Load.self)
        let writerBlock: @convention(block) (AnyObject, NSOutlineView, AnyObject) -> AnyObject? = { object, outline, node in
            let original = oldWriter(object, writer, outline, node) as? NSPasteboardWriting
            guard outline.dataSource as AnyObject? === object else { return original as AnyObject? }
            return shared.writer(node: node, source: outline, original: original) as AnyObject?
        }
        let validateBlock: @convention(block) (AnyObject, NSOutlineView, AnyObject, AnyObject?, Int) -> UInt = { object, outline, info, item, index in
            if let controller = object as? NSViewController, outline.delegate as AnyObject? === object,
               let drag = info as? NSDraggingInfo,
               let result = shared.validate(drag, controller: controller, item: item, index: index,
                                            option: NSEvent.modifierFlags.contains(.option)) { return result.rawValue }
            return oldValidate(object, validate, outline, info, item, index)
        }
        let acceptBlock: @convention(block) (AnyObject, NSOutlineView, AnyObject, AnyObject?, Int) -> Bool = { object, outline, info, item, index in
            if let controller = object as? NSViewController, outline.delegate as AnyObject? === object,
               let drag = info as? NSDraggingInfo,
               let result = shared.accept(drag, controller: controller, item: item, index: index,
                                          option: NSEvent.modifierFlags.contains(.option)) { return result }
            return oldAccept(object, accept, outline, info, item, index)
        }
        let loadBlock: @convention(block) (AnyObject) -> Void = { object in
            oldLoad(object, loaded)
            guard let controller = object as? NSViewController else { return }
            for outline in nativeDescendants(controller.view, as: NSOutlineView.self) where outline.delegate as AnyObject? === object {
                outline.registerForDraggedTypes(Array(Set(outline.registeredDraggedTypes + [NativeFileDragTickets.type])))
            }
        }
        func replace(_ selector: Selector, _ method: Method, _ block: IMP) {
            if !class_addMethod(cls, selector, block, method_getTypeEncoding(method)) { method_setImplementation(class_getInstanceMethod(cls, selector)!, block) }
        }
        replace(writer, wm, imp_implementationWithBlock(writerBlock))
        replace(validate, vm, imp_implementationWithBlock(validateBlock))
        replace(accept, am, imp_implementationWithBlock(acceptBlock))
        replace(loaded, lm, imp_implementationWithBlock(loadBlock))
        objc_setAssociatedObject(cls, &installed, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return true
    }
}
