import AppKit
import HarborleafCore
import Quartz
import QuickLook
import SwiftUI

struct ArchiveGallery: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.harborleafLocalizer) private var L
    @ObservedObject var controller: ArchiveController
    let profile: ConnectionProfile
    let policy: ArchivePolicy

    private enum Field: Hashable { case search, grid }
    private struct Query: Equatable {
        let connectionID: UUID
        let criteria: ArchiveSearch
        let revision: Int
        let refreshing: Bool
    }
    @Namespace private var viewport
    @FocusState private var focus: Field?
    @State private var search = ""
    @State private var source: ArchiveSource?
    @State private var missingOnly = false
    @State private var matchDay = false
    @State private var day = Date()
    @State private var filter: ArchiveMedia?
    @State private var filtered: (query: Query, rows: [ArchiveRecord])?
    @State private var selection: UUID?
    @State private var limit = 48
    @State private var visible: Set<UUID> = []
    @State private var previewURL: URL?
    @State private var transcript: ArchiveTranscript?
    @State private var previewTask: Task<Void, Never>?
    @State private var previewMonitor: Any?
    @State private var confirmation: ArchiveRecord?
    @State private var unsupportedPreview = false
    private let findWeChat: Bool

    init(controller: ArchiveController, profile: ConnectionProfile, policy: ArchivePolicy, findWeChat: Bool = false) {
        self.controller = controller
        self.profile = profile
        self.policy = policy
        self.findWeChat = findWeChat
        _source = State(initialValue: findWeChat ? .wechat : nil)
    }

    private var snapshot: ArchiveController.Snapshot { controller.snapshots[profile.id] ?? .init() }
    private func text(_ zh: String, _ en: String) -> String { L.language == .english ? en : zh }

    var body: some View {
        let current = snapshot
        let criteria = ArchiveSearch(search, source: source, media: filter,
                                     day: matchDay ? Calendar.current.dateInterval(of: .day, for: day) : nil,
                                     missingOnly: missingOnly)
        let query = Query(connectionID: profile.id, criteria: criteria, revision: current.rowsRevision,
                          refreshing: missingOnly && current.busy)
        let sameSearch = filtered?.query.criteria == criteria && filtered?.query.connectionID == profile.id
        let rows = criteria.isEmpty ? current.rows : (sameSearch ? filtered?.rows ?? [] : [])
        let selected = rows.prefix(limit).first { $0.id == selection } ?? rows.first
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(text("归档图库", "Archive Gallery")).font(.title2.weight(.semibold))
                        .accessibilityAddTraits(.isHeader)
                    Text(profile.name).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer()
                Button(text("补回图库记录", "Recover Gallery Entries")) {
                    Task { await controller.rebuild(profile, policy: policy) }
                }.disabled(!current.canChangeArchive)
                    .help(text("读取服务器清单，找回其他电脑上的备份。", "Read server manifests to find backups from other computers."))
                Button(text("完成", "Done")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            searchBar(count: rows.count, active: !criteria.isEmpty)

            if rows.isEmpty && !criteria.isEmpty && filtered?.query != query && !current.rows.isEmpty {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if rows.isEmpty {
                ContentUnavailableView(
                    snapshot.rows.isEmpty ? text("图库暂无归档", "Your gallery is empty") : text("没有匹配的归档", "No matching archives"),
                    systemImage: snapshot.rows.isEmpty ? "archivebox" : "magnifyingglass",
                    description: Text(snapshot.rows.isEmpty
                        ? text("文件备份并核验后会逐条显示。曾在另一台电脑备份？可在连接页补回图库记录。",
                               "Files appear as they finish backing up and pass verification. For earlier backups, recover gallery entries from the connection page.")
                        : text("试试文件名的一部分或取消日期限制。其他电脑的备份可点「补回图库记录」。",
                               "Try part of the filename or clear the date. Recover Gallery Entries includes backups from other computers."))
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                grid(rows, selected: selected)
            }

            if let selected {
                Divider()
                details(selected)
            }
            if let message = snapshot.message {
                Text(message).font(.callout).foregroundStyle(snapshot.problem ? Theme.attention : .secondary).textSelection(.enabled)
            }
            if let notice = snapshot.previewNotice {
                Text(notice.message).font(.callout).foregroundStyle(notice.problem ? Theme.attention : .secondary).textSelection(.enabled)
            }
        }
        .padding(22)
        .frame(minWidth: 570, idealWidth: 760, maxWidth: 980, minHeight: 470, idealHeight: 590, maxHeight: 720)
        .onAppear { focus = findWeChat || rows.isEmpty ? .search : .grid }
        .onChange(of: criteria) { _, _ in resetSelection() }
        .task(id: query) {
            await filterRows(current.rows, query: query)
        }
        .task(id: selected?.id) {
            if let selected { await controller.refreshPresence(selected, profile: profile) }
        }
        .quickLookPreview($previewURL)
        .sheet(item: $transcript, onDismiss: { focus = .grid }) { transcript in
            ArchiveTranscriptPreview(transcript: transcript)
        }
        .onChange(of: previewURL) { _, url in
            updatePreviewMonitor(active: url != nil)
            if url == nil { focus = .grid }
        }
        .onDisappear {
            previewTask?.cancel()
            previewURL = nil
            transcript = nil
            updatePreviewMonitor(active: false)
        }
        .alert(text("微信原图", "Original WeChat image"), isPresented: $unsupportedPreview) {
            Button(text("好", "OK"), role: .cancel) {}
        } message: {
            Text(text("请用「放回原位」在微信查看这张图片。", "Restore this image to its original location to view it in WeChat."))
        }
        .alert(text("移出本机原件？", "Release the local original?"), isPresented: Binding(
            get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }
        ), presenting: confirmation) { row in
            Button(text("移出原件，只留服务器副本", "Remove Original and Keep Server Copy"), role: .destructive) {
                Task { await controller.release(row, profile: profile, policy: policy, serverOnly: true) }
            }
            if row.source != .wechat {
                Button(text("选择另一块硬盘…", "Choose a Separate Disk…"), role: .destructive) {
                    Task { await controller.release(row, profile: profile, policy: policy) }
                }
            }
            Button(text("取消", "Cancel"), role: .cancel) {}
        } message: { row in
            let scope = row.hasWeChatMigration
                ? text("\n清单中记录的旧版微信硬链接也会一并移出。", "\nRecorded links in the legacy WeChat folder will also be removed.") : ""
            Text(row.filename + "\n" + text("将回读「\(profile.name)」的副本并核对本机原件。移出后需要放回才能从聊天打开。若唯一的服务器副本丢失，文件将无法恢复。",
                                               "Harborleaf checks the original against “\(profile.name)”. Restore the file before opening it from the chat. If the only server copy is lost, you cannot recover it.") + scope)
        }
    }

    private func searchBar(count: Int, active: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button { focus = .search } label: { Image(systemName: "magnifyingglass") }
                    .buttonStyle(.plain).keyboardShortcut("f", modifiers: .command)
                    .help(text("查找（⌘F）", "Find (⌘F)"))
                TextField(text("文件名、路径、日期或会话", "Filename, path, date or session"), text: $search)
                    .focused($focus, equals: .search)
                    .onSubmit { if count > 0 { focus = .grid } }
                Picker(text("来源", "Source"), selection: $source) {
                    Text(text("全部来源", "All Sources")).tag(ArchiveSource?.none)
                    ForEach(ArchiveSource.allCases) { app in
                        Text(app == .wechat ? text("微信", "WeChat") : app.title).tag(Optional(app))
                    }
                }.labelsHidden().fixedSize()
                Picker(text("类型", "Type"), selection: $filter) {
                    Text(text("全部类型", "All Types")).tag(ArchiveMedia?.none)
                    ForEach(ArchiveMedia.allCases) { kind in Text(kind.title(L)).tag(Optional(kind)) }
                }.labelsHidden().fixedSize()
            }
            HStack(spacing: 10) {
                Toggle(text("本机缺失", "Missing locally"), isOn: $missingOnly)
                    .help(text("只检查原路径是否缺文件，不下载附件。", "Check original paths for missing files without downloading them."))
                Toggle(text("修改日期", "Modified"), isOn: $matchDay)
                if matchDay {
                    DatePicker(text("文件修改日期", "File modification date"), selection: $day, displayedComponents: .date)
                        .labelsHidden().fixedSize()
                }
                Spacer()
                Text(text("\(count) 项", "\(count) items")).monospacedDigit().foregroundStyle(.secondary)
                if active {
                    Button(text("重置", "Reset")) {
                        search = ""; source = nil; filter = nil; matchDay = false; missingOnly = false; focus = .search
                    }
                }
            }.controlSize(.small).font(.callout)
        }
    }

    private func filterRows(_ rows: [ArchiveRecord], query: Query) async {
        guard !Task.isCancelled else { return }
        guard !query.criteria.isEmpty else {
            if filtered != nil { filtered = nil }
            return
        }
        let criteria = query.criteria
        if !search.isEmpty, filtered?.query.criteria != criteria { try? await Task.sleep(for: .milliseconds(120)) }
        guard !Task.isCancelled else { return }
        let work = Task.detached(priority: .userInitiated) { try criteria.results(rows) }
        guard var matches = try? await withTaskCancellationHandler(operation: { try await work.value },
                                                                   onCancel: { work.cancel() }) else { return }
        if criteria.missingOnly {
            guard let missing = try? await controller.missingOriginals(matches, profile: profile) else { return }
            matches = missing
        }
        guard !Task.isCancelled else { return }
        filtered = (query, matches)
    }

    private func grid(_ rows: [ArchiveRecord], selected: ArchiveRecord?) -> some View {
        GeometryReader { bounds in
            let columns = max(1, Int((bounds.size.width + 12) / 172))
            ScrollViewReader { reader in
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 0), spacing: 12), count: columns),
                              alignment: .leading, spacing: 12) {
                        ForEach(rows.prefix(limit)) { row in
                            ArchiveGalleryTile(
                                record: row, selected: row.id == selected?.id, status: status(row),
                                visible: visible.contains(row.id), busy: controller.busy,
                                thumbnailVersion: snapshot.previewVersion[row.id, default: 0],
                                select: { selection = row.id; focus = .grid },
                                loadThumbnail: { await controller.thumbnail(row, profile: profile, policy: policy) }
                            )
                            .background {
                                GeometryReader { tile in
                                    Color.clear.preference(key: ArchiveGalleryTileBounds.self,
                                                           value: [row.id: tile.frame(in: .named(viewport))])
                                }
                            }
                            .id(row.id)
                        }
                    }
                    .padding(2)
                    if rows.count > limit {
                        Button(text("显示更多", "Show More")) { limit += 48 }.padding(.vertical, 8)
                    }
                }
                .coordinateSpace(name: viewport)
                .onPreferenceChange(ArchiveGalleryTileBounds.self) { frames in
                    let area = CGRect(origin: .zero, size: bounds.size)
                    let shown = Set(frames.compactMap { id, frame in area.intersects(frame) ? id : nil })
                    if shown != visible { visible = shown }
                }
                .focusable()
                .focused($focus, equals: .grid)
                .focusEffectDisabled()
                .accessibilityLabel(text("归档项目，可用方向键选择", "Archived items. Use the arrow keys to select."))
                .onKeyPress(.space) {
                    guard let selected else { return .ignored }
                    openQuickLook(selected)
                    return .handled
                }
                .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow]) { press in
                    let offset: Int
                    switch press.key {
                    case .leftArrow: offset = -1
                    case .rightArrow: offset = 1
                    case .upArrow: offset = -columns
                    default: offset = columns
                    }
                    let current = rows.firstIndex { $0.id == selected?.id } ?? 0
                    let next = min(max(0, current + offset), rows.count - 1)
                    if next >= limit { limit += 48 }
                    selection = rows[next].id
                    return .handled
                }
                .onChange(of: selected?.id) { _, id in
                    if let id { reader.scrollTo(id) }
                }
            }
        }
    }

    private func details(_ row: ArchiveRecord) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: 14) {
                itemDetails(row).frame(minWidth: 145, maxWidth: .infinity, alignment: .leading)
                itemActions(row)
            }
            VStack(alignment: .leading, spacing: 8) {
                itemDetails(row)
                itemActions(row)
            }
        }
    }

    private func itemDetails(_ row: ArchiveRecord) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(row.session?.title ?? row.filename).font(.callout.weight(.semibold)).lineLimit(1).help(row.filename)
            let date = (row.session?.started ?? row.modified).formatted(date: .abbreviated, time: .shortened)
            Text("\(row.source.title) · \(DisplayFormat.bytes(row.bytes)) · \(date)")
                .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            if let path = row.paths.first, !row.source.isSessionSource {
                Text(path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled).help(row.paths.joined(separator: "\n") + "\nSHA-256 " + row.sha256)
            }
            if let session = row.session {
                Text([session.project, session.sessionID].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    .help(session.sessionID)
            }
        }
    }

    private func itemActions(_ row: ArchiveRecord) -> some View {
        HStack(spacing: 8) {
            if snapshot.retrieving == row.id || snapshot.previewing == row.id { ProgressView().controlSize(.small) }
            Button { openQuickLook(row) } label: { Label(text("预览", "Preview"), systemImage: "eye") }
                .help(text("预览所选项目（空格）", "Preview the selection (Space)"))
                .disabled(!snapshot.canPreview)
            Button(text("放回原位", "Restore to Original Location")) {
                Task { await controller.restore(row, profile: profile, policy: policy) }
            }.disabled(!snapshot.canChangeArchive)
            if !row.source.isSessionSource, snapshot.activeSources.contains(row.source),
               snapshot.presence[row.id] == .original || snapshot.presence[row.id] == .restored {
                Button(text("移出本机原件…", "Remove Local Original…")) { confirmation = row }
                    .disabled(!snapshot.canChangeArchive)
            }
            Menu {
                Button(text("在 Finder 中显示临时副本", "Show Temporary Copy in Finder")) {
                    Task { await controller.reveal(row, profile: profile, policy: policy) }
                }.disabled(!snapshot.canPreview)
                Button(text("复制原相对路径", "Copy Original Relative Path")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(row.paths.joined(separator: "\n"), forType: .string)
                }
                Button(text("复制 SHA-256 校验值", "Copy SHA-256 Checksum")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(row.sha256, forType: .string)
                }
                Divider()
                Button(text("临时打开", "Open Temporary Copy")) {
                    Task { await controller.open(row, profile: profile, policy: policy) }
                }.disabled(!snapshot.canPreview)
                Button(text("清除临时预览副本", "Clear Temporary Preview")) {
                    Task { await controller.clearPreview(row, profile: profile, policy: policy) }
                }.disabled(!snapshot.canChangeArchive)
            } label: {
                Image(systemName: "ellipsis.circle").accessibilityLabel(text("归档操作", "Archive Actions"))
            }
            .menuStyle(.borderlessButton).fixedSize()
        }
        .fixedSize()
    }

    private func openQuickLook(_ row: ArchiveRecord) {
        if previewURL != nil { previewURL = nil; return }
        guard snapshot.canPreview, previewTask == nil else { return }
        if row.isWeChatImage { unsupportedPreview = true; return }
        previewTask = Task {
            defer { previewTask = nil }
            guard let url = await controller.preview(row, profile: profile, policy: policy), !Task.isCancelled else { return }
            if row.media == .session {
                let result = await Task.detached(priority: .userInitiated) { try? ArchiveTranscript.read(url, row: row) }.value
                guard !Task.isCancelled else { return }
                if let result { transcript = result; return }
            }
            previewURL = url
        }
    }

    private func updatePreviewMonitor(active: Bool) {
        if let monitor = previewMonitor { NSEvent.removeMonitor(monitor); previewMonitor = nil }
        guard active else { return }
        previewMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard event.window is QLPreviewPanel, event.charactersIgnoringModifiers == " ", !event.isARepeat,
                  event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty else { return event }
            previewURL = nil
            return nil
        }
    }

    private func resetSelection() {
        selection = nil
        limit = 48
    }

    private func status(_ row: ArchiveRecord) -> String {
        if snapshot.retrieving == row.id || snapshot.previewing == row.id { return text("正在取回", "Retrieving") }
        switch snapshot.presence[row.id] {
        case .restored: return text("已放回", "Restored")
        case .original: return text("原件在本机", "Original on this Mac")
        case .changed: return text("本机有变化", "Local changes")
        case .inaccessible: return text("本机未验证", "Local copy unverified")
        case .missing: return text("本机缺失", "Missing locally")
        case nil: return missingOnly ? text("本机缺失", "Missing locally") : text("已归档", "Archived")
        }
    }
}

private struct ArchiveGalleryTileBounds: PreferenceKey {
    static let defaultValue: [UUID: CGRect] = [:]

    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, frame in frame })
    }
}

private struct ArchiveGalleryTile: View {
    private struct ThumbnailRequest: Equatable {
        let visible: Bool
        let busy: Bool
        let version: Int
    }

    let record: ArchiveRecord
    let selected: Bool
    let status: String
    let visible: Bool
    let busy: Bool
    let thumbnailVersion: Int
    let select: () -> Void
    let loadThumbnail: () async -> Data?
    @State private var thumbnail: NSImage?
    @State private var loading = false

    private var name: String { record.session?.title ?? record.filename }

    var body: some View {
        Button(action: select) {
            VStack(alignment: .leading, spacing: 7) {
                ZStack {
                    RoundedRectangle(cornerRadius: Theme.rowRadius).fill(Theme.field)
                    if let thumbnail {
                        Image(nsImage: thumbnail).resizable().scaledToFit().padding(4)
                    } else if loading {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: record.isWeChatImage ? "lock" : record.media.symbol)
                            .font(.system(size: 29, weight: .light))
                            .foregroundStyle(Theme.accent)
                    }
                }
                .frame(height: 92)
                .accessibilityHidden(true)
                Text(name).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                Text("\((record.session?.started ?? record.modified).formatted(date: .numeric, time: .omitted)) · \(DisplayFormat.bytes(record.bytes))")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Text("\(record.source.title) · \(status)")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(selected ? Theme.accent.opacity(0.15) : Theme.surface, in: RoundedRectangle(cornerRadius: 11))
            .overlay { RoundedRectangle(cornerRadius: 11).strokeBorder(selected ? Theme.accent : Theme.hairline, lineWidth: selected ? 2 : 1) }
            .contentShape(RoundedRectangle(cornerRadius: 11))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("\(name), \(record.source.title), \(status)"))
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(record.filename)
        .task(id: ThumbnailRequest(visible: visible, busy: busy, version: thumbnailVersion)) {
            loading = false
            guard visible, !busy, thumbnail == nil, ArchiveGalleryThumbnail.accepts(record) else { return }
            loading = true
            let bytes = await loadThumbnail()
            guard !Task.isCancelled else { return }
            if let bytes { thumbnail = NSImage(data: bytes) }
            loading = false
        }
    }
}

extension ArchiveRecord {
    var isWeChatImage: Bool { source == .wechat && filename.lowercased().hasSuffix(".dat") }
}

extension ArchiveMedia {
    func title(_ localizer: HarborleafLocalizer) -> String {
        let english = localizer.language == .english
        switch self {
        case .document: return english ? "Documents" : "文档"
        case .image: return english ? "Images" : "图片"
        case .video: return english ? "Videos" : "视频"
        case .audio: return english ? "Audio" : "音频"
        case .session: return english ? "Sessions" : "会话"
        case .resource: return english ? "Session Resources" : "会话资源"
        }
    }

    var symbol: String {
        switch self {
        case .document: return "doc.text"
        case .image: return "photo"
        case .video: return "film"
        case .audio: return "waveform"
        case .session: return "bubble.left.and.bubble.right"
        case .resource: return "paperclip"
        }
    }
}
