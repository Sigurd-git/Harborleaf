import AppKit
import ObjectiveC

// Standalone, inert AppKit fixtures; no windows, remote access or file moves.
// Compile from the repository root (module-name is required for RemoteNode):
// /usr/bin/swiftc -swift-version 5 -module-name Sheru -framework AppKit \
//   -module-cache-path /private/tmp/cloudmount-grid-drag-module-cache \
//   integrations/sheru/native-{bridge,badges,watch,runtime,actions,open,thumbnails,thumbnail-render,preview,open-with,favorites-drag,navigation,path-actions,file-drag,grid-drag}.swift \
//   integrations/sheru/native-grid-drag-tests.swift -o /private/tmp/cloudmount-grid-drag-tests
// /private/tmp/cloudmount-grid-drag-tests

private struct GridProvider { let id: String }
final class RemoteNode: NSObject {
    fileprivate let provider: GridProvider
    let path: String
    let isDirectory: Bool
    fileprivate init(_ provider: String, _ path: String, directory: Bool) {
        self.provider = GridProvider(id: provider); self.path = path; isDirectory = directory
    }
}
private final class UnknownGridNode: NSObject {}

private final class GridView: NSCollectionView {
    var masks: [(NSDragOperation, Bool)] = []
    var types: [NSPasteboard.PasteboardType] = [.string]
    override func setDraggingSourceOperationMask(_ mask: NSDragOperation, forLocal local: Bool) { masks.append((mask, local)) }
    override var registeredDraggedTypes: [NSPasteboard.PasteboardType] { types }
    override func registerForDraggedTypes(_ newTypes: [NSPasteboard.PasteboardType]) { types = newTypes }
}

private class GridController: NSViewController, NSCollectionViewDataSource, NSCollectionViewDelegate {
    var root: Any = RemoteNode("sftp", "", directory: true)
    var nodes: [Any] = []
    var loads = 0
    override func loadView() { view = NSView(frame: .zero) }
    override func viewDidLoad() { loads += 1 }
    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { nodes.count }
    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem { NSCollectionViewItem() }
}
private final class AddedGrid: GridController {}
private class OriginalGrid: GridController {
    let originalWriter = GridOriginalWriter()
    var writes = 0, validations = 0, accepts = 0
    var acceptedIndex: IndexPath?
    var acceptedOperation: Int?
    @objc(collectionView:pasteboardWriterForItemAtIndexPath:)
    func writer(_ view: NSCollectionView, index: NSIndexPath) -> AnyObject? { writes += 1; return originalWriter }
    @objc(collectionView:validateDrop:proposedIndexPath:dropOperation:)
    func validate(_ view: NSCollectionView, drag: AnyObject, index: NativeGridDrag.IndexPointer?, operation: UnsafeMutablePointer<Int>?) -> UInt {
        validations += 1
        index?.pointee = IndexPath(item: 7, section: 0) as NSIndexPath
        operation?.pointee = NSCollectionView.DropOperation.before.rawValue
        return NSDragOperation.generic.rawValue
    }
    @objc(collectionView:acceptDrop:indexPath:dropOperation:)
    func accept(_ view: NSCollectionView, drag: AnyObject, index: NSIndexPath, operation: Int) -> Bool {
        accepts += 1; acceptedIndex = index as IndexPath; acceptedOperation = operation; return true
    }
}
private final class WrappedGrid: OriginalGrid {}
private final class GridOriginalWriter: NSObject, NSPasteboardWriting {
    func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] { [NativeFavoritesDragTickets.type, .string] }
    func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        type == NativeFavoritesDragTickets.type ? "original-favorite-token" : "original-string"
    }
}
private final class FavoriteList: NSObject {
    @objc func outlineView(_ view: NSOutlineView, pasteboardWriterForItem item: AnyObject) -> AnyObject? { nil }
}
private final class FavoriteSidebar: NSObject {
    @objc func viewDidLoad() {}
    @objc func outlineView(_ view: NSOutlineView, validateDrop info: AnyObject, proposedItem item: AnyObject?, proposedChildIndex index: Int) -> UInt { 0 }
    @objc func outlineView(_ view: NSOutlineView, acceptDrop info: AnyObject, item: AnyObject?, childIndex index: Int) -> Bool { false }
}

private final class GridDragInfo: NSObject, NSDraggingInfo {
    // A named board is only passed to writer queries. No read/write/clear of
    // the user's pasteboard and no private tickets are submitted to a pipeline.
    let draggingPasteboard = NSPasteboard(name: NSPasteboard.Name("CloudMountGridTests-" + UUID().uuidString))
    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { [.copy, .move] }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 0 }
    var draggingFormation: NSDraggingFormation = .none
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 0
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    override func namesOfPromisedFilesDropped(atDestination dropDestination: URL) -> [String]? { nil }
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions, for view: NSView?, classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any], using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    func resetSpringLoading() {}
}

@main
struct NativeGridDragTests {
    static func main() throws {
        var checks = 0
        func check(_ value: Bool, _ message: String) throws {
            guard value else { throw bridgeError("FAIL: " + message) }; checks += 1
        }
        let folder = RemoteNode("sftp", "folder", directory: true)
        let file = RemoteNode("sftp", "file", directory: false)
        let nodes: [Any] = [folder, file]
        func target(_ item: Int, _ operation: NSCollectionView.DropOperation = .on, section: Int = 0) -> NativeGridDragTarget? {
            NativeGridDrag.target(nodes: nodes, indexPath: IndexPath(item: item, section: section), operation: operation)
        }
        try check(target(0)?.item === folder && target(0)?.operation == .on && target(0)?.indexPath.item == 0, "directory drop-on preserves exact node and index")
        try check(target(1)?.item == nil && target(1)?.indexPath.item == 2 && target(1)?.operation == .before, "file icon retargets to root with no file highlight")
        try check(target(0, .before)?.item == nil, "drop-before a directory targets root")
        try check(target(2)?.item == nil && target(2) != nil, "end-of-section blank area targets root")
        try check(target(NSNotFound)?.item == nil && target(NSNotFound)?.indexPath.item == 2, "AppKit no-item sentinel targets root")
        let empty = NativeGridDrag.target(nodes: [Any](), indexPath: IndexPath(item: 0, section: 0), operation: .before)
        try check(empty != nil && empty?.item == nil && empty?.indexPath.item == 0, "empty grid targets root")
        try check(target(3) == nil && target(-1) == nil && target(0, section: 1) == nil, "out-of-range and nonzero section rejected")
        try check(NativeGridDrag.target(nodes: nodes, indexPath: IndexPath(index: 0), operation: .on) == nil, "malformed index path rejected")
        try check(NativeGridDrag.target(nodes: [UnknownGridNode()], indexPath: IndexPath(item: 0, section: 0), operation: .on) == nil, "unknown node type fails closed")
        try check(NativeGridDrag.node(nodes, at: IndexPath(item: NSNotFound, section: 0)) == nil, "writer never indexes no-item sentinel")

        let writer = NativeGridDrag.writerSelector, validate = NativeGridDrag.validateSelector, accept = NativeGridDrag.acceptSelector
        let load = NSSelectorFromString("viewDidLoad")
        // Rejected ABIs must leave every existing IMP and absent method intact.
        for (selector, encoding) in [(writer, "q32@0:8@16@24"), (validate, "Q48@0:8@16@24@32^q40"),
                                     (validate, "Q48@0:8@16@24^q32^q40"), (accept, "B48@0:8@16@24@32^q40"), (load, "q16@0:8")] {
            let cls: AnyClass = objc_allocateClassPair(NSObject.self, "GridBad_" + UUID().uuidString.replacingOccurrences(of: "-", with: ""), 0)!
            let block: @convention(block) (AnyObject) -> Void = { _ in }
            let imp = imp_implementationWithBlock(block)
            if selector != load { class_addMethod(cls, load, imp, "v16@0:8") }
            class_replaceMethod(cls, selector, imp, encoding)
            objc_registerClassPair(cls)
            try check(!NativeGridDrag.install(on: cls), "wrong ABI rejected: " + encoding)
            try check(method_getImplementation(class_getInstanceMethod(cls, selector)!) == imp, "rejected install preserves original IMP")
            if selector != writer { try check(class_getInstanceMethod(cls, writer) == nil, "rejected install adds no writer") }
        }
        try check(!NativeGridDrag.install(on: NSObject.self), "missing viewDidLoad rejected")
        let parentIMPs = [writer, validate, accept, load].map { method_getImplementation(class_getInstanceMethod(OriginalGrid.self, $0)!) }
        try check(NativeGridDrag.install(on: WrappedGrid.self), "wrap verified inherited originals")
        for (selector, original) in zip([writer, validate, accept, load], parentIMPs) {
            try check(method_getImplementation(class_getInstanceMethod(OriginalGrid.self, selector)!) == original, "superclass IMP untouched")
        }
        let wrappedIMP = method_getImplementation(class_getInstanceMethod(WrappedGrid.self, validate)!)
        try check(NativeGridDrag.install(on: WrappedGrid.self) && method_getImplementation(class_getInstanceMethod(WrappedGrid.self, validate)!) == wrappedIMP, "installation idempotent")
        try check(NativeFavoritesDrag.signature(class_getInstanceMethod(WrappedGrid.self, validate)!, result: "Q", arguments: ["@", "@", "^@", "^q"]), "validate has object-pointer and NSInteger-pointer ABI")
        try check(NativeFavoritesDrag.signature(class_getInstanceMethod(WrappedGrid.self, accept)!, result: "B", arguments: ["@", "@", "@", "q"]), "accept has object and value ABI")

        let controller = WrappedGrid(), grid = GridView(), unrelated = GridView(), info = GridDragInfo()
        controller.nodes = nodes
        controller.view = NSView(frame: .zero)
        controller.view.addSubview(grid); controller.view.addSubview(unrelated)
        grid.dataSource = controller; grid.delegate = controller
        let loads = controller.loads
        controller.viewDidLoad()
        try check(controller.loads == loads + 1, "original viewDidLoad called once")
        try check(Set(grid.registeredDraggedTypes) == Set([.string, .fileURL, NativeFileDragTickets.type]), "register both drop types and preserve originals")
        try check(unrelated.registeredDraggedTypes == [.string], "foreign collection view unchanged")
        try check(grid.masks.isEmpty && unrelated.masks.isEmpty, "viewDidLoad never changes source masks")
        let writerCall = unsafeBitCast(method_getImplementation(class_getInstanceMethod(WrappedGrid.self, writer)!), to: NativeGridDrag.Writer.self)
        let validateCall = unsafeBitCast(wrappedIMP, to: NativeGridDrag.Validate.self)
        let acceptCall = unsafeBitCast(method_getImplementation(class_getInstanceMethod(WrappedGrid.self, accept)!), to: NativeGridDrag.Accept.self)
        let path = IndexPath(item: 0, section: 0) as NSIndexPath
        try check(writerCall(controller, writer, grid, path) === controller.originalWriter && controller.writes == 1, "non-CloudMount preserves original writer identity")
        try check(grid.masks.isEmpty, "non-CloudMount writer leaves mask unchanged")
        try check(writerCall(controller, writer, grid, IndexPath(item: 99, section: 0) as NSIndexPath) === controller.originalWriter, "invalid writer index preserves original")
        var proposed: NSIndexPath? = path
        var operation = NSCollectionView.DropOperation.on.rawValue
        let nativeResult = validateCall(controller, validate, grid, info, &proposed, &operation)
        try check(nativeResult == NSDragOperation.generic.rawValue && controller.validations == 1, "non-CloudMount delegates validation once")
        try check((proposed as IndexPath?)?.item == 7 && operation == NSCollectionView.DropOperation.before.rawValue, "original pointer mutations reach caller")
        try check(acceptCall(controller, accept, grid, info, path, NSCollectionView.DropOperation.on.rawValue) && controller.accepts == 1, "non-CloudMount original accept result preserved")
        try check(controller.acceptedIndex == path as IndexPath && controller.acceptedOperation == NSCollectionView.DropOperation.on.rawValue, "accept passes index object and operation value unchanged")

        // Claimed remote roots with no authenticated snapshot reject without
        // invoking originals, CLI, preparation or filesystem mutation.
        NativeFileDrag.shared.remember([])
        controller.root = RemoteNode("cloudmount/" + UUID().uuidString, "", directory: true)
        proposed = path; operation = NSCollectionView.DropOperation.on.rawValue
        try check(validateCall(controller, validate, grid, info, &proposed, &operation) == 0 && controller.validations == 1, "owned stale root rejected without native validation")
        try check(proposed === path && operation == NSCollectionView.DropOperation.on.rawValue, "rejection leaves proposed pointers unchanged")
        try check(!acceptCall(controller, accept, grid, info, path, operation) && controller.accepts == 1, "owned stale accept never falls through")
        try check(validateCall(controller, validate, grid, info, nil, nil) == 0 && controller.validations == 1, "owned null pointers fail closed")
        try check(!acceptCall(controller, accept, grid, info, path, 99) && controller.accepts == 1, "owned invalid operation cannot submit")

        // Exercise real favorites-first installation and file-writer wrapping
        // using only MNT_NOWAIT identity. These synthetic nodes are never read.
        guard let identity = nativeMountGenerations().sorted(by: { $0.key < $1.key }).first(where: { $0.key != "/" }) else {
            throw bridgeError("No non-root mounted volume available for writer identity fixture")
        }
        let mount = NativeMount(mountID: UUID(), root: identity.key, readOnly: false, state: "mounted")
        NativeFileDrag.shared.remember([mount], generations: [mount.mountID: identity.value])
        NativeFavoritesDrag.shared.remember([mount])
        defer { NativeFileDrag.shared.remember([]); NativeFavoritesDrag.shared.remember([]) }
        try check(NativeFavoritesDrag.install(list: FavoriteList.self, grid: AddedGrid.self, sidebar: FavoriteSidebar.self), "favorites installs grid writer first")
        try check(class_getInstanceMethod(AddedGrid.self, validate) == nil && class_getInstanceMethod(AddedGrid.self, accept) == nil, "no preexisting grid drop methods")
        try check(NativeGridDrag.install(on: AddedGrid.self), "grid adds exact missing drop methods")
        let added = AddedGrid(), source = GridView()
        let directory = RemoteNode("cloudmount/" + mount.mountID.uuidString, "mock-folder", directory: true)
        added.nodes = [directory]; source.dataSource = added; source.delegate = added
        let addedWriter = unsafeBitCast(method_getImplementation(class_getInstanceMethod(AddedGrid.self, writer)!), to: NativeGridDrag.Writer.self)
        guard let combined = addedWriter(added, writer, source, path) as? NSPasteboardWriting else { throw bridgeError("combined grid writer missing") }
        try check(Set(combined.writableTypes(for: info.draggingPasteboard)) == Set([NativeFavoritesDragTickets.type, NativeFileDragTickets.type]), "file writer retains favorites writer type")
        try check((combined.pasteboardPropertyList(forType: NativeFavoritesDragTickets.type) as? String)?.count == 36, "original favorites token survives outer writer")
        try check((combined.pasteboardPropertyList(forType: NativeFileDragTickets.type) as? String)?.count == 36, "grid source receives private file token")
        try check(source.masks.count == 1 && source.masks[0].0.contains([.copy, .move]) && source.masks[0].1, "filedrag controls local CloudMount mask")
        let addedValidate = unsafeBitCast(method_getImplementation(class_getInstanceMethod(AddedGrid.self, validate)!), to: NativeGridDrag.Validate.self)
        let addedAccept = unsafeBitCast(method_getImplementation(class_getInstanceMethod(AddedGrid.self, accept)!), to: NativeGridDrag.Accept.self)
        proposed = path; operation = NSCollectionView.DropOperation.on.rawValue
        try check(addedValidate(added, validate, source, info, &proposed, &operation) == 0, "unrelated grid without original validate returns none")
        try check(!addedAccept(added, accept, source, info, path, operation), "unrelated grid without original accept returns false")
        try check(addedWriter(added, writer, source, IndexPath(item: 3, section: 0) as NSIndexPath) == nil, "missing original writer and invalid index remain nil")
        print("Native grid drag: \(checks) checks passed (inert AppKit fixtures; no windows, file mutations or remote access).")
    }
}
