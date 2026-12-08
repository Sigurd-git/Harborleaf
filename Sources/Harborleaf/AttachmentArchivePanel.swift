import AppKit
import HarborleafCore
import SwiftUI

@MainActor
final class ArchiveController: ObservableObject {
    struct Snapshot {
        var policy: ArchivePolicy?
        var rows: [ArchiveRecord] = []
        var listing: ArchiveListing?
        var lastAttempt: Date?
        var message: String?
        var problem = false
        var busy = false
        var presence: [UUID: ArchivePresence] = [:]
        var interrupted: [ArchiveRecord] = []
    }
    @Published private(set) var snapshots: [UUID: Snapshot] = [:]
    var busy: Bool { snapshots.values.contains(where: \.busy) }
    private let paths: AppPaths
    private var workers: [UUID: ArchiveLibrary] = [:]

    init(paths: AppPaths) { self.paths = paths }
    static func supports(_ profile: ConnectionProfile) -> Bool {
        profile.kind == .webdav && !profile.readOnly &&
        (try? ArchiveRemoteLocation(profile: profile, directory: "Harborleaf-Archive")) != nil
    }

    func load(_ profile: ConnectionProfile) async {
        let id = profile.id
        guard Self.supports(profile), snapshots[id]?.busy != true else { return }
        do {
            let store = worker(id)
            if let policy = try await store.policy() {
                let rows = try await selectedRecords(store, profile, policy)
                var status: [UUID: ArchivePresence] = [:]
                for row in rows.prefix(300) { status[row.id] = await store.presence(row) }
                let interrupted = try await store.interruptedReleases(policy: policy, profile: profile)
                edit(id) { $0.policy = policy; $0.rows = rows; $0.presence = status; $0.interrupted = interrupted }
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
        await run(profile.id) { store in
            let listing = try await store.scan(policy)
            self.edit(profile.id) { $0.listing = listing }
            return nil
        }
    }

    func backup(_ profile: ConnectionProfile, policy: ArchivePolicy) async {
        await run(profile.id) { store in
            let report = try await store.backup(policy, profile: profile, secret: self.credential(profile))
            let summary = self.label("新归档 \(report.uploaded) 项 · 跳过未变化 \(report.unchanged) 项",
                                     "\(report.uploaded) newly archived · \(report.unchanged) unchanged")
            if !report.issues.isEmpty { throw ArchiveUINotice(message: summary + "\n" + report.issues.prefix(5).joined(separator: "\n")) }
            return summary
        }
        await load(profile)
    }

    func tick(_ profiles: [ConnectionProfile]) async {
        for profile in profiles where Self.supports(profile) {
            if Task.isCancelled { return }
            guard snapshots[profile.id]?.busy != true else { continue }
            let store = worker(profile.id)
            do {
                guard let policy = try await store.policy() else { continue }
                try await store.trimCache(hours: policy.cacheHours)
                if policy.due(after: try await store.lastAttempt()) { await backup(profile, policy: policy) }
            } catch { edit(profile.id) { $0.message = error.localizedDescription; $0.problem = true } }
        }
    }

    func rebuild(_ profile: ConnectionProfile, policy: ArchivePolicy) async {
        await run(profile.id) { store in
            let added = try await store.rebuild(policy, profile: profile, secret: self.credential(profile))
            return self.label("从云端找回了 \(added) 条记录。", "Recovered \(added) records from WebDAV.")
        }
        await load(profile)
    }
    func open(_ row: ArchiveRecord, profile: ConnectionProfile, policy: ArchivePolicy) async {
        await run(profile.id) { store in
            let url = try await store.openTemporary(row, policy: policy, profile: profile, secret: self.credential(profile))
            if row.filename.hasSuffix(".dat") {
                NSWorkspace.shared.activateFileViewerSelecting([url])
                return self.label("已下载微信原始图片。请用「放回原位」在微信查看。",
                                  "Downloaded the original WeChat image. Use Restore to Chat to view it in WeChat.")
            }
            NSWorkspace.shared.open(url)
            return self.label("已下载临时副本。", "Downloaded a temporary copy.")
        }
    }
    func restore(_ row: ArchiveRecord, profile: ConnectionProfile, policy: ArchivePolicy) async {
        await run(profile.id) { store in
            try await store.restore(row, policy: policy, profile: profile, secret: self.credential(profile))
            return self.label("原件已放回。现在可以回到原聊天打开。", "Restored. You can open it from the original chat.")
        }
        await load(profile)
    }
    func recoverRelease(_ row: ArchiveRecord, profile: ConnectionProfile, policy: ArchivePolicy) async {
        await run(profile.id) { store in
            try await store.recoverRelease(row, policy: policy, profile: profile, secret: self.credential(profile))
            return self.label("中断的移出已回退，原件已放回。", "Reversed the interrupted release and restored the original.")
        }
        await load(profile)
    }
    func release(_ row: ArchiveRecord, profile: ConnectionProfile, policy: ArchivePolicy) async {
        let isClosed: @Sendable () async -> Bool = {
            await MainActor.run { NSRunningApplication.runningApplications(withBundleIdentifier: row.source.bundleID).isEmpty }
        }
        guard await isClosed() else {
            edit(profile.id) {
                $0.message = self.label("请先退出 \(row.source.title)，再移出原件。", "Quit \(row.source.title) before releasing the original.")
                $0.problem = true
            }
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
        await load(profile)
    }

    private func credential(_ profile: ConnectionProfile) throws -> ConnectionSecret {
        if profile.username.isEmpty { return .init() }
        return try SecretStore().read(profile.id)
    }
    private func worker(_ id: UUID) -> ArchiveLibrary {
        if let value = workers[id] { return value }
        let value = ArchiveLibrary(paths: paths, connectionID: id, home: AppResources.archiveHome())
        workers[id] = value
        return value
    }
    private func selectedRecords(_ store: ArchiveLibrary, _ profile: ConnectionProfile, _ policy: ArchivePolicy) async throws -> [ArchiveRecord] {
        try await store.records(policy: policy, profile: profile)
    }
    private func label(_ zh: String, _ en: String) -> String { HarborleafLanguage.selected.resolved == .english ? en : zh }
    private func edit(_ id: UUID, _ body: (inout Snapshot) -> Void) {
        var current = snapshots[id] ?? Snapshot()
        body(&current); snapshots[id] = current
    }
    private func run(_ id: UUID, _ operation: (ArchiveLibrary) async throws -> String?) async {
        guard snapshots[id]?.busy != true else { return }
        edit(id) { $0.busy = true; $0.message = nil; $0.problem = false }
        defer { edit(id) { $0.busy = false } }
        do {
            let result = try await operation(worker(id))
            edit(id) { $0.message = result }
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
    @State private var search = ""
    @State private var confirmation: ArchiveRecord?
    @State private var limit = 50

    private var view: ArchiveController.Snapshot { controller.snapshots[profile.id] ?? .init() }
    private func text(_ zh: String, _ en: String) -> String { L.language == .english ? en : zh }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(text("附件归档", "Attachment Archive"), systemImage: "archivebox").font(.headline)
                Spacer()
                if view.busy { ProgressView().controlSize(.small) }
                Button(view.policy == nil ? text("设置归档…", "Set Up Archive…") : text("归档设置…", "Archive Settings…")) {
                    draft = view.policy ?? ArchivePolicy()
                    settings = true
                }.disabled(view.busy)
            }
            if let policy = view.policy {
                Text(policy.scheduled ? text("定时备份已开启 · 仅在 Harborleaf 运行时执行。", "Scheduled backups on · Harborleaf must be running.") :
                        text("定时备份已关闭。你仍可运行手动备份和恢复。", "Scheduled backups off. Manual backup and recovery are available."))
                    .font(.callout).foregroundStyle(.secondary)
                if let date = view.lastAttempt {
                    Text(text("最近尝试：", "Last attempt: ") + date.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack {
                    Button(text("预览候选", "Preview Candidates")) { Task { await controller.inspect(profile) } }
                    Button(text("立即备份", "Back Up Now")) { Task { await controller.backup(profile, policy: policy) } }
                    Button(text("重建索引", "Rebuild Index")) { Task { await controller.rebuild(profile, policy: policy) } }
                }.disabled(view.busy)
                ForEach(view.interrupted) { row in
                    HStack {
                        Label(text("移出中断：", "Interrupted release: ") + row.filename, systemImage: "exclamationmark.triangle")
                            .font(.callout).foregroundStyle(.orange)
                        Spacer()
                        Button(text("放回原件", "Restore Original")) {
                            Task { await controller.recoverRelease(row, profile: profile, policy: policy) }
                        }.disabled(view.busy)
                    }
                }
                if let listing = view.listing {
                    let estimate = listing.candidates.reduce(Int64.zero) { $0 + $1.estimatedRelease }
                    Text(text("\(listing.candidates.count) 项附件符合规则。符合条件时预计可释放 \(DisplayFormat.bytes(estimate))。",
                              "\(listing.candidates.count) items match. Estimated releasable: \(DisplayFormat.bytes(estimate))."))
                        .font(.callout)
                    ForEach(listing.issues, id: \.self) { Text($0).foregroundStyle(.orange).font(.caption) }
                    ForEach(listing.candidates.prefix(10)) { item in
                        Text("\(item.source.title) · \(item.filename) · \(DisplayFormat.bytes(item.bytes))")
                            .lineLimit(1).font(.caption).foregroundStyle(.secondary)
                    }
                }
                if !view.rows.isEmpty {
                    TextField(text("搜索文件名、应用、日期", "Search filename, app, or date"), text: $search)
                        .onChange(of: search) { _, _ in limit = 50 }
                    let visible = view.rows.filter { $0.matches(search) }
                    if visible.isEmpty { Text(text("没有匹配的附件。", "No matching attachments.")).foregroundStyle(.secondary) }
                    ForEach(visible.prefix(limit)) { row in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(row.filename).lineLimit(1).help(row.filename)
                                Text("\(row.source.title) · \(DisplayFormat.bytes(row.bytes)) · \(row.modified.formatted(date: .abbreviated, time: .omitted))")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if let state = view.presence[row.id] {
                                Text(presence(state)).font(.caption).foregroundStyle(.secondary)
                            }
                            Menu {
                                Button(text("临时打开", "Open Temporary Copy")) { Task { await controller.open(row, profile: profile, policy: policy) } }
                                Button(text("放回原位", "Restore to Chat")) { Task { await controller.restore(row, profile: profile, policy: policy) } }
                                Button(text("移出本机…", "Release Local Original…"), role: .destructive) { confirmation = row }
                            } label: { Image(systemName: "ellipsis.circle").accessibilityLabel(text("附件操作", "Attachment Actions")) }
                                .menuStyle(.borderlessButton).fixedSize().disabled(view.busy)
                        }
                        Divider()
                    }
                    if visible.count > limit {
                        Button(text("显示更多", "Show More")) { limit += 50 }
                    }
                }
            } else {
                Text(text("可选。把微信和 WhatsApp 附件备份到此连接。不备份聊天数据库，也不会自动移出本机原件。",
                          "Optional. Back up WeChat and WhatsApp attachments to this connection. Chat databases are excluded; originals are never released automatically."))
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
        .alert(text("移出本机原件？", "Release the Local Original?"), isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }), presenting: confirmation) { row in
            Button(text("选择另一块硬盘…", "Choose a Separate Disk…"), role: .destructive) {
                guard let policy = view.policy else { return }
                Task { await controller.release(row, profile: profile, policy: policy) }
            }
            Button(text("取消", "Cancel"), role: .cancel) {}
        } message: { row in
            Text(row.filename + "\n" + text("验证 WebDAV 和另一块硬盘上的副本后才会移出。之后请用「放回原位」恢复到聊天。",
                                               "Both the WebDAV and separate-disk copies must verify. Use Restore to Chat to put the file back."))
        }
    }

    private var configuration: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(text("设置附件归档", "Set Up Attachment Archive")).font(.title2)
            Form {
                TextField(text("WebDAV 归档目录", "WebDAV Archive Folder"), text: $draft.directory)
                ForEach(ArchiveSource.allCases) { source in
                    Toggle(source.title, isOn: Binding(get: { draft.sources.contains(source) }, set: {
                        if $0 { draft.sources.insert(source) } else { draft.sources.remove(source) }
                    }))
                }
                HStack {
                    ForEach(ArchiveMedia.allCases) { kind in
                        Toggle(mediaTitle(kind), isOn: Binding(get: { draft.media.contains(kind) }, set: {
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
            if profile.serverURL?.scheme == "http" {
                Label(text("此连接使用 HTTP。仅在你信任的私有网络中使用。",
                           "This connection uses HTTP. Use it only on a private network you trust."),
                      systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
            }
            Text(text("附件将按原始字节存到所选服务器。选择只有你能访问的目录。",
                      "Attachments are stored as original bytes. Select a folder only you can access."))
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

    private func mediaTitle(_ kind: ArchiveMedia) -> String {
        switch kind {
        case .document: return text("文档", "Documents")
        case .image: return text("图片", "Images")
        case .video: return text("视频", "Videos")
        case .audio: return text("音频", "Audio")
        }
    }

    private func presence(_ state: ArchivePresence) -> String {
        switch state {
        case .original: return text("本机有副本", "Local copy")
        case .missing: return text("已归档", "Archived")
        case .changed: return text("本机有变化", "Local changes")
        case .inaccessible: return text("无法检查本机", "Local copy unverified")
        }
    }
}
