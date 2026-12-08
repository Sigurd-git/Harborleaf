import AppKit
import HarborleafCore
import SwiftUI

@MainActor
final class ArchiveController: ObservableObject {
    struct Snapshot {
        var policy: ArchivePolicy?
        private(set) var rows: [ArchiveRecord] = []
        private(set) var rowsRevision = 0
        private(set) var archivedBytes: Int64 = 0
        private(set) var hasAttachmentRecords = false
        private(set) var hasWeChatRecords = false
        private var rowIDs: Set<UUID> = []
        var listing: ArchiveListing?
        var lastAttempt: Date?
        var message: String?
        var problem = false
        var busy = false
        var activity: String?
        var progress: ArchiveProgress?
        var backingUp = false
        var releasingOriginals = false
        var manualBackup = false
        var backupQueued = false
        var retrieving: UUID?
        var previewing: UUID?
        var previewNotice: (message: String, problem: Bool)?
        var previewVersion: [UUID: Int] = [:]
        var presence: [UUID: ArchivePresence] = [:]
        var interrupted: [ArchiveRecord] = []

        var canPreview: Bool { previewing == nil && (!busy || backingUp) }
        var canChangeArchive: Bool { !busy && previewing == nil }
        mutating func replaceRows(_ rows: [ArchiveRecord]) {
            guard self.rows != rows else { return }
            self.rows = rows
            rowIDs = Set(rows.map(\.id))
            archivedBytes = rows.reduce(0) { total, row in total + min(row.bytes, Int64.max - total) }
            hasAttachmentRecords = rows.contains { !$0.source.isSessionSource }
            hasWeChatRecords = rows.contains { $0.source == .wechat }
            rowsRevision += 1
        }

        mutating func addCommitted(_ row: ArchiveRecord) {
            guard rowIDs.insert(row.id).inserted else { return }
            rows.insert(row, at: 0)
            archivedBytes += min(row.bytes, Int64.max - archivedBytes)
            hasAttachmentRecords = hasAttachmentRecords || !row.source.isSessionSource
            hasWeChatRecords = hasWeChatRecords || row.source == .wechat
            rowsRevision += 1
        }
    }
    @Published private(set) var snapshots: [UUID: Snapshot] = [:]
    var busy: Bool { snapshots.values.contains { !$0.canChangeArchive } }
    private let paths: AppPaths
    private var workers: [UUID: ArchiveLibrary] = [:]
    private var previewWorkers: [UUID: ArchiveLibrary] = [:]
    private var thumbnailWork: (id: UUID, task: Task<Data?, Never>)?
    private var backupTasks: [UUID: Task<Void, Never>] = [:]
    private var releaseTasks: [UUID: Task<Void, Never>] = [:]
    private var queuedBackups: [UUID: ConnectionProfile] = [:]

    init(paths: AppPaths) { self.paths = paths }
    #if DEBUG
    convenience init(preview profile: ConnectionProfile, snapshot: Snapshot, root: URL) {
        self.init(paths: AppPaths(root: root))
        snapshots[profile.id] = snapshot
    }
    #endif
    static func supports(_ profile: ConnectionProfile) -> Bool {
        !profile.readOnly &&
        (try? ArchiveRemoteLocation(profile: profile, directory: "Harborleaf-Archive")) != nil
    }

    func load(_ profile: ConnectionProfile) async {
        let id = profile.id
        guard Self.supports(profile), snapshots[id]?.busy != true else { return }
        do {
            let store = worker(id)
            if let policy = try await store.policy() {
                let rows = try await store.records(policy: policy, profile: profile)
                let interrupted = try await store.interruptedReleases(policy: policy, profile: profile)
                guard snapshots[id]?.busy != true else { return }
                edit(id) { $0.policy = policy; $0.replaceRows(rows); $0.interrupted = interrupted }
            }
            let attempt = try await store.lastAttempt()
            edit(id) { $0.lastAttempt = attempt }
        } catch {
            edit(id) { $0.message = error.localizedDescription; $0.problem = true }
        }
    }

    func save(_ proposed: ArchivePolicy, profile: ConnectionProfile) async {
        var policy = proposed
        policy.connectionID = profile.id
        await run(profile.id) { store in
            _ = try ArchiveRemoteLocation(profile: profile, directory: policy.directory)
            try await store.save(policy)
            return nil
        }
        let ok = snapshots[profile.id]?.problem == false
        await load(profile)
        if ok, policy.scheduled { await tick([profile]) }
    }

    func inspect(_ profile: ConnectionProfile) async {
        guard let policy = snapshots[profile.id]?.policy else { return }
        await run(profile.id, activity: label("正在预览候选…", "Finding backup candidates…")) { store in
            let listing = try await self.withProgress(profile.id) { progress in
                try await store.scan(policy, progress: progress)
            }
            self.edit(profile.id) { $0.listing = listing }
            return nil
        }
    }

    func backupNow(_ profile: ConnectionProfile) {
        let id = profile.id
        if backupTasks[id] != nil {
            // A scheduled pass is already scanning and backing up the same
            // policy. Let the user take over that pass without duplicating it.
            edit(id) { $0.manualBackup = true }
        } else if snapshots[id]?.busy == true {
            queuedBackups[id] = profile
            edit(id) { $0.backupQueued = true }
        } else if let policy = snapshots[id]?.policy {
            startBackup(profile, policy: policy, manual: true)
        }
    }

    func cancelBackup(_ id: UUID) {
        if queuedBackups.removeValue(forKey: id) != nil { edit(id) { $0.backupQueued = false } }
        backupTasks[id]?.cancel()
        if backupTasks[id] != nil { edit(id) { $0.activity = self.label("正在停止备份…", "Stopping backup…"); $0.progress = nil } }
    }

    private func startBackup(_ profile: ConnectionProfile, policy: ArchivePolicy, manual: Bool) {
        let id = profile.id
        guard backupTasks[id] == nil, snapshots[id]?.busy != true else { return }
        edit(id) {
            $0.policy = policy; $0.manualBackup = manual; $0.backupQueued = false; $0.busy = true; $0.backingUp = true
            $0.activity = label("正在准备备份…", "Getting ready to back up…")
        }
        backupTasks[id] = Task {
            await run(id, activity: label("正在准备备份…", "Getting ready to back up…"), reserved: true) { store in
                try Task.checkCancellation()
                let secret = try self.credential(profile)
                let report = try await self.withProgress(id) { progress in
                    try await store.backup(policy, profile: profile, secret: secret, progress: progress)
                }
                let summary = report.uploaded == 0 && report.unchanged == 0 && report.issues.isEmpty
                    ? self.label("没有文件符合归档规则。可以在归档设置中调整来源、日期或最小大小。",
                                 "No files match the archive rules. Adjust the sources, age, or minimum size in Archive Settings.")
                    : self.label("新归档 \(report.uploaded) 项 · 跳过未变化 \(report.unchanged) 项",
                                 "\(report.uploaded) newly archived · \(report.unchanged) unchanged")
                if !report.issues.isEmpty { throw ArchiveUINotice(message: summary + "\n" + report.issues.prefix(5).joined(separator: "\n")) }
                return summary
            }
            backupTasks[id] = nil
            edit(id) { $0.manualBackup = false }
            await load(profile)
        }
    }

    private func withProgress<T>(_ id: UUID, _ operation: (@escaping @Sendable (ArchiveProgress) -> Void) async throws -> T) async rethrows -> T {
        let (events, continuation) = AsyncStream<ArchiveProgress>.makeStream()
        let consumer = Task {
            for await event in events {
                edit(id) { snapshot in
                    if case .saved(let row) = event {
                        snapshot.addCommitted(row)
                    } else if backupTasks[id]?.isCancelled != true { snapshot.progress = event }
                }
            }
        }
        do {
            let result = try await operation { continuation.yield($0) }
            continuation.finish()
            await consumer.value
            return result
        } catch {
            continuation.finish()
            await consumer.value
            throw error
        }
    }

    func tick(_ profiles: [ConnectionProfile]) async {
        for profile in profiles where Self.supports(profile) {
            if Task.isCancelled { return }
            guard snapshots[profile.id]?.busy != true else { continue }
            let store = worker(profile.id)
            do {
                guard let policy = try await store.policy() else { continue }
                try await store.trimCache(hours: policy.cacheHours)
                if snapshots[profile.id]?.policy == nil { await load(profile) }
                if policy.due(after: try await store.lastAttempt()), snapshots[profile.id]?.busy != true {
                    startBackup(profile, policy: policy, manual: false)
                }
            } catch { edit(profile.id) { $0.message = error.localizedDescription; $0.problem = true } }
        }
    }

    func rebuild(_ profile: ConnectionProfile, policy: ArchivePolicy) async {
        await run(profile.id, activity: label("正在读取服务器归档清单…", "Reading archive manifests on the server…")) { store in
            let added = try await store.rebuild(policy, profile: profile, secret: self.credential(profile))
            return added == 0
                ? self.label("没有需要补回的记录。如果在找以前的备份，请核对服务器归档目录。",
                             "There are no entries to recover. If you’re looking for earlier backups, check the server archive folder.")
                : self.label("已从服务器清单补回 \(added) 条图库记录。", "Recovered \(added) gallery entries from the server manifests.")
        }
        await load(profile)
    }
    func preview(_ row: ArchiveRecord, profile: ConnectionProfile, policy: ArchivePolicy) async -> URL? {
        let id = profile.id
        guard snapshots[id]?.canPreview == true else { return nil }
        edit(id) { $0.previewing = row.id; $0.previewNotice = nil }
        thumbnailWork?.task.cancel()
        defer { edit(id) { $0.previewing = nil } }
        // Scan and hash work on the backup actor can be lengthy even before an upload begins.
        let store = previewWorkers[id] ?? makeWorker(id)
        previewWorkers[id] = store
        do {
            let url = try await store.openTemporary(row, policy: policy, profile: profile, secret: credential(profile))
            edit(id) { $0.previewVersion[row.id, default: 0] += 1 }
            return url
        } catch {
            if !Task.isCancelled { edit(id) { $0.previewNotice = (error.localizedDescription, true) } }
            return nil
        }
    }
    func thumbnail(_ row: ArchiveRecord, profile: ConnectionProfile, policy: ArchivePolicy) async -> Data? {
        while let pending = thumbnailWork {
            guard !busy, !Task.isCancelled else { return nil }
            _ = await pending.task.value
            if thumbnailWork?.id == pending.id { thumbnailWork = nil }
        }
        guard !busy, !Task.isCancelled else { return nil }
        let store = worker(profile.id)
        let secret = try? credential(profile)
        let id = UUID()
        let task = Task<Data?, Never>(priority: .utility) {
            try? await store.thumbnail(row, policy: policy, profile: profile, secret: secret) { url in
                try await ArchiveGalleryThumbnail.render(url)
            }
        }
        thumbnailWork = (id, task)
        defer { if thumbnailWork?.id == id { thumbnailWork = nil } }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }
    func refreshPresence(_ row: ArchiveRecord, profile: ConnectionProfile) async {
        let state = await worker(profile.id).presence(row)
        edit(profile.id) { $0.presence[row.id] = state }
    }
    func open(_ row: ArchiveRecord, profile: ConnectionProfile, policy: ArchivePolicy) async {
        guard let url = await preview(row, profile: profile, policy: policy) else { return }
        if row.isWeChatImage {
            NSWorkspace.shared.activateFileViewerSelecting([url])
            edit(profile.id) {
                $0.previewNotice = (self.label("已下载微信原始图片。请用「放回原位」在微信查看。",
                                               "Downloaded the original WeChat image. Use Restore to Original Location to view it in WeChat."), false)
            }
        } else if !NSWorkspace.shared.open(url) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
            edit(profile.id) { $0.previewNotice = (self.label("已下载临时副本并在 Finder 中显示。", "The temporary copy is in Finder."), false) }
        }
    }
    func restore(_ row: ArchiveRecord, profile: ConnectionProfile, policy: ArchivePolicy) async {
        await run(profile.id, retrieving: row.id) { store in
            try await store.restore(row, policy: policy, profile: profile, secret: self.credential(profile))
            return row.source.isSessionSource
                ? self.label("会话原件已放回。", "The original session file has been restored.")
                : self.label("原件已放回。现在可以回到原聊天打开。", "Restored. You can open it from the original chat.")
        }
        await refreshPresence(row, profile: profile)
        await load(profile)
    }
    func recoverRelease(_ row: ArchiveRecord, profile: ConnectionProfile, policy: ArchivePolicy) async {
        await run(profile.id, retrieving: row.id) { store in
            try await store.recoverRelease(row, policy: policy, profile: profile, secret: self.credential(profile))
            return self.label("中断的移出已回退，原件已放回。", "Reversed the interrupted release and restored the original.")
        }
        await refreshPresence(row, profile: profile)
        await load(profile)
    }
    func clearPreview(_ row: ArchiveRecord, profile: ConnectionProfile, policy: ArchivePolicy) async {
        await run(profile.id) { store in
            let cleared = try await store.removeCachedPreview(row, policy: policy, profile: profile)
            return cleared ? self.label("已清除临时预览副本。", "Temporary preview cleared.") : self.label("没有可清除的未修改预览副本。", "No unchanged temporary preview to clear.")
        }
    }
    func release(_ row: ArchiveRecord, profile: ConnectionProfile, policy: ArchivePolicy, serverOnly: Bool = false) async {
        guard !row.source.isSessionSource else { return }
        let isClosed: @Sendable () async -> Bool = { await Self.sourceIsClosed(row.source) }
        guard await isClosed() else {
            edit(profile.id) {
                $0.message = self.label("请先退出 \(row.source.title)，再移出原件。", "Quit \(row.source.title) before releasing the original.")
                $0.problem = true
            }
            return
        }
        if serverOnly {
            await run(profile.id, activity: label("正在回读服务器文件并核验原件…", "Reading back the server copy and checking the original…")) { store in
                _ = try await store.releaseKeepingServerOnly(row, policy: policy, profile: profile, secret: self.credential(profile), canRelease: isClosed)
                return self.label("已移出本机原件，仍可从服务器放回原位。", "Local original removed. You can restore it from the server.")
            }
            await refreshPresence(row, profile: profile)
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = label("验证并移出", "Verify and release")
        panel.message = label("请选择另一块硬盘上的备份目录。验证两份副本后，Harborleaf 才会移出本机文件。",
                              "Choose a backup folder on a separate disk. Harborleaf releases the Mac copy only after verifying both backups.")
        guard panel.runModal() == .OK, let external = panel.url else { return }
        await run(profile.id) { store in
            let estimate = try await store.release(row, policy: policy, profile: profile, secret: self.credential(profile), external: external, canRelease: isClosed)
            return self.label("本机原件已移出，预计释放 \(DisplayFormat.bytes(estimate))。", "Released the local original (estimated \(DisplayFormat.bytes(estimate))).")
        }
        await refreshPresence(row, profile: profile)
        await load(profile)
    }

    func planWeChatMigration(profile: ConnectionProfile, policy: ArchivePolicy) async -> WeChatMigrationPlan? {
        var plan: WeChatMigrationPlan?
        await run(profile.id, activity: label("正在查找微信迁移硬链接…", "Finding WeChat migration links…")) { store in
            let found = try await store.planWeChatMigration(policy: policy, profile: profile)
            guard found.count > 0 else {
                return label("没有找到路径齐全且与归档一致的微信迁移硬链接。保留 \(found.skipped) 组待核验链接。",
                             "No complete WeChat migration link groups matched the archive. \(found.skipped) groups were left in place.")
            }
            plan = found
            return nil
        }
        return plan
    }

    private enum ReleaseBatch {
        case all([ArchiveRecord])
        case wechat(WeChatMigrationPlan)

        var count: Int {
            switch self {
            case .all(let rows): return rows.count
            case .wechat(let plan): return plan.count
            }
        }
    }

    func releaseAll(_ rows: [ArchiveRecord], profile: ConnectionProfile, policy: ArchivePolicy) {
        startRelease(.all(rows), profile: profile, policy: policy)
    }

    func releaseWeChatMigration(_ plan: WeChatMigrationPlan, profile: ConnectionProfile, policy: ArchivePolicy) {
        startRelease(.wechat(plan), profile: profile, policy: policy)
    }

    private func startRelease(_ batch: ReleaseBatch, profile: ConnectionProfile, policy: ArchivePolicy) {
        let id = profile.id
        guard batch.count > 0, let current = snapshots[id], current.canChangeArchive,
              current.policy == policy, releaseTasks[id] == nil else { return }
        let activity = label("正在检查可移出的本机原件…", "Checking local originals…")
        edit(id) { $0.busy = true; $0.releasingOriginals = true; $0.activity = activity }
        releaseTasks[id] = Task {
            await run(id, activity: activity, reserved: true) { store in
                let total = batch.count
                let progress: @Sendable (Int, ArchiveRecord) async -> Void = { index, row in
                    await MainActor.run {
                        guard !Task.isCancelled else { return }
                        self.edit(id) { $0.activity = self.label("正在核验 \(index)/\(total) · \(row.filename)",
                                                                "Verifying \(index)/\(total) · \(row.filename)") }
                    }
                }
                let secret = try credential(profile)
                let report: ArchiveReleaseReport
                switch batch {
                case .all(let rows):
                    report = try await store.releaseOriginals(rows, policy: policy, profile: profile, secret: secret,
                                                             canRelease: { await Self.sourceIsClosed($0) }, progress: progress)
                case .wechat(let plan):
                    report = try await store.releaseWeChatMigration(plan, policy: policy, profile: profile, secret: secret,
                                                                   canRelease: { await Self.sourceIsClosed(.wechat) }, progress: progress)
                }
                edit(id) { snapshot in
                    for entry in report.released where snapshot.presence[entry] != nil { snapshot.presence[entry] = .missing }
                    snapshot.problem = report.failed > 0
                }
                var lines = [label("已移出 \(report.released.count) 项原件 · 跳过 \(report.skipped) 项 · 失败 \(report.failed) 项",
                                   "Removed \(report.released.count) originals · \(report.skipped) skipped · \(report.failed) failed")]
                if report.cancelled { lines.insert(label("已停止批量移出。", "Stopped removing originals."), at: 0) }
                if !report.openSources.isEmpty {
                    let apps = report.openSources.map(\.title).sorted().joined(separator: ", ")
                    lines.append(label("请退出 \(apps) 后重试剩余附件。", "Quit \(apps) before retrying the remaining attachments."))
                }
                return (lines + report.issues).joined(separator: "\n")
            }
            releaseTasks[id] = nil
            edit(id) { $0.releasingOriginals = false }
            // Refresh interrupted transactions even when the batch task was cancelled.
            let refresh = Task { await load(profile) }
            await refresh.value
        }
    }

    func cancelReleaseAll(_ id: UUID) {
        guard let task = releaseTasks[id] else { return }
        task.cancel()
        edit(id) { $0.activity = label("正在停止移出原件…", "Stopping removal of originals…") }
    }

    private static func sourceIsClosed(_ source: ArchiveSource) -> Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: source.bundleID).isEmpty
    }

    private func credential(_ profile: ConnectionProfile) throws -> ConnectionSecret {
        if profile.username.isEmpty { return .init() }
        return try SecretStore().read(profile.id)
    }
    private func worker(_ id: UUID) -> ArchiveLibrary {
        if let value = workers[id] { return value }
        let value = makeWorker(id)
        workers[id] = value
        return value
    }
    private func makeWorker(_ id: UUID) -> ArchiveLibrary {
        ArchiveLibrary(paths: paths, connectionID: id, home: AppResources.archiveHome(),
                       archiveService: try? AppResources.offlineServiceURL())
    }
    private func label(_ zh: String, _ en: String) -> String { HarborleafLanguage.selected.resolved == .english ? en : zh }
    private func edit(_ id: UUID, _ body: (inout Snapshot) -> Void) {
        var current = snapshots[id] ?? Snapshot()
        body(&current); snapshots[id] = current
    }
    private func run(_ id: UUID, retrieving: UUID? = nil, activity: String? = nil, reserved: Bool = false,
                     _ operation: (ArchiveLibrary) async throws -> String?) async {
        guard reserved || snapshots[id]?.canChangeArchive != false else { return }
        edit(id) {
            $0.busy = true; $0.retrieving = retrieving; $0.message = nil; $0.problem = false
            $0.activity = activity ?? label("正在处理归档文件…", "Working on archive files…")
        }
        thumbnailWork?.task.cancel()
        defer {
            edit(id) { $0.busy = false; $0.backingUp = false; $0.retrieving = nil; $0.activity = nil; $0.progress = nil }
            if let profile = queuedBackups.removeValue(forKey: id) { backupNow(profile) }
        }
        do {
            let result = try await operation(worker(id))
            edit(id) { $0.message = result }
        } catch is CancellationError {
            edit(id) { $0.message = label("已停止。已经归档的文件仍可在图库查看。", "Stopped. Completed backups are still in the gallery.") }
        } catch { edit(id) { $0.message = error.localizedDescription; $0.problem = true } }
    }
}

private struct ArchiveUINotice: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

struct AttachmentArchivePanel: View {
    @Environment(\.harborleafLocalizer) private var L
    @ObservedObject var controller: ArchiveController
    let profile: ConnectionProfile
    @State private var draft = ArchivePolicy()
    @State private var settings = false
    @State private var gallery = false
    @State private var releaseRequest: ReleaseRequest?

    private enum ReleaseRequest {
        case all(ArchivePolicy, [ArchiveRecord])
        case wechat(ArchivePolicy, WeChatMigrationPlan)
    }

    private var view: ArchiveController.Snapshot { controller.snapshots[profile.id] ?? .init() }
    private func text(_ zh: String, _ en: String) -> String { L.language == .english ? en : zh }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(text("附件归档", "Attachment Archive"), systemImage: "archivebox").font(.headline)
                Spacer()
                Button(view.policy == nil ? text("设置归档…", "Set Up Archive…") : text("归档设置…", "Archive Settings…")) {
                    draft = view.policy ?? ArchivePolicy()
                    settings = true
                }.disabled(!view.canChangeArchive)
            }
            if let policy = view.policy {
                Text(policy.scheduled ? text("定时备份已开启 · 仅在 Harborleaf 运行时执行。", "Scheduled backups on · Harborleaf must be running.") :
                        text("定时备份已关闭。你仍可运行手动备份和恢复。", "Scheduled backups off. Manual backup and recovery are available."))
                    .font(.callout).foregroundStyle(.secondary)
                if let date = view.lastAttempt {
                    Text(text("最近尝试：", "Last attempt: ") + date.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if view.busy {
                    if case .fileBytes(_, _, _, _, let done, let size) = view.progress, size > 0 {
                        ProgressView(value: Double(done), total: Double(size))
                            .progressViewStyle(.linear)
                            .accessibilityLabel(text("当前文件进度", "Current file progress"))
                    }
                    HStack(alignment: .top, spacing: 8) {
                        if case .fileBytes = view.progress { EmptyView() } else { ProgressView().controlSize(.small) }
                        Text(progressDescription).font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if view.backupQueued {
                    Text(text("已排队：当前归档操作结束后会开始手动备份。", "Queued: backup will start after the current archive operation."))
                        .font(.caption).foregroundStyle(.secondary)
                }
                let bytes = DisplayFormat.bytes(view.archivedBytes)
                Text(text("图库已有 \(view.rows.count) 条归档记录 · 文件合计 \(bytes)", "\(view.rows.count) archive records · \(bytes) total file size"))
                    .font(.caption).foregroundStyle(.secondary)
                ViewThatFits(in: .horizontal) {
                    HStack { galleryActions(policy) }
                    VStack(alignment: .leading) { galleryActions(policy) }
                }
                ViewThatFits(in: .horizontal) {
                    HStack { archiveActions(policy) }
                    VStack(alignment: .leading) { archiveActions(policy) }
                }
                Text(text("每个备份在服务器上都有一条清单，记下文件名、原路径、体积和校验值。换机或重装后，点「补回图库记录」可从清单恢复本机列表，再按需预览文件。",
                          "Each backup has a server manifest with its name, original path, size, and checksum. After switching computers or reinstalling, use Recover Gallery Entries to restore the local list and preview files on demand."))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                ForEach(view.interrupted) { row in
                    HStack {
                        Label(text("移出中断：", "Interrupted release: ") + row.filename, systemImage: "exclamationmark.triangle")
                            .font(.callout).foregroundStyle(.orange)
                        Spacer()
                        Button(text("放回原件", "Restore Original")) {
                            Task { await controller.recoverRelease(row, profile: profile, policy: policy) }
                        }.disabled(!view.canChangeArchive)
                    }
                }
                if let listing = view.listing {
                    let estimate = listing.candidates.reduce(Int64.zero) { $0 + $1.estimatedRelease }
                    Text(text("\(listing.candidates.count) 项符合规则，预计最多可释放 \(DisplayFormat.bytes(estimate))。",
                              "\(listing.candidates.count) items match. Estimated releasable: \(DisplayFormat.bytes(estimate))."))
                        .font(.callout)
                    ForEach(listing.issues, id: \.self) { Text($0).foregroundStyle(.orange).font(.caption) }
                    ForEach(listing.candidates.prefix(10)) { item in
                        Text("\(item.source.title) · \(item.session?.title ?? item.filename) · \(DisplayFormat.bytes(item.bytes))")
                            .lineLimit(1).font(.caption).foregroundStyle(.secondary)
                    }
                }
            } else {
                Text(text("将微信、WhatsApp 附件和 Codex、Claude Code 会话备份到此连接，需要时可以搜索和恢复。",
                          "Archive WeChat and WhatsApp attachments and Codex and Claude Code sessions to this connection for search and recovery."))
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let message = view.message {
                Text(message).font(.callout).foregroundStyle(view.problem ? .orange : .secondary).textSelection(.enabled)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.field, in: RoundedRectangle(cornerRadius: Theme.cardRadius))
        .task(id: profile) { await controller.load(profile) }
        .sheet(isPresented: $settings) { configuration }
        .sheet(isPresented: $gallery) {
            if let policy = view.policy {
                ArchiveGallery(controller: controller, profile: profile, policy: policy)
            }
        }
        .alert(releaseTitle, isPresented: Binding(
            get: { releaseRequest != nil }, set: { if !$0 { releaseRequest = nil } }
        ), presenting: releaseRequest) { request in
            Button(text("核验并移出", "Verify and Remove"), role: .destructive) {
                switch request {
                case .all(let policy, let rows): controller.releaseAll(rows, profile: profile, policy: policy)
                case .wechat(let policy, let plan): controller.releaseWeChatMigration(plan, profile: profile, policy: policy)
                }
            }
            Button(text("取消", "Cancel"), role: .cancel) {}
        } message: { request in
            Text(releaseDetails(request))
        }
    }

    private var releaseTitle: String {
        if case .wechat = releaseRequest {
            return text("移出微信迁移硬链接？", "Remove WeChat migration links?")
        }
        return text("移出所有本机原件？", "Remove all local originals?")
    }

    private func releaseDetails(_ request: ReleaseRequest) -> String {
        switch request {
        case .all(_, let rows):
            let summary = text("将检查「\(profile.name)」的 \(rows.count) 条已归档聊天附件记录。逐项核验服务器备份和清单后，才会移出原件。移出后原聊天暂时无法直接打开这些附件，可从归档图库放回原位。",
                               "Harborleaf will check \(rows.count) archived attachment records in \(profile.name). It verifies each server copy and manifest before removing the original. Restore removed attachments from the archive gallery to open them in the original chat.")
            guard rows.contains(where: \.hasWeChatMigration) else { return summary }
            return summary + "\n\n" + text("清单中记录的旧版微信硬链接也会一并移出。", "Recorded links in the legacy WeChat folder will also be removed.")
        case .wechat(_, let plan):
            let size = DisplayFormat.bytes(plan.estimatedBytes)
            return text("找到 \(plan.count) 组路径齐全的已归档附件，预计最多可释放 \(size)。请先退出微信。核验通过后，会同时移出新版原路径和旧版 MessageTemp 中的链接，还可从图库放回两处。另有 \(plan.skipped) 组会保留。",
                        "Found \(plan.count) complete archived link groups, with up to \(size) of space to reclaim. Quit WeChat first. Harborleaf verifies each backup before removing its current path and legacy MessageTemp links. Restore both locations from the gallery. \(plan.skipped) other groups will be left in place.")
        }
    }

    private var progressDescription: String {
        switch view.progress {
        case .scanning(let source, let checked):
            return text("正在扫描 \(source.title) · 已检查 \(checked) 项", "Scanning \(source.title) · \(checked) entries checked")
        case .readingSessions(let source, let files):
            return text("正在读取 \(source.title) 的 \(files) 个候选文件", "Reading \(files) candidate files from \(source.title)")
        case .indexing(let count):
            return text("找到 \(count) 项候选，正在检查哪些需要备份", "Found \(count) candidates; checking which need backup")
        case .preparing:
            return text("正在连接服务器并检查归档目录", "Connecting and checking the archive folder")
        case .copying(let index, let total, let name, let bytes):
            return text("正在读取 \(index)/\(total) · \(name)（\(DisplayFormat.bytes(bytes))）",
                        "Reading \(index)/\(total) · \(name) (\(DisplayFormat.bytes(bytes)))")
        case .sending(let index, let total, let name, let bytes):
            return text("正在上传或核验 \(index)/\(total) · \(name)（\(DisplayFormat.bytes(bytes))）",
                        "Uploading or verifying \(index)/\(total) · \(name) (\(DisplayFormat.bytes(bytes)))")
        case .fileBytes(let index, let total, let name, let phase, let done, let size):
            let verb: String
            switch phase {
            case .upload: verb = text("上传", "Uploading")
            case .verify: verb = text("核验服务器副本", "Verifying server copy")
            case .verifyStaged: verb = text("核验上传内容", "Verifying upload")
            case .verifyFinal: verb = text("核验最终副本", "Verifying final copy")
            }
            let percent = Int(100 * Double(done) / Double(max(1, size)))
            return "\(verb) · \(index)/\(total) · \(name) · \(DisplayFormat.bytes(done)) / \(DisplayFormat.bytes(size))（\(percent)%）"
        default: return view.activity ?? text("正在处理归档文件…", "Working on archive files…")
        }
    }

    @ViewBuilder
    private func galleryActions(_ policy: ArchivePolicy) -> some View {
        Button { gallery = true } label: { Label(text("打开归档图库", "Open Archive Gallery"), systemImage: "square.grid.2x2") }
        Button(text("移出所有本机原件…", "Remove All Local Originals…")) {
            releaseRequest = .all(policy, view.rows.filter { !$0.source.isSessionSource })
        }.disabled(!view.canChangeArchive || !view.hasAttachmentRecords)
        if view.hasWeChatRecords {
            Button(text("移出微信迁移硬链接…", "Remove WeChat Migration Links…")) {
                Task {
                    if let plan = await controller.planWeChatMigration(profile: profile, policy: policy) {
                        releaseRequest = .wechat(policy, plan)
                    }
                }
            }.disabled(!view.canChangeArchive)
        }
        if view.releasingOriginals {
            Button(text("停止移出", "Stop Removing")) { controller.cancelReleaseAll(profile.id) }
        }
    }

    @ViewBuilder
    private func archiveActions(_ policy: ArchivePolicy) -> some View {
        Button(text("预览候选", "Preview Candidates")) { Task { await controller.inspect(profile) } }
            .disabled(!view.canChangeArchive)
            .help(text("列出这台 Mac 上符合归档规则的文件。", "List files on this Mac that match your archive rules."))
        Button(text("立即备份", "Back Up Now")) { controller.backupNow(profile) }.disabled(view.manualBackup || view.backupQueued)
        if view.manualBackup || view.backupQueued {
            Button(text("取消备份", "Cancel Backup")) { controller.cancelBackup(profile.id) }
        }
        Button(text("补回图库记录", "Recover Gallery Entries")) { Task { await controller.rebuild(profile, policy: policy) } }
            .disabled(!view.canChangeArchive)
    }

    private var configuration: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(text("设置附件归档", "Set Up Attachment Archive")).font(.title2)
            Form {
                TextField(text("远端归档目录", "Remote Archive Folder"), text: $draft.directory)
                ForEach(ArchiveSource.allCases) { source in
                    Toggle(source.title, isOn: Binding(get: { draft.sources.contains(source) }, set: {
                        if $0 {
                            draft.sources.insert(source)
                            if source.isSessionSource, draft.media.isDisjoint(with: [.session, .resource]) {
                                draft.media.formUnion([.session, .resource])
                            }
                        } else { draft.sources.remove(source) }
                    }))
                }
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), alignment: .leading)]) {
                    ForEach(ArchiveMedia.allCases) { kind in
                        Toggle(kind.title(L), isOn: Binding(get: { draft.media.contains(kind) }, set: {
                            if $0 { draft.media.insert(kind) } else { draft.media.remove(kind) }
                        }))
                    }
                }
                Stepper(text("至少 \(draft.minimumDays) 天前修改", "Modified at least \(draft.minimumDays) days ago"), value: $draft.minimumDays, in: 1...3650)
                Stepper(text("最小 \(draft.minimumMiB) MiB", "Minimum \(draft.minimumMiB) MiB"), value: $draft.minimumMiB, in: 0...102_400)
                Toggle(text("定时增量备份", "Scheduled Incremental Backup"), isOn: $draft.scheduled)
                if draft.scheduled {
                    Stepper(text("每 \(draft.intervalHours) 小时", "Every \(draft.intervalHours) hours"), value: $draft.intervalHours, in: 1...720)
                }
                Stepper(text("临时副本保留 \(draft.cacheHours) 小时", "Keep temporary copies for \(draft.cacheHours) hours"), value: $draft.cacheHours, in: 1...720)
            }
            if let scheme = profile.serverURL?.scheme?.lowercased(),
               scheme == "http" || (scheme == "ftp" && !profile.ftpTLS) {
                Label(text("此连接使用 \(scheme.uppercased())。请只在信任的私有网络中使用。",
                           "This connection uses \(scheme.uppercased()). Use it only on a private network you trust."),
                      systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
            Text(text("原件将按原始字节存到服务器。请选择私有目录。",
                      "The server stores the original bytes. Choose a private folder."))
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button(text("取消", "Cancel")) { settings = false }.keyboardShortcut(.cancelAction)
                Button(text("保存", "Save")) {
                    let update = draft
                    settings = false
                    Task { await controller.save(update, profile: profile) }
                }.keyboardShortcut(.defaultAction)
                    .disabled(draft.sources.isEmpty || draft.media.isEmpty || draft.directory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(22).frame(width: 495)
    }

}
