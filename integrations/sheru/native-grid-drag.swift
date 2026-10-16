import AppKit
import ObjectiveC

/// AppKit's grid coordinates are translated to file-drag's drop-on-node API.
/// A root drop uses the end of section zero, so a file never stays highlighted
/// as the destination. Only an explicit drop-on-directory targets that node.
struct NativeGridDragTarget {
    let item: AnyObject?
    let indexPath: IndexPath
    let operation: NSCollectionView.DropOperation
}

enum NativeGridDrag {
    static let writerSelector = NSSelectorFromString("collectionView:pasteboardWriterForItemAtIndexPath:")
    static let validateSelector = NSSelectorFromString("collectionView:validateDrop:proposedIndexPath:dropOperation:")
    static let acceptSelector = NSSelectorFromString("collectionView:acceptDrop:indexPath:dropOperation:")
    private static let loadSelector = NSSelectorFromString("viewDidLoad")
    private static var installed: UInt8 = 0

    static func node(_ nodes: Any, at path: IndexPath) -> Any? {
        guard path.count == 2, path.section == 0, path.item >= 0 else { return nil }
        return nativeIndexedValues(nodes, indexes: [path.item])[path.item]
    }

    static func target(nodes: Any, indexPath: IndexPath, operation: NSCollectionView.DropOperation) -> NativeGridDragTarget? {
        guard let collection = nodes as? any RandomAccessCollection,
              indexPath.count == 2, indexPath.section == 0, indexPath.item >= 0,
              indexPath.item <= collection.count || indexPath.item == NSNotFound,
              operation == .on || operation == .before else { return nil }
        if operation == .on, indexPath.item < collection.count {
            guard let node = node(nodes, at: indexPath), let directory = nativeField(node, "isDirectory") as? Bool else { return nil }
            if directory { return NativeGridDragTarget(item: node as AnyObject, indexPath: indexPath, operation: .on) }
        }
        return NativeGridDragTarget(item: nil, indexPath: IndexPath(item: collection.count, section: 0), operation: .before)
    }

    // NSCollectionView.h: proposedIndexPath is NSIndexPath **, NOT NSInteger *
    // or an NSIndexPath object. NSCollectionViewDropOperation is NSInteger.
    // Confirmed against the SDK and Sheru's protocol metadata:
    // validate Q48@0:8@16@24^@32^q40; accept B48@0:8@16@24@32q40.
    typealias IndexPointer = AutoreleasingUnsafeMutablePointer<NSIndexPath?>
    typealias Writer = @convention(c) (AnyObject, Selector, NSCollectionView, NSIndexPath) -> AnyObject?
    typealias Validate = @convention(c) (AnyObject, Selector, NSCollectionView, AnyObject, IndexPointer?, UnsafeMutablePointer<Int>?) -> UInt
    typealias Accept = @convention(c) (AnyObject, Selector, NSCollectionView, AnyObject, NSIndexPath, Int) -> Bool
    private typealias Load = @convention(c) (AnyObject, Selector) -> Void

    /// Bootstrap installs this after favorites and list file-drag, before any
    /// grid loads. No scan of existing windows, UI creation or AppKit swizzling.
    /// File-drag owns masks, mount/navigation validation and refresh recovery.
    @discardableResult
    static func install(on cls: AnyClass) -> Bool {
        precondition(Thread.isMainThread)
        if objc_getAssociatedObject(cls, &installed) != nil { return true }
        let writerMethod = class_getInstanceMethod(cls, writerSelector)
        let validateMethod = class_getInstanceMethod(cls, validateSelector)
        let acceptMethod = class_getInstanceMethod(cls, acceptSelector)
        guard let loadMethod = class_getInstanceMethod(cls, loadSelector),
              NativeFavoritesDrag.signature(loadMethod, result: "v", arguments: []),
              writerMethod.map({ NativeFavoritesDrag.signature($0, result: "@", arguments: ["@", "@"]) }) ?? true,
              validateMethod.map({ NativeFavoritesDrag.signature($0, result: "Q", arguments: ["@", "@", "^@", "^q"]) }) ?? true,
              acceptMethod.map({ NativeFavoritesDrag.signature($0, result: "B", arguments: ["@", "@", "@", "q"]) }) ?? true else { return false }

        // Capture every original before changing the class. Inherited methods
        // are shadowed on this class, never replaced on their superclass.
        let oldWriter = writerMethod.map { unsafeBitCast(method_getImplementation($0), to: Writer.self) }
        let oldValidate = validateMethod.map { unsafeBitCast(method_getImplementation($0), to: Validate.self) }
        let oldAccept = acceptMethod.map { unsafeBitCast(method_getImplementation($0), to: Accept.self) }
        let oldLoad = unsafeBitCast(method_getImplementation(loadMethod), to: Load.self)
        let writerBlock: @convention(block) (AnyObject, NSCollectionView, NSIndexPath) -> AnyObject? = { object, view, index in
            let original = oldWriter?(object, writerSelector, view, index) as? NSPasteboardWriting
            guard view.dataSource as AnyObject? === object, let nodes = nativeField(object, "nodes"),
                  let node = node(nodes, at: index as IndexPath) else { return original as AnyObject? }
            return NativeFileDrag.shared.writer(node: node, source: view, original: original) as AnyObject?
        }
        let validateBlock: @convention(block) (AnyObject, NSCollectionView, AnyObject, IndexPointer?, UnsafeMutablePointer<Int>?) -> UInt = { object, view, drag, index, operation in
            if let controller = object as? NSViewController, view.delegate as AnyObject? === object,
               let info = drag as? NSDraggingInfo {
                let destination: NativeGridDragTarget? = {
                    guard let path = index?.pointee, let raw = operation?.pointee,
                          let drop = NSCollectionView.DropOperation(rawValue: raw), let nodes = nativeField(object, "nodes") else { return nil }
                    return target(nodes: nodes, indexPath: path as IndexPath, operation: drop)
                }()
                // Probe ownership even when coordinates are malformed; an
                // owned invalid drop must not fall through to a native move.
                if let result = NativeFileDrag.shared.validate(info, controller: controller, item: destination?.item,
                    index: NSOutlineViewDropOnItemIndex, option: NSEvent.modifierFlags.contains(.option)) {
                    guard let destination, let index, let operation else { return 0 }
                    if !result.isEmpty {
                        index.pointee = destination.indexPath as NSIndexPath
                        operation.pointee = destination.operation.rawValue
                    }
                    return result.rawValue
                }
            }
            return oldValidate?(object, validateSelector, view, drag, index, operation) ?? 0
        }
        let acceptBlock: @convention(block) (AnyObject, NSCollectionView, AnyObject, NSIndexPath, Int) -> Bool = { object, view, drag, index, operation in
            if let controller = object as? NSViewController, view.delegate as AnyObject? === object,
               let info = drag as? NSDraggingInfo {
                let destination = nativeField(object, "nodes").flatMap { nodes in
                    NSCollectionView.DropOperation(rawValue: operation).flatMap { target(nodes: nodes, indexPath: index as IndexPath, operation: $0) }
                }
                let option = NSEvent.modifierFlags.contains(.option)
                if let destination {
                    if let result = NativeFileDrag.shared.accept(info, controller: controller, item: destination.item,
                        index: NSOutlineViewDropOnItemIndex, option: option) { return result }
                } else if NativeFileDrag.shared.validate(info, controller: controller, item: nil,
                    index: NSOutlineViewDropOnItemIndex, option: option) != nil { return false }
            }
            return oldAccept?(object, acceptSelector, view, drag, index, operation) ?? false
        }
        let loadBlock: @convention(block) (AnyObject) -> Void = { object in
            oldLoad(object, loadSelector)
            guard let controller = object as? NSViewController else { return }
            for view in nativeDescendants(controller.view, as: NSCollectionView.self) where view.delegate as AnyObject? === object {
                view.registerForDraggedTypes(Array(Set(view.registeredDraggedTypes + [NativeFileDragTickets.type, .fileURL])))
            }
        }
        class_replaceMethod(cls, writerSelector, imp_implementationWithBlock(writerBlock), "@32@0:8@16@24")
        class_replaceMethod(cls, validateSelector, imp_implementationWithBlock(validateBlock), "Q48@0:8@16@24^@32^q40")
        class_replaceMethod(cls, acceptSelector, imp_implementationWithBlock(acceptBlock), "B48@0:8@16@24@32q40")
        class_replaceMethod(cls, loadSelector, imp_implementationWithBlock(loadBlock), method_getTypeEncoding(loadMethod))
        objc_setAssociatedObject(cls, &installed, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return true
    }
}
