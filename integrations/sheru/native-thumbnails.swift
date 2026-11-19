import AppKit
import Darwin
import ObjectiveC

/// Register the concrete collection item before installing any overlays. Only
/// registered instances are cleaned; the original public reuse callback runs
/// once, after restoring icon alpha, so host resets keep their normal order.
enum NativeThumbnailReuse {
    private static var installed: UInt8 = 0
    private static var registered: UInt8 = 0

    @discardableResult
    static func register(_ item: NSCollectionViewItem) -> Bool {
        guard Thread.isMainThread else { return false }
        let cls: AnyClass = type(of: item)
        if objc_getAssociatedObject(cls, &installed) == nil {
            let selector = NSSelectorFromString("prepareForReuse")
            guard let method = class_getInstanceMethod(cls, selector), method_getNumberOfArguments(method) == 2 else { return false }
            let result = method_copyReturnType(method)
            let receiver = method_copyArgumentType(method, 0)
            let command = method_copyArgumentType(method, 1)
            defer { free(result); free(receiver); free(command) }
            guard let receiver, let command,
                  String(cString: result) == "v", String(cString: receiver) == "@", String(cString: command) == ":",
                  let encoding = method_getTypeEncoding(method) else { return false }
            typealias Reuse = @convention(c) (AnyObject, Selector) -> Void
            let original = unsafeBitCast(method_getImplementation(method), to: Reuse.self)
            let hook: @convention(block) (NSCollectionViewItem) -> Void = { item in
                if Thread.isMainThread, objc_getAssociatedObject(item, &registered) != nil, item.isViewLoaded {
                    clear(in: item.view)
                }
                original(item, selector)
            }
            let replacement = imp_implementationWithBlock(hook)
            // Add an override for inherited methods; never mutate a superclass.
            if !class_addMethod(cls, selector, replacement, encoding) {
                class_replaceMethod(cls, selector, replacement, encoding)
            }
            objc_setAssociatedObject(cls, &installed, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        objc_setAssociatedObject(item, &registered, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return true
    }

    static func register(containing view: NSView) {
        guard Thread.isMainThread else { return }
        var ancestor: NSView? = view
        var visited = Set<ObjectIdentifier>()
        for _ in 0..<32 {
            guard let current = ancestor else { return }
            var responder: NSResponder? = current
            for _ in 0..<32 {
                guard let next = responder, visited.insert(ObjectIdentifier(next)).inserted else { break }
                if let item = next as? NSCollectionViewItem { register(item); return }
                responder = next.nextResponder
            }
            ancestor = current.superview
        }
    }

    static func clear(in view: NSView) {
        let overlays: [NSView] = nativeDescendants(view, as: NativeThumbnailView.self) + nativeDescendants(view, as: NativeBadgeView.self)
        for overlay in overlays {
            overlay.toolTip = nil
            overlay.setAccessibilityLabel(nil); overlay.setAccessibilityHelp(nil)
            overlay.setAccessibilityTitle(nil); overlay.setAccessibilityValue(nil)
            overlay.setAccessibilityElement(false)
            if let thumbnail = overlay as? NativeThumbnailView { thumbnail.thumbnail = nil; thumbnail.identity = "" }
            overlay.removeFromSuperview()
        }
    }
}

/// This view occupies only the host icon, and never intercepts selection/open.
final class NativeThumbnailView: NSView {
    weak var hostIcon: NSImageView?
    private var originalAlpha: CGFloat = 1
    var identity = ""
    var thumbnail: NSImage? { didSet { needsDisplay = true } }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var acceptsFirstResponder: Bool { false }
    override var isFlipped: Bool { true }

    func attach(to icon: NSImageView) {
        if hostIcon !== icon { restore(); hostIcon = icon; originalAlpha = icon.alphaValue }
        icon.alphaValue = 0
    }
    func restore() { hostIcon?.alphaValue = originalAlpha; hostIcon = nil }
    override func removeFromSuperview() { restore(); super.removeFromSuperview() }
    override func draw(_ dirtyRect: NSRect) {
        guard let thumbnail, thumbnail.size.width > 0, thumbnail.size.height > 0 else { return }
        let scale = min(bounds.width / thumbnail.size.width, bounds.height / thumbnail.size.height)
        let size = NSSize(width: thumbnail.size.width * scale, height: thumbnail.size.height * scale)
        let rect = NSRect(x: (bounds.width-size.width)/2, y: (bounds.height-size.height)/2, width:size.width,height:size.height)
        thumbnail.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high])
    }
}

struct NativeThumbnailStamp: Equatable {
    let inode: UInt64
    let bytes: Int64
    let modifiedSeconds: Int64
    let modifiedNanos: Int64
    let changedSeconds: Int64
    let changedNanos: Int64
    static func read(_ url: URL) -> Self? {
        var value = stat()
        guard lstat(url.path, &value) == 0, value.st_mode & S_IFMT == S_IFREG,
              value.st_size > 0, value.st_size <= 256 * 1024 * 1024 else { return nil }
        return Self(inode: UInt64(value.st_ino), bytes: Int64(value.st_size),
            modifiedSeconds: Int64(value.st_mtimespec.tv_sec), modifiedNanos: Int64(value.st_mtimespec.tv_nsec),
            changedSeconds: Int64(value.st_ctimespec.tv_sec), changedNanos: Int64(value.st_ctimespec.tv_nsec))
    }
}

/// Main-thread cache, bounded independently of directory size. Failed requests
/// are cached briefly as well, so malformed AI files never create a hot loop.
struct NativeThumbnailCache {
    struct Entry { var stamp: NativeThumbnailStamp?; var image: NSImage?; var checked: TimeInterval; var used: TimeInterval; var retryAfter: TimeInterval? }
    var entries: [String: Entry] = [:]
    static let maximumEntries = 96
    mutating func put(_ key: String, stamp: NativeThumbnailStamp?, image: NSImage?, now: TimeInterval) {
        entries[key] = Entry(stamp:stamp,image:image,checked:now,used:now,retryAfter:nil)
        while entries.count > Self.maximumEntries, let victim = entries.min(by: { $0.value.used < $1.value.used })?.key { entries.removeValue(forKey:victim) }
    }
    mutating func touch(_ key: String, now: TimeInterval) -> Entry? {
        guard var value = entries[key] else { return nil }
        value.used = now; entries[key] = value; return value
    }
    func due(_ key: String, now: TimeInterval) -> Bool {
        guard let value = entries[key] else { return true }
        if let retryAfter = value.retryAfter { return now >= retryAfter }
        return now - value.checked >= (value.image == nil ? 30 : 5)
    }
    mutating func deferChanged(_ key: String, now: TimeInterval) {
        put(key,stamp:nil,image:nil,now:now)
        entries[key]?.retryAfter = now + 2
    }
}

final class NativeThumbnails {
    static let shared = NativeThumbnails()
    private var wanted: [String: NativeOpenItem] = [:]
    private var generation: [String: String] = [:]
    private var cache = NativeThumbnailCache()
    private var pending = Set<String>()
    private var authorizing = false
    private var rendering = Set<String>()
    private let metadata = DispatchQueue(label:"com.sigurd.cloudmount.thumbnail-metadata",qos:.utility)
    private let renderers: OperationQueue = {
        let queue = OperationQueue(); queue.name = "com.sigurd.cloudmount.thumbnail-render"
        queue.maxConcurrentOperationCount = 2; queue.qualityOfService = .utility; return queue
    }()

    func beginScan() { wanted = [:]; generation = nativeMountGenerations() }
    func suspend() { wanted = [:] }
    static func eligible(path: String, directory: Bool?) -> Bool {
        directory == false && !path.isEmpty && NativeSelection.relativePath(path) == path && (path as NSString).pathExtension.lowercased() == "ai"
    }

    func apply(cell: NSView, icon: NSImageView?, node: Any, target: NativeBadgeTarget?, mounts: [NativeMount]) {
        NativeThumbnailReuse.register(containing: cell)
        let old = cell.subviews.compactMap { $0 as? NativeThumbnailView }.first
        guard let target, Self.eligible(path:target.path, directory:nativeField(node,"isDirectory") as? Bool),
              let mount = mounts.first(where: { $0.mountID == target.mountID }), let stamp = generation[mount.root],
              let icon, !icon.isHiddenOrHasHiddenAncestor, icon.bounds.width >= 12 else { old?.removeFromSuperview(); return }
        let item = NativeOpenItem(mount:mount,path:target.path,generation:stamp)
        wanted[item.key] = item
        let now = ProcessInfo.processInfo.systemUptime
        guard let entry = cache.touch(item.key,now:now), let image = entry.image else { old?.removeFromSuperview(); return }
        let view = old ?? NativeThumbnailView()
        if view.superview !== cell { cell.addSubview(view, positioned:.below, relativeTo:cell.subviews.first(where: { $0 is NativeBadgeView })) }
        view.attach(to:icon)
        view.frame = icon.convert(icon.bounds,to:cell)
        if view.identity != item.key || view.thumbnail !== image { view.identity = item.key; view.thumbnail = image }
        view.toolTip = "\((target.path as NSString).lastPathComponent)：内容预览"
        view.setAccessibilityElement(true); view.setAccessibilityRole(.image); view.setAccessibilityLabel(view.toolTip)
    }

    func endScan() {
        guard !authorizing, rendering.count < 2 else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let items = wanted.values.filter { !pending.contains($0.key) && !rendering.contains($0.key) && cache.due($0.key,now:now) }
            .sorted { (cache.entries[$0.key]?.checked ?? -.infinity) < (cache.entries[$1.key]?.checked ?? -.infinity) }
        guard let first = items.first else { return }
        let batch = Array(items.filter { $0.mount.mountID == first.mount.mountID }.prefix(12))
        authorizing = true; pending.formUnion(batch.map(\.key))
        metadata.async {
            let reply = (try? NativeCLI.call(["request":"status","mountID":first.mount.mountID.uuidString,"paths":batch.map(\.path)])) as? [String: Any]
            // Thumbnails read only complete cached files, which remain valid
            // while an identity block pauses sync.
            let valid = (reply?["mountID"] as? String).flatMap(UUID.init(uuidString:)) == first.mount.mountID &&
                reply?["root"] as? String == first.mount.root && reply?["initialized"] as? Bool == true && reply?["identityBlocked"] is Bool
            let complete = reply?["cached"] as? [String:Bool]
            let badges = reply?["badges"] as? [String:String] ?? [:]
            var results: [(NativeOpenItem,NativeThumbnailStamp?)] = []
            for item in batch {
                let cached = complete.map { $0[item.path] == true } ?? (badges[item.path] == "ready")
                var stamp: NativeThumbnailStamp?
                if valid && cached && nativeMountGeneration(item.mount.root) == item.generation,
                   (try? NativeOpenResolver().validateFile(item)) != nil { stamp = NativeThumbnailStamp.read(item.url) }
                results.append((item,stamp))
            }
            DispatchQueue.main.async {
                self.authorizing = false
                for (item,stamp) in results {
                    self.pending.remove(item.key)
                    guard self.wanted[item.key] != nil else { continue }
                    guard let stamp else { self.cache.put(item.key,stamp:nil,image:nil,now:ProcessInfo.processInfo.systemUptime); continue }
                    if let old = self.cache.entries[item.key], old.stamp == stamp, old.image != nil {
                        self.cache.put(item.key,stamp:stamp,image:old.image,now:ProcessInfo.processInfo.systemUptime)
                    } else if self.rendering.count < 2 {
                        // Discard the old content before asynchronous rendering.
                        self.cache.entries.removeValue(forKey:item.key)
                        self.render(item,stamp:stamp)
                    }
                }
            }
        }
    }

    private func render(_ item: NativeOpenItem, stamp: NativeThumbnailStamp) {
        rendering.insert(item.key)
        renderers.addOperation {
            let image: NSImage?
            if nativeMountGeneration(item.mount.root) == item.generation {
                image = NativeThumbnailRenderer.render(url:item.url,pixels:256)
            } else { image = nil }
            let unchanged = nativeMountGeneration(item.mount.root) == item.generation && NativeThumbnailStamp.read(item.url) == stamp
            DispatchQueue.main.async {
                self.rendering.remove(item.key)
                guard self.wanted[item.key] != nil else { return }
                guard unchanged else {
                    self.cache.deferChanged(item.key,now:ProcessInfo.processInfo.systemUptime)
                    return
                }
                self.cache.put(item.key,stamp:stamp,image:image,now:ProcessInfo.processInfo.systemUptime)
            }
        }
    }
}
