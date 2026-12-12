import AppKit
import HarborleafCore
import SwiftUI

@MainActor
final class ArchiveController: ObservableObject {
    struct Snapshot {
        var policy: ArchivePolicy?
        var otherWeChatTarget: String?
        var unreadableRecords = 0
        var bindingError: String?
        var weChatBlocked: Bool { otherWeChatTarget != nil || bindingError != nil }
        var activeSources: Set<ArchiveSource> {
            var sources = policy?.sources ?? []
            if weChatBlocked { sources.remove(.wechat) }
            return sources
        }
        private(set) var rows: [ArchiveRecord] = []
        private(set) var rowsRevision = 0
        private(set) var archivedBytes: Int64 = 0
        private var attachmentSources: Set<ArchiveSource> = []
        var hasAttachmentRecords: Bool { !attachmentSources.isDisjoint(with: activeSources) }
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
        var canChangeArchive: Bool { !busy && !releasingOriginals && previewing == nil }
        mutating func replaceRows(_ rows: [ArchiveRecord]) {
            guard self.rows != rows else { return }
            self.rows = rows
            rowIDs = Set(rows.map(\.id))
            presence = presence.filter { rowIDs.contains($0.key) }
            previewVersion = previewVersion.filter { rowIDs.contains($0.key) }
            archivedBytes = rows.reduce(0) { total, row in total + min(row.bytes, Int64.max - total) }
            attachmentSources = Set(rows.lazy.map(\.source).filter { !$0.isSessionSource })
            rowsRevision += 1
        }

        mutating func addCommitted(_ row: ArchiveRecord) {
            guard rowIDs.insert(row.id).inserted else { return }
            rows.insert(row, at: 0)
            archivedBytes += min(row.bytes, Int64.max - archivedBytes)
            if !row.source.isSessionSource { attachmentSources.insert(row.source) }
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
    private var lastTrim: [UUID: Date] = [:]
    private var loadedProfiles: [UUID: ConnectionProfile] = [:]
    private var loadID: [UUID: UUID] = [:]
    private var changingProfiles = Set<UUID>()

    func beginProfileChange(_ id: UUID) -> Bool {
        guard snapshots[id]?.canChangeArchive != false, queuedBackups[id] == nil else { return false }
        return changingProfiles.insert(id).inserted
    }
    func endProfileChange(_ id: UUID, removed: Bool = false) {
        changingProfiles.remove(id)
        loadedProfiles[id] = nil
        loadID[id] = nil
        if removed {
            lastTrim[id] = nil
            snapshots[id] = nil
            workers[id] = nil
            previewWorkers[id] = nil
        }
    }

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

    private func refreshBinding(_ id: UUID, store: ArchiveLibrary) async {
        var target: String?
        var problem: String?
        do { target = try await store.otherWeChatTarget() }
        catch { problem = error.localizedDescription }
        guard !Task.isCancelled, !changingProfiles.contains(id),
              snapshots[id]?.otherWeChatTarget != target || snapshots[id]?.bindingError != problem else { return }
        edit(id) { $0.otherWeChatTarget = target; $0.bindingError = problem }
    }

    func load(_ profile: ConnectionProfile) async {
        let id = profile.id
        guard Self.supports(profile), snapshots[id]?.busy != true, !changingProfiles.contains(id) else { return }
        let request = UUID()
        loadID[id] = request
        do {
            let store = worker(id)
            await refreshBinding(id, store: store)
            if let policy = try await store.policy() {
                let rows = try await store.records(policy: policy, profile: profile)
                let unreadable = await store.unreadableRecords
                let interrupted = try await store.interruptedReleases(policy: policy, profile: profile)
                let attempt = try await store.lastAttempt(policy: policy, profile: profile)
                guard loadID[id] == request, snapshots[id]?.busy != true, !Task.isCancelled else { return }
                loadedProfiles[id] = profile
                edit(id) {
                    if $0.policy != policy { $0.listing = nil }
                    $0.policy = policy; $0.replaceRows(rows); $0.interrupted = interrupted
                    $0.lastAttempt = attempt
                    $0.unreadableRecords = unreadable
                }
            }
        } catch is DecodingError {
            guard loadID[id] == request, !Task.isCancelled else { return }
            edit(id) {
                $0.message = label("本机归档设置或记录无法读取。请检查归档设置，重新保存时会保留损坏的设置文件。",
                                   "Cannot read the local archive settings or records. Check Archive Settings. Saving again keeps a copy of damaged settings.")
                $0.problem = true
            }
        } catch {
            guard loadID[id] == request, !Task.isCancelled else { return }
            edit(id) { $0.message = error.localizedDescription; $0.problem = true }
        }
    }

    func save(_ proposed: ArchivePolicy, profile: ConnectionProfile) async {
        var policy = proposed
        policy.connectionID = profile.id
        if policy.sources.isEmpty { policy.scheduled = false }
        await run(profile.id) { store in
            _ = try ArchiveRemoteLocation(profile: profile, directory: policy.directory)
            try await store.save(policy)
            self.edit(profile.id) { snapshot in
                if snapshot.policy?.directory != policy.directory {
                    snapshot.replaceRows([])
                    snapshot.interrupted = []
                    snapshot.lastAttempt = nil
                }
                snapshot.policy = policy
                snapshot.listing = nil
            }
            return nil
        }
        let ok = snapshots[profile.id]?.problem == false
        await load(profile)
        if ok, policy.scheduled { await tick([profile]) }
    }

    func inspect(_ profile: ConnectionProfile) async {
        guard let snapshot = snapshots[profile.id], var policy = snapshot.policy else { return }
        policy.sources = snapshot.activeSources
        guard !policy.sources.isEmpty else { return }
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
        guard backupTasks[id] == nil, let current = snapshots[id], !current.busy, !changingProfiles.contains(id),
              !current.activeSources.isEmpty, current.policy == policy else { return }
        var effective = policy
        effective.sources = current.activeSources
        edit(id) {
            $0.policy = policy; $0.manualBackup = manual; $0.backupQueued = false; $0.busy = true; $0.backingUp = true
            $0.activity = label("正在准备备份…", "Getting ready to back up…")
        }
        backupTasks[id] = Task {
            await run(id, activity: label("正在准备备份…", "Getting ready to back up…"), reserved: true) { store in
                try Task.checkCancellation()
                let secret = try self.credential(profile)
                let report = try await self.withProgress(id) { progress in
                    try await store.backup(effective, profile: profile, secret: secret, progress: progress)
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
            // A cancelled upload must still refresh the last attempt and committed files.
            await Task { await self.load(profile) }.value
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
            guard snapshots[profile.id]?.busy != true, !changingProfiles.contains(profile.id) else { continue }
            let store = worker(profile.id)
            do {
                guard let policy = try await store.policy() else { continue }
                if Date().timeIntervalSince(lastTrim[profile.id] ?? .distantPast) >= 900 {
                    do {
                        try await store.trimCache(hours: policy.cacheHours)
                        lastTrim[profile.id] = Date()
                    } catch {
                        edit(profile.id) { $0.message = error.localizedDescription; $0.problem = true }
                    }
                }
                guard policy.scheduled, !policy.sources.isEmpty else { continue }
                // Avoid resolving OpenSSH configuration and walking all records every minute.
                if loadedProfiles[profile.id] != profile || snapshots[profile.id]?.policy != policy {
                    await load(profile)
                } else if policy.sources.contains(.wechat), policy.due(after: snapshots[profile.id]?.lastAttempt) {
                    await refreshBinding(profile.id, store: store)
                }
                guard loadedProfiles[profile.id] == profile, policy.due(after: snapshots[profile.id]?.lastAttempt),
                      !Task.isCancelled else { continue }
                startBackup(profile, policy: policy, manual: false)
            } catch { edit(profile.id) { $0.message = error.localizedDescription; $0.problem = true } }
        }
    }

    func rebuild(_ profile: ConnectionProfile, policy: ArchivePolicy) async {
        await run(profile.id, activity: label("正在读取服务器归档清单…", "Reading archive manifests on the server…")) { store in
            let report = try await store.recoverGallery(policy, profile: profile, secret: self.credential(profile))
            let added = report.added
            if report.skipped > 0 {
                throw ArchiveUINotice(message: self.label(
                    "补回 \(added) 项，跳过 \(report.skipped) 条无法核验的清单。请核对连接地址、账号和归档目录。",
                    "Recovered \(added) items. Skipped \(report.skipped) unverifiable manifests. Check the endpoint, account and archive folder."))
            }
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
        guard !Task.isCancelled else { return }
        edit(profile.id) { $0.presence[row.id] = state }
    }
    func missingOriginals(_ rows: [ArchiveRecord], profile: ConnectionProfile) async throws -> [ArchiveRecord] {
        let store = previewWorkers[profile.id] ?? makeWorker(profile.id)
        previewWorkers[profile.id] = store
        return try await store.missingOriginals(rows)
    }
    func reveal(_ row: ArchiveRecord, profile: ConnectionProfile, policy: ArchivePolicy) async {
        guard let url = await preview(row, profile: profile, policy: policy) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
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
            if row.hasWeChatMigration {
                return self.label("已放回微信附件，并重建旧版 MessageTemp 中的硬链接。",
                                  "Restored the WeChat attachment and recreated its legacy MessageTemp links.")
            }
            return row.source.isSessionSource
                ? self.label("会话原件已放回。", "The original session file has been restored.")
                : self.label("已放回原路径。请回到原聊天检查附件。", "Restored to its original path. Check the attachment in the original chat.")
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

    func releaseAll(_ rows: [ArchiveRecord], profile: ConnectionProfile, policy: ArchivePolicy) {
        let id = profile.id
        guard !rows.isEmpty, let current = snapshots[id], current.canChangeArchive,
              current.policy == policy, releaseTasks[id] == nil else { return }
        let activity = label("正在检查可移出的本机原件…", "Checking local originals…")
        edit(id) { $0.busy = true; $0.releasingOriginals = true; $0.activity = activity }
        releaseTasks[id] = Task {
            await run(id, activity: activity, reserved: true) { store in
                let total = rows.count
                let progress: @Sendable (Int, ArchiveRecord) async -> Void = { index, row in
                    await MainActor.run {
                        guard !Task.isCancelled else { return }
                        self.edit(id) { $0.activity = self.label("正在核验 \(index)/\(total) · \(row.filename)",
                                                                "Verifying \(index)/\(total) · \(row.filename)") }
                    }
                }
                let secret = try credential(profile)
                let report = try await store.releaseOriginals(rows, policy: policy, profile: profile, secret: secret,
                                                              canRelease: { await Self.sourceIsClosed($0) }, progress: progress)
                edit(id) { snapshot in
                    for entry in report.released where snapshot.presence[entry] != nil { snapshot.presence[entry] = .missing }
                    snapshot.problem = report.failed > 0
                }
                var lines = [label("已移出 \(report.released.count) 项原件 · 跳过 \(report.skipped) 项 · 失败 \(report.failed) 项",
                                   "Removed \(report.released.count) originals · \(report.skipped) skipped · \(report.failed) failed")]
                if report.cancelled { lines.insert(label("已停止批量移出。", "Stopped removing originals."), at: 0) }
                if !report.released.isEmpty {
                    let size = DisplayFormat.bytes(report.estimatedReleasedBytes)
                    lines.append(label("预计已释放 \(size)。", "Estimated space reclaimed: \(size)."))
                }
                if report.releasedWeChatMigrations > 0 {
                    let count = report.releasedWeChatMigrations
                    lines.append(label("其中 \(count) 项微信附件已一并移出旧版硬链接。", "Removed the legacy hard links for \(count) of those WeChat attachments."))
                }
                if report.skippedWeChatLinks > 0 {
                    let count = report.skippedWeChatLinks
                    lines.append(label("保留了 \(count) 项找不齐硬链接路径的微信附件。", "Kept \(count) WeChat attachments whose hard-link paths could not all be found."))
                }
                if !report.openSources.isEmpty {
                    let apps = report.openSources.map(\.title).sorted().joined(separator: ", ")
                    lines.append(label("请退出 \(apps) 后重试剩余附件。", "Quit \(apps) before retrying the remaining attachments."))
                }
                return (lines + report.issues).joined(separator: "\n")
            }
            // Refresh the new manifests and interrupted transactions before enabling gallery actions.
            let refresh = Task { await load(profile) }
            await refresh.value
            releaseTasks[id] = nil
            edit(id) { $0.releasingOriginals = false }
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
        guard reserved || (snapshots[id]?.canChangeArchive != false && !changingProfiles.contains(id)) else { return }
        loadID[id] = nil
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
    private enum GalleryMode: Identifiable {
        case all, wechat
        var id: Self { self }
    }
    @State private var gallery: GalleryMode?
    @State private var releaseRequest: ReleaseRequest?

    private struct ReleaseRequest {
        let policy: ArchivePolicy
        let rows: [ArchiveRecord]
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
                if let problem = view.bindingError {
                    Label(problem, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
                } else if policy.sources.contains(.wechat), let other = view.otherWeChatTarget {
                    Label(text("微信也在「\(other)」启用。已暂停微信备份和移出微信原件，请只在一个连接保留微信。其他来源不受影响。",
                               "WeChat is also enabled in “\(other)”. WeChat backup and removal are paused. Keep it enabled on one connection only. Other sources are unaffected."),
                          systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
                } else if policy.sources.isEmpty {
                    Text(text("未选择备份来源。历史归档仍可查看和放回。", "No backup sources selected. Earlier archives can still be viewed and restored."))
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    Text(policy.scheduled ? text("定时备份已开启 · 仅在 Harborleaf 运行时执行。", "Scheduled backups on · Harborleaf must be running.") :
                         text("定时备份已关闭。你仍可运行手动备份和恢复。", "Scheduled backups off. Manual backup and recovery are available."))
                        .font(.callout).foregroundStyle(.secondary)
                }
                if view.unreadableRecords > 0 {
                    Text(text("有 \(view.unreadableRecords) 条本机清单无法读取。请点「补回图库记录」从服务器修复。",
                              "\(view.unreadableRecords) unreadable local records. Use Recover Gallery Entries to repair them."))
                        .font(.caption).foregroundStyle(.orange)
                }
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
                Text(text("其他电脑也备份到这里？点「补回图库记录」读取它们的清单。相同路径和内容只显示一次，内容不同的版本分别保留。",
                          "Use Recover Gallery Entries to find backups from other computers. Identical chat files at the same paths appear once. Different versions stay separate."))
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
        .sheet(item: $gallery) { mode in
            if let policy = view.policy {
                ArchiveGallery(controller: controller, profile: profile, policy: policy, findWeChat: mode == .wechat)
            }
        }
        .alert(text("移出所有本机原件？", "Remove all local originals?"), isPresented: Binding(
            get: { releaseRequest != nil }, set: { if !$0 { releaseRequest = nil } }
        ), presenting: releaseRequest) { request in
            Button(text("核验并移出", "Verify and Remove"), role: .destructive) {
                controller.releaseAll(request.rows, profile: profile, policy: request.policy)
            }
            Button(text("取消", "Cancel"), role: .cancel) {}
        } message: { request in
            Text(releaseDetails(request.rows))
        }
    }

    private func releaseDetails(_ rows: [ArchiveRecord]) -> String {
        let summary = text("请先退出聊天应用。将检查「\(profile.name)」的 \(rows.count) 条聊天附件记录，逐项核验服务器文件和清单后移出原件。移出后服务器可能是唯一副本，丢失将无法恢复。需要时可从图库放回原位。",
                           "Quit the chat apps first. Harborleaf checks \(rows.count) chat records in “\(profile.name)” and verifies each server copy and manifest before removal. The server may hold the only remaining copy. If lost, the file cannot be recovered. Restore files from the gallery.")
        guard rows.contains(where: { $0.source == .wechat }) else { return summary }
        return summary + "\n\n" + text("路径齐全的微信迁移硬链接会随原件一起移出。放回原位时会重建旧版 MessageTemp 中的硬链接。找不齐全部链接的附件会留在本机。",
                                      "Complete sets of WeChat migration links will be removed with their originals. Restoring the attachment recreates its legacy MessageTemp links. Attachments with unaccounted links stay on this Mac.")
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
        Button { gallery = .all } label: { Label(text("打开归档图库", "Open Archive Gallery"), systemImage: "square.grid.2x2") }
        Button(text("找微信附件", "Find WeChat Files")) { gallery = .wechat }
            .accessibilityIdentifier("archive.findWeChat")
            #if DEBUG
            .background(ArchiveGallerySmoke.ShortcutMarker())
            #endif
        if !view.activeSources.isDisjoint(with: [.wechat, .whatsapp]) {
            Button(text("移出所有本机原件…", "Remove All Local Originals…")) {
                let sources = view.activeSources
                releaseRequest = ReleaseRequest(policy: policy, rows: view.rows.filter { !$0.source.isSessionSource && sources.contains($0.source) })
            }.disabled(!view.canChangeArchive || !view.hasAttachmentRecords)
        }
        if view.releasingOriginals {
            Button(text("停止移出", "Stop Removing")) { controller.cancelReleaseAll(profile.id) }
        }
    }

    @ViewBuilder
    private func archiveActions(_ policy: ArchivePolicy) -> some View {
        if !view.activeSources.isEmpty {
            Button(text("预览候选", "Preview Candidates")) { Task { await controller.inspect(profile) } }
                .disabled(!view.canChangeArchive)
                .help(text("列出这台 Mac 上符合归档规则的文件。", "List files on this Mac that match your archive rules."))
            Button(text("立即备份", "Back Up Now")) { controller.backupNow(profile) }.disabled(view.manualBackup || view.backupQueued)
            if view.manualBackup || view.backupQueued {
                Button(text("取消备份", "Cancel Backup")) { controller.cancelBackup(profile.id) }
            }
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
                    Toggle(source == .wechat ? text("微信", "WeChat") : source.title, isOn: Binding(get: { draft.sources.contains(source) }, set: {
                        if $0 {
                            draft.sources.insert(source)
                            if source.isSessionSource, draft.media.isDisjoint(with: [.session, .resource]) {
                                draft.media.formUnion([.session, .resource])
                            }
                        } else { draft.sources.remove(source) }
                    })).disabled(source == .wechat && view.weChatBlocked && !draft.sources.contains(.wechat))
                    if source == .wechat, let error = view.bindingError {
                        Label(error, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if source == .wechat, let other = view.otherWeChatTarget {
                        Label(text("微信已在「\(other)」设置备份。每台 Mac 只能选一个目标。换盘前，请先在原连接取消勾选微信并保存。",
                                   "WeChat is assigned to “\(other)”. Only one destination is allowed on this Mac. Deselect WeChat there and save before switching."),
                              systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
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
                HStack {
                    Button(text("含小文件 · 满 1 天", "Include small files · 1 day")) { draft.minimumDays = 1; draft.minimumMiB = 0 }
                    Button(text("恢复默认范围", "Default range")) { draft.minimumDays = 90; draft.minimumMiB = 1 }
                }.controlSize(.small)
                Toggle(text("定时增量备份", "Scheduled Incremental Backup"), isOn: $draft.scheduled)
                    .disabled(draft.sources.isEmpty)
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
            Text(draft.sources.isEmpty && view.policy != nil
                 ? text("保存后会停止此连接的备份，保留历史归档。", "Saving stops backups on this connection and keeps all earlier archives.")
                 : text("原件将按原始字节存到服务器。请选择私有目录。微信只能备份到一个连接。",
                        "Use a private server folder for original files. WeChat can back up to one connection only."))
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button(text("取消", "Cancel")) { settings = false }.keyboardShortcut(.cancelAction)
                Button(text("保存", "Save")) {
                    let update = draft
                    settings = false
                    Task { await controller.save(update, profile: profile) }
                }.keyboardShortcut(.defaultAction)
                    .disabled((draft.sources.isEmpty && view.policy == nil) || draft.media.isEmpty ||
                              (draft.sources.contains(.wechat) && view.weChatBlocked) ||
                              draft.directory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(22).frame(width: 495)
    }

}
