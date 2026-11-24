import AppKit
import UniformTypeIdentifiers

private final class NativeOpenWithContext {
    weak var controller: NSViewController?
    let files: [NativeOpenItem]
    let application: URL?
    init(_ controller: NSViewController, files: [NativeOpenItem], application: URL? = nil) {
        self.controller = controller; self.files = files; self.application = application
    }
}

/// Uses Launch Services' content-type registry, never remote file contents, to
/// populate the menu. Every launch still passes the normal open validation.
final class NativeOpenWith: NSObject {
    static let shared = NativeOpenWith()
    private let worker = DispatchQueue(label: "com.sigurd.cloudmount.open-with", qos: .userInitiated)

    func add(to menu: NSMenu, controller: NSViewController, mounts: [NativeMount]) {
        guard let nodes = NativeOpenCapture.selectedNodes(in: controller),
              case .files(let files) = NativeOpenCapture.capture(nodes, mounts: mounts, generation: nativeMountGeneration),
              !files.isEmpty else { return }
        for item in menu.items where item.submenu?.items.contains(where: {
            ["openWithApp:", "alwaysOpenWithApp:"].contains($0.action.map(NSStringFromSelector) ?? "")
        }) == true { menu.removeItem(item) }
        let parent = NSMenuItem(title: "打开方式", action: nil, keyEquivalent: "")
        parent.identifier = NSUserInterfaceItemIdentifier("cloudmount.native.openWith")
        let submenu = NSMenu(title: "打开方式"); parent.submenu = submenu
        let context = NativeOpenWithContext(controller, files: files)
        let standard = entry("默认应用打开", context: context, action: #selector(open(_:)))
        submenu.addItem(standard)
        submenu.addItem(.separator())
        let other = entry("选择其他应用", context: context, action: #selector(choose(_:)))
        submenu.addItem(other)
        let index = menu.items.firstIndex { $0.action.map(NSStringFromSelector) == "openSelection:" }.map { $0 + 1 } ?? 0
        menu.insertItem(parent, at: index)
        worker.async {
            let types = Set(files.map { $0.url.pathExtension.lowercased() })
            var candidates: Set<URL>?
            for ext in types {
                guard let type = UTType(filenameExtension: ext) else { candidates = []; break }
                let available = Set(NSWorkspace.shared.urlsForApplications(toOpen: type))
                candidates = candidates.map { $0.intersection(available) } ?? available
            }
            var apps = Array(candidates ?? []).filter { $0.pathExtension == "app" }
            if types == ["ai"], Bundle(url: URL(fileURLWithPath: "/Applications/VectorCraft.app")) != nil {
                apps.insert(URL(fileURLWithPath: "/Applications/VectorCraft.app"), at: 0)
            }
            // Launch Services may know old staged copies; prefer installed apps
            // and one entry per bundle identity.
            apps.sort { ($0.path.hasPrefix("/Applications/") ? 0 : 1, $0.path) < ($1.path.hasPrefix("/Applications/") ? 0 : 1, $1.path) }
            var seen = Set<String>()
            let named = apps.compactMap { url -> (URL,String)? in
                guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier, seen.insert(id).inserted else { return nil }
                return (url, bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? bundle.object(forInfoDictionaryKey: "CFBundleName") as? String ?? url.deletingPathExtension().lastPathComponent)
            }.prefix(20)
            DispatchQueue.main.async {
                guard let controller = context.controller, self.valid(context) != nil else { return }
                for (offset, value) in named.enumerated() {
                    submenu.insertItem(self.entry(value.1, context: NativeOpenWithContext(controller, files: files, application: value.0), action: #selector(self.open(_:))), at: offset + 1)
                }
            }
        }
    }

    private func entry(_ title: String, context: NativeOpenWithContext, action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self; item.representedObject = context; return item
    }

    private func valid(_ context: NativeOpenWithContext) -> NSWindow? {
        guard let controller = context.controller, let window = controller.view.window, window.isVisible,
              let nodes = NativeOpenCapture.selectedNodes(in: controller),
              case .files(let selected) = NativeOpenCapture.capture(nodes, mounts: Array(Set(context.files.map(\.mount.mountID))).compactMap { id in context.files.first { $0.mount.mountID == id }?.mount }, generation: nativeMountGeneration),
              selected == context.files else { return nil }
        return window
    }

    @objc private func open(_ sender: NSMenuItem) {
        guard let context = sender.representedObject as? NativeOpenWithContext, valid(context) != nil else { return }
        NativeOpen.shared.submit(context.files, application: context.application)
    }

    @objc private func choose(_ sender: NSMenuItem) {
        guard let context = sender.representedObject as? NativeOpenWithContext, let window = valid(context), window.attachedSheet == nil else { return }
        let panel = NSOpenPanel()
        panel.title = "选择用于打开文件的应用"; panel.prompt = "打开"
        panel.message = "直接打开这个文件；不会更改系统的默认应用。"
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.allowedContentTypes = [.applicationBundle]; panel.canChooseFiles = true
        panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.beginSheetModal(for: window) { result in
            guard result == .OK, let application = panel.url, self.valid(context) != nil else { return }
            NativeOpen.shared.submit(context.files, application: application)
        }
    }
}
