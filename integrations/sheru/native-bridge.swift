import AppKit
import ObjectiveC
import OSLog
import Darwin
import CryptoKit

// This is a local compatibility bridge for the exact Sheru build checked by
// patch-native.py. No Swift function addresses, memory offsets or credentials
// are used. All mutations go through CloudMount's existing validated CLI.
struct NativeMount: Codable, Equatable {
    let mountID: UUID
    let root: String
    let readOnly: Bool
    let state: String
}

struct NativeSelection: Equatable {
    let mount: NativeMount
    let paths: [String]
    var generation = ""
    var directoriesOnly = false

    static func relativePath(_ path: String) -> String? {
        guard !path.hasPrefix("/"), !path.utf8.contains(0), path.utf8.count <= 4096 else { return nil }
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        if path.isEmpty { return "" }
        let clean = path.hasSuffix("/") ? Array(components.dropLast()) : components
        guard clean.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              clean.first?.hasPrefix(".cloudmount-") != true else { return nil }
        return clean.joined(separator: "/")
    }

    static func remote(provider: String, path: String, mounts: [NativeMount]) -> (NativeMount, String)? {
        let id: UUID
        let relative: String
        if provider == "cloudmount" {
            let parts = path.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
            guard let first = parts.first, let parsed = UUID(uuidString: String(first)) else { return nil }
            id = parsed
            relative = parts.count == 2 ? String(parts[1]) : ""
        } else {
            let parts = provider.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2, parts[0] == "cloudmount", let parsed = UUID(uuidString: String(parts[1])) else { return nil }
            id = parsed
            relative = path
        }
        guard let clean = relativePath(relative),
              mounts.filter({ $0.mountID == id }).count == 1,
              let mount = mounts.first(where: { $0.mountID == id }), mount.state == "mounted" else { return nil }
        return (mount, clean)
    }

    static func local(url: URL, mounts: [NativeMount]) -> (NativeMount, String)? {
        guard url.isFileURL else { return nil }
        let path = url.standardizedFileURL.path
        let matches = mounts.filter { path == $0.root || path.hasPrefix($0.root + "/") }
        guard matches.count == 1, let mount = matches.first, mount.state == "mounted" else { return nil }
        let suffix = path == mount.root ? "" : String(path.dropFirst(mount.root.count + 1))
        guard let clean = relativePath(suffix) else { return nil }
        return (mount, clean)
    }

    static func make(_ targets: [(NativeMount, String)]) -> NativeSelection? {
        guard !targets.isEmpty, targets.count <= 256, let mount = targets.first?.0,
              targets.allSatisfy({ $0.0 == mount }) else { return nil }
        let paths = Array(Set(targets.map(\.1))).sorted()
        return NativeSelection(mount: mount, paths: paths)
    }

    var deletionPaths: [String] {
        paths.filter { child in !paths.contains { parent in child != parent && (parent.isEmpty || child.hasPrefix(parent + "/")) } }
    }
}

// Kernel mount identity, using MNT_NOWAIT: no server request is made while a
// menu opens. Recheck this identity before dispatch to reject stale mounts.
func nativeMountGenerations() -> [String: String] {
    let count = getfsstat(nil, 0, MNT_NOWAIT)
    guard count > 0, count < 4096 else { return [:] }
    typealias MountStat = statfs
    var records = [MountStat](repeating: MountStat(), count: Int(count) + 8)
    let actual = records.withUnsafeMutableBufferPointer {
        getfsstat($0.baseAddress, Int32($0.count * MemoryLayout<MountStat>.stride), MNT_NOWAIT)
    }
    guard actual > 0, actual <= records.count else { return [:] }
    var result: [String: String] = [:]
    for index in 0..<Int(actual) {
        var record = records[index]
        let path = withUnsafePointer(to: &record.f_mntonname) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        result[path] = "\(record.f_fsid.val.0):\(record.f_fsid.val.1)"
    }
    return result
}

func nativeMountGeneration(_ root: String) -> String? { nativeMountGenerations()[root] }

enum NativeCLIError: LocalizedError {
    case rejected(String)
    case uncertain

    var errorDescription: String? {
        switch self {
        case .rejected(let message): return message
        case .uncertain: return "CloudMount 操作结果尚未确认，请先核对项目状态，不要重复删除。"
        }
    }
}

enum NativeCLI {
    static let executable = "/Applications/CloudMount.app/Contents/MacOS/cloudmountctl"

    static func statusBatches(_ paths: [String], mountID: UUID) throws -> [[String]] {
        let base = try JSONSerialization.data(withJSONObject: ["request": "status", "mountID": mountID.uuidString, "paths": []]).count
        var result: [[String]] = [], batch: [String] = []
        var bytes = base
        for path in paths {
            let encoded = try JSONSerialization.data(withJSONObject: path, options: .fragmentsAllowed).count
            if !batch.isEmpty && (batch.count == 256 || bytes + encoded + 1 > 65_536) {
                result.append(batch); batch = []; bytes = base
            }
            guard base + encoded <= 65_536 else { throw NativeCLIError.rejected("文件路径超过请求限制。") }
            bytes += encoded + (batch.isEmpty ? 0 : 1); batch.append(path)
        }
        if !batch.isEmpty { result.append(batch) }
        return result
    }

    static func call(_ request: [String: Any], timeoutSeconds: Double = 8, launchPath: String = executable) throws -> Any {
        let input = try JSONSerialization.data(withJSONObject: request)
        guard input.count <= 65_536 else { throw NativeCLIError.rejected("选择项目过多，请分批操作。") }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: launchPath, isDirectory: false)
        process.arguments = []
        // Regular, unlinked files avoid inherited-pipe EOF hangs and keep the
        // deadline independent of a child's pipe behaviour.
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: temporary) }
        func privateHandle(_ name: String) throws -> FileHandle {
            let path = temporary.appendingPathComponent(name, isDirectory: false).path
            let descriptor = Darwin.open(path, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
            guard descriptor >= 0 else { throw NativeCLIError.rejected("无法建立本机命令通道。") }
            guard unlink(path) == 0 else { close(descriptor); throw NativeCLIError.uncertain }
            return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        }
        let stdin = try privateHandle("input"), stdout = try privateHandle("output")
        defer { try? stdin.close(); try? stdout.close() }
        try stdin.write(contentsOf: input + Data([10])); try stdin.seek(toOffset: 0)
        process.standardInput = stdin; process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        do { try process.run() }
        catch { throw NativeCLIError.rejected("无法启动 CloudMount，请确认它已安装，并且这个连接已经连上。") }
        let deadline = ProcessInfo.processInfo.systemUptime + timeoutSeconds
        while process.isRunning {
            if ProcessInfo.processInfo.systemUptime >= deadline {
                process.terminate()
                let grace = ProcessInfo.processInfo.systemUptime + 0.25
                while process.isRunning && ProcessInfo.processInfo.systemUptime < grace { Thread.sleep(forTimeInterval: 0.01) }
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                throw NativeCLIError.uncertain
            }
            var metadata = stat()
            guard fstat(stdout.fileDescriptor, &metadata) == 0, metadata.st_size <= 8_388_608 else {
                kill(process.processIdentifier, SIGKILL); throw NativeCLIError.uncertain
            }
            Thread.sleep(forTimeInterval: 0.01)
        }
        try stdout.seek(toOffset: 0)
        let data = try stdout.read(upToCount: 8_388_609) ?? Data()
        guard data.count <= 8_388_608 else { throw NativeCLIError.uncertain }
        guard let reply = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw NativeCLIError.uncertain }
        guard process.terminationStatus == 0, reply["ok"] as? Bool == true else {
            let error = reply["error"] as? [String: Any]
            if let code = error?["code"] as? String,
               ["invalidRequest", "invalidPath", "invalidSession", "collision", "readOnly", "needsNetwork", "busy", "forbidden", "rejected"].contains(code) {
                throw NativeCLIError.rejected(error?["message"] as? String ?? "CloudMount 已拒绝操作。")
            }
            throw NativeCLIError.uncertain
        }
        return reply["result"] ?? NSNull()
    }

    static func mounts() throws -> [NativeMount] {
        let data = try JSONSerialization.data(withJSONObject: call(["request": "list"]))
        let mounts = try JSONDecoder().decode([NativeMount].self, from: data)
        guard nativeValidMounts(mounts) else { throw NativeCLIError.uncertain }
        return mounts
    }
}


func bridgeError(_ message: String) -> NSError {
    NSError(domain: "CloudMountSheru", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
}

func nativeSnapshotIsFresh(_ sampled: TimeInterval, now: TimeInterval = ProcessInfo.processInfo.systemUptime,
                           maximumAge: TimeInterval = 8) -> Bool {
    sampled.isFinite && now >= sampled && now - sampled < maximumAge
}

// Read named Swift stored properties through supported reflection, never KVC
// arbitrary keys or hard-coded field offsets. Unknown layouts simply opt out.
func nativeField(_ object: Any, _ name: String) -> Any? {
    var mirror: Mirror? = Mirror(reflecting: object)
    while let current = mirror {
        if let value = current.children.first(where: { $0.label == name })?.value {
            let wrapped = Mirror(reflecting: value)
            return wrapped.displayStyle == .optional ? wrapped.children.first?.value : value
        }
        mirror = current.superclassMirror
    }
    return nil
}

// Open the collection existential rather than cast an entire [Node] to [Any].
// A large grid must only box the visible/selected nodes, not every file twice
// per second. Array's random access preserves O(visible items) work here.
func nativeIndexedValues(_ value: Any, indexes: [Int]) -> [Int: Any] {
    guard indexes.count <= NativeBadges.maximumVisibleItems,
          let values = value as? any RandomAccessCollection else { return [:] }
    return nativeIndexedValuesInCollection(values, indexes: indexes)
}

private func nativeIndexedValuesInCollection<C: RandomAccessCollection>(_ values: C, indexes: [Int]) -> [Int: Any] {
    var result: [Int: Any] = [:]
    for offset in indexes where offset >= 0 && offset < values.count {
        result[offset] = values[values.index(values.startIndex, offsetBy: offset)]
    }
    return result
}

func nativeDescendants<T: NSView>(_ view: NSView, as type: T.Type) -> [T] {
    var stack = [view], found: [T] = [], visited = 0
    while let current = stack.popLast(), visited < 4096 {
        visited += 1
        if let match = current as? T { found.append(match); continue }
        let remaining = max(0, 4096 - visited - stack.count)
        stack.append(contentsOf: current.subviews.prefix(remaining).reversed())
    }
    return found
}

private final class NativeMenuContext: NSObject {
    weak var controller: NSViewController?
    let selection: NativeSelection
    let created = Date()
    let action: String

    init(controller: NSViewController, selection: NativeSelection, action: String) {
        self.controller = controller; self.selection = selection; self.action = action
    }
}

private final class CloudMountNativeBridge: NSObject, NSMenuItemValidation {
    static let shared = CloudMountNativeBridge()
    private let logger = Logger(subsystem: "com.sigurd.cloudmount", category: "SheruNative")
    private let worker = DispatchQueue(label: "com.sigurd.cloudmount.sheru-commands", qos: .utility)
    private var mounts: [NativeMount] = []
    private var sampled = -Double.infinity
    private var statuses: [UUID: [String: String]] = [:]
    private var interests: [UUID: Set<String>] = [:]
    private var generations: [UUID: String] = [:]
    private var timer: Timer?
    private var badgeSamples: [UUID: [String: TimeInterval]] = [:]
    private var lastScan = -Double.infinity
    private lazy var watch = NativeWatch { [weak self] event in self?.watchEvent(event) }
    private var tick = 0
    private var busy = false
    private var deleteKeys: Any?

    func start() {
        NativeOpen.shared.start()
        watch.start()
        deleteKeys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, NativeDeleteShortcut.matches(keyCode: event.keyCode, modifiers: event.modifierFlags, isRepeat: event.isARepeat),
                  let controller = NativeDeleteShortcut.controller(in: event.window ?? NSApp.keyWindow),
                  self.deleteSelection(controller) else { return event }
            return nil
        }
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self else { return }
            let visible = NSApplication.shared.windows.contains {
                $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible)
            }
            let interval: TimeInterval = !visible ? 15 : (NSApplication.shared.isActive ? 0.5 : 3)
            let now = ProcessInfo.processInfo.systemUptime
            if now - self.lastScan >= interval {
                self.lastScan = now
                if visible { self.updateBadges() }
                else { NativeThumbnails.shared.suspend(); self.interests = [:]; self.statuses = [:]; self.badgeSamples = [:]; self.watch.replace([:]) }
            }
        }
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func updateBadges() {
        let now = ProcessInfo.processInfo.systemUptime
        let current = nativeMountGenerations()
        let active = nativeSnapshotIsFresh(sampled, maximumAge: 35) ? mounts.filter {
            let expected = generations[$0.mountID]
            return expected != nil && current[$0.root] == expected
        } : []
        var fresh: [UUID: [String: String]] = [:]
        for (id, badges) in statuses {
            fresh[id] = badges.filter { nativeSnapshotIsFresh(badgeSamples[id]?[$0.key] ?? -.infinity, now: now, maximumAge: 35) }
        }
        interests = NativeBadges.refresh(mounts: active, statuses: fresh)
        for (id, badges) in statuses {
            statuses[id] = badges.filter { interests[id]?.contains($0.key) == true }
            badgeSamples[id] = badgeSamples[id]?.filter { interests[id]?.contains($0.key) == true }
        }
        watch.replace(interests)
    }

    private func refreshMounts() { watch.refresh() }

    func preserveOutline(_ controller: NSViewController, notification: NSNotification?) -> NativeOutlineRefresh? {
        guard nativeSnapshotIsFresh(sampled, maximumAge: 35) else { return nil }
        let current = nativeMountGenerations()
        let active = mounts.filter { generations[$0.mountID] != nil && current[$0.root] == generations[$0.mountID] }
        if let notification {
            guard let renamed = NativeOutlineHooks.rename(controller: controller, notification: notification, mounts: active) else { return nil }
            return NativeOutlineRefresh(controller: controller, mounts: active, renamed: renamed)
        }
        guard !NativeDeleteShortcut.isEditing(in: controller) else { return nil }
        return NativeOutlineRefresh(controller: controller, mounts: active)
    }

    private func watchEvent(_ event: [String: Any]) {
        guard let kind = event["event"] as? String else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if kind == "disconnected" {
            mounts = []; generations = [:]; statuses = [:]; badgeSamples = [:]; sampled = -.infinity
            NativePreview.shared.remember([])
            NativeFavoritesDrag.shared.remember([])
            NativeNavigation.shared.remember([])
            NativePathActions.shared.remember([])
            NativeFileDrag.shared.remember([])
            NativeCreate.shared.remember([])
        } else if kind == "mounts", let array = event["mounts"] as? [[String: Any]], array.count <= 256 {
            guard let data = try? JSONSerialization.data(withJSONObject: array),
                  let next = try? JSONDecoder().decode([NativeMount].self, from: data),
                  Set(next.map(\.mountID)).count == next.count else { return }
            guard nativeValidMounts(next) else { return }
            let nextGenerations = Dictionary(uniqueKeysWithValues: array.compactMap { row -> (UUID, String)? in
                guard let id = row["mountID"] as? String, let uuid = UUID(uuidString: id),
                      let generation = row["generation"] as? String, generation.utf8.count <= 80 else { return nil }
                return (uuid, generation)
            })
            for id in generations.keys where generations[id] != nextGenerations[id] {
                statuses.removeValue(forKey: id); badgeSamples.removeValue(forKey: id)
            }
            mounts = next; generations = nextGenerations; sampled = now
            NativeOpen.shared.remember(next)
            NativePreview.shared.remember(next)
            NativeFavoritesDrag.shared.remember(next)
            NativeNavigation.shared.remember(next, generations: nextGenerations)
            NativePathActions.shared.remember(next)
            NativeFileDrag.shared.remember(next, generations: nextGenerations)
            NativeCreate.shared.remember(next, generations: nextGenerations)
            NativeFavorites.reconcile(next)
        } else if let raw = event["mountID"] as? String, let id = UUID(uuidString: raw),
                  let paths = event["paths"] as? [String], paths.count <= 256 {
            if kind == "unavailable" {
                for path in paths { statuses[id]?.removeValue(forKey: path); badgeSamples[id]?.removeValue(forKey: path) }
            } else if let generation = event["generation"] as? String,
                      generations[id] == generation || (kind == "snapshot" && mounts.contains(where: { $0.mountID == id })) {
                if generations[id] != generation {
                    statuses[id] = [:]; badgeSamples[id] = [:]; generations[id] = generation
                }
                if kind == "snapshot" {
                    for path in paths { statuses[id]?.removeValue(forKey: path) }
                }
                for path in event["removed"] as? [String] ?? [] { statuses[id]?.removeValue(forKey: path) }
                for (path, state) in event["badges"] as? [String: String] ?? [:] { statuses[id, default: [:]][path] = state }
                for path in paths { badgeSamples[id, default: [:]][path] = now }
            }
        }
        // Transport events mutate only cached values. The bounded scan timer
        // paints changes, avoiding one full view walk per service delta.
    }

    private func selection(_ controller: NSViewController, requireFresh: Bool = true, openingMenu: Bool = true) -> NativeSelection? {
        guard !requireFresh || nativeSnapshotIsFresh(sampled, maximumAge: 35) else { return nil }
        if openingMenu && nativeField(controller, "menuTargetsEmptyArea") as? Bool != false { return nil }
        let nodes: [Any]
        if let outline = nativeDescendants(controller.view, as: NSOutlineView.self).first {
            guard !outline.selectedRowIndexes.isEmpty, outline.selectedRowIndexes.count <= 256 else { return nil }
            if openingMenu && (outline.clickedRow < 0 || !outline.selectedRowIndexes.contains(outline.clickedRow)) { return nil }
            nodes = outline.selectedRowIndexes.compactMap { outline.item(atRow: $0) }
        } else if let grid = nativeDescendants(controller.view, as: NSCollectionView.self).first,
                  let values = nativeField(controller, "nodes"),
                  !grid.selectionIndexPaths.isEmpty, grid.selectionIndexPaths.count <= 256 {
            let indexes = grid.selectionIndexPaths.sorted { $0.item < $1.item }
            guard indexes.allSatisfy({ $0.section == 0 }) else { return nil }
            let selected = nativeIndexedValues(values, indexes: indexes.map(\.item))
            guard selected.count == indexes.count else { return nil }
            nodes = indexes.compactMap { selected[$0.item] }
        } else { return nil }
        var targets: [(NativeMount, String)] = []
        for node in nodes {
            if String(reflecting: type(of: node)) == "Sheru.RemoteNode" {
                guard let provider = nativeField(node, "provider"), let id = nativeField(provider, "id") as? String,
                      let path = nativeField(node, "path") as? String,
                      let target = NativeSelection.remote(provider: id, path: path, mounts: mounts) else { return nil }
                targets.append(target)
            } else {
                guard let url = (nativeField(node, "localURL") ?? nativeField(node, "url")) as? URL,
                      let target = NativeSelection.local(url: url, mounts: mounts) else { return nil }
                targets.append(target)
            }
        }
        guard var selected = NativeSelection.make(targets), let generation = nativeMountGeneration(selected.mount.root) else { return nil }
        selected.generation = generation
        selected.directoriesOnly = NativeFavorites.accepts(nodes)
        return selected
    }

    func update(_ menu: NSMenu, controller: NSViewController) {
        for item in menu.items where item.identifier?.rawValue.hasPrefix("cloudmount.native.") == true {
            menu.removeItem(item)
        }
        for item in menu.items where item.action.flatMap({ NativePathAction(rawValue: NSStringFromSelector($0)) }) != nil {
            if let enabled = NativePathActions.shared.menuValidation(controller) { item.isEnabled = enabled }
        }
        // The original delegate already reconciled the right-click selection.
        guard let selected = selection(controller) else { return }
        for item in menu.items where ["moveToTrash:", "deletePermanently:", "addToFavorites:", "removeFromFavorites:"].contains(item.action.map(NSStringFromSelector) ?? "") {
            menu.removeItem(item)
        }
        NativeOpenWith.shared.add(to: menu, controller: controller, mounts: mounts)
        let isFavorite = NativeFavorites.contains(selected)
        if isFavorite || selected.directoriesOnly {
            let favoriteAction = isFavorite ? "favoriteRemove" : "favoriteAdd"
            let favorite = NSMenuItem(title: isFavorite ? "从个人收藏移除" : "添加到个人收藏",
                                      action: #selector(invoke(_:)), keyEquivalent: "")
            favorite.identifier = NSUserInterfaceItemIdentifier("cloudmount.native.favorite")
            favorite.target = self
            favorite.representedObject = NativeMenuContext(controller: controller, selection: selected, action: favoriteAction)
            favorite.isEnabled = !busy
            menu.insertItem(favorite, at: min(2, menu.items.count))
        }
        let separator = NSMenuItem.separator()
        separator.identifier = NSUserInterfaceItemIdentifier("cloudmount.native.separator")
        menu.addItem(separator)
        for (action, title) in [("pin", "下载到这台 Mac，断网也能用"), ("unpin", "不再保留在这台 Mac"), ("evict", "腾出这台 Mac 的空间"), ("delete", "永久删除")] {
            let item = NSMenuItem(title: title, action: #selector(invoke(_:)), keyEquivalent: "")
            item.identifier = NSUserInterfaceItemIdentifier("cloudmount.native." + action)
            item.target = self
            item.representedObject = NativeMenuContext(controller: controller, selection: selected, action: action)
            item.isEnabled = !busy && !(action == "delete" && (selected.mount.readOnly || selected.paths.contains("")))
            menu.addItem(item)
        }
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard !busy, let context = item.representedObject as? NativeMenuContext,
              context.controller != nil, Date().timeIntervalSince(context.created) < 30 else { return false }
        return context.action != "delete" || (!context.selection.mount.readOnly && !context.selection.paths.contains(""))
    }

    @objc private func invoke(_ item: NSMenuItem) {
        guard !busy, let context = item.representedObject as? NativeMenuContext,
              let controller = context.controller, controller.view.window?.isVisible == true,
              Date().timeIntervalSince(context.created) < 30,
              selection(controller, requireFresh: false, openingMenu: false) == context.selection else {
            showError("选择或连接已变化，请重新右键选择项目。")
            return
        }
        if context.action == "favoriteAdd" || context.action == "favoriteRemove" {
            NativeFavorites.change(context.selection, remove: context.action == "favoriteRemove")
            return
        }
        if context.action == "delete" {
            guard !context.selection.mount.readOnly, !context.selection.paths.contains("") else { return }
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "CloudMount：永久删除 \(context.selection.deletionPaths.count) 个项目？"
            alert.informativeText = "这些文件和文件夹会从服务器上永久删除，不会放进废纸篓，无法撤销。断网时会先记下来，联网后再删除；如果服务器上的文件在这期间变了，会先来问你。"
            let text = NSTextView(frame: NSRect(x: 0, y: 0, width: 440, height: 130))
            text.isEditable = false
            text.string = "连接：\(URL(fileURLWithPath: context.selection.mount.root, isDirectory: true).lastPathComponent)\n" + context.selection.deletionPaths.joined(separator: "\n")
            let scroll = NSScrollView(frame: text.frame)
            scroll.hasVerticalScroller = true; scroll.documentView = text
            alert.accessoryView = scroll
            alert.addButton(withTitle: "取消").keyEquivalent = "\r"
            alert.addButton(withTitle: "永久删除").keyEquivalent = ""
            guard alert.runModal() == .alertSecondButtonReturn else { return }
            guard Date().timeIntervalSince(context.created) < 30,
                  selection(controller, requireFresh: false, openingMenu: false) == context.selection else {
                showError("确认期间选择或连接已变化，或确认已超时。请重新右键选择项目。")
                return
            }
        }
        busy = true
        let requestID = UUID()
        worker.async {
            var completed = 0
            var failure: String?
            var pendingDeletion: String?
            var unknownDeletion: String?
            do {
                let current = try NativeCLI.mounts()
                guard current.contains(context.selection.mount), nativeMountGeneration(context.selection.mount.root) == context.selection.generation else { throw bridgeError("连接已重新连接过或发生变化，请重新选择项目。") }
                let paths = context.action == "delete" ? context.selection.deletionPaths : context.selection.paths
                for path in paths {
                    guard nativeMountGeneration(context.selection.mount.root) == context.selection.generation else { throw bridgeError("连接已重新连接过，剩下的操作没有执行。") }
                    var request: [String: Any] = ["request": "action", "mountID": context.selection.mount.mountID.uuidString,
                                                  "path": path, "action": context.action]
                    if context.action == "delete" {
                        let operation = UUID().uuidString
                        request["operationID"] = operation
                        pendingDeletion = operation
                        self.logger.notice("Sheru deletion dispatched, request \(requestID.uuidString, privacy: .public), operation \(operation, privacy: .public)")
                    }
                    _ = try NativeCLI.call(request, timeoutSeconds: 30)
                    completed += 1
                    pendingDeletion = nil
                }
            } catch {
                failure = error.localizedDescription
                if case NativeCLIError.uncertain = error { unknownDeletion = pendingDeletion }
            }
            self.logger.notice("Sheru native action \(context.action, privacy: .public), request \(requestID.uuidString, privacy: .public), accepted \(completed), failed \(failure != nil)")
            DispatchQueue.main.async {
                self.busy = false
                self.refreshMounts()
                if let failure {
                    let unknown = unknownDeletion.map { "\n另有 1 项删除结果未确认，操作编号：\($0)。请先核实，不要重复删除。" } ?? ""
                    self.showError("已确认接受 \(completed) 项；剩余项目已停止。\n" + failure + unknown)
                }
                // Pin/unpin/evict only change sync status: the watch repaints
                // badges without rebuilding the tree. Namespace changes need
                // a listing refresh, with expansion restored by stable paths.
                if context.action == "delete", completed > 0,
                   let callback = nativeField(controller, "onRefresh") as? (() -> Void) {
                    let outlineRefresh = NativeOutlineRefresh(controller: controller, selection: context.selection, mounts: self.mounts)
                    outlineRefresh?.begin()
                    callback()
                }
            }
        }
    }

    /// Return false only for unrelated files so Sheru keeps its native local
    /// Trash behavior. All recognized CloudMount paths keep permanent deletion.
    func deleteSelection(_ controller: NSViewController) -> Bool {
        guard let selected = selection(controller, openingMenu: false) else { return false }
        // Sheru's menu key equivalent can reach its browser action while a
        // field editor owns the key. Keep Command-Backspace in text editing.
        if let editor = NativeDeleteShortcut.textEditor(in: controller),
           let event = NSApp.currentEvent, event.type == .keyDown,
           NativeDeleteShortcut.matches(keyCode: event.keyCode, modifiers: event.modifierFlags, isRepeat: false) {
            editor.deleteToBeginningOfLine(nil)
            return true
        }
        guard !NativeDeleteShortcut.isEditing(in: controller),
              NativeDeleteShortcut.controller(in: controller.view.window) != nil else { return true }
        guard !busy else { return true }
        guard !selected.mount.readOnly, !selected.paths.contains("") else {
            showError("只读连接或连接根目录不能删除。")
            return true
        }
        let item = NSMenuItem()
        item.representedObject = NativeMenuContext(controller: controller, selection: selected, action: "delete")
        invoke(item)
        return true
    }

    func favoriteSelection(_ controller: NSViewController, remove: Bool) -> Bool {
        guard let selected = selection(controller, openingMenu: false) else { return false }
        guard remove || selected.directoriesOnly else { return true }
        NativeFavorites.change(selected, remove: remove)
        return true
    }

    private func showError(_ message: String) {
        let alert = NSAlert(); alert.alertStyle = .warning
        alert.messageText = "CloudMount 操作未完成"; alert.informativeText = message
        alert.addButton(withTitle: "好")
        alert.runModal()
    }
}

private var installedKey: UInt8 = 0

@_cdecl("CloudMountSheruInstall")
public func cloudMountSheruInstall() {
    let info = Bundle.main.infoDictionary ?? [:]
    guard Bundle.main.bundleIdentifier == "tech.typesafe.sheru",
          info["CFBundleShortVersionString"] as? String == "0.1.17",
          info["CloudMountNativeBridgeVersion"] as? String == "0.2.17",
          info["CloudMountOriginalExecutableSHA256"] as? String == "59f8cba6239f1aa59dac3892d922516d30ceefdfa6e7df7d06a79f61cf6666db",
          let cls = NSClassFromString("Sheru.FileBrowserViewController"),
          objc_getAssociatedObject(cls, &installedKey) == nil,
          let method = class_getInstanceMethod(cls, NSSelectorFromString("menuNeedsUpdate:")),
          method_getNumberOfArguments(method) == 3,
          let encoding = method_getTypeEncoding(method), String(cString: encoding).hasPrefix("v") else { return }
    typealias Update = @convention(c) (AnyObject, Selector, NSMenu) -> Void
    let original = unsafeBitCast(method_getImplementation(method), to: Update.self)
    let hook: @convention(block) (AnyObject, NSMenu) -> Void = { object, menu in
        original(object, NSSelectorFromString("menuNeedsUpdate:"), menu)
        if let controller = object as? NSViewController {
            CloudMountNativeBridge.shared.update(menu, controller: controller)
        }
    }
    method_setImplementation(method, imp_implementationWithBlock(hook))
    NativeOpen.install(on: cls)
    NativeFavoritesDrag.install()
    NativeOutlineHooks.install(on: cls) { controller, notification in
        CloudMountNativeBridge.shared.preserveOutline(controller, notification: notification)
    }
    for name in ["Sheru.FileBrowserViewController", "Sheru.FileListViewController", "Sheru.IconGridViewController"] {
        if let target = NSClassFromString(name) {
            NativeOutlineHooks.installMutations(on: target) { controller in
                CloudMountNativeBridge.shared.preserveOutline(controller, notification: nil)
            }
        }
    }
    if let list = NSClassFromString("Sheru.FileListViewController") {
        NativeFileDrag.install(on: list) { controller in
            CloudMountNativeBridge.shared.preserveOutline(controller, notification: nil)
        }
    }
    if let grid = NSClassFromString("Sheru.IconGridViewController") { NativeGridDrag.install(on: grid) }
    for name in ["Sheru.FileBrowserViewController", "Sheru.FileListViewController", "Sheru.IconGridViewController"] {
        if let target = NSClassFromString(name) {
            NativeCreate.install(on: target) { controller in
                CloudMountNativeBridge.shared.preserveOutline(controller, notification: nil)
            }
        }
    }
    NativePathHooks.install(on: cls)
    NativeNavigation.install(on: cls)
    for name in ["moveToTrash:", "deletePermanently:", "addToFavorites:", "removeFromFavorites:"] {
        let selector = NSSelectorFromString(name)
        guard let action = class_getInstanceMethod(cls, selector), method_getNumberOfArguments(action) == 3,
              let encoding = method_getTypeEncoding(action), String(cString: encoding).hasPrefix("v") else { continue }
        typealias Action = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
        let originalAction = unsafeBitCast(method_getImplementation(action), to: Action.self)
        let block: @convention(block) (AnyObject, AnyObject?) -> Void = { object, sender in
            if let controller = object as? NSViewController {
                let handled = name == "addToFavorites:" || name == "removeFromFavorites:"
                    ? CloudMountNativeBridge.shared.favoriteSelection(controller, remove: name == "removeFromFavorites:")
                    : CloudMountNativeBridge.shared.deleteSelection(controller)
                if handled { return }
            }
            originalAction(object, selector, sender)
        }
        method_setImplementation(action, imp_implementationWithBlock(block))
    }
    objc_setAssociatedObject(cls, &installedKey, true, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    CloudMountNativeBridge.shared.start()
    NativeLoadedMarker.publish()
}
