import AppKit
import HarborleafCore
import Combine
import Foundation

struct AppNotice: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    var connectionID: UUID? = nil
    var filePath: String? = nil
}

/// What a conflict card shows about advice for its file.
enum ConflictAdviceState: Equatable {
    case loading(usingAI: Bool)
    case ready(ConflictAdvice)
    case image(ImageAdvice)
    case failed(String)
    /// Compared on this Mac; no advice, and nothing was sent anywhere.
    case compared(ConflictEvidence.Comparison)
}

/// What one "check and resume" run found, and when it finished. It describes a
/// past event, so it is shown with its time and only for a while.
struct RecoveryOutcome: Equatable {
    var report: SharedDirectoryVerification
    var finishedAt: Date
    /// How long the result stays on screen unless it is dismissed sooner.
    static let lifetime: TimeInterval = 30 * 60
}

enum ConflictMergeState: Equatable {
    case loading
    case ready(ConflictMerge)
    case failed(String)
}

struct ProfileDraft: Identifiable {
    let id = UUID()
    let original: ConnectionProfile?
    let profile: ConnectionProfile
    let secret: ConnectionSecret
    let identityLocked: Bool
}

@MainActor
final class StatusSampleTimes: ObservableObject {
    @Published var dates: [UUID: Date] = [:]
}

@MainActor
final class AppModel: ObservableObject {
    @Published private(set) var profiles: [ConnectionProfile] = []
    @Published var selection: UUID?
    @Published private(set) var snapshots: [UUID: MountSnapshot] = [:]
    let statusSampleTimes = StatusSampleTimes()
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
    @Published var storageID: UUID?
    @Published private(set) var recoveryResults: [UUID: RecoveryOutcome] = [:]
    /// Keyed by the conflict's operation ID.
    @Published private(set) var conflictAdvice: [String: ConflictAdviceState] = [:]
    /// The two versions each piece of advice was based on. Advice is only
    /// shown or carried out while both versions are still exactly those.
    private var adviceBasis: [String: String] = [:]
    private var adviceQueue: Task<Void, Never>?
    private var adviceTasks: [String: Task<Void, Never>] = [:]
    /// What was read of each conflict's two versions, kept for a later merge request.
    private var conflictEvidence: [String: ConflictEvidence] = [:]
    /// Merged texts waiting for the person's decision, by conflict.
    @Published private(set) var merges: [String: ConflictMergeState] = [:]
    private var mergeSources: [String: (basis: String, evidence: ConflictEvidence)] = [:]
    private var mergeTasks: [String: Task<Void, Never>] = [:]
    private var mergeRequests: [String: UUID] = [:]
    /// Identical conflict copies cleared automatically since the person last acknowledged it.
    @Published var cleanedCopies: [UUID: Int] = [:]
    private var automaticAdviceRequests = 0
    private var verifyingIDs: Set<UUID> = []
    @Published var editor: ProfileDraft?
    @Published var deletion: ConnectionProfile?
    /// The connection whose log is on screen.
    @Published var logID: UUID?
    /// The three-step introduction, shown once to someone who has no connection yet.
    @Published var showingGuide = false
    @Published var showingTroubleshooter = false
    /// The assistant's conversation outlives its window, so closing it loses nothing.
    let troubleshooter = TroubleshootSession()
    @Published private(set) var activity = L("正在载入连接…")
    @Published private(set) var trashItems: [UUID: [TrashItem]] = [:]
    @Published private(set) var trashLoadingIDs: Set<UUID> = []
    @Published private(set) var trashRestoringIDs: Set<String> = []
    @Published private(set) var trashErrors: [UUID: String] = [:]

    let paths: AppPaths
    let settings = AppSettings()
    private var finderPass: Task<Void, Never>?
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
    /// Connections whose next failed action is handed back to the caller instead of raising an alert.
    private var quietActions: Set<UUID> = []
    private var quietFailures: [UUID: String] = [:]
    private lazy var fileIntegration = FileIntegration(paths: paths)

    func refreshTrash(_ id: UUID) async {
        guard !trashLoadingIDs.contains(id), !quitting else { return }
        #if DEBUG
        // Preview fixtures have no file service, so there is nothing to list.
        if previewing { return }
        #endif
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

    /// Restores every listed item in turn. One that cannot be restored, for
    /// example because a file of the same name is in its place, stays listed.
    func restoreAllTrash(_ id: UUID) async {
        let items = trashItems[id] ?? []
        guard !isBusy(id), !items.isEmpty, profiles.first(where: { $0.id == id })?.readOnly == false else { return }
        busyIDs.insert(id)
        var failures: [String] = [], done = 0
        for (offset, item) in items.enumerated() {
            guard let operationID = UUID(uuidString: item.id) else { continue }
            busyLabels[id] = L("正在恢复 \(offset + 1)/\(items.count)…")
            trashRestoringIDs.insert(item.id)
            do { try await fileIntegration.restore(id, operationID: operationID); done += 1 }
            catch { failures.append("\(item.originalPath)：\(error.localizedDescription)") }
            trashRestoringIDs.remove(item.id)
        }
        busyIDs.remove(id); busyLabels.removeValue(forKey: id)
        trashErrors.removeValue(forKey: id)
        await refreshTrash(id)
        await collectSnapshots()
        if !failures.isEmpty {
            notice = AppNotice(title: done == 0 ? L("没有恢复成功") : L("已恢复 \(done) 个，\(failures.count) 个没有恢复"),
                               message: failures.prefix(5).joined(separator: "\n") + (failures.count > 5 ? "\n…" : "") + L("\n\n没有恢复的内容仍在列表里，可以稍后再试。"))
        }
    }

    init() {
        paths = AppResources.applicationPaths()
        #if DEBUG
        if Bundle.main.bundleIdentifier == "com.sigurd.harborleaf.validation" {
            finderBridge = FinderBridge(authorized: false)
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

    #if DEBUG
    private var previewing = false
    var previewStorage: ((UUID, StorageAction) async throws -> StorageReport)?

    /// Fixture state for `UIPreviewRenderer`: no engine, instance lock or polling,
    /// and only inside the isolated validation bundle's own data folder.
    init(previewProfiles: [ConnectionProfile], snapshots: [UUID: MountSnapshot]) {
        precondition(Bundle.main.bundleIdentifier == "com.sigurd.harborleaf.validation", "preview state needs the validation bundle")
        paths = AppResources.applicationPaths()
        finderBridge = FinderBridge(authorized: false)
        profiles = previewProfiles
        self.snapshots = snapshots
        sessionIDs = Set(snapshots.keys)
        selection = previewProfiles.first?.id
        booting = false; storageReady = true; activity = ""; previewing = true
    }

    /// Drops the fixture's saved session, as for a connection that is not connected.
    func previewForget(_ id: UUID) { sessionIDs.remove(id) }

    func previewSet(advice: [String: ConflictAdviceState], recovery: [UUID: SharedDirectoryVerification] = [:], busy: [UUID: String] = [:],
                    merges: [String: ConflictMergeState] = [:], evidence: [String: ConflictEvidence] = [:], cleaned: [UUID: Int] = [:]) {
        self.merges = merges; conflictEvidence = evidence; cleanedCopies = cleaned
        conflictAdvice = advice
        for snapshot in snapshots.values {
            for item in snapshot.transferItems where advice[item.id] != nil || evidence[item.id] != nil { adviceBasis[item.id] = Self.adviceBasis(item) }
        }
        recoveryResults = recovery.mapValues { RecoveryOutcome(report: $0, finishedAt: Date(timeIntervalSince1970: 1_795_455_720)) }
        busyIDs = Set(busy.keys); busyLabels = busy
    }
    #endif

    var selectedProfile: ConnectionProfile? { profiles.first { $0.id == selection } }
    var blocked: Bool { booting || quitting || persisting || fatalError != nil }
    var mountedCount: Int { snapshots.values.filter { $0.phase == .mounted }.count }
    var pendingCount: Int { snapshots.values.reduce(0) { $0 + $1.queued + $1.uploading } }
    var attentionCount: Int {
        snapshots.values.reduce(0) { $0 + ConnectionPresentation.attentionCount($1) }
    }
    var hasWork: Bool { blocked || !busyIDs.isEmpty }

    /// Whether buttons that need the engine are offered. The rendered previews
    /// have no engine, and should still show the buttons the real app shows.
    private var engineAvailable: Bool {
        #if DEBUG
        if previewing { return true }
        #endif
        return engine != nil
    }

    func isBusy(_ id: UUID) -> Bool { blocked || busyIDs.contains(id) }
    func isReconnection(_ id: UUID) -> Bool { sessionIDs.contains(id) && reconnectableIDs.contains(id) }
    func canEdit(_ id: UUID) -> Bool {
        guard storageReady, editor == nil, !isBusy(id), !sessionIDs.contains(id) else { return false }
        if let phase = snapshots[id]?.phase { return phase == .disconnected || phase == .failed }
        return true
    }
    func canConnect(_ id: UUID) -> Bool {
        engineAvailable && storageReady && editor == nil && !isBusy(id) &&
            (!sessionIDs.contains(id) || reconnectableIDs.contains(id))
    }
    func hasConnection(_ id: UUID) -> Bool {
        sessionIDs.contains(id) || [.mounted, .connecting, .draining, .recovering].contains(snapshots[id]?.phase ?? .disconnected)
    }

    func canManageStorage(_ id: UUID) -> Bool {
        guard let snapshot = snapshots[id], snapshot.phase == .mounted, snapshot.engineVersion == 2,
              sessionIDs.contains(id), !reconnectableIDs.contains(id) else { return false }
        return !isBusy(id)
    }

    func manageStorage(_ id: UUID, action: StorageAction) async throws -> StorageReport {
        guard canManageStorage(id) else { throw HarborleafError.unavailable(L("请先连接。")) }
        busyIDs.insert(id)
        defer { busyIDs.remove(id); busyLabels.removeValue(forKey: id) }
        if action != .report { busyLabels[id] = L("正在整理本机存储空间…") }
        #if DEBUG
        if previewing, let previewStorage { return try await previewStorage(id, action) }
        #endif
        guard let engine else { throw HarborleafError.unavailable(L("请先连接。")) }
        let report = try await engine.storage(id, action: action)
        snapshots[id]?.bytesUsed = report.bytesUsed
        return report
    }

    func canUpload(_ id: UUID) -> Bool {
        guard editor == nil, engineAvailable, !isBusy(id), let profile = profiles.first(where: { $0.id == id }),
              let snapshot = snapshots[id] else { return false }
        return ConnectionPresentation.canUpload(snapshot, readOnly: profile.readOnly)
    }

    func canRetry(_ id: UUID) -> Bool {
        guard !isBusy(id), let snapshot = snapshots[id] else { return false }
        return ConnectionPresentation.canRetry(snapshot)
    }

    func testConnection(_ profile: ConnectionProfile, secret: ConnectionSecret) async throws {
        guard let engine else { throw HarborleafError.unavailable(ConnectionDiagnosis.serviceStart.message) }
        try await engine.testConnection(profile, secret: secret)
    }

    func chooseExport(_ id: UUID) {
        guard !isBusy(id), let engine, snapshots[id]?.phase == .mounted else { return }
        let picker = NSOpenPanel()
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.canCreateDirectories = true
        picker.prompt = L("在此导出")
        picker.message = L("选择本机磁盘上的文件夹。Harborleaf 会新建子文件夹存放可恢复的文件和清单。")
        guard picker.runModal() == .OK, let folder = picker.url else { return }
        guard !isBusy(id) else { return }
        busyIDs.insert(id)
        busyLabels[id] = L("正在把还没上传的修改保存到这台 Mac…")
        Task {
            defer { busyIDs.remove(id); busyLabels.removeValue(forKey: id) }
            do {
                let receipt = try await engine.exportChanges(id, to: folder)
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: receipt.directory, isDirectory: true)])
                notice = AppNotice(title: L("导出完成"),
                                   message: L("已导出 \(receipt.completeFiles) 个完整文件。清单记录了 \(receipt.incompleteFiles) 个内容不完整的项目以及待移动或删除的操作。"))
            } catch { showError(L("未能导出本地修改"), error) }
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

    func dismissRecoveryResult(_ id: UUID) { recoveryResults.removeValue(forKey: id) }

    func finishGuide() {
        showingGuide = false
        UserDefaults.standard.set(true, forKey: "welcomeGuideSeen")
    }

    func showTroubleshooting() {
        let document = HarborleafLanguage.selected.resolved == .english ? "troubleshooting.en" : "troubleshooting"
        if let local = Bundle.main.url(forResource: document, withExtension: "md"),
           NSWorkspace.shared.open(local) { return }
        let repositoryGuide = URL(string: "https://github.com/Sigurd-git/Harborleaf/blob/main/docs/\(document).md")!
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
            if profiles.isEmpty, !UserDefaults.standard.bool(forKey: "welcomeGuideSeen") { showingGuide = true }
        } catch {
            showError(L("连接文件未载入"), error)
            return
        }
        guard let engine else {
            notice = AppNotice(title: L("Harborleaf 的后台组件不可用"), message: engineError ?? L("找不到 Harborleaf 的后台组件，请重新安装应用。"))
            return
        }
        activity = L("正在恢复上次的连接和还没上传的文件…")
        await engine.recover(profiles)
        await collectSnapshots()
        activity = L("正在自动连接…")
        for profile in profiles where profile.autoConnect {
            // Recovery owns existing sessions; never replace them or erase their cache.
            if await engine.hasSession(profile.id), !(await engine.canReconnect(profile.id)) { continue }
            do {
                let secret = profile.usesOpenSSH ? ConnectionSecret() : try secrets.read(profile.id)
                try await engine.connect(profile, secret: secret)
            } catch { showError(L("自动连接失败：\(profile.name)"), error) }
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
            applySnapshot(snapshot, id: id, hasSession: hasSession, canReconnect: canReconnect)
            reportBatch(previous: previous, current: snapshot, id: id)
        }
        // A recovery result is news for a while, not a standing status.
        for (id, outcome) in recoveryResults where Date().timeIntervalSince(outcome.finishedAt) > RecoveryOutcome.lifetime {
            recoveryResults.removeValue(forKey: id)
        }
        let conflicts = Set(snapshots.values.flatMap { $0.transferItems.filter { $0.state == "conflict" }.map(\.id) })
        for key in conflictAdvice.keys where !conflicts.contains(key) {
            // Keep advice across a brief disconnect; drop it once every connection reports and the conflict is gone.
            if snapshots.values.allSatisfy({ $0.phase == .mounted || $0.phase == .disconnected }) {
                conflictAdvice.removeValue(forKey: key); adviceBasis.removeValue(forKey: key)
                conflictEvidence.removeValue(forKey: key); discardMerge(key)
            }
        }
        // Compared on this Mac without waiting for anyone to open the list; nothing is sent anywhere.
        if settings.autoCleanIdentical {
            for (id, snapshot) in snapshots where snapshot.phase == .mounted && !snapshot.identityBlocked && snapshot.conflicts > 0 {
                guard profiles.first(where: { $0.id == id })?.readOnly == false else { continue }
                for item in snapshot.transferItems.prefix(60) where item.state == "conflict" && item.kind != "delete" && !item.isDirectory {
                    requestAdvice(item, connectionID: id, automatic: true, background: true)
                }
            }
        }
        scheduleFinderUpdate()
        await reconnectServices()
    }

    // Never make connection polling or user actions wait for a TCC decision.
    private func scheduleFinderUpdate() {
        guard FinderBridge.available, !UserDefaults.standard.bool(forKey: FinderBridge.denialKey),
              finderPass == nil, let engine, !quitting else { return }
        finderPass = Task {
            defer { finderPass = nil }
            await refreshFinderBadges(engine)
            await finderBridge.publish(snapshots)
            await consumeFinderCommands()
        }
    }

    func resumeFinderIntegration() {
        guard FinderBridge.available else { return }
        Task {
            await finderBridge.resume()
            scheduleFinderUpdate()
        }
    }

    private func refreshFinderBadges(_ engine: MountEngine) async {
        let paths = await finderBridge.requestedPaths()
        guard !paths.isEmpty else { await finderBridge.setRequestedBadges([:]); return }
        let mounts = FinderState.mounts(snapshots).sorted { $0.value.root.count > $1.value.root.count }
        var byMount: [UUID: [String]] = [:]
        for path in paths {
            guard let (id, mount) = mounts.first(where: { path == $0.value.root || path.hasPrefix($0.value.root + "/") }) else { continue }
            let relative = path == mount.root ? "" : String(path.dropFirst(mount.root.count + 1))
            byMount[id, default: []].append(relative)
        }
        var result: [UUID: [String: String]] = [:]
        for (id, relative) in byMount {
            // A failed Finder query must never affect connection health.
            for start in stride(from: 0, to: relative.count, by: 128) {
                let batch = Array(relative[start..<min(start + 128, relative.count)])
                guard let badges = try? await engine.finderBadges(id, paths: batch) else { break }
                result[id, default: [:]].merge(badges) { _, new in new }
            }
        }
        await finderBridge.setRequestedBadges(result)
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
        busyLabels[id] = L("正在读取连接…")
        defer { busyIDs.remove(id); busyLabels.removeValue(forKey: id) }
        if let engine, await engine.hasSession(id) {
            notice = AppNotice(title: L("请先断开连接"), message: L("这个连接还连着。请等文件上传完，点“断开连接”后再编辑。"))
            return
        }
        do {
            let secret = profile.usesOpenSSH ? ConnectionSecret() : try secrets.read(id)
            // The existence of even clean cache binds this UUID to its original remote identity.
            let locked = FileManager.default.fileExists(atPath: paths.cache(id).path) || FileManager.default.fileExists(atPath: paths.offline(id).appendingPathComponent("state.sqlite").path)
            editor = ProfileDraft(original: profile, profile: profile, secret: secret, identityLocked: locked)
        } catch { showError(L("无法读取连接凭据"), error) }
    }

    func chooseUpload(_ id: UUID) {
        guard canUpload(id), let profile = profiles.first(where: { $0.id == id }) else { return }
        let panel = NSOpenPanel()
        panel.title = L("选择要上传的文件或文件夹")
        panel.prompt = L("选择")
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        let sources = panel.urls.sorted { $0.path < $1.path }
        let review = NSAlert()
        review.messageText = L("上传到“\(profile.name)”？")
        review.informativeText = L("文件夹里的内容会复制到这个连接在服务器上的文件夹；单个文件使用原来的文件名。同名文件可能被覆盖。上传后，这台 Mac 上的原文件保留不动。")
        review.alertStyle = .warning
        review.addButton(withTitle: L("上传"))
        review.addButton(withTitle: L("取消"))
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 460, height: 200))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let text = NSTextView(frame: scroll.bounds)
        text.isEditable = false
        text.isSelectable = true
        text.font = .systemFont(ofSize: 12)
        text.textContainerInset = NSSize(width: 10, height: 10)
        text.autoresizingMask = [.width]
        text.string = L("上传到：\(profile.displayEndpoint)\n服务器上的文件夹：\(profile.remoteDirectoryDescription)\n\n要上传的文件或文件夹（\(sources.count) 项）：\n") + sources.map(\.path).joined(separator: "\n")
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
                busyLabels[id] = L("正在上传 \(offset + 1)/\(sources.count)：\(source.lastPathComponent)")
                // The regular poll loop continues sampling the engine during this awaited job.
                try await engine.upload(id, source: source)
            }
        } catch {
            showError(L("批量上传未完成"), HarborleafError.engine(error.localizedDescription + L("\n这台 Mac 上的原文件都还在。部分内容可能已经上传，请先在 Finder 里看一下服务器上的文件夹，再重试。")))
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

    func save(_ profile: ConnectionProfile, secret: ConnectionSecret, original: ConnectionProfile?) async -> Bool {
        guard storageReady, !blocked, !busyIDs.contains(profile.id) else { return false }
        persisting = true
        defer { persisting = false }
        do {
            try profile.validate()
            if let engine, await engine.hasSession(profile.id) {
                throw HarborleafError.pending(L("这个连接还连着，请先点“断开连接”再编辑。"))
            }
            guard !FileManager.default.fileExists(atPath: paths.session(profile.id).path) else {
                throw HarborleafError.pending(L("这个连接还没有完全断开。请先点“断开连接”，再修改它在这台 Mac 上的名称或位置。"))
            }
            // Re-find by UUID after the actor hop; never keep an index across await.
            let current = profiles.first { $0.id == profile.id }
            guard current == original else { throw HarborleafError.invalid(L("连接已发生变化，请关闭编辑器并重新打开。")) }
            if let current, !Self.sameIdentity(current, profile),
               (FileManager.default.fileExists(atPath: paths.cache(profile.id).path) || FileManager.default.fileExists(atPath: paths.offline(profile.id).appendingPathComponent("state.sqlite").path)) {
                throw HarborleafError.pending(L("这个连接已经下载过文件，所以不能再改服务器地址、类型、文件夹、账号、密钥等设置，也不能切换只读。需要改这些时请新建一个连接；原来的连接和已下载的文件都会保留。"))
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
                catch { rollbackErrors.append(L("连接文件回滚失败：\(error.localizedDescription)")) }
                do {
                    if let previousSecret {
                        if original == nil { try secrets.delete(profile.id) }
                        else { try secrets.save(previousSecret, for: profile.id) }
                    }
                } catch { rollbackErrors.append(L("凭据回滚失败：\(error.localizedDescription)")) }
                if !rollbackErrors.isEmpty {
                    // Display the actual disk state if a partial atomic write cannot be restored.
                    do { profiles = try ProfileStore(paths: paths).load() }
                    catch { storageReady = false }
                }
                throw HarborleafError.unavailable(([L("未完成保存：\(originalError.localizedDescription)")] + rollbackErrors).joined(separator: "\n"))
            }
            profiles = updated
            selection = profile.id
            editor = nil
            return true
        } catch { showError(L("保存失败"), error); return false }
    }

    enum ConnectionAction { case connect, disconnect, refresh, retry, pin, unpin, evict, pause, resume, rebindSharedDirectory }

    func perform(_ action: ConnectionAction, id: UUID) async {
        guard editor == nil, !isBusy(id), let profile = profiles.first(where: { $0.id == id }), let engine else { return }
        busyIDs.insert(id)
        switch action {
        case .connect: busyLabels[id] = L("正在连接…")
        case .disconnect: busyLabels[id] = L("正在断开连接，并保存还没上传的修改…")
        case .refresh: busyLabels[id] = L("正在刷新目录…")
        case .retry: busyLabels[id] = L("正在重试上传…")
        case .pin: busyLabels[id] = L("正在下载到这台 Mac…")
        case .unpin: busyLabels[id] = L("正在取消“断网也能用”…")
        case .evict: busyLabels[id] = L("正在腾出这台 Mac 上的空间…")
        case .pause: busyLabels[id] = L("正在暂停同步…")
        case .resume: busyLabels[id] = L("正在继续同步…")
        case .rebindSharedDirectory: busyLabels[id] = L("正在核对已下载的文件，通过后会自动恢复同步…")
        }
        defer { busyIDs.remove(id); busyLabels.removeValue(forKey: id) }
        do {
            switch action {
            case .connect:
                manualEjections.remove(id)
                let secret = profile.usesOpenSSH ? ConnectionSecret() : try secrets.read(id)
                try await engine.connect(profile, secret: secret)
            case .disconnect:
                try await engine.disconnect(id, timeout: 120) { [weak self] reason in
                    guard let self else { return false }
                    return await self.confirmAdministratorRetry(profile, reason: reason)
                }
                manualEjections.insert(id)
            case .refresh: try await engine.refresh(id)
            case .retry: try await engine.retryUploads(id)
            case .pin: try await engine.pin(id, path: "")
            case .unpin: try await engine.unpin(id, path: "")
            case .evict: _ = await freeSpace([paths.mount(profile).path], connectionID: id)
            case .pause: try await engine.pause(id)
            case .resume: try await engine.resume(id)
            case .rebindSharedDirectory:
                recoveryResults[id] = nil
                let expected = snapshots[id]?.downloadedFileCount
                verifyingIDs.insert(id)
                defer { verifyingIDs.remove(id) }
                let report = try await engine.rebindSharedDirectory(profile) { [weak self] progress in
                    Task { @MainActor in
                        guard let self, self.verifyingIDs.contains(id) else { return }
                        let total = expected.map { L("，共约 \($0.formatted()) 个") } ?? ""
                        self.busyLabels[id] = L("正在核对已下载的文件：已核对 \(progress.files.formatted()) 个\(total)（\(DisplayFormat.bytes(progress.bytes))）。通过后会自动恢复同步…")
                    }
                }
                recoveryResults[id] = RecoveryOutcome(report: report, finishedAt: Date())
                manualEjections.remove(id)
            }
        } catch is CancellationError where action == .disconnect {
            // The user kept the connection. Refresh its actual state below.
        } catch {
            let title: String
            switch action {
            case .connect: title = L("没有连上")
            case .disconnect: title = L("没有断开连接")
            case .refresh: title = L("没能刷新文件列表")
            case .retry: title = L("再试一次没有成功")
            case .pin: title = L("没有开始下载")
            case .unpin: title = L("没能取消“断网也能用”")
            case .evict: title = L("没能腾出空间")
            case .pause, .resume: title = L("同步状态未改变")
            case .rebindSharedDirectory: title = L("这次没有恢复同步")
            }
            if quietActions.contains(id) { quietFailures[id] = L("\(title)：\(error.localizedDescription)") } else { showError(title, error) }
        }
        let snapshot = await engine.snapshot(id)
        let hasSession = await engine.hasSession(id)
        let canReconnect = await engine.canReconnect(id)
        if profiles.contains(where: { $0.id == id }) {
            applySnapshot(snapshot, id: id, hasSession: hasSession, canReconnect: canReconnect)
        }
        scheduleFinderUpdate()
    }

    /// The same action as "perform", for a caller that shows the outcome in
    /// its own place: returns what went wrong, or nil when it went through.
    func performQuietly(_ action: ConnectionAction, id: UUID) async -> String? {
        guard editor == nil, !isBusy(id), engine != nil, profiles.contains(where: { $0.id == id }) else {
            return L("现在没法执行：这个连接正在处理别的操作，或者 Harborleaf 还没准备好。")
        }
        quietActions.insert(id); quietFailures[id] = nil
        defer { quietActions.remove(id); quietFailures[id] = nil }
        await perform(action, id: id)
        return quietFailures[id]
    }

    private func applySnapshot(_ snapshot: MountSnapshot, id: UUID, hasSession: Bool, canReconnect: Bool) {
        if snapshots[id] != snapshot { snapshots[id] = snapshot }
        statusSampleTimes.dates[id] = Date()
        if hasSession != sessionIDs.contains(id) {
            if hasSession { sessionIDs.insert(id) } else { sessionIDs.remove(id) }
        }
        if canReconnect != reconnectableIDs.contains(id) {
            if canReconnect { reconnectableIDs.insert(id) } else { reconnectableIDs.remove(id) }
        }
    }

    private func confirmAdministratorRetry(_ profile: ConnectionProfile, reason: String) async -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("未能断开“\(profile.name)”")
        alert.informativeText = reason + L("\n\n请先保存正在编辑的文件。强制断开会中断应用对这个文件夹的访问，未保存的编辑可能丢失。Harborleaf 已存到本机的待上传修改会保留。")
        alert.addButton(withTitle: L("取消")).keyEquivalent = "\u{1b}"
        alert.addButton(withTitle: L("以管理员身份重试…")).hasDestructiveAction = true
        NSApp.activate(ignoringOtherApps: true)
        let response: NSApplication.ModalResponse
        if let window = NSApp.mainWindow, window.isVisible, window.attachedSheet == nil {
            response = await alert.beginSheetModal(for: window)
        } else {
            response = alert.runModal()
        }
        if response == .alertSecondButtonReturn {
            busyLabels[profile.id] = L("正在以管理员身份重试断开…")
            return true
        }
        return false
    }

    func deleteProfile(_ profile: ConnectionProfile, keepCache: Bool) async {
        let id = profile.id
        guard storageReady, editor == nil, !isBusy(id), profiles.contains(profile) else { return }
        persisting = true
        busyIDs.insert(id)
        busyLabels[id] = L("正在删除连接…")
        defer { persisting = false; busyIDs.remove(id); busyLabels.removeValue(forKey: id) }
        do {
            if let engine, await engine.hasSession(id) {
                try await engine.disconnect(id, timeout: 120)
                guard !(await engine.hasSession(id)) else { throw HarborleafError.pending(L("这个连接还连着，请先断开连接再删除。")) }
            }
            let previousSecret = try secrets.read(id)
            let store = ProfileStore(paths: paths)
            do {
                profiles = try store.removeDetached(profile, deleteCredentials: { try secrets.delete(id) },
                                                    restoreCredentials: { try secrets.save(previousSecret, for: id) })
            } catch {
                do { profiles = try store.load() }
                catch { storageReady = false }
                throw error
            }
            sessionIDs.remove(id)
            reconnectableIDs.remove(id)
            snapshots.removeValue(forKey: id)
            statusSampleTimes.dates.removeValue(forKey: id)
            if selection == id { selection = profiles.first?.id }
            scheduleFinderUpdate()
            if keepCache {
                let locations = paths.connectionCacheLocations(id).map(\.path).joined(separator: "\n")
                notice = AppNotice(title: L("连接已删除"), message: L("已下载的文件和还没上传的修改都保留在这台 Mac 上。这个连接不会再同步。\n\n保存位置\n\(locations)"))
            } else {
                let paths = self.paths
                let failures = await Task.detached { paths.trashConnectionCache(profile) }.value
                if failures.isEmpty {
                    notice = AppNotice(title: L("连接已删除"), message: L("这个连接在这台 Mac 上保存的文件已移到废纸篓，清倒之前都可以找回。"))
                } else {
                    notice = AppNotice(title: L("连接已删除，但有些本机文件没有移走"),
                                       message: L("请检查以下位置。\n\n") + failures.joined(separator: "\n\n"))
                }
            }
        } catch { showError(L("无法删除连接"), error) }
    }

    func openFinder(_ id: UUID) {
        guard snapshots[id]?.phase == .mounted, let path = snapshots[id]?.mountPath, !path.isEmpty else { return }
        if !NSWorkspace.shared.open(URL(fileURLWithPath: path, isDirectory: true)) {
            notice = AppNotice(title: L("无法打开 Finder"), message: L("这个文件夹打不开：\(path)"))
        }
    }

    func chooseItemsToFreeSpace(_ id: UUID) {
        guard let snapshot = snapshots[id], snapshot.engineVersion >= 2, snapshot.phase == .mounted, !isBusy(id) else { return }
        let panel = NSOpenPanel()
        panel.title = L("选择文件或文件夹")
        panel.prompt = L("选择")
        panel.directoryURL = URL(fileURLWithPath: snapshot.mountPath, isDirectory: true)
        panel.canChooseFiles = true; panel.canChooseDirectories = true; panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        let paths = panel.urls.map(\.path)
        Task {
            _ = await freeSpace(paths, connectionID: id)
            await collectSnapshots()
        }
    }

    /// Both the connection window and Finder operate on the same selection.
    /// Changing offline availability requires a separate choice for pinned items.
    private func freeSpace(_ paths: [String], connectionID: UUID? = nil) async -> String? {
        var pinned: [(id: UUID, path: String, name: String)] = []
        var results: [CacheEvictionResult] = []
        var problems: [String] = []
        var legacyAcknowledgements = 0
        var firstIssue: (id: UUID, path: String)?
        func record(_ result: CacheEvictionResult?) {
            if let result { results.append(result) } else { legacyAcknowledgements += 1 }
        }
        for fullPath in paths {
            guard let (id, snapshot) = snapshots.first(where: { id, value in
                (connectionID == nil || id == connectionID) && value.phase == .mounted && !value.mountPath.isEmpty &&
                    (fullPath == value.mountPath || fullPath.hasPrefix(value.mountPath + "/"))
            }), let relative = try? FilePathSafety.relativePath(fullPath, root: snapshot.mountPath) else {
                problems.append(L("请在已连接的文件夹中重新选择项目。"))
                continue
            }
            let name = relative.isEmpty ? URL(fileURLWithPath: snapshot.mountPath).lastPathComponent + L("（整个连接）") : relative
            do { record(try await fileIntegration.performAction(id, action: "evict", path: relative)) }
            catch FileIntegrationError.evictPinned { pinned.append((id, relative, name)) }
            catch {
                if firstIssue == nil { firstIssue = (id, relative) }
                problems.append("「\(name)」\(error.localizedDescription)")
            }
        }

        var keptByChoice = 0
        if !pinned.isEmpty {
            let alert = NSAlert()
            alert.messageText = L("取消所选项目的离线保留并腾出空间？")
            let names = pinned.prefix(5).map(\.name).joined(separator: "\n")
            alert.informativeText = names + (pinned.count > 5 ? "\n…" : "") +
                L("\n\n这些项目已设为“断网也能用”，或继承了上级文件夹的设置。确认后，只释放所选范围内可重新下载的本机副本，下次打开需要联网。单独保留的子项和待上传的修改会继续保留。")
            alert.addButton(withTitle: L("保留离线副本"))
            alert.addButton(withTitle: L("取消离线保留并腾出空间")).keyEquivalent = ""
            NSApp.activate(ignoringOtherApps: true)
            if alert.runModal() == .alertSecondButtonReturn {
                for target in pinned {
                    do {
                        try await fileIntegration.performAction(target.id, action: "unpin", path: target.path)
                        do { record(try await fileIntegration.performAction(target.id, action: "evict", path: target.path)) }
                        catch {
                            if firstIssue == nil { firstIssue = (target.id, target.path) }
                            problems.append(L("「\(target.name)」的离线保留已取消。\(error.localizedDescription)"))
                        }
                    } catch {
                        if firstIssue == nil { firstIssue = (target.id, target.path) }
                        problems.append("「\(target.name)」\(error.localizedDescription)")
                    }
                }
            } else { keptByChoice = pinned.count }
        }

        var lines: [String] = []
        let count = results.reduce(0) { $0 + $1.released }
        if count > 0 {
            let bytes = results.reduce(Int64(0)) { $0 + $1.releasedBytes }
            lines.append(L("已释放 \(count) 个文件的本机副本，约 \(DisplayFormat.bytes(bytes))。"))
        } else if !results.isEmpty { lines.append(L("所选项目已经没有可释放的本机副本。")) }
        if legacyAcknowledgements > 0 { lines.append(L("文件服务已完成释放操作。")) }
        let reasons = [(\CacheEvictionResult.pinned, L("离线保留")), (\.pending, L("待上传")), (\.conflicts, L("有冲突")), (\.inUse, L("使用中"))]
        let kept = reasons.compactMap { key, label -> String? in
            let total = results.reduce(0) { $0 + $1[keyPath: key] }
            return total > 0 ? L("\(label) \(total) 个") : nil
        }
        if !kept.isEmpty { lines.append(L("继续保留的副本包括") + kept.joined(separator: "、") + "。") }
        if keptByChoice > 0 { lines.append(L("按你的选择，\(keptByChoice) 个项目继续保留离线副本。")) }
        lines.append(contentsOf: problems.prefix(4))
        if problems.count > 4 { lines.append(L("另有 \(problems.count - 4) 个项目未完成。")) }
        let message = lines.joined(separator: "\n")
        let outcome = AppNotice(title: problems.isEmpty ? L("腾出空间") : L("部分本机副本已保留"),
                                message: message, connectionID: firstIssue?.id, filePath: firstIssue?.path)
        if connectionID == nil && !problems.isEmpty { finderNotice = outcome }
        else {
            if let previous = finderNotice, let id = previous.connectionID, let path = previous.filePath,
               let root = snapshots[id]?.mountPath,
               paths.contains(path.isEmpty ? root : root + "/" + path) { finderNotice = nil }
            notice = outcome
        }
        return problems.isEmpty ? nil : message
    }

    private func consumeFinderCommands() async {
        guard !quitting, !processingFinderCommand else { return }
        let commands = await finderBridge.commands()
        guard !commands.isEmpty else { return }
        processingFinderCommand = true
        defer { processingFinderCommand = false }
        for (url, command) in commands {
            if command.action == "evict" {
                let failure = await freeSpace(command.paths)
                await finderBridge.finish(url, error: failure)
                continue
            }
            // Never reinterpret an old recoverable request as permanent deletion.
            if command.action == "trash" {
                await finderBridge.finish(url, error: L("已停用 Harborleaf 回收站。请重新选择“永久删除…”并确认。"))
                notice = AppNotice(title: L("旧回收操作未执行"), message: L("现在删除为永久删除，请重新右键选择“永久删除…”并确认。"))
                continue
            }
            let selectedPaths = command.action == "delete" ? command.paths.filter { candidate in
                !command.paths.contains { parent in candidate != parent && candidate.hasPrefix(parent + "/") }
            } : command.paths
            if command.action == "delete" {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = L("永久删除所选的 \(selectedPaths.count) 个项目？")
                let names = selectedPaths.prefix(5).map { URL(fileURLWithPath: $0).lastPathComponent }.joined(separator: "\n")
                alert.informativeText = names + (selectedPaths.count > 5 ? "\n…" : "") + L("\n\n这些文件和文件夹会从服务器上永久删除，不会放进废纸篓，Harborleaf 无法帮你找回。断网时会先记下来，联网后再删除；如果文件变了，或无法核对原来的版本，会先来问你。")
                alert.addButton(withTitle: L("取消"))
                alert.addButton(withTitle: L("永久删除")).keyEquivalent = ""
                NSApplication.shared.activate(ignoringOtherApps: true)
                guard alert.runModal() == .alertSecondButtonReturn else {
                    await finderBridge.finish(url, error: L("已取消，未删除文件。"))
                    continue
                }
            }
            var failure: String?
            var failedConnection: UUID?
            var failedPath: String?
            for fullPath in selectedPaths {
                guard let pair = snapshots.first(where: { !$0.value.mountPath.isEmpty && (fullPath == $0.value.mountPath || fullPath.hasPrefix($0.value.mountPath + "/")) }) else { failure = L("所选项目不在已连接的 Harborleaf 文件夹里。"); break }
                do {
                    let relative = try FilePathSafety.relativePath(fullPath, root: pair.value.mountPath)
                    guard ["pin", "unpin", "sync", "delete"].contains(command.action) else { throw FileIntegrationError.invalidRequest }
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
            await finderBridge.finish(url, error: failure)
            if let failure {
                finderNotice = AppNotice(title: L("Finder 操作未完成"), message: failure,
                                         connectionID: failedConnection, filePath: failedPath)
            }
        }
    }

    private func reconnectServices() async {
        guard !quitting, !blocked, let engine else { return }
        for profile in profiles where sessionIDs.contains(profile.id) && reconnectableIDs.contains(profile.id) && !manualEjections.contains(profile.id) && !busyIDs.contains(profile.id) {
            guard snapshots[profile.id]?.identityBlocked != true, (reconnectDates[profile.id] ?? .distantPast) <= Date() else { continue }
            let id = profile.id
            busyIDs.insert(id); busyLabels[id] = L("正在重新连接…")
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
        let issues = ConnectionPresentation.notificationIssues(current)
        let key = "\(current.identityBlocked):\(current.conflicts > 0):\(current.actionableTransfers > 0):\(current.outOfSpace):\(current.lastSaveFailedAt ?? 0)"
        if issues.isEmpty { notificationKeys.removeValue(forKey: id) }
        if !issues.isEmpty, notificationKeys[id] != key,
           Date().timeIntervalSince(notificationDates[id] ?? .distantPast) > 30 {
            notificationKeys[id] = key; notificationDates[id] = Date()
            settings.notify(id: id, title: L("\(profile.name) 需要处理"), body: issues.joined(separator: "\n"))
        } else if let previous, previous.queued + previous.uploading > 0,
                  !current.hasLocalChanges, issues.isEmpty, current.online, !current.paused {
            settings.notify(id: id, title: L("\(profile.name) 同步完成"), body: L("这台 Mac 上的修改都已上传到服务器。"))
        } else if let previous, previous.pinTotal > previous.pinReady, current.pinTotal > 0, current.pinTotal == current.pinReady {
            settings.notify(id: id, title: L("\(profile.name) 已下载完成"), body: L("你选的文件和文件夹已完整下载，断网也能用。"))
        }
    }

    /// The user's own choice. `basis` describes the two versions the user was
    /// shown when confirming a replacement; if either has changed since, nothing
    /// is done and the card shows the new versions instead.
    func resolveConflict(_ id: UUID, operationID: String, resolution: String, basis: String? = nil) async {
        guard let engine, !isBusy(id) else { return }
        busyIDs.insert(id)
        defer { busyIDs.remove(id) }
        if let basis {
            guard let current = await currentConflict(id, operationID: operationID), Self.adviceBasis(current) == basis else {
                notice = AppNotice(title: L("这个文件刚刚又变了"), message: L("为了不覆盖你还没看到的内容，这次没有处理。请再看一下两个版本，然后重新选择。"))
                return
            }
        }
        do { try await engine.resolveConflict(id, operationID: operationID, resolution: resolution) }
        catch { showError(L("冲突处理未完成"), error) }
        await collectSnapshots()
    }

    /// The conflict as the engine reports it at this moment, not as last drawn.
    private func currentConflict(_ id: UUID, operationID: String) async -> OfflineTransfer? {
        await engine?.snapshot(id).transferItems.first { $0.id == operationID && $0.state == "conflict" }
    }

    static func keepLocalBlockedReason(_ item: OfflineTransfer, profile: ConnectionProfile, snapshot: MountSnapshot) -> String? {
        ConflictApproval.keepLocalBlockedReason(item, readOnly: profile.readOnly, identityBlocked: snapshot.identityBlocked)
    }

    /// Compares the two versions on this Mac and, when the user has turned AI
    /// advice on, asks the chosen service. Requests run one at a time.
    /// `automatic` requests come from a card appearing on screen.
    /// `background` requests come from a status update, with no card on screen:
    /// they only compare the two versions on this Mac and never ask an AI.
    /// `bounded` requests are part of asking about many files at once: each
    /// sends the same short excerpt an automatic request would, never whole files.
    func requestAdvice(_ item: OfflineTransfer, connectionID: UUID, automatic: Bool, background: Bool = false,
                       bounded: Bool = false, guidance: String? = nil) {
        // A deleted folder has no two versions to compare: it is settled by reviewing what is left in it.
        guard item.state == "conflict", !ConflictApproval.isFolderDeletion(item),
              let snapshot = snapshots[connectionID], snapshot.phase == .mounted,
              let profile = profiles.first(where: { $0.id == connectionID }) else { return }
        let basis = Self.adviceBasis(item)
        let image = Self.isImageConflict(item)
        let wantsAI = !background && settings.aiAdvice &&
            (!automatic || (!Self.isImageFile(item) && settings.aiAutomatic && automaticAdviceRequests < 40))
        if guidance != nil {
            guard wantsAI else { return }
            adviceTasks[item.id]?.cancel()
        } else if adviceBasis[item.id] == basis, let state = conflictAdvice[item.id] {
            if case .loading = state { return }
            if background { return }
            // A background comparison does not stand in for the advice a visible card asks for.
            if automatic { if case .compared = state, wantsAI {} else { return } }
        }
        adviceBasis[item.id] = basis
        if automatic && wantsAI { automaticAdviceRequests += 1 }
        conflictAdvice[item.id] = .loading(usingAI: wantsAI)
        let allowsKeepLocal = Self.keepLocalBlockedReason(item, profile: profile, snapshot: snapshot) == nil
        let mountPath = snapshot.mountPath, previous = adviceQueue
        // While the server is reachable, a small version that is not downloaded yet may be fetched for comparison.
        let fetchLimit = snapshot.online ? ConflictEvidence.smallFetchLimit : 0
        let task = Task { [weak self] in
            await previous?.value
            // A result is recorded only for the versions it was asked about: a
            // newer request for the same file owns the entry from then on.
            @MainActor func current() -> Bool { !Task.isCancelled && self?.adviceBasis[item.id] == basis && self?.conflictAdvice[item.id] != nil }
            guard let self, current() else { return }
            if image, wantsAI {
                let provider = self.settings.aiProvider, modelID = self.settings.aiModel(self.settings.aiProvider)
                do {
                    let review = try await self.imageReview(connectionID, operationID: item.id)
                    guard current(), let latest = await self.currentConflict(connectionID, operationID: item.id), Self.adviceBasis(latest) == basis else { return }
                    let reply = try await self.imageAdvice(review, provider: provider, modelID: modelID, guidance: guidance)
                    if current() { self.conflictAdvice[item.id] = .image(reply) }
                } catch {
                    if current() { self.conflictAdvice[item.id] = .failed(error.localizedDescription) }
                }
                return
            }
            let evidence = await ConflictEvidence.gather(item: item, mountPath: mountPath, allowsKeepLocal: allowsKeepLocal, fetchLimit: fetchLimit, timeout: 20)
            guard current() else { return }
            self.conflictEvidence[item.id] = evidence
            if guidance == nil, evidence.comparison == .identical, await self.cleanIdenticalCopy(item, basis: basis, connectionID: connectionID) { return }
            guard current() else { return }
            if guidance == nil, let local = ConflictAdvisor.localAdvice(evidence) { self.conflictAdvice[item.id] = .ready(local); return }
            // Read again when its turn comes: switching advice off also stops requests still waiting.
            guard wantsAI, self.settings.aiAdvice else { self.conflictAdvice[item.id] = .compared(evidence.comparison); return }
            let provider = self.settings.aiProvider
            guard let tool = await self.settings.aiTool(refresh: !automatic && !bounded && guidance == nil) else {
                if current() { self.conflictAdvice[item.id] = .failed(L("无法使用此 AI 账号。请在 Harborleaf 设置的「文件冲突」中检查 CLI 和登录状态。")) }
                return
            }
            guard current(), self.settings.aiAdvice, self.settings.aiProvider == provider else {
                if current() { self.conflictAdvice[item.id] = .compared(evidence.comparison) }
                return
            }
            let state: ConflictAdviceState?
            do {
                if !automatic, !bounded, !item.isDirectory, item.kind != "delete",
                   evidence.server?.isBinary == false, evidence.mine?.isBinary == false,
                   max(evidence.server?.size ?? 0, evidence.mine?.size ?? 0) > 48 * 1024 {
                    let full = await ConflictEvidence.gather(item: item, mountPath: mountPath, allowsKeepLocal: allowsKeepLocal,
                        fetchLimit: snapshot.online ? Int64.max : 0, fullText: true, timeout: 1800)
                    guard current(), let latest = await self.currentConflict(connectionID, operationID: item.id), Self.adviceBasis(latest) == basis else { return }
                    if full.server?.text != nil, full.mine?.text != nil {
                        guard let engine = self.engine else { throw HarborleafError.unavailable(L("请先连接。")) }
                        state = .ready(try await engine.adviseLargeText(full, provider: provider, tool: tool, model: self.settings.aiModel(provider), guidance: guidance))
                    } else {
                        state = .ready(try await ConflictAdvisor.advise(evidence: evidence, provider: provider, tool: tool, model: self.settings.aiModel(provider), guidance: guidance))
                    }
                } else {
                    state = .ready(try await ConflictAdvisor.advise(evidence: evidence, provider: provider, tool: tool, model: self.settings.aiModel(provider), guidance: guidance))
                }
            }
            catch is CancellationError { state = nil }
            catch { state = .failed(error.localizedDescription) }
            if current() { self.conflictAdvice[item.id] = state }
        }
        adviceQueue = task
        adviceTasks[item.id] = task
    }

    func reconsiderConflicts(_ items: [OfflineTransfer], connectionID: UUID, guidance: String) {
        guard settings.aiAdvice else { return }
        let conflicts = items.filter { $0.state == "conflict" }
        for item in conflicts {
            requestAdvice(item, connectionID: connectionID, automatic: false, bounded: conflicts.count > 1, guidance: guidance)
        }
    }

    /// The conflicts that asking about "the rest" would cover: those with no
    /// advice for their current versions, including ones whose last request
    /// failed. Images are compared one at a time in their own window.
    func adviceCandidates(_ items: [OfflineTransfer]) -> [OfflineTransfer] {
        guard settings.aiAdvice else { return [] }
        return items.filter { item in
            guard item.state == "conflict", !Self.isImageConflict(item), !ConflictApproval.isFolderDeletion(item) else { return false }
            switch currentAdvice(item) {
            case .none, .compared, .failed: return true
            case .loading, .ready, .image: return false
            }
        }
    }

    /// Asks about each of these in turn. More than one at a time sends only excerpts.
    func askAdvice(_ items: [OfflineTransfer], connectionID: UUID) {
        for item in items { requestAdvice(item, connectionID: connectionID, automatic: false, bounded: items.count > 1) }
    }

    /// The conflicts an AI is being asked about, or that are waiting their turn.
    func adviceWaiting(_ items: [OfflineTransfer]) -> [OfflineTransfer] {
        items.filter { if case .loading(usingAI: true) = currentAdvice($0) { return true }; return false }
    }

    func cancelAdvice(_ item: OfflineTransfer) {
        adviceTasks.removeValue(forKey: item.id)?.cancel()
        conflictAdvice[item.id] = .compared(.unknown)
    }

    func cancelAdvice(_ items: [OfflineTransfer]) {
        for item in adviceWaiting(items) { cancelAdvice(item) }
    }

    static func isImageFile(_ item: OfflineTransfer) -> Bool {
        guard !item.isDirectory, item.kind != "delete" else { return false }
        return ["png", "jpg", "jpeg"].contains(((item.conflictOriginal?.path ?? item.path) as NSString).pathExtension.lowercased())
    }

    static func isImageConflict(_ item: OfflineTransfer) -> Bool {
        guard ["upload", "move"].contains(item.kind), !item.isDirectory,
              let original = item.conflictOriginal, let copy = item.conflictCopy,
              !original.isDirectory, !copy.isDirectory else { return false }
        return isImageFile(item)
    }

    func imageReview(_ id: UUID, operationID: String) async throws -> ImageReview {
        guard let engine else { throw HarborleafError.unavailable(L("请先连接。")) }
        return try await engine.reviewImages(id, operationID: operationID)
    }

    /// What the server still holds in a folder whose deletion was refused. Reads only.
    func deleteRemainder(_ id: UUID, operationID: String) async throws -> DeleteRemainder {
        guard let engine else { throw HarborleafError.unavailable(L("请先连接。")) }
        return try await engine.reviewDeleteRemainder(id, operationID: operationID)
    }

    /// Deletes the reviewed listing minus the excluded paths.
    @discardableResult
    func confirmDeleteRemainder(_ id: UUID, remainder: DeleteRemainder, excluded: [String]) async throws -> DeleteRemainderResult {
        guard let engine, !isBusy(id) else { throw HarborleafError.pending(L("连接正在处理其他操作。")) }
        busyIDs.insert(id)
        defer { busyIDs.remove(id) }
        let result = try await engine.confirmDeleteRemainder(id, operationID: remainder.operationID, token: remainder.token, excluded: excluded)
        await collectSnapshots()
        return result
    }

    func imageAdvice(_ review: ImageReview, provider: AIProvider, modelID: String?, guidance: String? = nil) async throws -> ImageAdvice {
        guard let engine, settings.aiAdvice, settings.aiProvider == provider else { throw HarborleafError.unavailable(L("请先在设置中启用并配置 AI 工具。")) }
        guard let tool = await settings.aiTool(), settings.aiAdvice, settings.aiProvider == provider else { throw HarborleafError.unavailable(L("请先在设置中启用并配置 AI 工具。")) }
        guard settings.aiModel(provider) == modelID else { throw HarborleafError.unavailable(L("AI 设置已更改，请重新确认服务和模型。")) }
        return try await engine.imageAdvice(review, provider: provider, tool: tool, model: modelID, guidance: guidance)
    }

    func resolveImage(_ id: UUID, operationID: String, resolution: String, review: ImageReview) async throws {
        guard let engine, !isBusy(id) else { throw HarborleafError.pending(L("连接正在处理其他操作。")) }
        busyIDs.insert(id)
        defer { busyIDs.remove(id) }
        try await engine.resolveImages(id, operationID: operationID, resolution: resolution, review: review)
        await collectSnapshots()
    }

    static func adviceBasis(_ item: OfflineTransfer) -> String { ConflictApproval.basis(item) }

    /// Settles a conflict whose two versions are byte for byte the same, without
    /// asking: the redundant copy goes to the Trash, the conflict is recorded as
    /// "use the server's version", and the copy leaves the folder (and, once
    /// uploaded, the server). Only while the person has switched this on. Returns false,
    /// changing nothing, whenever any condition for that is not met.
    private func cleanIdenticalCopy(_ item: OfflineTransfer, basis: String, connectionID id: UUID) async -> Bool {
        guard settings.autoCleanIdentical, let engine, !isBusy(id), item.kind != "delete", !item.isDirectory,
              let profile = profiles.first(where: { $0.id == id }), !profile.readOnly,
              let snapshot = snapshots[id], snapshot.phase == .mounted, !snapshot.identityBlocked,
              let original = item.conflictOriginal, let copy = item.conflictCopy, copy.complete,
              original.complete || (snapshot.online && original.size <= ConflictEvidence.smallFetchLimit),
              let copyURL = ConflictEvidence.localURL(copy.path, mountPath: snapshot.mountPath),
              let current = await currentConflict(id, operationID: item.id), Self.adviceBasis(current) == basis else { return false }
        let mountPath = snapshot.mountPath
        let kept: URL?
        do {
            // Compared again on a duplicate taken now; that duplicate is what goes to the Trash.
            kept = try await Task.detached(priority: .utility) { try ConflictCleanup.setAside(current, mountPath: mountPath) }.value
            try await engine.resolveConflict(id, operationID: item.id, resolution: "keepRemote")
        } catch { return false }
        // Removed by name through the folder, exactly as deleting it in Finder
        // would, which also deletes the uploaded copy on the server. Only when
        // the copy still holds the bytes now in the Trash: an edit made since the
        // comparison stays, and the conflict simply remains resolved.
        let removed = await Task.detached(priority: .utility) { () -> Bool in
            guard let kept, ConflictCleanup.stillMatches(copyURL, kept: kept) else { return false }
            return (try? FileManager.default.removeItem(at: copyURL)) != nil
        }.value
        conflictAdvice.removeValue(forKey: item.id); adviceBasis.removeValue(forKey: item.id); conflictEvidence.removeValue(forKey: item.id)
        if removed { cleanedCopies[id, default: 0] += 1 }
        await collectSnapshots()
        return true
    }

    /// True when the AI may be asked to combine this conflict's two versions.
    func canMerge(_ item: OfflineTransfer) -> Bool {
        guard !Self.isImageFile(item), settings.aiAdvice, adviceBasis[item.id] == Self.adviceBasis(item),
              let evidence = conflictEvidence[item.id], !evidence.isDeletion, !evidence.isDirectory,
              evidence.allowsKeepLocal, evidence.comparison != .identical,
              let server = evidence.server, let mine = evidence.mine, !server.isBinary, !mine.isBinary else { return false }
        return true
    }

    /// An explicit request may download and read the complete files; background advice stays bounded.
    func requestMerge(_ item: OfflineTransfer, connectionID: UUID) {
        guard canMerge(item), let snapshot = snapshots[connectionID] else { return }
        if case .loading = merges[item.id] { return }
        let basis = Self.adviceBasis(item), token = UUID()
        mergeRequests[item.id] = token
        merges[item.id] = .loading
        mergeTasks[item.id] = Task { [weak self] in
            guard let self else { return }
            let provider = self.settings.aiProvider, model = self.settings.aiModel(provider)
            let evidence = await ConflictEvidence.gather(item: item, mountPath: snapshot.mountPath, allowsKeepLocal: true,
                fetchLimit: snapshot.online ? Int64.max : 0, fullText: true, timeout: 1800)
            guard self.mergeRequests[item.id] == token, self.merges[item.id] == .loading else { return }
            guard let current = await self.currentConflict(connectionID, operationID: item.id), Self.adviceBasis(current) == basis else {
                self.merges[item.id] = .failed(L("文件刚刚又变了，请重新比较后再合并。")); return
            }
            guard self.mergeRequests[item.id] == token else { return }
            self.mergeSources[item.id] = (basis, evidence)
            let state: ConflictMergeState
            if let tool = await self.settings.aiTool(), self.settings.aiAdvice, self.settings.aiProvider == provider {
                do {
                    let merged: ConflictMerge
                    if max(evidence.server?.text?.utf8.count ?? 0, evidence.mine?.text?.utf8.count ?? 0) > 48 * 1024, let engine = self.engine {
                        merged = try await engine.mergeLargeText(evidence, provider: provider, tool: tool, model: model)
                    } else {
                        merged = try await ConflictAdvisor.merge(evidence: evidence, provider: provider, tool: tool, model: model)
                    }
                    state = .ready(merged)
                }
                catch { state = .failed(error.localizedDescription) }
            } else {
                state = .failed(L("无法使用此 AI 账号。请在 Harborleaf 设置的「文件冲突」中检查 CLI 和登录状态。"))
            }
            if self.mergeRequests[item.id] == token, self.mergeSources[item.id]?.basis == basis, self.merges[item.id] == .loading { self.merges[item.id] = state }
        }
    }

    func discardMerge(_ operationID: String) {
        mergeRequests.removeValue(forKey: operationID)
        mergeTasks.removeValue(forKey: operationID)?.cancel()
        merges.removeValue(forKey: operationID); mergeSources.removeValue(forKey: operationID)
    }

    /// Saves the merged text the person has just approved over the server's
    /// version. This Mac's version stays as the separate copy file. Nothing is
    /// written unless both versions still hold exactly the text that was merged.
    func applyMerge(_ item: OfflineTransfer, connectionID id: UUID) async -> Bool {
        guard case .ready(let merge) = merges[item.id], let source = mergeSources[item.id], let engine, !isBusy(id),
              let profile = profiles.first(where: { $0.id == id }), let snapshot = snapshots[id], snapshot.phase == .mounted,
              Self.keepLocalBlockedReason(item, profile: profile, snapshot: snapshot) == nil else { return false }
        busyIDs.insert(id); busyLabels[id] = L("正在保存合并后的内容…")
        defer { busyIDs.remove(id); busyLabels.removeValue(forKey: id) }
        let changed = AppNotice(title: L("文件刚刚又变了"), message: L("两个版本和合并时看到的不一样了，所以没有保存合并后的内容。请重新合并一次。"))
        guard let current = await currentConflict(id, operationID: item.id), Self.adviceBasis(current) == source.basis,
              let path = current.conflictOriginal?.path, let url = ConflictEvidence.localURL(path, mountPath: snapshot.mountPath) else {
            discardMerge(item.id); notice = changed; return false
        }
        let fresh = await ConflictEvidence.gather(item: current, mountPath: snapshot.mountPath, allowsKeepLocal: true,
                                                  fetchLimit: snapshot.online ? Int64.max : 0, fullText: true, timeout: 1800)
        guard let serverText = source.evidence.server?.text, let freshServer = fresh.server?.text,
              freshServer.utf8.elementsEqual(serverText.utf8), fresh.server?.truncated == false,
              let localText = source.evidence.mine?.text, let freshLocal = fresh.mine?.text,
              freshLocal.utf8.elementsEqual(localText.utf8), fresh.mine?.truncated == false else {
            discardMerge(item.id); notice = changed; return false
        }
        if max(serverText.utf8.count, localText.utf8.count) > 48 * 1024 {
            do { try await engine.applyTextMerge(id, operationID: item.id, serverText: serverText, localText: localText, mergedText: merge.text) }
            catch { showError(L("合并后的内容没有保存成功"), error); return false }
            discardMerge(item.id)
            conflictAdvice.removeValue(forKey: item.id); adviceBasis.removeValue(forKey: item.id); conflictEvidence.removeValue(forKey: item.id)
            await collectSnapshots()
            notice = AppNotice(title: L("已保存合并后的内容"), message: L("合并稿已保存并排队上传，原来的本地副本仍然保留。"))
            return true
        }
        let merged = Data(merge.text.utf8), previous = Data(serverText.utf8)
        do {
            try await Task.detached(priority: .userInitiated) {
                try ConflictMerge.overwrite(url, with: merged, restoring: previous)
            }.value
        } catch {
            showError(L("合并后的内容没有保存成功"), HarborleafError.engine(L("原来的内容已放回，两个版本都还在。\(error.localizedDescription)")))
            return false
        }
        do { try await engine.resolveConflict(id, operationID: item.id, resolution: "keepRemote") }
        catch { showError(L("合并后的内容已保存，但这个冲突还没有结束"), HarborleafError.engine(L("请在冲突卡片上点“用服务器上的版本”来结束它；合并后的内容不会受影响。\(error.localizedDescription)"))) }
        let copyName = (current.conflictCopy?.path as NSString?)?.lastPathComponent ?? ""
        discardMerge(item.id)
        conflictAdvice.removeValue(forKey: item.id); adviceBasis.removeValue(forKey: item.id); conflictEvidence.removeValue(forKey: item.id)
        await collectSnapshots()
        notice = AppNotice(title: L("已保存合并后的内容"),
                           message: L("它会自动上传，替换服务器上现在的版本。这台 Mac 上原来的版本仍保留为旁边的副本文件") + (copyName.isEmpty ? "" : "“\(copyName)”") + L("，确认合并结果没问题后可以把它删掉。"))
        return true
    }

    /// Advice for this conflict, only while both versions are unchanged since it was given.
    func currentAdvice(_ item: OfflineTransfer) -> ConflictAdviceState? {
        guard let state = conflictAdvice[item.id] else { return nil }
        guard adviceBasis[item.id] == Self.adviceBasis(item) else { return nil }
        return state
    }

    /// The advice that can be carried out now for these conflicts, one step
    /// per file. See `ConflictApproval.adviceSteps`.
    func adviceSteps(_ items: [OfflineTransfer], connectionID id: UUID) -> [ConflictApproval.Step] {
        guard let snapshot = snapshots[id], snapshot.phase == .mounted,
              let profile = profiles.first(where: { $0.id == id }) else { return [] }
        return ConflictApproval.adviceSteps(items, readOnly: profile.readOnly, identityBlocked: snapshot.identityBlocked) { item in
            guard case .ready(let advice) = conflictAdvice[item.id], let basis = adviceBasis[item.id] else { return nil }
            return (advice, basis)
        }
    }

    /// Carries out the steps the user has just approved. Each conflict is
    /// settled by the same engine request as its manual button; one failure
    /// does not stop the rest, and nothing is done that was not shown for approval.
    func applySteps(_ approved: [ConflictApproval.Step], connectionID id: UUID) async {
        guard let engine, !isBusy(id), !approved.isEmpty else { return }
        busyIDs.insert(id)
        var failures: [String] = [], done = 0, serverChanges = 0
        var reported: [String: OfflineTransfer] = [:], readAt = Date.distantPast
        for (offset, step) in approved.enumerated() {
            busyLabels[id] = approved.count == 1 ? L("正在处理…") : L("正在处理 \(offset + 1)/\(approved.count)…")
            let path = step.item.conflictOriginal?.path ?? step.item.path
            // The approval covered the versions on screen. Each file is compared with what the
            // engine reports now, read again at least once a second while a long list is worked through.
            if Date().timeIntervalSince(readAt) > 1 {
                let conflicts = await engine.snapshot(id).transferItems.filter { $0.state == "conflict" }
                reported = Dictionary(conflicts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                readAt = Date()
            }
            guard let current = reported[step.id], Self.adviceBasis(current) == step.basis else {
                failures.append(L("\(path)：这个文件在你确认之后又变了，这次没有处理。"))
                conflictAdvice.removeValue(forKey: step.id)
                continue
            }
            do {
                try await engine.resolveConflict(id, operationID: step.id, resolution: step.resolution.rawValue)
                done += 1
                if step.changesServer { serverChanges += 1 }
                adviceTasks.removeValue(forKey: step.id)?.cancel()
                conflictAdvice.removeValue(forKey: step.id); adviceBasis.removeValue(forKey: step.id)
            } catch {
                failures.append("\(path)：\(error.localizedDescription)")
            }
        }
        busyIDs.remove(id); busyLabels.removeValue(forKey: id)
        await collectSnapshots()
        let scheduled = serverChanges == 0 ? "" : L("\(serverChanges) 个文件已安排删除或替换，会在同步时执行。如果服务器上的文件在那之前又变了，Harborleaf 会再来问你。")
        if !failures.isEmpty {
            notice = AppNotice(title: done == 0 ? L("没有处理成功") : L("已处理 \(done) 个，\(failures.count) 个没有处理"),
                               message: failures.prefix(5).joined(separator: "\n") + (failures.count > 5 ? "\n…" : "") + L("\n\n没有处理的文件保持原样，可以稍后再试。")
                                   + (scheduled.isEmpty ? "" : "\n\n" + scheduled))
        } else if approved.count > 1 {
            notice = AppNotice(title: L("已处理 \(done) 个冲突"),
                               message: scheduled.isEmpty ? L("没有文件被删除或替换。服务器上的版本留在原位；这台 Mac 上改过的版本仍保留为旁边的副本文件。") : scheduled)
        }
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
            terminationAlert(L("正在更新登录启动设置。请等待系统操作完成后再退出 Harborleaf。"))
            return .terminateCancel
        }
        if booting || persisting || processingFinderCommand || !busyIDs.isEmpty || editor != nil {
            terminationAlert(L("请先等当前操作完成，或关闭编辑窗口，再退出 Harborleaf。还没上传的文件会继续上传。"))
            return .terminateCancel
        }
        // No live engine work can start during this synchronous main-actor check.
        if sessionIDs.isEmpty && !snapshots.values.contains(where: { $0.hasPendingWrites || [.mounted, .connecting, .draining, .recovering].contains($0.phase) }) {
            do {
                for profile in profiles {
                    if FileManager.default.fileExists(atPath: paths.session(profile.id).path) { throw HarborleafError.pending(L("还有连接没有断开。")) }
                    if try CacheInspector.hasPendingWrites(in: paths.cache(profile.id)) {
                        throw HarborleafError.pending(L("\(profile.name) 还有文件没上传。请先连接并等上传完成，再退出。"))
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
        activity = L("正在退出：断开连接，并保存还没上传的修改…")
        terminationTask = Task { [weak self] in
            guard let self else { application.reply(toApplicationShouldTerminate: false); return }
            let failure = await self.drainForTermination()
            if let failure {
                self.quitting = false
                self.activity = ""
                application.reply(toApplicationShouldTerminate: false)
                self.terminationAlert(failure + L("\n\n请按上述原因处理后重试退出。"), retry: true)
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
        alert.messageText = L("退出已取消")
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: L("继续管理连接"))
        if retry { alert.addButton(withTitle: L("重试退出")) }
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
        guard let engine else { return engineError ?? L("Harborleaf 的后台组件不可用，无法确认连接已经安全断开。") }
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
            return L("有文件夹正在被使用，或有连接需要处理。现在的连接都还能用。\n") + preflight.1.joined(separator: "\n")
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
                    quitFailures.append(L("\(profile.name) 没能重新连上。\(error.localizedDescription)"))
                }
            }
        }
        await collectSnapshots()
        return quitFailures.isEmpty ? nil : quitFailures.joined(separator: "\n")
    }

    private func verifyTerminatedSessions(_ engine: MountEngine) async -> [String] {
        if !(await engine.activeIDs()).isEmpty { return [L("还有连接没有断开，暂时不能退出。")] }
        do {
            for profile in profiles {
                if await engine.hasSession(profile.id) { return [L("\(profile.name) 还没有完全断开。")] }
                let cachePending = try CacheInspector.hasPendingWrites(in: paths.cache(profile.id))
                let snapshot = await engine.snapshot(profile.id)
                if cachePending || (snapshot.engineVersion < 2 && snapshot.hasPendingWrites) {
                    return [L("\(profile.name) 还有等待上传或上传失败的文件。")]
                }
            }
        } catch { return [L("无法确认文件都已上传。\(error.localizedDescription)")] }
        return []
    }
}
