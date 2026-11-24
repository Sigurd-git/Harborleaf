import AppKit
import Darwin
import ObjectiveC

enum NativeCreateAction: String {
    case folder = "newFolder:"
    case file = "newFile:"
    var name: String { self == .folder ? "untitled folder" : "untitled.txt" }
}

/// No existence preflight: only the kernel's exclusive create decides whether
/// a name is available. All descriptor work belongs on the create worker.
enum NativeCreateAtomic {
    static let maximumAttempts = 10_000

    static func name(_ base: String, number: Int, directory: Bool) -> String {
        guard number > 1 else { return base }
        let ext = directory ? "" : (base as NSString).pathExtension
        guard !ext.isEmpty else { return base + " \(number)" }
        return String(base.dropLast(ext.count + 1)) + " \(number)." + ext
    }

    private static func identity(_ descriptor: Int32, generation: String) throws -> stat {
        var metadata = stat(), filesystem = statfs()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFDIR,
              fstatfs(descriptor, &filesystem) == 0,
              "\(filesystem.f_fsid.val.0):\(filesystem.f_fsid.val.1)" == generation else {
            throw bridgeError("要新建的位置或连接已经变化，没有创建。")
        }
        return metadata
    }

    /// Walk the absolute root too: O_NOFOLLOW on just the final mount component
    /// would still follow a symlink in one of its ancestors.
    private static func parent(_ item: NativeOpenItem) throws -> Int32 {
        var descriptor = Darwin.open("/", O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        do {
            for component in item.mount.root.split(separator: "/") {
                let next = openat(descriptor, String(component), O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard next >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
                close(descriptor); descriptor = next
            }
            _ = try identity(descriptor, generation: item.generation)
            for component in item.path.split(separator: "/") {
                let next = openat(descriptor, String(component), O_EVTONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard next >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
                close(descriptor); descriptor = next
                _ = try identity(descriptor, generation: item.generation)
            }
            return descriptor
        } catch { close(descriptor); throw error }
    }

    @discardableResult
    static func create(in item: NativeOpenItem, directory: Bool, base: String,
                       limit: Int = maximumAttempts, isCurrent: () -> Bool = { true }) throws -> String {
        guard NativePathCapture.valid([item]), item.isDirectory, !item.mount.readOnly,
              !base.isEmpty, base != ".", base != "..", !base.contains("/"),
              !base.hasPrefix(".cloudmount-"), base.utf8.count <= 255,
              base.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil,
              (1...maximumAttempts).contains(limit) else {
            throw bridgeError("CloudMount 新建目标、名称或序号上界无效，或连接为只读。")
        }
        let descriptor = try parent(item)
        defer { close(descriptor) }
        let expected = try identity(descriptor, generation: item.generation)
        for number in 1...limit {
            let candidate = name(base, number: number, directory: directory)
            guard candidate.utf8.count <= 255 else { throw bridgeError("新建名称超过文件系统长度限制。") }
            guard isCurrent() else { throw bridgeError("当前文件夹或连接已经变化，已取消新建。") }
            // Rewalk to detect a renamed/replaced parent as well as remounts.
            // The actual mutation is relative to the held directory descriptor.
            let current = try parent(item)
            let metadata: stat
            do { metadata = try identity(current, generation: item.generation) }
            catch { close(current); throw error }
            close(current)
            guard metadata.st_dev == expected.st_dev, metadata.st_ino == expected.st_ino else {
                throw bridgeError("新建目录已移动或被替换，已停止创建。")
            }
            // Check the held descriptor again after the main-thread admission.
            _ = try identity(descriptor, generation: item.generation)
            if directory {
                if mkdirat(descriptor, candidate, 0o777) == 0 { return candidate }
            } else {
                let file = openat(descriptor, candidate, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o666)
                if file >= 0 {
                    // A new file is deliberately empty; no truncation or write.
                    let flushed = fsync(file), flushError = errno
                    let result = close(file), closeError = errno
                    guard flushed == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(flushError)) }
                    guard result == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(closeError)) }
                    return candidate
                }
            }
            let failure = errno
            if failure != EEXIST { throw NSError(domain: NSPOSIXErrorDomain, code: Int(failure)) }
        }
        throw bridgeError("已尝试 \(limit) 个名称，重名序号已达上界；请整理目录后重试。")
    }
}

protocol NativeCreateResolving {
    func generations() -> [String: String]
    func mounts() throws -> [NativeMount]
    func status(_ mount: NativeMount) throws -> NativeOpenStatus
    func create(_ action: NativeCreateAction, in target: NativeOpenItem, isCurrent: () -> Bool) throws -> String
}

struct NativeCreateResolver: NativeCreateResolving {
    func generations() -> [String: String] { nativeMountGenerations() }
    func mounts() throws -> [NativeMount] { try NativeCLI.mounts() }
    func status(_ mount: NativeMount) throws -> NativeOpenStatus { try NativePathResolver().status(mount) }
    func create(_ action: NativeCreateAction, in target: NativeOpenItem, isCurrent: () -> Bool) throws -> String {
        try NativeCreateAtomic.create(in: target, directory: action == .folder, base: action.name, isCurrent: isCurrent)
    }
}

final class NativeCreatePipeline {
    private let resolver: NativeCreateResolving
    private let worker = DispatchQueue(label: "com.sigurd.cloudmount.sheru-create", qos: .userInitiated)
    private var busy = false
    var report: (String) -> Void
    var didFinish: (() -> Void)?

    init(resolver: NativeCreateResolving = NativeCreateResolver(), report: @escaping (String) -> Void) {
        self.resolver = resolver; self.report = report
    }

    /// isCurrent and refresh are exclusively main-thread callbacks. The worker
    /// asks for admission immediately before each syscall, including retries;
    /// navigation during CLI validation cannot dispatch a stale mutation.
    func submit(_ action: NativeCreateAction, target: NativeOpenItem, isCurrent: @escaping () -> Bool,
                refresh: @escaping () -> Void, cancel: @escaping () -> Void = {}) {
        precondition(Thread.isMainThread)
        guard NativePathCapture.valid([target]), target.isDirectory, !target.mount.readOnly else {
            cancel(); report("CloudMount 新建目标无效或连接为只读。"); return
        }
        guard !busy else { cancel(); report("正在新建 CloudMount 项目，请等待完成。"); return }
        busy = true
        worker.async {
            do {
                try self.check(target)
                let mounts = try self.resolver.mounts()
                guard nativeValidMounts(mounts), mounts.contains(target.mount) else {
                    throw bridgeError("CloudMount 连接或读写状态已变化，已停止新建。")
                }
                let status = try self.resolver.status(target.mount)
                guard status.mountID == target.mount.mountID, status.root == target.mount.root,
                      status.initialized, !status.identityBlocked else {
                    throw bridgeError("无法确认 CloudMount 连接的状态，没有新建。")
                }
                try self.check(target)
                _ = try self.resolver.create(action, in: target) {
                    guard self.resolver.generations()[target.mount.root] == target.generation else { return false }
                    guard DispatchQueue.main.sync(execute: isCurrent) else { return false }
                    return self.resolver.generations()[target.mount.root] == target.generation
                }
                DispatchQueue.main.async {
                    defer { self.finish() }
                    // Once the atomic syscall succeeds it stays successful.
                    // A later navigation only suppresses restoration/refresh.
                    if isCurrent(), self.resolver.generations()[target.mount.root] == target.generation { refresh() }
                    else { cancel() }
                }
            } catch {
                DispatchQueue.main.async { cancel(); self.report(error.localizedDescription); self.finish() }
            }
        }
    }

    private func check(_ target: NativeOpenItem) throws {
        guard resolver.generations()[target.mount.root] == target.generation else {
            throw bridgeError("CloudMount 连接已断开或重新连接过，没有新建。")
        }
    }
    private func finish() { busy = false; didFinish?() }
}

enum NativeCreateCapture {
    enum Result { case native, rejected(String), target(NativeOpenItem) }

    static func capture(root: Any, location: NativeNavigationLocation?, mounts: [NativeMount], roots: [String],
                        generations: [String: String]) -> Result {
        let rootLocation = NativeNavigationLocation.root(root)
        let owned = rootLocation?.belongsToCloudMount(roots: roots) == true
            || location?.belongsToCloudMount(roots: roots) == true
        guard owned else { return .native }
        guard let location, rootLocation == location, NativeOutlineRoot(root, mounts: mounts) != nil else {
            return .rejected("目标目录仍在导航或无法确认，请打开目标目录后重新新建。")
        }
        switch NativePathCapture.capture([root], mounts: mounts, roots: roots, generations: generations) {
        case .native: return .rejected("无法确认 CloudMount 新建目标目录。")
        case .rejected(let message): return .rejected(message)
        case .items(let items):
            guard let item = items.first, item.isDirectory, !item.mount.readOnly else {
                return .rejected("CloudMount 新建目标必须为可写目录。")
            }
            return .target(item)
        }
    }
}

/// Bridge wiring (after outlineMutations): install(on:prepare:), and remember
/// every authenticated watch snapshot, including [] on disconnect. UUID-bound
/// generations must come from that same event. This file installs nothing itself.
final class NativeCreate {
    static let shared = NativeCreate()
    private var mounts: [NativeMount] = []
    private var roots: [String] = []
    private var generations: [String: String] = [:]
    private var sampled = -Double.infinity
    private let resolver: NativeCreateResolving
    private let mountGenerations: () -> [String: String]
    private lazy var pipeline = NativeCreatePipeline(resolver: resolver) { [weak self] in self?.report($0) }
    var report: (String) -> Void = { message in
        let alert = NSAlert(); alert.messageText = "CloudMount 新建未完成"; alert.informativeText = message
        alert.addButton(withTitle: "好")
        if let window = NSApp.keyWindow, window.attachedSheet == nil { alert.beginSheetModal(for: window) }
    }

    init(resolver: NativeCreateResolving = NativeCreateResolver(),
         mountGenerations: @escaping () -> [String: String] = nativeMountGenerations) {
        self.resolver = resolver; self.mountGenerations = mountGenerations
    }

    func remember(_ next: [NativeMount], generations: [UUID: String] = [:]) {
        precondition(Thread.isMainThread)
        guard nativeValidMounts(next) else { mounts = []; self.generations = [:]; sampled = -.infinity; return }
        for mount in next where !roots.contains(mount.root) { roots.append(mount.root) }
        if roots.count > 512 { roots = Array(roots.suffix(512)) }
        guard generations.count == next.count,
              next.allSatisfy({ generations[$0.mountID].map { !$0.isEmpty && $0.utf8.count <= 80 } == true }) else {
            mounts = []; self.generations = [:]; sampled = -.infinity; return
        }
        mounts = next
        self.generations = Dictionary(uniqueKeysWithValues: next.map { ($0.root, generations[$0.mountID]!) })
        sampled = ProcessInfo.processInfo.systemUptime
    }

    func verifiedGenerations(_ current: [String: String]) -> [String: String] {
        guard nativeSnapshotIsFresh(sampled, maximumAge: 35) else { return [:] }
        return generations.filter { current[$0.key] == $0.value }
    }

    @discardableResult
    func handle(_ action: NativeCreateAction, controller: NSViewController,
                prepare: (NSViewController) -> NativeOutlineRefresh?) -> Bool {
        precondition(Thread.isMainThread)
        // Unknown host layouts keep their original implementation. These are
        // the only classes/fields established by the verified 0.1.17 ABI.
        guard ["Sheru.FileBrowserViewController", "Sheru.FileListViewController", "Sheru.IconGridViewController"]
            .contains(String(reflecting: type(of: controller))),
              !NativeDeleteShortcut.isEditing(in: controller), let root = nativeField(controller, "root") else { return false }
        let host = NativeNavigation.host(controller)
        let location = host.flatMap { nativeField($0, "currentLocation") }.flatMap(NativeNavigationLocation.init)
        switch NativeCreateCapture.capture(root: root, location: location, mounts: mounts, roots: roots,
                                          generations: verifiedGenerations(mountGenerations())) {
        case .native: return false
        case .rejected(let message): report(message)
        case .target(let target):
            guard let host, let location, let window = controller.view.window,
                  let load = nativeField(host, "remoteLoadGeneration") as? Int,
                  nativeField(host, "activeBrowser") as? NSViewController === controller,
                  let callback = nativeField(controller, "onRefresh") as? (() -> Void) else {
                report("无法确认 CloudMount 新建动作所属视图，请重新打开目标目录。")
                return true
            }
            // Capture before any mutation or onRefresh, never in the completion
            // of the provider's asynchronous reload. Owned targets fail closed
            // if the bridge cannot prepare restoration, including empty layouts
            // unsupported by the current NativeOutlineRefresh implementation.
            guard let restoration = prepare(controller) else {
                report("无法保留 CloudMount 目录展开状态，已停止新建；请刷新目录后重试。")
                return true
            }
            pipeline.submit(action, target: target, isCurrent: { [weak self, weak controller, weak host, weak window] in
                guard let self, let controller, let host, let window, controller.view.window === window,
                      host.view.window === window, window.attachedSheet == nil,
                      NativeNavigation.host(controller) === host,
                      nativeField(host, "activeBrowser") as? NSViewController === controller,
                      nativeField(host, "remoteLoadGeneration") as? Int == load,
                      nativeField(host, "currentLocation").flatMap(NativeNavigationLocation.init) == location,
                      let currentRoot = nativeField(controller, "root"),
                      case .target(let current) = NativeCreateCapture.capture(root: currentRoot, location: location,
                          mounts: self.mounts, roots: self.roots,
                          generations: self.verifiedGenerations(self.mountGenerations())) else { return false }
                return current == target
            }, refresh: { restoration.begin(); callback() }, cancel: { restoration.stop() })
        }
        return true
    }

    private static var installed = Set<String>()

    static func install(on cls: AnyClass, prepare: @escaping (NSViewController) -> NativeOutlineRefresh?) {
        precondition(Thread.isMainThread)
        for action in [NativeCreateAction.folder, .file] {
            let selector = NSSelectorFromString(action.rawValue), key = NSStringFromClass(cls) + ":" + action.rawValue
            guard !installed.contains(key), let inherited = class_getInstanceMethod(cls, selector),
                  let encoding = method_getTypeEncoding(inherited), String(cString: encoding) == "v24@0:8@16" else { continue }
            var ancestor: AnyClass? = class_getSuperclass(cls)
            var alreadyWrapped = false
            while let parent = ancestor {
                if installed.contains(NSStringFromClass(parent) + ":" + action.rawValue),
                   class_getInstanceMethod(parent, selector) == inherited { alreadyWrapped = true; break }
                ancestor = class_getSuperclass(parent)
            }
            guard !alreadyWrapped else { continue }
            class_addMethod(cls, selector, method_getImplementation(inherited), encoding)
            guard let method = class_getInstanceMethod(cls, selector) else { continue }
            typealias Action = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
            let original = unsafeBitCast(method_getImplementation(method), to: Action.self)
            let hook: @convention(block) (AnyObject, AnyObject?) -> Void = { object, sender in
                if let controller = object as? NSViewController,
                   shared.handle(action, controller: controller, prepare: prepare) { return }
                original(object, selector, sender)
            }
            method_setImplementation(method, imp_implementationWithBlock(hook)); installed.insert(key)
        }
    }
}
