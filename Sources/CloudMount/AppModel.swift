import AppKit
import CloudMountCore
import Combine
import Foundation

struct AppNotice: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    var connectionID: UUID? = nil
    var filePath: String? = nil
}

struct ProfileDraft: Identifiable {
    let id = UUID()
    let original: ConnectionProfile?
    let profile: ConnectionProfile
    let secret: ConnectionSecret
    let identityLocked: Bool
}

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var profiles: [ConnectionProfile] = []
    @Published var selection: UUID?
    @Published private(set) var snapshots: [UUID: MountSnapshot] = [:]
    @Published private(set) var sampleDates: [UUID: Date] = [:]
    @Published private(set) var sessionIDs: Set<UUID> = []
    @Published private(set) var reconnectableIDs: Set<UUID> = []
    @Published private(set) var busyIDs: Set<UUID> = []
    @Published private(set) var busyLabels: [UUID: String] = [:]
    @Published private(set) var booting = true
    @Published private(set) var persisting = false
    @Published private(set) var quitting = false
    @Published private(set) var storageReady = false
    @Published private(set) var fatalError: String?
    @Published private(set) var engineError: String?
    @Published var notice: AppNotice?
    @Published var finderNotice: AppNotice?
    @Published var recoveryID: UUID?
    @Published private(set) var recoveryResults: [UUID: SharedDirectoryVerification] = [:]
    @Published var editor: ProfileDraft?
    @Published var deletion: ConnectionProfile?
    @Published private(set) var activity = "正在载入连接…"
    @Published private(set) var trashItems: [UUID: [TrashItem]] = [:]
    @Published private(set) var trashLoadingIDs: Set<UUID> = []
    @Published private(set) var trashRestoringIDs: Set<String> = []
    @Published private(set) var trashErrors: [UUID: String] = [:]

    let paths: AppPaths
    let settings = AppSettings()
    private let finderBridge: FinderBridge
    private var manualEjections: Set<UUID> = []
    private var reconnectDates: [UUID: Date] = [:]
    private var reconnectAttempts: [UUID: Int] = [:]
    private var notificationKeys: [UUID: String] = [:]
    private var notificationDates: [UUID: Date] = [:]
    private var instanceLock: InstanceLock?
    private var engine: MountEngine?
    private let secrets = SecretStore()
    private var startupTask: Task<Void, Never>?
    private var pollTask: Task<Void, Never>?
    private var terminationTask: Task<Void, Never>?
    private var terminationNotice: NSAlert?
    private var started = false
    private var collectingSnapshots = false
    private var processingFinderCommand = false
    private lazy var fileIntegration = FileIntegration(paths: paths)

    func refreshTrash(_ id: UUID) async {
        guard !trashLoadingIDs.contains(id), !quitting else { return }
        trashLoadingIDs.insert(id)
        defer { trashLoadingIDs.remove(id) }
        do {
            trashItems[id] = try await fileIntegration.trashList(id)
            trashErrors.removeValue(forKey: id)
        } catch {
            trashErrors[id] = error.localizedDescription
        }
    }

    func restoreTrash(_ item: TrashItem, id: UUID) async {
        guard !isBusy(id), !trashRestoringIDs.contains(item.id), let operationID = UUID(uuidString: item.id),
              profiles.first(where: { $0.id == id })?.readOnly == false else { return }
        trashRestoringIDs.insert(item.id)
        defer { trashRestoringIDs.remove(item.id) }
        do {
            try await fileIntegration.restore(id, operationID: operationID)
            trashErrors.removeValue(forKey: id)
            await refreshTrash(id)
            await collectSnapshots()
        } catch {
            trashErrors[id] = error.localizedDescription
        }
    }

    init() {
        paths = AppResources.applicationPaths()
        #if DEBUG
        if Bundle.main.bundleIdentifier == "com.sigurd.cloudmount.validation" {
            finderBridge = FinderBridge(defaults: nil, container: paths.root)
        } else {
            finderBridge = FinderBridge()
        }
        #else
        finderBridge = FinderBridge()
        #endif
        do {
            instanceLock = try InstanceLock(paths: paths)
            do { engine = MountEngine(binaryURL: try AppResources.rcloneURL(), offlineBinaryURL: try AppResources.offlineServiceURL(), paths: paths) }
            catch { engineError = error.localizedDescription }
        } catch {
            fatalError = error.localizedDescription
            booting = false
        }
    }

    var selectedProfile: ConnectionProfile? { profiles.first { $0.id == selection } }
    var blocked: Bool { booting || quitting || persisting || fatalError != nil }
    var mountedCount: Int { snapshots.values.filter { $0.phase == .mounted }.count }
    var pendingCount: Int { snapshots.values.reduce(0) { $0 + $1.queued + $1.uploading } }
    var attentionCount: Int {
        snapshots.values.reduce(0) { total, snapshot in
            total + snapshot.conflicts + snapshot.actionableTransfers +
                (snapshot.identityBlocked || snapshot.outOfSpace || snapshot.phase == .failed || snapshot.lastSaveFailedAt != nil ? 1 : 0)
        }
    }
    var hasWork: Bool { blocked || !busyIDs.isEmpty }

    func isBusy(_ id: UUID) -> Bool { blocked || busyIDs.contains(id) }
    func isReconnection(_ id: UUID) -> Bool { sessionIDs.contains(id) && reconnectableIDs.contains(id) }
    func canEdit(_ id: UUID) -> Bool {
        guard storageReady, editor == nil, !isBusy(id), !sessionIDs.contains(id) else { return false }
        if let phase = snapshots[id]?.phase { return phase == .disconnected || phase == .failed }
        return true
    }
    func canConnect(_ id: UUID) -> Bool {
        engine != nil && storageReady && editor == nil && !isBusy(id) &&
            (!sessionIDs.contains(id) || reconnectableIDs.contains(id))
    }
    func hasConnection(_ id: UUID) -> Bool {
        sessionIDs.contains(id) || [.mounted, .connecting, .draining, .recovering].contains(snapshots[id]?.phase ?? .disconnected)
    }

    func canUpload(_ id: UUID) -> Bool {
        guard editor == nil, engine != nil, !isBusy(id), let profile = profiles.first(where: { $0.id == id }),
              !profile.readOnly, let snapshot = snapshots[id], snapshot.phase == .mounted, !snapshot.identityBlocked else { return false }
        return snapshot.engineVersion >= 2 || (!snapshot.hasPendingWrites && snapshot.queue.isEmpty)
    }

    func canRetry(_ id: UUID) -> Bool {
        guard !isBusy(id), let snapshot = snapshots[id], snapshot.phase == .mounted,
              !snapshot.identityBlocked, !snapshot.paused,
              snapshot.engineVersion < 2 || snapshot.online else { return false }
        return snapshot.queued > 0 || snapshot.actionableTransfers > 0
    }

    func testConnection(_ profile: ConnectionProfile, secret: ConnectionSecret) async throws {
        guard let engine else { throw CloudMountError.unavailable(ConnectionDiagnosis.serviceStart.message) }
        try await engine.testConnection(profile, secret: secret)
    }

    func chooseExport(_ id: UUID) {
        guard !isBusy(id), let engine, snapshots[id]?.phase == .mounted else { return }
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.canCreateDirectories = true
        picker.prompt = "在此导出"
        picker.message = "选择本机磁盘上的文件夹。CloudMount 会新建子文件夹存放可恢复的文件和清单。"
        guard picker.runModal() == .OK, let folder = picker.url else { return }
        guard !isBusy(id) else { return }
        busyIDs.insert(id)
        busyLabels[id] = "正在将未同步修改导出到本机…"
        Task {
            defer { busyIDs.remove(id); busyLabels.removeValue(forKey: id) }
            do {
                let receipt = try await engine.exportChanges(id, to: folder)
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: receipt.directory, isDirectory: true)])
                notice = AppNotice(title: "导出完成",
                                   message: "已导出 \(receipt.completeFiles) 个完整文件。清单记录了 \(receipt.incompleteFiles) 个内容不完整的项目以及待移动或删除的操作。")
            } catch { showError("未能导出本地修改", error) }
        }
    }

    func revealFiles(_ relativePaths: [String], connectionID: UUID) {
        guard let snapshot = snapshots[connectionID], snapshot.phase == .mounted, !snapshot.mountPath.isEmpty else { return }
        let root = URL(fileURLWithPath: snapshot.mountPath, isDirectory: true)
        let urls = relativePaths.compactMap { path -> URL? in
            guard !path.isEmpty, !path.hasPrefix("/") else { return nil }
            let url = root.appendingPathComponent(path)
            guard (try? FilePathSafety.relativePath(url.path, root: snapshot.mountPath)) == path else { return nil }
            return url
        }
        if !urls.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(urls) }
    }

    func showTroubleshooting() {
        if let local = Bundle.main.url(forResource: "troubleshooting", withExtension: "md"),
           NSWorkspace.shared.open(local) { return }
        let repositoryGuide = URL(string: "https://github.com/Sigurd-git/cloudmount/blob/main/docs/troubleshooting.md")!
        NSWorkspace.shared.open(repositoryGuide)
    }

    func start() {
        guard !started, fatalError == nil else { return }
        started = true
        startupTask = Task { [weak self] in await self?.loadAndRecover() }
    }

    private func loadAndRecover() async {
        defer { booting = false; activity = "" }
        do {
            profiles = try ProfileStore(paths: paths).load()
            storageReady = true
            selection = profiles.first?.id
        } catch {
            showError("连接文件未载入", error)
            return
        }
        guard let engine else {
            notice = AppNotice(title: "挂载引擎不可用", message: engineError ?? "找不到挂载引擎。")
            return
        }
        activity = "正在恢复已有会话与写回缓存…"
        await engine.recover(profiles)
        await collectSnapshots()
        activity = "正在自动连接…"
        for profile in profiles where profile.autoConnect {
            // Recovery owns existing sessions; never replace them or erase their cache.
            if await engine.hasSession(profile.id), !(await engine.canReconnect(profile.id)) { continue }
            do {
                let secret = profile.usesOpenSSH ? ConnectionSecret() : try secrets.read(profile.id)
                try await engine.connect(profile, secret: secret)
            } catch { showError("自动连接失败：\(profile.name)", error) }
        }
        await collectSnapshots()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(nanoseconds: 2_000_000_000) }
                catch { break }
                guard let self else { break }
                // A single loop awaits each pass before scheduling the next one.
                if !self.quitting { await self.collectSnapshots() }
            }
        }
    }

    private func collectSnapshots() async {
        guard let engine, !collectingSnapshots else { return }
        collectingSnapshots = true
        defer { collectingSnapshots = false }
        let ids = profiles.map(\.id)
        for id in ids {
            let previous = snapshots[id]
            let snapshot = await engine.snapshot(id)
            let hasSession = await engine.hasSession(id)
            let canReconnect = await engine.canReconnect(id)
            guard profiles.contains(where: { $0.id == id }) else { continue }
            snapshots[id] = snapshot
            sampleDates[id] = Date()
            if hasSession { sessionIDs.insert(id) } else { sessionIDs.remove(id) }
            if canReconnect { reconnectableIDs.insert(id) } else { reconnectableIDs.remove(id) }
            reportBatch(previous: previous, current: snapshot, id: id)
        }
        finderBridge.publish(snapshots)
        await consumeFinderCommands()
        await reconnectServices()
    }

    func newProfile(kind: RemoteProtocol = .webdav) {
        guard storageReady, !blocked, editor == nil else { return }
        var profile = ConnectionProfile(kind: kind)
        if kind == .sftp { profile.openSSH = OpenSSHOptions() }
        editor = ProfileDraft(original: nil, profile: profile,
                              secret: ConnectionSecret(), identityLocked: false)
    }

    func editProfile(_ id: UUID) async {
        guard canEdit(id), let profile = profiles.first(where: { $0.id == id }) else { return }
        busyIDs.insert(id)
        busyLabels[id] = "正在读取连接…"
        defer { busyIDs.remove(id); busyLabels.removeValue(forKey: id) }
        if let engine, await engine.hasSession(id) {
            notice = AppNotice(title: "请先安全推出", message: "此连接仍有引擎会话。请等待写回并安全推出后再编辑。")
            return
        }
        do {
            let secret = profile.usesOpenSSH ? ConnectionSecret() : try secrets.read(id)
            // The existence of even clean cache binds this UUID to its original remote identity.
            let locked = FileManager.default.fileExists(atPath: paths.cache(id).path) || FileManager.default.fileExists(atPath: paths.offline(id).appendingPathComponent("state.sqlite").path)
            editor = ProfileDraft(original: profile, profile: profile, secret: secret, identityLocked: locked)
        } catch { showError("无法读取连接凭据", error) }
    }

    func chooseUpload(_ id: UUID) {
        guard canUpload(id), let profile = profiles.first(where: { $0.id == id }) else { return }
        let panel = NSOpenPanel()
        panel.title = "选择要上传的文件或目录"
        panel.prompt = "选择"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let sources = panel.urls.sorted { $0.path < $1.path }
        let review = NSAlert()
        review.messageText = "上传到“\(profile.name)”？"
        review.informativeText = "目录中的内容会复制到当前远端目录；单文件使用原文件名。同名文件可能被覆盖。上传后保留本地源文件。"
        review.alertStyle = .warning
        review.addButton(withTitle: "上传")
        review.addButton(withTitle: "取消")
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 460, height: 200))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let text = NSTextView(frame: scroll.bounds)
        text.isEditable = false
        text.isSelectable = true
        text.font = .systemFont(ofSize: 12)
        text.textContainerInset = NSSize(width: 10, height: 10)
        text.autoresizingMask = [.width]
        text.string = "目标：\(profile.displayEndpoint)\n远端目录：\(profile.remoteDirectoryDescription)\n\n源文件 / 目录（\(sources.count) 项）：\n" + sources.map(\.path).joined(separator: "\n")
        scroll.documentView = text
        review.accessoryView = scroll
        guard review.runModal() == .alertFirstButtonReturn else { return }
        Task { await upload(sources, to: profile) }
    }

    private func upload(_ sources: [URL], to profile: ConnectionProfile) async {
        guard canUpload(profile.id), profiles.first(where: { $0.id == profile.id }) == profile, let engine else { return }
        let id = profile.id
        busyIDs.insert(id)
        defer { busyIDs.remove(id); busyLabels.removeValue(forKey: id) }
        do {
            for (offset, source) in sources.enumerated() {
                busyLabels[id] = "正在上传 \(offset + 1)/\(sources.count)：\(source.lastPathComponent)"
                // The regular poll loop continues sampling the engine during this awaited job.
                try await engine.upload(id, source: source)
            }
        } catch {
            showError("批量上传未完成", CloudMountError.engine(error.localizedDescription + "\n本地源文件已保留。部分内容可能已上传，请检查远端目录与日志后再重试。"))
        }
        await collectSnapshots()
    }

    static func sameIdentity(_ lhs: ConnectionProfile, _ rhs: ConnectionProfile) -> Bool {
        // v2 currently fingerprints readOnly as well. Lock this policy without changing existing store hashes.
        lhs.id == rhs.id && lhs.kind == rhs.kind && lhs.endpoint == rhs.endpoint && lhs.remotePath == rhs.remotePath &&
        lhs.username == rhs.username && lhs.privateKeyPath == rhs.privateKeyPath &&
        lhs.knownHostsPath == rhs.knownHostsPath && lhs.hostKeys == rhs.hostKeys && lhs.ftpTLS == rhs.ftpTLS &&
        lhs.openSSH == rhs.openSSH && lhs.readOnly == rhs.readOnly
    }

    static func offlineDeletionNeedsVerification(storeExists: Bool, snapshot: MountSnapshot?) -> Bool {
        guard storeExists else { return false }
        // A fresh actor's legacy default says nothing about a persisted offline queue.
        // Only a successfully closed, authenticated v2 snapshot can establish it is clean.
        guard let snapshot, snapshot.engineVersion == 2, snapshot.initialized,
              snapshot.phase == .disconnected, !snapshot.identityBlocked,
              snapshot.lastError.isEmpty, !snapshot.hasPendingWrites else { return true }
        return false
    }

    func save(_ profile: ConnectionProfile, secret: ConnectionSecret, original: ConnectionProfile?) async -> Bool {
        guard storageReady, !blocked, !busyIDs.contains(profile.id) else { return false }
        persisting = true
        defer { persisting = false }
        do {
            try profile.validate()
            if let engine, await engine.hasSession(profile.id) {
                throw CloudMountError.pending("连接仍有引擎会话，请安全推出后再编辑。")
            }
            guard !FileManager.default.fileExists(atPath: paths.session(profile.id).path) else {
                throw CloudMountError.pending("连接仍有保存的会话，请正常推出并结束会话后再修改挂载设置。")
            }
            // Re-find by UUID after the actor hop; never keep an index across await.
            let current = profiles.first { $0.id == profile.id }
            guard current == original else { throw CloudMountError.invalid("连接已发生变化，请关闭编辑器并重新打开。") }
            if let current, !Self.sameIdentity(current, profile),
               (FileManager.default.fileExists(atPath: paths.cache(profile.id).path) || FileManager.default.fileExists(atPath: paths.offline(profile.id).appendingPathComponent("state.sqlite").path)) {
                throw CloudMountError.pending("此连接已有本地缓存，不能修改远端地址、协议、目录、账户、私钥、主机信任、SSH 模式、OpenSSH 参数或只读设置。切换只读/读写请新建连接；原连接与缓存会保留。")
            }
            let previousProfiles = profiles
            // OpenSSH owns authentication; leave any stored built-in credentials untouched.
            let previousSecret = profile.usesOpenSSH ? nil : try secrets.read(profile.id)
            var updated = profiles.filter { $0.id != profile.id }
            if let position = profiles.firstIndex(where: { $0.id == profile.id }) { updated.insert(profile, at: position) }
            else { updated.append(profile) }
            try ProfileStore(paths: paths).validateMounts(updated)
            do {
                if !profile.usesOpenSSH { try secrets.save(secret, for: profile.id) }
                try ProfileStore(paths: paths).save(updated)
            } catch {
                let originalError = error
                var rollbackErrors: [String] = []
                do { try ProfileStore(paths: paths).save(previousProfiles) }
                catch { rollbackErrors.append("连接文件回滚失败：\(error.localizedDescription)") }
                do {
                    if let previousSecret {
                        if original == nil { try secrets.delete(profile.id) }
                        else { try secrets.save(previousSecret, for: profile.id) }
                    }
                } catch { rollbackErrors.append("凭据回滚失败：\(error.localizedDescription)") }
                if !rollbackErrors.isEmpty {
                    // Display the actual disk state if a partial atomic write cannot be restored.
                    do { profiles = try ProfileStore(paths: paths).load() }
                    catch { storageReady = false }
                }
                throw CloudMountError.unavailable((["未完成保存：\(originalError.localizedDescription)"] + rollbackErrors).joined(separator: "\n"))
            }
            profiles = updated
            selection = profile.id
            editor = nil
            return true
        } catch { showError("保存失败", error); return false }
    }

    enum ConnectionAction { case connect, disconnect, refresh, retry, pin, unpin, evict, pause, resume, rebindSharedDirectory }

    func perform(_ action: ConnectionAction, id: UUID) async {
        guard editor == nil, !isBusy(id), let profile = profiles.first(where: { $0.id == id }), let engine else { return }
        busyIDs.insert(id)
        switch action {
        case .connect: busyLabels[id] = "正在挂载…"
        case .disconnect: busyLabels[id] = "正在安全卸载并保存本地任务…"
        case .refresh: busyLabels[id] = "正在刷新目录…"
        case .retry: busyLabels[id] = "正在重试上传…"
        case .pin: busyLabels[id] = "正在准备离线内容…"
        case .unpin: busyLabels[id] = "正在取消离线固定…"
        case .evict: busyLabels[id] = "正在释放可清理的内容…"
        case .pause: busyLabels[id] = "正在暂停派发…"
        case .resume: busyLabels[id] = "正在继续同步…"
        case .rebindSharedDirectory: busyLabels[id] = "正在核验原共享目录的缓存内容，完成后重新挂载…"
        }
        defer { busyIDs.remove(id); busyLabels.removeValue(forKey: id) }
        do {
            switch action {
            case .connect:
                manualEjections.remove(id)
                let secret = profile.usesOpenSSH ? ConnectionSecret() : try secrets.read(id)
                try await engine.connect(profile, secret: secret)
            case .disconnect:
                try await engine.disconnect(id, timeout: 120)
                manualEjections.insert(id)
            case .refresh: try await engine.refresh(id)
            case .retry: try await engine.retryUploads(id)
            case .pin: try await engine.pin(id, path: "")
            case .unpin: try await engine.unpin(id, path: "")
            case .evict: try await engine.evict(id, path: "")
            case .pause: try await engine.pause(id)
            case .resume: try await engine.resume(id)
            case .rebindSharedDirectory:
                recoveryResults[id] = nil
                recoveryResults[id] = try await engine.rebindSharedDirectory(profile)
                manualEjections.remove(id)
            }
        } catch {
            let title: String
            switch action {
            case .connect: title = "挂载失败"
            case .disconnect: title = "未能安全推出"
            case .refresh: title = "刷新失败"
            case .retry: title = "重试上传失败"
            case .pin: title = "离线准备未开始"
            case .unpin: title = "取消固定失败"
            case .evict: title = "无法释放本地空间"
            case .pause, .resume: title = "同步状态未改变"
            case .rebindSharedDirectory: title = "共享目录恢复未完成"
            }
            showError(title, error)
        }
        let snapshot = await engine.snapshot(id)
        let hasSession = await engine.hasSession(id)
        let canReconnect = await engine.canReconnect(id)
        if profiles.contains(where: { $0.id == id }) {
            snapshots[id] = snapshot
            sampleDates[id] = Date()
            if hasSession { sessionIDs.insert(id) } else { sessionIDs.remove(id) }
            if canReconnect { reconnectableIDs.insert(id) } else { reconnectableIDs.remove(id) }
        }
        finderBridge.publish(snapshots)
    }

    func deleteProfile(_ id: UUID) async {
        guard storageReady, editor == nil, !blocked, !busyIDs.contains(id), let profile = profiles.first(where: { $0.id == id }) else { return }
        persisting = true
        busyIDs.insert(id)
        defer { persisting = false; busyIDs.remove(id) }
        do {
            var closedSnapshot: MountSnapshot?
            if let engine {
                var offlineStatusUnavailable = false
                if await engine.hasSession(id) {
                    let beforeDisconnect = await engine.snapshot(id)
                    offlineStatusUnavailable = beforeDisconnect.engineVersion == 2 &&
                        (beforeDisconnect.phase == .failed || !beforeDisconnect.initialized || !beforeDisconnect.lastError.isEmpty)
                    try await engine.disconnect(id, timeout: 120)
                }
                guard !(await engine.hasSession(id)) else { throw CloudMountError.pending("引擎会话仍存在，不能删除连接。") }
                let snapshot = await engine.snapshot(id)
                // Disconnecting a dead service does not authenticate its persisted queue.
                closedSnapshot = offlineStatusUnavailable ? nil : snapshot
                snapshots[id] = snapshot
                guard !snapshot.hasPendingWrites else { throw CloudMountError.pending("仍有待上传或写回失败的文件，不能删除连接。") }
            } else if FileManager.default.fileExists(atPath: paths.session(id).path) {
                throw CloudMountError.pending("引擎不可用且存在会话文件，不能删除连接。")
            }
            let offlineStoreExists = FileManager.default.fileExists(atPath: paths.offline(id).appendingPathComponent("state.sqlite").path)
            guard !Self.offlineDeletionNeedsVerification(storeExists: offlineStoreExists, snapshot: closedSnapshot) else {
                throw CloudMountError.pending("离线存储的待同步状态尚未确认，不能删除连接。请重新连接，完成同步后安全推出并重试；连接、凭据和离线存储会保留。")
            }
            guard try !CacheInspector.hasPendingWrites(in: paths.cache(id)) else {
                throw CloudMountError.pending("本地缓存仍有待写回内容，不能删除连接。请重新挂载并完成上传。")
            }
            guard profiles.first(where: { $0.id == id }) == profile else {
                throw CloudMountError.invalid("连接已变化，请重新执行删除。")
            }
            let previousProfiles = profiles
            let previousSecret = try secrets.read(id)
            let updated = profiles.filter { $0.id != id }
            do {
                try secrets.delete(id)
                try ProfileStore(paths: paths).save(updated)
            } catch {
                let originalError = error
                var rollbackErrors: [String] = []
                do { try ProfileStore(paths: paths).save(previousProfiles) }
                catch { rollbackErrors.append("连接文件回滚失败：\(error.localizedDescription)") }
                do { try secrets.save(previousSecret, for: id) }
                catch { rollbackErrors.append("凭据回滚失败：\(error.localizedDescription)") }
                if !rollbackErrors.isEmpty {
                    do { profiles = try ProfileStore(paths: paths).load() }
                    catch { storageReady = false }
                }
                throw CloudMountError.unavailable(([originalError.localizedDescription] + rollbackErrors).joined(separator: "\n"))
            }
            profiles = updated
            sessionIDs.remove(id)
            reconnectableIDs.remove(id)
            snapshots.removeValue(forKey: id)
            sampleDates.removeValue(forKey: id)
            if selection == id { selection = profiles.first?.id }
            // Deliberately keep the cache, log, and mount directories.
            notice = AppNotice(title: "连接已删除", message: "本地缓存已保留在：\n\(paths.cache(id).path)\n离线存储目录：\n\(paths.offline(id).path)\n删除连接不会删除缓存文件。")
        } catch { showError("无法删除连接", error) }
    }

    func openFinder(_ id: UUID) {
        guard snapshots[id]?.phase == .mounted, let path = snapshots[id]?.mountPath, !path.isEmpty else { return }
        if !NSWorkspace.shared.open(URL(fileURLWithPath: path, isDirectory: true)) {
            notice = AppNotice(title: "无法打开 Finder", message: "挂载目录无法打开：\(path)")
        }
    }

    func chooseOfflineItems(_ id: UUID, action: ConnectionAction) {
        guard let snapshot = snapshots[id], snapshot.engineVersion >= 2, snapshot.phase == .mounted, !isBusy(id) else { return }
        let panel = NSOpenPanel()
        panel.title = action == .pin ? "选择需要离线使用的文件或文件夹" : "选择本地缓存项目"
        panel.prompt = "选择"
        panel.directoryURL = URL(fileURLWithPath: snapshot.mountPath, isDirectory: true)
        panel.canChooseFiles = true; panel.canChooseDirectories = true; panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        let paths = panel.urls.map(\.path)
        Task {
            for path in paths {
                do { try await performPathAction(action, id: id, fullPath: path) }
                catch { showError("文件操作未完成", error); break }
            }
            await collectSnapshots()
        }
    }

    func inspectOfflineFile(_ id: UUID) {
        guard let engine, let snapshot = snapshots[id], snapshot.phase == .mounted, !snapshot.mountPath.isEmpty else { return }
        let picker = NSOpenPanel()
        picker.canChooseFiles = true
        picker.canChooseDirectories = false
        picker.directoryURL = URL(fileURLWithPath: snapshot.mountPath, isDirectory: true)
        picker.prompt = "查看状态"
        guard picker.runModal() == .OK, let file = picker.url else { return }
        Task {
            let current = await engine.snapshot(id)
            guard current.phase == .mounted, current.mountPath == snapshot.mountPath,
                  let path = try? FilePathSafety.relativePath(file.path, root: current.mountPath), !path.isEmpty else {
                showError("无法查看文件状态", CloudMountError.invalid("请选择此连接挂载目录中的文件。"))
                return
            }
            let badge = current.badges[path]
            let complete = current.cached?[path]
            let local = complete == true || (complete == nil && badge == "ready")
                ? "本机有完整内容，可离线打开。" : "本机尚未确认有完整内容。"
            let sync: String
            switch badge {
            case "pending":
                sync = current.identityBlocked ? "本机修改等待恢复 SSH 目标。" : "本机修改等待同步或确认服务器结果。"
            case "error": sync = "同步遇到问题，请查看连接中的传输任务。"
            case "conflict": sync = "本地与远端版本存在冲突，请查看恢复选项。"
            case "downloading":
                sync = current.online && !current.paused ? "离线下载尚未完成。" : "离线下载正在等待连接或同步恢复。"
            case "ready", "online": sync = "当前无待处理的同步任务。"
            default: sync = "同步状态尚未确认。"
            }
            notice = AppNotice(title: file.lastPathComponent, message: local + "\n\n" + sync)
        }
    }

    private func performPathAction(_ action: ConnectionAction, id: UUID, fullPath: String) async throws {
        guard let snapshot = snapshots[id], snapshot.engineVersion >= 2, snapshot.phase == .mounted, let engine else { throw CloudMountError.unavailable("此连接尚未使用离线文件层。请先安全推出旧连接并重新挂载。") }
        let root = snapshot.mountPath
        guard !fullPath.split(separator: "/").contains(".."), fullPath == root || fullPath.hasPrefix(root + "/") else {
            throw CloudMountError.invalid("只能操作此连接挂载目录中的项目。")
        }
        let relative = fullPath == root ? "" : String(fullPath.dropFirst(root.count + 1))
        switch action {
        case .pin: try await engine.pin(id, path: relative)
        case .unpin: try await engine.unpin(id, path: relative)
        case .evict: try await engine.evict(id, path: relative)
        case .refresh: try await engine.refresh(id, path: relative)
        default: throw CloudMountError.invalid("未知文件操作。")
        }
    }

    private func consumeFinderCommands() async {
        guard !quitting, !processingFinderCommand else { return }
        let commands = finderBridge.commands()
        guard !commands.isEmpty else { return }
        processingFinderCommand = true
        defer { processingFinderCommand = false }
        for (url, command) in commands {
            // Never reinterpret an old recoverable request as permanent deletion.
            if command.action == "trash" {
                finderBridge.finish(url, error: "已停用 CloudMount 回收站。请重新选择“永久删除…”并确认。")
                notice = AppNotice(title: "旧回收操作未执行", message: "现在删除为永久删除，请重新右键选择“永久删除…”并确认。")
                continue
            }
            let selectedPaths = command.action == "delete" ? command.paths.filter { candidate in
                !command.paths.contains { parent in candidate != parent && candidate.hasPrefix(parent + "/") }
            } : command.paths
            if command.action == "delete" {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "永久删除所选的 \(selectedPaths.count) 个项目？"
                let names = selectedPaths.prefix(5).map { URL(fileURLWithPath: $0).lastPathComponent }.joined(separator: "\n")
                alert.informativeText = names + (selectedPaths.count > 5 ? "\n…" : "") + "\n\n文件和文件夹将从远端永久删除，不会放入废纸篓，无法通过 CloudMount 撤销。离线时先记录删除，联网后同步；远端发生变化时会提示冲突。"
                alert.addButton(withTitle: "取消")
                alert.addButton(withTitle: "永久删除").keyEquivalent = ""
                NSApplication.shared.activate(ignoringOtherApps: true)
                guard alert.runModal() == .alertSecondButtonReturn else {
                    finderBridge.finish(url, error: "已取消，未删除文件。")
                    continue
                }
            }
            var failure: String?
            var failedConnection: UUID?
            var failedPath: String?
            for fullPath in selectedPaths {
                guard let pair = snapshots.first(where: { !$0.value.mountPath.isEmpty && (fullPath == $0.value.mountPath || fullPath.hasPrefix($0.value.mountPath + "/")) }) else { failure = "选择项目不属于已挂载的 CloudMount 连接。"; break }
                do {
                    let relative = try FilePathSafety.relativePath(fullPath, root: pair.value.mountPath)
                    guard ["pin", "unpin", "evict", "sync", "delete"].contains(command.action) else { throw FileIntegrationError.invalidRequest }
                    try await fileIntegration.performAction(pair.key, action: command.action, path: relative,
                        operationID: command.action == "delete" ? command.operationID(for: fullPath) : nil)
                }
                catch {
                    failure = error.localizedDescription
                    failedConnection = pair.key
                    failedPath = try? FilePathSafety.relativePath(fullPath, root: pair.value.mountPath)
                    break
                }
            }
            finderBridge.finish(url, error: failure)
            if let failure {
                finderNotice = AppNotice(title: "Finder 操作未完成", message: failure,
                                         connectionID: failedConnection, filePath: failedPath)
            }
        }
    }

    private func reconnectServices() async {
        guard !quitting, !blocked, let engine else { return }
        for profile in profiles where sessionIDs.contains(profile.id) && reconnectableIDs.contains(profile.id) && !manualEjections.contains(profile.id) && !busyIDs.contains(profile.id) {
            guard snapshots[profile.id]?.identityBlocked != true, (reconnectDates[profile.id] ?? .distantPast) <= Date() else { continue }
            let id = profile.id
            busyIDs.insert(id); busyLabels[id] = "正在恢复本地文件服务…"
            do {
                let secret = profile.usesOpenSSH ? ConnectionSecret() : try secrets.read(id)
                try await engine.connect(profile, secret: secret)
                reconnectAttempts[id] = 0; reconnectDates.removeValue(forKey: id)
            } catch {
                let attempts = (reconnectAttempts[id] ?? 0) + 1
                reconnectAttempts[id] = attempts
                reconnectDates[id] = Date().addingTimeInterval(min(60, pow(2, Double(min(attempts, 6)))))
            }
            busyIDs.remove(id); busyLabels.removeValue(forKey: id)
        }
    }

    private func reportBatch(previous: MountSnapshot?, current: MountSnapshot, id: UUID) {
        guard let profile = profiles.first(where: { $0.id == id }) else { return }
        let issues = [
            current.lastSaveFailedAt != nil ? "本机最近一次保存未完成。请查看连接详情。" : nil,
            current.identityBlocked ? "SSH 目标已改变。已下载文件可打开，请从连接详情查看恢复选项。" : nil,
            current.conflicts > 0 ? "\(current.conflicts) 个冲突等待选择。" : nil,
            current.actionableTransfers > 0 ? "\(current.actionableTransfers) 项传输需要处理。" : nil,
            current.outOfSpace ? "本地空间不足，新增下载已暂停。" : nil
        ].compactMap { $0 }
        let key = "\(current.identityBlocked):\(current.conflicts > 0):\(current.actionableTransfers > 0):\(current.outOfSpace):\(current.lastSaveFailedAt ?? 0)"
        if issues.isEmpty { notificationKeys.removeValue(forKey: id) }
        if !issues.isEmpty, notificationKeys[id] != key,
           Date().timeIntervalSince(notificationDates[id] ?? .distantPast) > 30 {
            notificationKeys[id] = key; notificationDates[id] = Date()
            settings.notify(id: id, title: "\(profile.name) 需要处理", body: issues.joined(separator: "\n"))
        } else if let previous, previous.queued + previous.uploading > 0,
                  current.queued + current.uploading == 0, issues.isEmpty, current.online, !current.paused {
            settings.notify(id: id, title: "\(profile.name) 同步完成", body: "本批次的本地修改已经同步到服务器。")
        } else if let previous, previous.pinTotal > previous.pinReady, current.pinTotal > 0, current.pinTotal == current.pinReady {
            settings.notify(id: id, title: "\(profile.name) 已可离线使用", body: "固定项目的目录和内容已经完整下载。")
        }
    }

    func resolveConflict(_ id: UUID, operationID: String, resolution: String) async {
        guard let engine, !isBusy(id) else { return }
        busyIDs.insert(id)
        do { try await engine.resolveConflict(id, operationID: operationID, resolution: resolution) }
        catch { showError("冲突处理未完成", error) }
        busyIDs.remove(id)
        await collectSnapshots()
    }

    func showError(_ title: String, _ error: Error) {
        notice = AppNotice(title: title, message: error.localizedDescription)
    }

    /// Called by the delegate, including the menu bar's Quit action.
    func requestTermination(_ application: NSApplication) -> NSApplication.TerminateReply {
        if fatalError != nil { return .terminateNow }
        if quitting { return .terminateLater }
        if let alert = terminationNotice {
            NSApp.activate(ignoringOtherApps: true)
            alert.window.makeKeyAndOrderFront(nil)
            return .terminateCancel
        }
        if settings.loginChangeInProgress {
            terminationAlert("正在更新登录启动设置。请等待系统操作完成后再退出 CloudMount。")
            return .terminateCancel
        }
        if booting || persisting || processingFinderCommand || !busyIDs.isEmpty || editor != nil {
            terminationAlert("请先完成当前连接操作或关闭编辑器，再退出 CloudMount。应用会继续管理写回队列。")
            return .terminateCancel
        }
        // No live engine work can start during this synchronous main-actor check.
        if sessionIDs.isEmpty && !snapshots.values.contains(where: { $0.hasPendingWrites || [.mounted, .connecting, .draining, .recovering].contains($0.phase) }) {
            do {
                for profile in profiles {
                    if FileManager.default.fileExists(atPath: paths.session(profile.id).path) { throw CloudMountError.pending("仍有会话需要安全断开。") }
                    if try CacheInspector.hasPendingWrites(in: paths.cache(profile.id)) {
                        throw CloudMountError.pending("\(profile.name) 有待写回缓存。请挂载并完成上传后再退出。")
                    }
                }
                return .terminateNow
            } catch {
                // A pending cache with no engine session cannot be drained by quitting.
                if sessionIDs.isEmpty && !profiles.contains(where: { FileManager.default.fileExists(atPath: paths.session($0.id).path) }) {
                    terminationAlert(error.localizedDescription)
                    return .terminateCancel
                }
            }
        }
        quitting = true
        activity = "正在安全退出：卸载连接并持久保存本地任务…"
        terminationTask = Task { [weak self] in
            guard let self else { application.reply(toApplicationShouldTerminate: false); return }
            let failure = await self.drainForTermination()
            if let failure {
                self.quitting = false
                self.activity = ""
                application.reply(toApplicationShouldTerminate: false)
                self.terminationAlert(failure + "\n\n请按上述原因处理后重试退出。", retry: true)
            } else {
                self.pollTask?.cancel()
                application.reply(toApplicationShouldTerminate: true)
            }
        }
        return .terminateLater
    }

    private func terminationAlert(_ message: String, retry: Bool = false) {
        // Do not nest runModal inside applicationShouldTerminate's callback.
        // A sheet keeps the app responsive while the user releases a busy volume.
        guard terminationNotice == nil else { return }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "退出已取消"
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "继续管理连接")
        if retry { alert.addButton(withTitle: "重试退出") }
        terminationNotice = alert
        let completion: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            self?.terminationNotice = nil
            if retry && response == .alertSecondButtonReturn {
                RunLoop.main.perform(inModes: [.common]) { NSApp.terminate(nil) }
            }
        }
        if let window = NSApp.windows.first(where: { $0.canBecomeMain && $0.attachedSheet == nil && $0 !== alert.window }) {
            window.makeKeyAndOrderFront(nil)
            alert.beginSheetModal(for: window, completionHandler: completion)
        } else {
            // Menu-bar-only use has no document window to host a sheet.
            RunLoop.main.perform(inModes: [.common]) { completion(alert.runModal()) }
        }
    }

    private func drainForTermination() async -> String? {
        guard let engine else { return engineError ?? "挂载引擎不可用，无法确认会话已安全结束。" }
        var ids = Set(await engine.activeIDs())
        for profile in profiles where await engine.hasSession(profile.id) { ids.insert(profile.id) }
        let names = Dictionary(uniqueKeysWithValues: profiles.map { ($0.id, $0.name) })
        let preflight = await withTaskGroup(of: (UUID, Bool, String?).self) { group in
            for id in ids {
                group.addTask {
                    do { return (id, try await engine.preflightTermination(id), nil) }
                    catch { return (id, false, error.localizedDescription) }
                }
            }
            var mounted = Set<UUID>()
            var failures: [String] = []
            for await (id, isMounted, error) in group {
                if isMounted { mounted.insert(id) }
                if let error { failures.append("\(names[id] ?? id.uuidString)　\(error)") }
            }
            return (mounted, failures.sorted())
        }
        if !preflight.1.isEmpty {
            return "检测到卷被占用或会话需要处理，现有挂载仍可用。\n" + preflight.1.joined(separator: "\n")
        }
        let failures = await withTaskGroup(of: String?.self, returning: [String].self) { group in
            for id in ids {
                group.addTask {
                    do { try await engine.disconnect(id, timeout: 120); return nil }
                    catch { return "\(names[id] ?? String(id.uuidString.prefix(8)))：\(error.localizedDescription)" }
                }
            }
            var failures: [String] = []
            for await failure in group { if let failure { failures.append(failure) } }
            return failures
        }
        var quitFailures = failures
        if quitFailures.isEmpty { quitFailures = await verifyTerminatedSessions(engine) }
        if !quitFailures.isEmpty {
            for profile in profiles where preflight.0.contains(profile.id) {
                do {
                    let secret = profile.usesOpenSSH ? ConnectionSecret() : try secrets.read(profile.id)
                    try await engine.restoreAfterFailedTermination(profile, secret: secret)
                    manualEjections.remove(profile.id)
                } catch {
                    quitFailures.append("\(profile.name) 未能恢复挂载。\(error.localizedDescription)")
                }
            }
        }
        await collectSnapshots()
        return quitFailures.isEmpty ? nil : quitFailures.joined(separator: "\n")
    }

    private func verifyTerminatedSessions(_ engine: MountEngine) async -> [String] {
        if !(await engine.activeIDs()).isEmpty { return ["仍有活动连接，无法安全退出。"] }
        do {
            for profile in profiles {
                if await engine.hasSession(profile.id) { return ["\(profile.name) 的会话尚未结束。"] }
                let cachePending = try CacheInspector.hasPendingWrites(in: paths.cache(profile.id))
                let snapshot = await engine.snapshot(profile.id)
                if cachePending || (snapshot.engineVersion < 2 && snapshot.hasPendingWrites) {
                    return ["\(profile.name) 仍有等待上传或写回失败的文件。"]
                }
            }
        } catch { return ["无法确认缓存已写回。\(error.localizedDescription)"] }
        return []
    }
}
