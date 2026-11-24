import AppKit
import ObjectiveC
import Darwin
import OSLog

/// The pasteboard carries only an unguessable, short-lived lookup key. Paths,
/// UUIDs and directory flags always come from our process's captured nodes.
final class NativeFavoritesDragTickets {
    static let type = NSPasteboard.PasteboardType("com.sigurd.cloudmount.favorite-directory")
    private struct Ticket {
        weak var source: AnyObject?
        let selection: NativeSelection
        let created: TimeInterval
    }
    private var tickets: [String: Ticket] = [:]
    let lifetime: TimeInterval = 45

    func issue(_ selection: NativeSelection, source: AnyObject, now: TimeInterval) -> String? {
        tickets = tickets.filter { $0.value.source != nil && now >= $0.value.created && now - $0.value.created < lifetime }
        guard tickets.count < 512, selection.directoriesOnly, selection.paths.count == 1,
              nativeValidMounts([selection.mount]), !selection.generation.isEmpty,
              selection.paths.allSatisfy({ NativeSelection.relativePath($0) == $0 }) else { return nil }
        let token = UUID().uuidString
        tickets[token] = Ticket(source: source, selection: selection, created: now)
        return token
    }

    func selection(tokens: [String], source: AnyObject?, mounts: [NativeMount], now: TimeInterval,
                   generation: (String) -> String?) -> NativeSelection? {
        guard let source, nativeValidMounts(mounts), !tokens.isEmpty, tokens.count <= 256,
              Set(tokens).count == tokens.count else { return nil }
        var targets: [(NativeMount, String)] = []
        var expected: String?
        for token in tokens {
            guard token.utf8.count == 36, let ticket = tickets[token], ticket.source === source,
                  now >= ticket.created, now - ticket.created < lifetime,
                  mounts.contains(ticket.selection.mount),
                  generation(ticket.selection.mount.root) == ticket.selection.generation,
                  expected == nil || expected == ticket.selection.generation else { return nil }
            expected = ticket.selection.generation
            targets.append((ticket.selection.mount, ticket.selection.paths[0]))
        }
        guard var selection = NativeSelection.make(targets), let expected else { return nil }
        selection.generation = expected; selection.directoriesOnly = true
        return selection
    }

    func consume(_ tokens: [String]) { for token in tokens { tickets.removeValue(forKey: token) } }
    func clear() { tickets.removeAll() }
}

private final class NativeFavoritesDragWriter: NSObject, NSPasteboardWriting {
    private let original: NSPasteboardWriting?
    private let token: String
    init(original: NSPasteboardWriting?, token: String) { self.original = original; self.token = token }
    func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        [NativeFavoritesDragTickets.type] + (original?.writableTypes(for: pasteboard) ?? []).filter { $0 != NativeFavoritesDragTickets.type }
    }
    func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        type == NativeFavoritesDragTickets.type ? token : original?.pasteboardPropertyList(forType: type)
    }
    func writingOptions(forType type: NSPasteboard.PasteboardType, pasteboard: NSPasteboard) -> NSPasteboard.WritingOptions {
        type == NativeFavoritesDragTickets.type ? [] : original?.writingOptions?(forType: type, pasteboard: pasteboard) ?? []
    }
}

enum NativeFavoritesDragDirectory {
    /// Worker-only, metadata-only validation. Walk from / so neither the root
    /// nor any ancestor/descendant can hide a symlink. Never list/read contents.
    static func validate(_ selection: NativeSelection, generation: (String) -> String? = nativeMountGeneration) throws {
        guard selection.directoriesOnly, nativeValidMounts([selection.mount]),
              !selection.paths.isEmpty, selection.paths.count <= 256,
              selection.paths.allSatisfy({ NativeSelection.relativePath($0) == $0 }),
              generation(selection.mount.root) == selection.generation else { throw bridgeError("拖放连接已变化，请重新拖动文件夹。") }
        var root = Darwin.open("/", O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard root >= 0 else { throw bridgeError("无法确认这个连接的文件夹。") }
        defer { close(root) }
        for component in selection.mount.root.split(separator: "/").map(String.init) {
            let next = openat(root, component, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw bridgeError("连接的文件夹路径里有替身（符号链接），或者打不开。") }
            close(root); root = next
        }
        func matches(_ descriptor: Int32) -> Bool {
            var filesystem = statfs()
            return fstatfs(descriptor, &filesystem) == 0 && "\(filesystem.f_fsid.val.0):\(filesystem.f_fsid.val.1)" == selection.generation
        }
        guard matches(root) else { throw bridgeError("连接已断开或重新连接过。") }
        for path in selection.paths {
            var descriptor = dup(root)
            guard descriptor >= 0 else { throw bridgeError("无法验证文件夹。") }
            defer { close(descriptor) }
            for component in path.split(separator: "/").map(String.init) {
                let next = openat(descriptor, component, O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard next >= 0 else { throw bridgeError("收藏仅接受可访问的文件夹，路径不能包含符号链接。") }
                close(descriptor); descriptor = next
                guard matches(descriptor) else { throw bridgeError("这个文件夹不在当前连接里。") }
            }
        }
        guard generation(selection.mount.root) == selection.generation else { throw bridgeError("拖放期间连接已变化，请重新拖动文件夹。") }
    }
}

final class NativeFavoritesDrag {
    static let shared = NativeFavoritesDrag()
    private let tickets = NativeFavoritesDragTickets()
    private var mounts: [NativeMount] = []
    private var sampled = -Double.infinity
    private let worker = DispatchQueue(label: "com.sigurd.cloudmount.sheru-favorites-drag", qos: .utility)
    private var pending = false
    private let logger = Logger(subsystem: "com.sigurd.cloudmount", category: "SheruFavoritesDrag")
    private var diagnosticCounts: [String: Int] = [:]
    private var diagnosticTotal = 0

    /// Main-thread hook diagnostics only: at most 16 records per phase and
    /// 160 overall per process. Values are flags/counts, never node identity,
    /// names, URLs, UUIDs, pasteboard contents or generation strings.
    private func diagnostic(_ phase: String, _ flags: String) {
        guard diagnosticTotal < 160, diagnosticCounts[phase, default: 0] < 16 else { return }
        diagnosticCounts[phase, default: 0] += 1; diagnosticTotal += 1
        logger.notice("FavoritesDrag phase=\(phase, privacy: .public) \(flags, privacy: .public)")
    }

    /// Feed only the bridge's authenticated session/kernel mount snapshots.
    /// Passing [] on disconnect invalidates outstanding drags immediately.
    func remember(_ mounts: [NativeMount]) {
        let valid = nativeValidMounts(mounts)
        if !sampled.isFinite || self.mounts != mounts { diagnostic("remember", "valid=\(valid) count=\(mounts.count)") }
        guard valid else { self.mounts = []; sampled = -.infinity; tickets.clear(); return }
        self.mounts = mounts; sampled = ProcessInfo.processInfo.systemUptime
    }

    func writer(node: Any, source: NSView, original: NSPasteboardWriting?) -> NSPasteboardWriting? {
        let fresh = nativeSnapshotIsFresh(sampled, maximumAge: 35)
        let directory = NativeFavorites.accepts([node])
        let target = fresh && directory ? NativeBadges.target(node, mounts: mounts) : nil
        let mount = target.flatMap { value in mounts.first { $0.mountID == value.mountID } }
        let generation = mount.flatMap { nativeMountGeneration($0.root) }
        diagnostic("source", "grid=\(source is NSCollectionView) original=\(original != nil) fresh=\(fresh) directory=\(directory) target=\(target != nil) generation=\(generation != nil)")
        guard fresh, directory, let target, let mount, let generation else { return original }
        var selection = NativeSelection(mount: mount, paths: [target.path])
        selection.generation = generation; selection.directoriesOnly = true
        guard let token = tickets.issue(selection, source: source, now: ProcessInfo.processInfo.systemUptime) else {
            diagnostic("issue", "issued=false"); return original
        }
        diagnostic("issue", "issued=true root=\(target.path.isEmpty)")
        return NativeFavoritesDragWriter(original: original, token: token)
    }

    static func tokens(_ pasteboard: NSPasteboard) -> [String]? {
        guard let items = pasteboard.pasteboardItems, !items.isEmpty, items.count <= 256 else { return nil }
        var result: [String] = []
        for item in items {
            guard let value = item.string(forType: NativeFavoritesDragTickets.type), value.utf8.count == 36 else { return nil }
            result.append(value)
        }
        return result
    }

    static func isFavoritesDestination(controller: AnyObject, item: AnyObject?) -> Bool {
        guard let group = nativeField(controller, "favoritesGroup") as AnyObject? else { return false }
        // Also permit dropping on a favorite row, but never a device, connector,
        // unrelated group or the outline's implicit root.
        if group === item { return true }
        guard let item, let children = nativeField(group, "children") as? [AnyObject] else { return false }
        return children.prefix(4096).contains { $0 === item }
    }

    private func selection(_ info: NSDraggingInfo) -> (NativeSelection, [String])? {
        let fresh = nativeSnapshotIsFresh(sampled, maximumAge: 35)
        let tokens = Self.tokens(info.draggingPasteboard)
        let source = info.draggingSource as AnyObject?
        diagnostic("selection", "pending=\(pending) fresh=\(fresh) tokens=\(tokens?.count ?? 0) localSource=\(source != nil) outline=\(source is NSOutlineView) grid=\(source is NSCollectionView)")
        guard !pending, fresh, let tokens, let source,
              let selected = tickets.selection(tokens: tokens, source: source, mounts: mounts,
                  now: ProcessInfo.processInfo.systemUptime, generation: nativeMountGeneration) else {
            diagnostic("resolve", "accepted=false"); return nil
        }
        diagnostic("resolve", "accepted=true")
        return (selected, tokens)
    }

    static func operation(_ mask: NSDragOperation) -> NSDragOperation {
        // Sheru's list exposes Generic|Move for local drags. Favorites creates
        // a link only; never acknowledge Move (which could remove the source).
        if mask.contains(.copy) { return .copy }
        return mask.contains(.generic) ? .generic : []
    }

    func validate(_ info: NSDraggingInfo, controller: AnyObject, item: AnyObject?) -> NSDragOperation {
        let operation = Self.operation(info.draggingSourceOperationMask)
        let destination = Self.isFavoritesDestination(controller: controller, item: item)
        diagnostic("validate", "operation=\(operation.rawValue) mask=\(info.draggingSourceOperationMask.rawValue) destination=\(destination) item=\(item != nil) group=\(nativeField(controller, "favoritesGroup") != nil)")
        guard !operation.isEmpty, destination,
              selection(info) != nil else { return [] }
        return operation
    }

    func accept(_ info: NSDraggingInfo, controller: NSViewController, item: AnyObject?) -> Bool {
        diagnostic("accept", "copy=\(info.draggingSourceOperationMask.contains(.copy)) destination=\(Self.isFavoritesDestination(controller: controller, item: item))")
        guard !Self.operation(info.draggingSourceOperationMask).isEmpty, Self.isFavoritesDestination(controller: controller, item: item),
              let (selected, tokens) = selection(info) else { return false }
        tickets.consume(tokens); pending = true
        worker.async { [weak controller] in
            var failure: Error?
            do {
                guard try NativeCLI.mounts().contains(selected.mount) else { throw bridgeError("连接已变化，请重新拖动文件夹。") }
                try NativeFavoritesDragDirectory.validate(selected)
            } catch { failure = error }
            DispatchQueue.main.async { [weak controller] in
                self.pending = false
                if failure == nil && (!nativeSnapshotIsFresh(self.sampled, maximumAge: 35) || !self.mounts.contains(selected.mount) || nativeMountGeneration(selected.mount.root) != selected.generation) {
                    failure = bridgeError("连接已变化，请重新拖动文件夹。")
                }
                if let failure {
                    self.logger.error("FavoritesDrag phase=complete validated=false")
                    if let window = controller?.view.window, window.isVisible, window.attachedSheet == nil {
                        let alert = NSAlert(); alert.messageText = "未添加到个人收藏"
                        alert.informativeText = failure.localizedDescription; alert.addButton(withTitle: "好")
                        alert.beginSheetModal(for: window)
                    }
                    return
                }
                self.diagnostic("complete", "validated=true count=\(selected.paths.count)")
                NativeFavorites.change(selected, remove: false)
            }
        }
        return true
    }

    private static var installed: UInt8 = 0

    /// Called once from CloudMountSheruInstall *after* its exact-build guard.
    @discardableResult static func install() -> Bool {
        let list: AnyClass? = NSClassFromString("Sheru.FileListViewController")
        let grid: AnyClass? = NSClassFromString("Sheru.IconGridViewController")
        let sidebar: AnyClass? = NSClassFromString("Sheru.SidebarViewController")
        shared.diagnostic("install", "list=\(list != nil) grid=\(grid != nil) sidebar=\(sidebar != nil)")
        guard let list, let grid, let sidebar else { return false }
        return install(list: list, grid: grid, sidebar: sidebar)
    }

    /// Check every ABI before mutating any class. No Swift addresses/offsets,
    /// global AppKit swizzles, responder interception or external drag monitor.
    @discardableResult static func install(list: AnyClass, grid: AnyClass, sidebar: AnyClass) -> Bool {
        if objc_getAssociatedObject(sidebar, &installed) != nil { shared.diagnostic("install", "already=true"); return true }
        let writer = NSSelectorFromString("outlineView:pasteboardWriterForItem:")
        let gridWriter = NSSelectorFromString("collectionView:pasteboardWriterForItemAtIndexPath:")
        let validate = NSSelectorFromString("outlineView:validateDrop:proposedItem:proposedChildIndex:")
        let accept = NSSelectorFromString("outlineView:acceptDrop:item:childIndex:")
        let loaded = NSSelectorFromString("viewDidLoad")
        let listABI = class_getInstanceMethod(list, writer).map { signature($0, result: "@", arguments: ["@", "@"]) } ?? false
        let validateABI = class_getInstanceMethod(sidebar, validate).map { signature($0, result: "Q", arguments: ["@", "@", "@", "q"]) } ?? false
        let acceptABI = class_getInstanceMethod(sidebar, accept).map { signature($0, result: "B", arguments: ["@", "@", "@", "q"]) } ?? false
        let loadABI = class_getInstanceMethod(sidebar, loaded).map { signature($0, result: "v", arguments: []) } ?? false
        let gridExists = class_getInstanceMethod(grid, gridWriter) != nil
        let gridABI = class_getInstanceMethod(grid, gridWriter).map { signature($0, result: "@", arguments: ["@", "@"]) } ?? true
        shared.diagnostic("installABI", "list=\(listABI) validate=\(validateABI) accept=\(acceptABI) load=\(loadABI) gridExists=\(gridExists) grid=\(gridABI)")
        guard let listMethod = class_getInstanceMethod(list, writer), signature(listMethod, result: "@", arguments: ["@", "@"]),
              let validateMethod = class_getInstanceMethod(sidebar, validate), signature(validateMethod, result: "Q", arguments: ["@", "@", "@", "q"]),
              let acceptMethod = class_getInstanceMethod(sidebar, accept), signature(acceptMethod, result: "B", arguments: ["@", "@", "@", "q"]),
              let loadMethod = class_getInstanceMethod(sidebar, loaded), signature(loadMethod, result: "v", arguments: []),
              class_getInstanceMethod(grid, gridWriter).map({ signature($0, result: "@", arguments: ["@", "@"]) }) ?? true else { return false }

        typealias Writer = @convention(c) (AnyObject, Selector, AnyObject, AnyObject) -> AnyObject?
        let originalWriter = unsafeBitCast(method_getImplementation(listMethod), to: Writer.self)
        let writerBlock: @convention(block) (AnyObject, NSOutlineView, AnyObject) -> AnyObject? = { object, outline, node in
            shared.diagnostic("listWriter", "dataSource=\(outline.dataSource as AnyObject? === object) delegate=\(outline.delegate as AnyObject? === object) selected=\(outline.selectedRowIndexes.count)")
            let original = originalWriter(object, writer, outline, node) as? NSPasteboardWriting
            guard outline.dataSource as AnyObject? === object else { return original as AnyObject? }
            return shared.writer(node: node, source: outline, original: original) as AnyObject?
        }
        replace(list, writer, listMethod, imp_implementationWithBlock(writerBlock))

        let oldGrid = class_getInstanceMethod(grid, gridWriter).map { unsafeBitCast(method_getImplementation($0), to: Writer.self) }
        let gridBlock: @convention(block) (AnyObject, NSCollectionView, NSIndexPath) -> AnyObject? = { object, view, index in
            shared.diagnostic("gridWriter", "dataSource=\(view.dataSource as AnyObject? === object) delegate=\(view.delegate as AnyObject? === object) selectable=\(view.isSelectable) selected=\(view.selectionIndexPaths.count)")
            let original = oldGrid?(object, gridWriter, view, index) as? NSPasteboardWriting
            let path = index as IndexPath
            guard view.dataSource as AnyObject? === object, path.count == 2, path.section == 0, path.item >= 0,
                  let nodes = nativeField(object, "nodes"), let node = nativeIndexedValues(nodes, indexes: [path.item])[path.item] else { return original as AnyObject? }
            return shared.writer(node: node, source: view, original: original) as AnyObject?
        }
        if let method = class_getInstanceMethod(grid, gridWriter) { replace(grid, gridWriter, method, imp_implementationWithBlock(gridBlock)) }
        else { class_addMethod(grid, gridWriter, imp_implementationWithBlock(gridBlock), "@32@0:8@16@24") }

        typealias Validate = @convention(c) (AnyObject, Selector, NSOutlineView, AnyObject, AnyObject?, Int) -> UInt
        let originalValidate = unsafeBitCast(method_getImplementation(validateMethod), to: Validate.self)
        let validateBlock: @convention(block) (AnyObject, NSOutlineView, AnyObject, AnyObject?, Int) -> UInt = { object, outline, drag, item, index in
            let probe = drag as? NSDraggingInfo
            shared.diagnostic("validateHook", "info=\(probe != nil) custom=\(probe?.draggingPasteboard.types?.contains(NativeFavoritesDragTickets.type) == true) dataSource=\(outline.dataSource as AnyObject? === object) registered=\(outline.registeredDraggedTypes.contains(NativeFavoritesDragTickets.type)) item=\(item != nil) index=\(index)")
            guard let info = drag as? NSDraggingInfo,
                  info.draggingPasteboard.types?.contains(NativeFavoritesDragTickets.type) == true else {
                return originalValidate(object, validate, outline, drag, item, index)
            }
            guard outline.dataSource as AnyObject? === object else { return 0 }
            return shared.validate(info, controller: object, item: item).rawValue
        }
        replace(sidebar, validate, validateMethod, imp_implementationWithBlock(validateBlock))

        typealias Accept = @convention(c) (AnyObject, Selector, NSOutlineView, AnyObject, AnyObject?, Int) -> Bool
        let originalAccept = unsafeBitCast(method_getImplementation(acceptMethod), to: Accept.self)
        let acceptBlock: @convention(block) (AnyObject, NSOutlineView, AnyObject, AnyObject?, Int) -> Bool = { object, outline, drag, item, index in
            let probe = drag as? NSDraggingInfo
            shared.diagnostic("acceptHook", "info=\(probe != nil) custom=\(probe?.draggingPasteboard.types?.contains(NativeFavoritesDragTickets.type) == true) dataSource=\(outline.dataSource as AnyObject? === object) item=\(item != nil) index=\(index)")
            guard let info = drag as? NSDraggingInfo,
                  info.draggingPasteboard.types?.contains(NativeFavoritesDragTickets.type) == true else {
                return originalAccept(object, accept, outline, drag, item, index)
            }
            guard let controller = object as? NSViewController, outline.dataSource as AnyObject? === object else { return false }
            return shared.accept(info, controller: controller, item: item)
        }
        replace(sidebar, accept, acceptMethod, imp_implementationWithBlock(acceptBlock))

        typealias Load = @convention(c) (AnyObject, Selector) -> Void
        let originalLoad = unsafeBitCast(method_getImplementation(loadMethod), to: Load.self)
        let loadBlock: @convention(block) (AnyObject) -> Void = { object in
            originalLoad(object, loaded)
            guard let controller = object as? NSViewController else { return }
            let outlines = nativeDescendants(controller.view, as: NSOutlineView.self)
            shared.diagnostic("sidebarLoad", "outlines=\(outlines.count) owned=\(outlines.filter { $0.dataSource as AnyObject? === object }.count) group=\(nativeField(object, "favoritesGroup") != nil)")
            for outline in outlines where outline.dataSource as AnyObject? === object {
                outline.registerForDraggedTypes(Array(Set(outline.registeredDraggedTypes + [NativeFavoritesDragTickets.type])))
                shared.diagnostic("register", "registered=\(outline.registeredDraggedTypes.contains(NativeFavoritesDragTickets.type))")
            }
        }
        replace(sidebar, loaded, loadMethod, imp_implementationWithBlock(loadBlock))
        objc_setAssociatedObject(sidebar, &installed, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        shared.diagnostic("install", "complete=true")
        return true
    }

    static func signature(_ method: Method, result: String, arguments: [String]) -> Bool {
        guard method_getNumberOfArguments(method) == arguments.count + 2 else { return false }
        let returnType = method_copyReturnType(method)
        defer { free(returnType) }
        guard String(cString: returnType) == result else { return false }
        for (index, expected) in arguments.enumerated() {
            guard let type = method_copyArgumentType(method, UInt32(index + 2)) else { return false }
            defer { free(type) }
            guard String(cString: type) == expected else { return false }
        }
        return true
    }

    private static func replace(_ cls: AnyClass, _ selector: Selector, _ method: Method, _ implementation: IMP) {
        if !class_addMethod(cls, selector, implementation, method_getTypeEncoding(method)) { method_setImplementation(method, implementation) }
    }
}
