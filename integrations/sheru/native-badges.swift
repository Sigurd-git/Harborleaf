import AppKit

struct NativeBadgeTarget: Hashable {
    let mountID: UUID
    let path: String
}

final class NativeBadgeView: NSView {
    var state = "unknown"
    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override var acceptsFirstResponder: Bool { false }

    static func appearance(_ state: String) -> (symbol: String, label: String, color: NSColor) {
        switch state {
        case "online": return ("icloud", "还没下载，打开时再下载", .systemTeal)
        case "ready": return ("checkmark.circle.fill", "已下载，断网也能用", .systemGreen)
        case "downloading": return ("arrow.down.circle.fill", "正在下载", .systemBlue)
        case "pending": return ("arrow.triangle.2.circlepath", "正在上传或等待上传", .systemBlue)
        case "conflict": return ("exclamationmark.triangle.fill", "两边都改过，等你选择", .systemOrange)
        case "error": return ("xmark.octagon.fill", "上传出了问题", .systemRed)
        default: return ("questionmark.circle", "还不清楚同步状态", .secondaryLabelColor)
        }
    }

    private var symbolImage: NSImage?
    private var lastLabel = ""
    func update(state: String, name: String) {
        let appearance = Self.appearance(state)
        if self.state != state || symbolImage == nil {
            self.state = state
            symbolImage = NSImage(systemSymbolName: appearance.symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .bold))?
                .withSymbolConfiguration(.init(paletteColors: appearance.symbol.hasSuffix(".fill") ? [.white, appearance.color] : [appearance.color]))
            needsDisplay = true
        }
        let label = "\(name)：\(appearance.label)"
        guard label != lastLabel else { return }
        lastLabel = label
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
        setAccessibilityLabel(label)
        toolTip = label
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.withAlphaComponent(0.97).setFill()
        NSBezierPath(ovalIn: bounds.insetBy(dx: 0.2, dy: 0.2)).fill()
        symbolImage?.draw(in: bounds.insetBy(dx: 0.7, dy: 0.7), from: .zero,
            operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }
}

// The host already owns row geometry and file metadata. Only inspect visible
// AppKit views and its named node properties; no listing, stat, icon download,
// xattr changes, private stored offsets, or remote calls happen on this path.
enum NativeBadges {
    static let maximumVisibleItems = 256

    static func target(_ node: Any, mounts: [NativeMount]) -> NativeBadgeTarget? {
        let resolved: (NativeMount, String)?
        if String(reflecting: type(of: node)) == "Sheru.RemoteNode" {
            guard let provider = nativeField(node, "provider"), let id = nativeField(provider, "id") as? String,
                  let path = nativeField(node, "path") as? String else { return nil }
            resolved = NativeSelection.remote(provider: id, path: path, mounts: mounts)
        } else if let url = (nativeField(node, "localURL") ?? nativeField(node, "url")) as? URL {
            resolved = NativeSelection.local(url: url, mounts: mounts)
        } else { return nil }
        guard let (mount, path) = resolved else { return nil }
        return NativeBadgeTarget(mountID: mount.mountID, path: path)
    }

    static func visibleRows(_ range: NSRange, count: Int) -> Range<Int> {
        guard count > 0, range.location != NSNotFound, range.location >= 0, range.location < count, range.length > 0 else { return 0..<0 }
        let length = min(range.length, maximumVisibleItems, count - range.location)
        return range.location..<(range.location + length)
    }

    private static func updateRootTitle(_ controller: NSViewController, window: NSWindow, mounts: [NativeMount]) {
        guard let root = nativeField(controller, "root"), let target = target(root, mounts: mounts),
              target.path.isEmpty, window.title.caseInsensitiveCompare(target.mountID.uuidString) == .orderedSame,
              let mount = mounts.first(where: { $0.mountID == target.mountID }) else { return }
        let name = URL(fileURLWithPath: mount.root, isDirectory: true).lastPathComponent
        let suffix = "-" + mount.mountID.uuidString.prefix(6)
        window.title = name.lowercased().hasSuffix(suffix.lowercased()) ? String(name.dropLast(suffix.count)) : name
    }

    static func refresh(mounts: [NativeMount], statuses: [UUID: [String: String]]) -> [UUID: Set<String>] {
        NativeThumbnails.shared.beginScan()
        var interests: [UUID: Set<String>] = [:]
        for window in NSApplication.shared.windows.prefix(32) where window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible) {
            guard let content = window.contentView else { continue }
            for outline in nativeDescendants(content, as: NSOutlineView.self) {
                guard let controller = outline.delegate as? NSViewController,
                      String(reflecting: type(of: controller)) == "Sheru.FileListViewController",
                      !outline.isHiddenOrHasHiddenAncestor else { continue }
                updateRootTitle(controller, window: window, mounts: mounts)
                let range = visibleRows(outline.rows(in: outline.visibleRect), count: outline.numberOfRows)
                for row in range {
                    guard let node = outline.item(atRow: row),
                          let cell = outline.view(atColumn: 0, row: row, makeIfNecessary: false) else { continue }
                    let image = (cell as? NSTableCellView)?.imageView ?? nativeDescendants(cell, as: NSImageView.self).first
                    apply(cell: cell, image: image, node: node, mounts: mounts, statuses: statuses, interests: &interests)
                }
            }
            for grid in nativeDescendants(content, as: NSCollectionView.self) {
                guard let controller = grid.delegate as? NSViewController,
                      String(reflecting: type(of: controller)) == "Sheru.IconGridViewController",
                      !grid.isHiddenOrHasHiddenAncestor,
                      let values = nativeField(controller, "nodes") else { continue }
                updateRootTitle(controller, window: window, mounts: mounts)
                let indexes = grid.indexPathsForVisibleItems().filter { $0.section == 0 }
                    .sorted(by: { $0.item < $1.item }).prefix(maximumVisibleItems)
                let nodes = nativeIndexedValues(values, indexes: indexes.map(\.item))
                for index in indexes {
                    guard let node = nodes[index.item], let item = grid.item(at: index) else { continue }
                    NativeThumbnailReuse.register(item)
                    let image = item.imageView ?? nativeField(item, "iconImageView") as? NSImageView
                    apply(cell: item.view, image: image, node: node, mounts: mounts, statuses: statuses, interests: &interests)
                }
            }
        }
        NativeThumbnails.shared.endScan()
        return interests
    }

    private static func apply(cell: NSView, image: NSImageView?, node: Any, mounts: [NativeMount],
                              statuses: [UUID: [String: String]], interests: inout [UUID: Set<String>]) {
        NativeThumbnails.shared.apply(cell: cell, icon: image, node: node, target: target(node, mounts: mounts), mounts: mounts)
        let old = cell.subviews.compactMap { $0 as? NativeBadgeView }.first
        guard let target = target(node, mounts: mounts), let image, image.bounds.width >= 12,
              image.bounds.height >= 12, !image.isHiddenOrHasHiddenAncestor else { old?.removeFromSuperview(); return }
        let icon = image.convert(image.bounds, to: cell)
        let side: CGFloat = icon.width >= 40 ? 18 : 13
        let y = cell.isFlipped ? icon.maxY - side * 0.65 : icon.minY - side * 0.35
        let rect = NSRect(x: max(0, min(cell.bounds.maxX - side, icon.maxX - side * 0.65)),
            y: max(0, min(cell.bounds.maxY - side, y)), width: side, height: side)
        guard rect.minX.isFinite, rect.minY.isFinite, rect.intersects(cell.bounds) else { old?.removeFromSuperview(); return }
        interests[target.mountID, default: []].insert(target.path)
        let badge = old ?? NativeBadgeView(frame: rect)
        if badge.superview !== cell { cell.addSubview(badge) }
        if badge.frame != rect { badge.frame = rect }
        let name = target.path.split(separator: "/").last.map(String.init) ?? "CloudMount"
        badge.update(state: statuses[target.mountID]?[target.path] ?? "unknown", name: name)
    }
}
