import AppKit
import ObjectiveC
import Darwin
import OSLog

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
        guard now.isFinite, entries.count < 512, NativeFileDragPlan.safe(item), !item.path.isEmpty else { return nil }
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

/// Local pasteboards carry only file URLs; file types and access are checked
/// off main. A URL is never converted to a shell command or remote endpoint.
struct NativeLocalDragItem: Equatable {
    let url: URL
    var valid: Bool {
        url.isFileURL && (url.host == nil || url.host == "" || url.host == "localhost") &&
        url.query == nil && url.fragment == nil && url.path == url.standardizedFileURL.path &&
        url.path != "/" && !url.path.contains("\\") &&
        url.path.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil &&
        NativeSelection.relativePath(url.lastPathComponent) == url.lastPathComponent
    }
}

struct NativeFileDragPlan {
    let sources: [NativeOpenItem]
    let destination: NativeOpenItem
    var copy = false
    var localSources: [NativeLocalDragItem] = []
    var sourceURLs: [URL] { sources.map(\.url) + localSources.map(\.url) }
    var count: Int { sourceURLs.count }
    var operation: NSDragOperation { copy ? .copy : .move }

    static func safe(_ item: NativeOpenItem) -> Bool {
        NativePathCapture.valid([item]) && !item.path.contains("\\")
    }
    var targets: [NativeOpenItem] {
        sourceURLs.enumerated().map { index, url in
            let name = url.lastPathComponent
            return NativeOpenItem(mount: destination.mount, path: destination.path.isEmpty ? name : destination.path + "/" + name,
                generation: destination.generation, isDirectory: index < sources.count ? sources[index].isDirectory : false)
        }
    }
    var valid: Bool {
        guard Self.safe(destination), destination.isDirectory, !destination.mount.readOnly,
              count > 0, count <= 256, sources.isEmpty != localSources.isEmpty else { return false }
        if !sources.isEmpty {
            guard NativePathCapture.valid(sources), sources.allSatisfy({ Self.safe($0) && !$0.path.isEmpty }),
                  copy || sources.allSatisfy({ !$0.mount.readOnly && $0.mount == destination.mount && $0.generation == destination.generation }) else { return false }
        } else {
            guard copy, localSources.allSatisfy(\.valid) else { return false }
        }
        let paths = sourceURLs.map { $0.path }
        guard Set(paths).count == paths.count else { return false }
        for path in paths {
            if destination.url.path == path || destination.url.path.hasPrefix(path + "/") { return false }
            if paths.contains(where: { $0 != path && $0.hasPrefix(path + "/") }) { return false }
        }
        let next = targets
        return next.allSatisfy(Self.safe) && Set(next.map(\.path)).count == next.count &&
            !zip(sourceURLs, next).contains(where: { $0.path == $1.url.path })
    }
    static func operation(mask: NSDragOperation, option: Bool) -> NSDragOperation {
        if option { return mask.contains(.copy) ? .copy : [] }
        return mask.contains(.move) ? .move : (mask.contains(.copy) ? .copy : [])
    }
}

protocol NativeFileDragMoving {
    func preflight(_ plan: NativeFileDragPlan) throws
    func move(_ source: NativeOpenItem, to target: NativeOpenItem) throws
    func copy(_ source: URL, to target: NativeOpenItem) throws
}

extension NativeFileDragMoving {
    func copy(_ source: URL, to target: NativeOpenItem) throws { try NativeFileDragMover().copy(source, to: target) }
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
            try NativePathResolver().validate(Self.sourceForValidation(source, copy: plan.copy))
        }
        // Copy walks metadata first so a symlink or special file in a directory
        // never becomes an implicit read outside the user's dragged tree.
        if plan.copy { for url in plan.sourceURLs { try Self.validateTree(url) } }
        for target in plan.targets { try absent(target) }
    }
    func move(_ source: NativeOpenItem, to target: NativeOpenItem) throws {
        // FileManager.moveItem refuses an existing destination; never remove
        // it, replace it or fall back to copy+delete in application code.
        try absent(target)
        try FileManager.default.moveItem(at: source.url, to: target.url)
    }
    static func sourceForValidation(_ item: NativeOpenItem, copy: Bool) throws -> NativeOpenItem {
        guard copy else { return item }
        var metadata = stat()
        guard lstat(item.url.path, &metadata) == 0 else { throw bridgeError("无法读取复制来源。") }
        return NativeOpenItem(mount: item.mount, path: item.path, generation: item.generation,
                              isDirectory: metadata.st_mode & S_IFMT == S_IFDIR)
    }
    static func validateTree(_ url: URL) throws {
        guard NativeLocalDragItem(url: url).valid else { throw bridgeError("拖入的本机路径无效。") }
        var path = ""
        for component in url.path.split(separator: "/") {
            path += "/" + component
            var info = stat()
            guard lstat(path, &info) == 0, info.st_mode & S_IFMT != S_IFLNK else { throw bridgeError("来源包含符号链接或不可访问路径，未复制。") }
        }
        func verify(_ candidate: URL) throws {
            var info = stat()
            guard lstat(candidate.path, &info) == 0,
                  [mode_t(S_IFREG), mode_t(S_IFDIR)].contains(info.st_mode & S_IFMT) else {
                throw bridgeError("来源包含符号链接或特殊文件，未复制。")
            }
        }
        try verify(url)
        var info = stat(); guard lstat(url.path, &info) == 0 else { throw bridgeError("无法读取来源。") }
        if info.st_mode & S_IFMT == S_IFDIR {
            var failure: Error?
            guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil,
                errorHandler: { _, error in failure = error; return false }) else { throw bridgeError("无法读取来源目录。") }
            var count = 0
            for case let child as URL in enumerator {
                count += 1
                guard count <= 1_000_000 else { throw bridgeError("目录项目过多，请分批复制。") }
                try verify(child)
            }
            if let failure { throw failure }
        }
    }
    func copy(_ source: URL, to target: NativeOpenItem) throws {
        try absent(target)
        try FileManager.default.copyItem(at: source, to: target.url)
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
            var copyingTarget: NativeOpenItem?
            do {
                try self.identity(plan)
                let mounts = try self.resolver.mounts()
                guard nativeValidMounts(mounts), mounts.contains(plan.destination.mount), plan.sources.allSatisfy({ mounts.contains($0.mount) }) else { throw bridgeError("CloudMount 连接已变化。") }
                var checked = Set<UUID>()
                for mount in [plan.destination.mount] + plan.sources.map(\.mount) where checked.insert(mount.mountID).inserted {
                    let status = try self.resolver.status(mount)
                    guard status.mountID == mount.mountID, status.root == mount.root,
                          status.initialized, !status.identityBlocked else { throw bridgeError("无法确认 CloudMount 连接的状态。") }
                }
                try self.resolver.validate(plan.destination)
                for source in plan.sources { try self.resolver.validate(NativeFileDragMover.sourceForValidation(source, copy: plan.copy)) }
                try self.mover.preflight(plan)
                try self.identity(plan)
                for (index, target) in plan.targets.enumerated() {
                    try self.identity(plan)
                    // Recheck paths after preflight and immediately before
                    // each move. No overwrite or remote exporter fallback.
                    try self.resolver.validate(plan.destination)
                    if index < plan.sources.count { try self.resolver.validate(NativeFileDragMover.sourceForValidation(plan.sources[index], copy: plan.copy)) }
                    try self.identity(plan)
                    if plan.copy {
                        copyingTarget = target
                        try self.mover.copy(plan.sourceURLs[index], to: target)
                        copyingTarget = nil
                    }
                    else { try self.mover.move(plan.sources[index], to: target) }
                    completed += 1
                    try self.identity(plan)
                }
            } catch { failure = error }
            let count = completed, error = failure, partial = copyingTarget
            DispatchQueue.main.async {
                defer { self.busy = false; self.didFinish?() }
                let current = isCurrent() && self.resolver.generations()[plan.destination.mount.root] == plan.destination.generation
                if (count > 0 || partial != nil) && current { refresh() } else { cancel() }
                if let error {
                    let detail = partial.map { "复制“\($0.path)”未完成，目标可能包含部分内容；请检查后再重试。\n" } ?? ""
                    self.report("已完成 \(count)/\(plan.count) 个项目；已停止剩余操作。\n" + detail + error.localizedDescription)
                }
            }
        }
        return true
    }
    private func identity(_ plan: NativeFileDragPlan) throws {
        let expected = [plan.destination] + plan.sources
        let current = resolver.generations()
        guard expected.allSatisfy({ current[$0.mount.root] == $0.generation }) else {
            throw bridgeError("CloudMount 连接已断开或重新连接过，请重新拖动项目。")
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
    private let logger = Logger(subsystem: "com.sigurd.cloudmount", category: "SheruFileDrag")
    private var diagnosticCounts: [String: Int] = [:]
    // Bounded flags only: no names, paths, pasteboard contents or identities.
    private func diagnostic(_ phase: String, _ flags: String) {
        guard diagnosticCounts.values.reduce(0, +) < 160, diagnosticCounts[phase, default: 0] < 16 else { return }
        diagnosticCounts[phase, default: 0] += 1
        logger.notice("FileDrag phase=\(phase, privacy: .public) \(flags, privacy: .public)")
    }
    private lazy var pipeline = NativeFileDragPipeline { [weak self] in self?.report($0) }
    var prepare: ((NSViewController) -> NativeOutlineRefresh?)?
    var report: (String) -> Void = { message in
        let alert = NSAlert(); alert.messageText = "CloudMount 文件操作未完成"; alert.informativeText = message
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

    func writer(node: Any, source: AnyObject, original: NSPasteboardWriting?) -> NSPasteboardWriting? {
        diagnostic("writer", "fresh=\(nativeSnapshotIsFresh(sampled, maximumAge: 35)) mounts=\(mounts.count) outline=\(source is NSOutlineView)")
        guard nativeSnapshotIsFresh(sampled, maximumAge: 35),
              case .items(let items) = NativePathCapture.capture([node], mounts: mounts, roots: roots, generations: verifiedGenerations(nativeMountGenerations())),
              let item = items.first, let key = tickets.issue(item, source: source, now: ProcessInfo.processInfo.systemUptime) else { diagnostic("issue", "accepted=false"); return original }
        diagnostic("issue", "accepted=true")
        if let outline = source as? NSOutlineView { outline.setDraggingSourceOperationMask([.copy, .move, .generic], forLocal: true) }
        if let grid = source as? NSCollectionView { grid.setDraggingSourceOperationMask([.copy, .move, .generic], forLocal: true) }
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
        diagnostic("plan", "busy=\(pipeline.busy) fresh=\(nativeSnapshotIsFresh(sampled, maximumAge: 35)) index=\(index) editing=\(NativeDeleteShortcut.isEditing(in: controller)) mask=\(info.draggingSourceOperationMask.rawValue) option=\(option)")
        guard !pipeline.busy, nativeSnapshotIsFresh(sampled, maximumAge: 35), index == NSOutlineViewDropOnItemIndex,
              !NativeDeleteShortcut.isEditing(in: controller), let root = nativeField(controller, "root"),
              let location = NativeNavigationLocation.root(root) else { diagnostic("reject", "gate"); return nil }
        // Never drop into the previous browser during asynchronous navigation.
        if let host = NativeNavigation.host(controller) {
            guard nativeField(host, "currentLocation").flatMap(NativeNavigationLocation.init) == location else { diagnostic("reject", "navigation"); return nil }
        }
        let generations = verifiedGenerations(nativeMountGenerations())
        let target = item ?? root as AnyObject
        guard case .items(let values) = NativePathCapture.capture([target], mounts: mounts, roots: roots, generations: generations),
              let destination = values.first, destination.isDirectory else { diagnostic("reject", "destination"); return nil }
        let result: NativeFileDragPlan
        if info.draggingPasteboard.types?.contains(NativeFileDragTickets.type) == true {
            guard let source = info.draggingSource as AnyObject?, let tokens = Self.tokens(info.draggingPasteboard),
                  let sources = tickets.resolve(tokens, source: source, mounts: mounts, generations: generations,
                                               now: ProcessInfo.processInfo.systemUptime) else { diagnostic("reject", "ticket sourceOutline=\(info.draggingSource is NSOutlineView) sourceGrid=\(info.draggingSource is NSCollectionView)"); return nil }
            let copy = option || sources.contains { $0.mount != destination.mount || $0.mount.readOnly }
            guard info.draggingSourceOperationMask.contains(copy ? .copy : .move) else { diagnostic("reject", "mask copy=\(copy)"); return nil }
            result = NativeFileDragPlan(sources: sources, destination: destination, copy: copy)
        } else {
            guard info.draggingSourceOperationMask.contains(.copy),
                  let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
                  !urls.isEmpty, urls.count <= 256 else { return nil }
            var sources: [NativeOpenItem] = [], locals: [NativeLocalDragItem] = []
            for url in urls {
                guard NativeLocalDragItem(url: url).valid else { return nil }
                if let (mount, path) = NativeSelection.local(url: url, mounts: mounts) {
                    guard let generation = generations[mount.root] else { return nil }
                    // External file URLs have no trustworthy directory flag. The
                    // worker verifies the actual type; copy needs no source mutation.
                    sources.append(NativeOpenItem(mount: mount, path: path, generation: generation, isDirectory: false))
                } else {
                    guard !roots.contains(where: { url.path == $0 || url.path.hasPrefix($0 + "/") }) else { return nil }
                    locals.append(NativeLocalDragItem(url: url))
                }
            }
            // Mixed mounted/unmanaged batches are ambiguous; split the drag.
            guard sources.isEmpty || locals.isEmpty else { return nil }
            result = NativeFileDragPlan(sources: sources, destination: destination, copy: true, localSources: locals)
        }
        diagnostic("result", "valid=\(result.valid) copy=\(result.copy)")
        return result.valid ? result : nil
    }

    /// nil means native/unrelated; an empty operation means owned and rejected.
    func validate(_ info: NSDraggingInfo, controller: NSViewController, item: AnyObject?, index: Int, option: Bool) -> NSDragOperation? {
        diagnostic("validate", "claimed=\(claimed(info, controller: controller, item: item)) private=\(info.draggingPasteboard.types?.contains(NativeFileDragTickets.type) == true)")
        guard claimed(info, controller: controller, item: item) else { return nil }
        return plan(info, controller: controller, item: item, index: index, option: option)?.operation ?? []
    }

    /// nil preserves the original acceptDrop, false rejects, true acknowledges
    /// an asynchronous in-process job. No original acceptDrop runs for our job.
    func accept(_ info: NSDraggingInfo, controller: NSViewController, item: AnyObject?, index: Int, option: Bool) -> Bool? {
        diagnostic("accept", "entered=true")
        guard claimed(info, controller: controller, item: item) else { return nil }
        guard let plan = plan(info, controller: controller, item: item, index: index, option: option),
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
        if accepted { if let tokens = Self.tokens(info.draggingPasteboard) { tickets.consume(tokens) } } else { restoration.stop() }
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
                outline.registerForDraggedTypes(Array(Set(outline.registeredDraggedTypes + [NativeFileDragTickets.type, .fileURL])))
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
