import AppKit
import HarborleafCore
import SwiftUI

/// One connection's page, read from top to bottom: what it is, how it is doing
/// and the one thing worth doing now, then the files in flight, the files kept
/// for offline use, and last the settings few people need to read.
struct ConnectionDetail: View {
    @Environment(\.harborleafLocalizer) private var L
    @ObservedObject var model: AppModel
    let profile: ConnectionProfile
    let logs: () -> Void
    @State private var showingDetails = false
    @State private var tab = DetailTab.overview

    private enum DetailTab: Hashable { case overview, conflicts }

    private var snapshot: MountSnapshot? { model.snapshots[profile.id] }
    private var measuredSnapshot: MountSnapshot? {
        guard let snapshot, [.mounted, .draining].contains(snapshot.phase), !model.reconnectableIDs.contains(profile.id) else { return nil }
        return snapshot
    }
    private var isLive: Bool { model.hasConnection(profile.id) }
    private var localMountDirectory: String {
        if isLive, let path = snapshot?.mountPath, !path.isEmpty { return path }
        return model.paths.mount(profile).path
    }
    private var offlineQueueUnverified: Bool {
        guard FileManager.default.fileExists(atPath: model.paths.offline(profile.id).appendingPathComponent("state.sqlite").path) else { return false }
        // An authenticated v2 status still reports its queue when remote I/O fails.
        // lastError is a transfer/network diagnostic, not evidence of an unknown queue.
        guard let snapshot, snapshot.engineVersion == 2, snapshot.initialized,
              snapshot.phase != .failed else { return true }
        return false
    }

    var body: some View {
        GeometryReader { viewport in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    tabs
                    VStack(alignment: .leading, spacing: 8) {
                        statusCard
                        if let error = model.engineError {
                            Notice(error, symbol: "exclamationmark.triangle.fill", color: .orange)
                        }
                        if let snapshot { statusMessages(snapshot) }
                        finderNotice
                    }
                    if tab == .conflicts {
                        conflictQueue
                    } else {
                        if let measured = measuredSnapshot { stats(measured) }
                        queue
                        if let snapshot, snapshot.engineVersion >= 2, snapshot.phase == .mounted { offline(snapshot) }
                        if let snapshot, snapshot.engineVersion >= 2,
                           model.trashItems[profile.id]?.isEmpty == false || model.trashErrors[profile.id] != nil {
                            TrashPanel(model: model, profile: profile)
                        }
                        configuration
                        footer
                    }
                }
                // Bound the content before asking Text for its full height. A
                // long description must not widen the vertical scroll content.
                .frame(width: max(0, min(viewport.size.width, 1120) - 48), alignment: .leading)
                .padding(.horizontal, 24).padding(.vertical, 22).frame(maxWidth: .infinity, alignment: .top)
            }
        }
        .task(id: "\(profile.id):\(snapshot?.engineVersion ?? 0):\(snapshot?.phase == .mounted)") {
            if let snapshot, snapshot.engineVersion >= 2, snapshot.phase == .mounted {
                await model.refreshTrash(profile.id)
            }
        }
    }

    // MARK: Header

    private var header: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 14) {
                heading.frame(minWidth: 165, maxWidth: .infinity, alignment: .leading)
                headerActions
            }
            VStack(alignment: .leading, spacing: 10) {
                heading
                headerActions
            }
        }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(profile.name).font(Theme.display(34)).foregroundStyle(Theme.ink).wrappingDescription()
                .accessibilityAddTraits(.isHeader)
            Text(subtitle).font(.system(.callout, design: .monospaced)).foregroundStyle(Theme.mutedInk).wrappingDescription()
        }
    }

    private var headerActions: some View {
        HStack(spacing: 8) {
            Button(L("编辑连接…")) { Task { await model.editProfile(profile.id) } }
                .disabled(!model.canEdit(profile.id))
            if let snapshot, snapshot.engineVersion >= 2, snapshot.phase == .mounted,
               let toggle = ConnectionPresentation.pauseToggle(snapshot, localize: L) {
                Button { perform(toggle.action) } label: {
                    Label(toggle.label, systemImage: toggle.action == .resume ? "play.fill" : "pause.fill")
                }
                .disabled(model.isBusy(profile.id))
            }
            if isLive {
                Button(L("断开连接")) { Task { await model.perform(.disconnect, id: profile.id) } }
                    .disabled(model.isBusy(profile.id))
            }
            if snapshot?.phase == .mounted {
                Button { perform(.open) } label: { Label(L("在 Finder 中打开"), systemImage: "folder") }
                    .buttonStyle(.borderedProminent).disabled(model.isBusy(profile.id))
            }
        }
        .controlSize(.regular)
        .fixedSize(horizontal: true, vertical: false)
    }

    private var subtitle: String {
        var parts = [profile.kind.title, profile.displayEndpoint, profile.remoteDirectoryDescription, localMountDirectory]
        if profile.readOnly { parts.append(L("只读")) }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private var tabs: some View {
        let conflicts = L("文件冲突")
        let overview = L.language == .english ? "Overview" : "概览"
        let count = snapshot?.conflicts ?? 0
        return VStack(alignment: .leading, spacing: 10) {
            Picker(overview, selection: $tab) {
                Text(overview).tag(DetailTab.overview)
                Text(count > 0 ? "\(conflicts) · \(count.formatted(.number.locale(L.language.locale)))" : conflicts)
                    .tag(DetailTab.conflicts)
            }
            .pickerStyle(.segmented).labelsHidden().frame(width: 260)
            Rectangle().fill(Theme.hairline).frame(height: 1)
        }
    }

    // MARK: Status card

    private typealias Step = ConnectionPresentation.Step

    private var step: Step { ConnectionPresentation.step(snapshot, busy: model.isBusy(profile.id)) }

    private func perform(_ action: ConnectionPresentation.Action) {
        let id = profile.id
        switch action {
        case .open: model.openFinder(id)
        case .connect: Task { await model.perform(.connect, id: id) }
        case .pause: Task { await model.perform(.pause, id: id) }
        case .resume: Task { await model.perform(.resume, id: id) }
        case .recover: model.recoveryID = id
        case .help: model.showTroubleshooting()
        case .makeRoom: model.chooseItemsToFreeSpace(id)
        }
    }

    private var statusCard: some View {
        let step = self.step
        let look = ConnectionPresentation.card(step, snapshot: snapshot, readOnly: profile.readOnly,
            mountFolderName: profile.mountFolderName, busyLabel: model.busyLabels[profile.id],
            canConnect: model.canConnect(profile.id), reconnection: model.isReconnection(profile.id), localize: L, bytes: DisplayFormat.bytes)
        let color = step == .ready ? Theme.success : Theme.color(look.tone)
        let needsAttention = step != .working && (look.tone == .orange || look.tone == .red)
        let shape = RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
        return HStack(alignment: .center, spacing: 12) {
            if step == .working {
                Circle().fill(color.opacity(0.15)).frame(width: 32, height: 32)
                    .overlay { ProgressView().controlSize(.small) }
            } else {
                SymbolDisc(symbol: look.symbol, size: 32, color: color)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(look.title).font(.callout.weight(.semibold)).foregroundStyle(Theme.ink).wrappingDescription()
                if !look.detail.isEmpty {
                    Text(look.detail).font(.callout).foregroundStyle(Theme.mutedInk).wrappingDescription()
                }
            }
            if let button = look.button, button.action != .open, button.action != .resume {
                Button(button.label) { perform(button.action) }.buttonStyle(.borderedProminent)
                    .disabled(model.isBusy(profile.id))
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 13).frame(maxWidth: .infinity, alignment: .leading)
        .background(needsAttention ? color.opacity(0.13) : Theme.field, in: shape)
        .overlay(shape.strokeBorder(needsAttention ? color.opacity(0.55) : Theme.hairline))
    }

    // MARK: Notices

    /// Whatever else is going on besides the step shown in the card above.
    @ViewBuilder private func statusMessages(_ snapshot: MountSnapshot) -> some View {
        let step = self.step
        if snapshot.lastSaveFailedAt != nil, step != .saveFailed {
            Notice(L("最近一次保存没有完成。连上以后这里会说明怎么办。"), symbol: "exclamationmark.octagon.fill", color: .red) {
                Button(L("查看帮助")) { model.showTroubleshooting() }
            }
        }
        if let identity = ConnectionPresentation.identityNotice(snapshot, step: step, localize: L) {
            Notice(identity, symbol: "pause.circle.fill", color: .orange) {
                Button(L("查看怎么恢复")) { model.recoveryID = profile.id }
            }
        }
        connectivityMessage(snapshot, step: step)
        if snapshot.conflicts > 0, !snapshot.identityBlocked, step != .conflicts {
            Notice(L("\(snapshot.conflicts) 个文件有同步冲突，等你选择如何处理。"), symbol: "arrow.triangle.branch", color: .orange) {
                Button(L("去选择")) { model.recoveryID = profile.id }
            }
        }
        if snapshot.actionableTransfers > 0, !snapshot.identityBlocked, step != .stuck {
            Notice(L("\(snapshot.actionableTransfers) 个文件没有传完。原因写在下面“正在传输的文件”里。"), symbol: "exclamationmark.triangle.fill", color: .orange) {
                Button(L("查看帮助")) { model.showTroubleshooting() }
            }
        }
        if snapshot.outOfSpace, step != .space {
            Notice(L("这台 Mac 的空间不够了，新的下载已暂停。") + shortfallText(snapshot), symbol: "internaldrive.fill", color: .orange) {
                Button(L("腾出空间…")) { model.chooseItemsToFreeSpace(profile.id) }
                    .disabled(snapshot.phase != .mounted || model.isBusy(profile.id))
            }
        }
        if let cleaned = model.cleanedCopies[profile.id], cleaned > 0 {
            Notice(L("有 \(cleaned) 个文件两边改成了完全一样的内容，Harborleaf 已自动处理：多余的副本已从文件夹和服务器上删除，这台 Mac 的废纸篓里留有一份。"), symbol: "checkmark.circle.fill", color: Theme.accent) {
                Button(L("知道了")) { model.cleanedCopies[profile.id] = nil }
            }
        }
        if let outcome = model.recoveryResults[profile.id], !snapshot.identityBlocked {
            Notice(RecoveryPanel.headline(outcome) + "。" + RecoveryPanel.summary(outcome.report), symbol: "checkmark.circle.fill", color: Theme.accent) {
                Button(L("知道了")) { model.dismissRecoveryResult(profile.id) }
            }
        }
        if !snapshot.migrationMessage.isEmpty {
            Notice(snapshot.migrationMessage, symbol: "info.circle.fill", color: .secondary)
        }
    }

    @ViewBuilder private func connectivityMessage(_ snapshot: MountSnapshot, step: Step) -> some View {
        if let notice = ConnectionPresentation.connectivity(snapshot, step: step, readOnly: profile.readOnly, localize: L) {
            Notice(notice.text, symbol: notice.symbol, color: Theme.color(notice.tone))
        }
    }

    private func shortfallText(_ snapshot: MountSnapshot) -> String {
        guard let bytes = snapshot.spaceShortfallBytes, bytes > 0 else { return "" }
        return L("请再腾出至少 \(DisplayFormat.bytes(bytes))。")
    }

    @ViewBuilder private var finderNotice: some View {
        if let notice = model.finderNotice, notice.connectionID == profile.id {
            Notice(notice.message, symbol: "exclamationmark.triangle.fill", color: .orange) {
                if let path = notice.filePath {
                    Button(L("在 Finder 中显示")) { model.revealFiles([path], connectionID: profile.id) }
                }
                Button(L("知道了")) { model.finderNotice = nil }
            }
        }
    }

    // MARK: Numbers

    /// Shown only while connected: a connection that is not connected has nothing to measure.
    private func stats(_ snapshot: MountSnapshot) -> some View {
        let attention = snapshot.actionableTransfers + snapshot.conflicts
        let pending = metricGroup(L("本机概况"), storage: snapshot.engineVersion == 2 && snapshot.phase == .mounted) {
            stat(L("等待上传"), snapshot.queued.formatted(.number.locale(L.language.locale)))
            stat(L("需要你处理"), attention.formatted(.number.locale(L.language.locale)), warning: attention > 0)
            stat(L("占用这台 Mac"), DisplayFormat.bytes(snapshot.bytesUsed))
        }
        let progress = metricGroup(L("传输进度")) {
            stat(L("正在上传"), snapshot.uploading.formatted(.number.locale(L.language.locale)))
            stat(L("传输速度"), DisplayFormat.speed(snapshot.speed))
            stat(L("已传输"), DisplayFormat.bytes(snapshot.bytesTransferred))
        }
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 12) {
                pending.frame(minWidth: 243)
                progress.frame(minWidth: 243)
            }
            VStack(alignment: .leading, spacing: 12) {
                pending
                progress
            }
        }
    }

    private func metricGroup<Metrics: View>(_ title: String, storage: Bool = false, @ViewBuilder metrics: () -> Metrics) -> some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(spacing: 6) {
                Text(title).tracking(0.4).font(.caption.weight(.semibold)).textCase(.uppercase)
                    .foregroundStyle(Theme.mutedInk).accessibilityAddTraits(.isHeader)
                if storage {
                    Spacer(minLength: 0)
                    Button(L("管理存储空间…")) { model.storageID = profile.id }
                        .buttonStyle(.link).font(.caption.weight(.medium)).foregroundStyle(Theme.accent)
                        .disabled(!model.canManageStorage(profile.id))
                        .accessibilityIdentifier("connection-storage")
                }
            }
            HStack(alignment: .top, spacing: 9, content: metrics)
        }
        .card(padding: 14)
    }

    private func stat(_ title: String, _ value: String, warning: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value).font(.system(size: 21, weight: .semibold)).monospacedDigit()
                .foregroundStyle(warning ? Theme.attention : Theme.ink).lineLimit(1).minimumScaleFactor(0.70)
            Text(title).font(.caption).foregroundStyle(Theme.mutedInk).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .ignore).accessibilityLabel(Text(title)).accessibilityValue(Text(value))
    }

    // MARK: Files in flight

    private var conflictQueue: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionHeader(L("文件冲突")) {
                if let snapshot, snapshot.conflicts > 0 || snapshot.identityBlocked {
                    Button(L("查看详情")) { model.recoveryID = profile.id }
                }
            }
            if let snapshot, snapshot.conflicts > 0 {
                let items = Array(snapshot.transferItems.filter { $0.state == "conflict" }.prefix(100))
                ConflictBatchBar(model: model, profile: profile, snapshot: snapshot, items: items)
                ForEach(items) { item in
                    ConflictDetails(model: model, profile: profile, snapshot: snapshot, item: item)
                        .card(padding: 14)
                }
                if items.count < snapshot.conflicts {
                    Text(L("这里先显示 \(items.count) 个，共 \(snapshot.conflicts) 个。处理完这些后，其余的会接着出现。"))
                        .font(.caption).foregroundStyle(Theme.mutedInk)
                }
            } else if let snapshot, measuredSnapshot != nil, snapshot.initialized || snapshot.engineVersion < 2 {
                Notice(L.language == .english ? "No file conflicts reported for this connection." : "这个连接目前没有报告文件冲突。",
                       symbol: "checkmark.circle.fill", color: Theme.success)
            } else {
                Notice(isLive ? L("正在读取连接状态…") : L("请点“连接”，连上后就能看到。"),
                       symbol: isLive ? "hourglass" : "link", color: .secondary)
            }
        }
    }

    private var queue: some View {
        VStack(alignment: .leading, spacing: 0) {
            SectionHeader(L("正在传输的文件")) {
                if model.canRetry(profile.id) {
                    Button { Task { await model.perform(.retry, id: profile.id) } } label: { Label(L("没传完的再试一次"), systemImage: "arrow.clockwise") }
                }
                Button { model.chooseUpload(profile.id) } label: { Label(L("上传文件…"), systemImage: "square.and.arrow.up") }
                    .disabled(!model.canUpload(profile.id))
            }.padding(.horizontal, 12).padding(.vertical, 10)
            Rectangle().fill(Theme.hairline).frame(height: 1)
            if let snapshot, snapshot.engineVersion >= 2, !snapshot.transferItems.isEmpty {
                transfers(snapshot)
            } else if let snapshot, !snapshot.queue.isEmpty {
                legacyQueue(snapshot)
            } else {
                emptyQueue
            }
        }.card(padding: 0)
    }

    private func transfers(_ snapshot: MountSnapshot) -> some View {
        let shown = Array(prioritizedTransfers(snapshot.transferItems).prefix(100))
        let conflicts = snapshot.conflicts
        return VStack(alignment: .leading, spacing: 8) {
            if conflicts > 1 {
                // The cards below settle one file each; the conflicts tab can settle them together.
                HStack(spacing: 10) {
                    Label(L("这里有 \(conflicts) 个冲突，不用一个一个点。"), systemImage: "checklist").font(.callout)
                        .foregroundStyle(Theme.ink)
                    Spacer(minLength: 8)
                    Button(L("一起处理…")) { tab = .conflicts }.controlSize(.small)
                }
                .padding(.horizontal, 12).padding(.vertical, 9)
                .background(Theme.accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .padding(.horizontal, 12).padding(.top, 10)
            }
            VStack(alignment: .leading, spacing: 0) {
                ForEach(shown) { item in
                    transferRow(item, snapshot)
                    if item.id != shown.last?.id { Divider() }
                }
            }
            .padding(.horizontal, 16)
            if snapshot.transferItems.count > 100 {
                Text(L("只显示前 100 个，需要你选择的排在最前。")).font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 16).padding(.bottom, 8)
            }
        }
    }

    private func transferRow(_ item: OfflineTransfer, _ snapshot: MountSnapshot) -> some View {
        let conflict = item.state == "conflict"
        return VStack(alignment: .leading, spacing: 6) {
            if conflict {
                HStack {
                    Spacer()
                    Chip(text: transferLabel(item), color: Theme.attention)
                }
                ConflictDetails(model: model, profile: profile, snapshot: snapshot, item: item)
            } else {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: transferSymbol(item)).foregroundStyle(.secondary).frame(width: 18)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(item.path).font(.system(.callout, design: .monospaced)).wrappingDescription()
                        transferFacts(item, snapshot)
                    }
                    Text(transferLabel(item)).font(.caption)
                        .foregroundStyle(item.state == "uploading" || item.state == "downloading" ? Theme.accent : Theme.mutedInk)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(Theme.field, in: RoundedRectangle(cornerRadius: 4))
                        .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Theme.hairline))
                }
            }
        }
        .padding(.vertical, 10)
    }

    @ViewBuilder private func transferFacts(_ item: OfflineTransfer, _ snapshot: MountSnapshot) -> some View {
        if item.total > 0, item.bytes > 0 {
            ProgressView(value: Double(min(item.bytes, item.total)), total: Double(item.total))
                .tint(Theme.accent)
            Text(L("\(DisplayFormat.bytes(item.bytes)) / \(DisplayFormat.bytes(item.total)) · 已试 \(item.tries) 次"))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        } else if item.total > 0 {
            // Nothing sent yet: an empty bar says less than the size does.
            Text(L("\(DisplayFormat.bytes(item.total)) · 已试 \(item.tries) 次"))
                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
        if let complete = snapshot.cached?[item.path], !item.isDirectory {
            Text(complete ? L("已完整下载到这台 Mac") : L("还没有完整下载到这台 Mac"))
                .font(.caption).foregroundStyle(.secondary)
        }
        if let code = item.reasonCode, let diagnosis = ConnectionDiagnosis(rawValue: code) {
            Text(diagnosis.message).font(.caption).foregroundStyle(.secondary).wrappingDescription()
        }
    }

    private func legacyQueue(_ snapshot: MountSnapshot) -> some View {
        Table(snapshot.queue) {
            TableColumn(L("文件")) { item in Text(item.name).lineLimit(1).help(item.name) }.width(min: 180, ideal: 330)
            TableColumn(L("大小")) { Text(DisplayFormat.bytes($0.size)).monospacedDigit() }.width(100)
            TableColumn(L("状态")) { item in
                Text(item.uploading ? L("正在上传") : (item.tries > 0 ? L("等待重试") : L("等待上传")))
                    .foregroundStyle(item.uploading ? Theme.accent : Color.secondary)
            }.width(110)
            TableColumn(L("已试次数")) { Text(String($0.tries)).monospacedDigit() }.width(70)
        }
        .frame(height: min(300, max(150, CGFloat(snapshot.queue.count) * 30 + 40)))
    }

    private var emptyQueue: some View {
        HStack(spacing: 12) {
            Image(systemName: emptyQueueSymbol)
                .font(.title3).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 3) {
                Text(emptyQueueTitle).font(.callout)
                if offlineQueueUnverified {
                    Text(L("请点“连接”，连上后就能看到。")).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .foregroundStyle(.secondary)
        .padding(14)
    }

    private var emptyQueueSymbol: String {
        if offlineQueueUnverified { return "questionmark.circle" }
        guard let snapshot else { return "hourglass" }
        return snapshot.queued + snapshot.uploading > 0 ? "hourglass" : "checkmark.circle"
    }

    private var emptyQueueTitle: String {
        if offlineQueueUnverified { return L("还不清楚有没有文件等待上传") }
        guard let snapshot else { return L("正在读取…") }
        // Counts can arrive a moment before the list of files does.
        return snapshot.queued + snapshot.uploading > 0 ? L("正在读取…") : L("现在没有正在传输的文件")
    }

    private func prioritizedTransfers(_ items: [OfflineTransfer]) -> [OfflineTransfer] {
        // Preserve service order within each group before applying the display limit.
        items.filter { $0.state == "conflict" } + items.filter { $0.state == "verify" } +
            items.filter { $0.state != "conflict" && $0.state != "verify" }
    }

    private func transferSymbol(_ item: OfflineTransfer) -> String {
        switch item.state {
        case "verify": return "checkmark.circle"
        case "retry": return "clock.arrow.circlepath"
        case "uploading": return "arrow.up.circle"
        case "downloading": return "arrow.down.circle"
        default: return item.isDirectory ? "folder" : "doc"
        }
    }

    private func transferLabel(_ item: OfflineTransfer) -> String {
        ConnectionPresentation.transferLabel(item, localize: L, date: { DisplayFormat.date($0) })
    }

    // MARK: Files kept for offline use

    private func offline(_ snapshot: MountSnapshot) -> some View {
        return VStack(alignment: .leading, spacing: 10) {
            SectionHeader(L("断网也能用的文件"))
            Group {
                if snapshot.pinTotal > 0 {
                    pinProgress(snapshot)
                } else {
                    // Same layout as the empty transfer list above it.
                    HStack(spacing: 12) {
                        Image(systemName: "arrow.down.circle").font(.title3)
                        Text(L("还没有设为“断网也能用”的文件或文件夹")).font(.callout)
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(.secondary)
                }
            }
            .card(padding: 14)
            VStack(alignment: .leading, spacing: 4) {
                Text(L("在 Finder 里右键点文件或文件夹，选「下载到这台 Mac，断网也能用」「不再保留在这台 Mac」或「腾出这台 Mac 的空间」。文件旁的小图标表示它是否已下载、是否已同步。"))
                if !snapshot.conditionalWrites {
                    Text(L("这类服务器不能在上传的同时核对版本，所以 Harborleaf 在上传前先检查一次。万一两边同时改了同一个文件，服务器上的版本保持不动，你的修改会另存为旁边的副本，不会丢。"))
                }
            }
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 4)
        }
    }

    @ViewBuilder private func pinProgress(_ snapshot: MountSnapshot) -> some View {
        let missing = max(0, snapshot.pinTotal - snapshot.pinReady)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: missing == 0 ? "checkmark.circle.fill" : "arrow.down.circle")
                    .foregroundStyle(missing == 0 ? Theme.success : Color.secondary)
                Text(ConnectionPresentation.pinLabel(snapshot, missing: missing, localize: L))
                    .font(.callout.monospacedDigit())
            }
            if missing > 0 {
                ProgressView(value: Double(snapshot.pinReady), total: Double(snapshot.pinTotal))
                if let paths = snapshot.missingPins, !paths.isEmpty {
                    DisclosureGroup(L("查看还没下载完的项目")) {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(paths, id: \.self) { path in
                                Text(path.isEmpty ? L("整个连接") : path).font(.caption).wrappingDescription()
                            }
                            if paths.count < missing {
                                Text(L("这里显示 \(paths.count) 项，共 \(missing) 项还没下载完。")).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.top, 4)
                    }
                    .font(.callout)
                }
            }
        }
    }

    // MARK: Details

    /// Settings a person rarely needs to read stay folded away.
    private var configuration: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { showingDetails.toggle() }
            } label: {
                HStack {
                    Text(L("连接的详细信息")).font(.headline)
                    Spacer()
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        .rotationEffect(.degrees(showingDetails ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if showingDetails {
                detailRows.font(.callout).padding(.top, 14)
            }
        }
        .card()
    }

    private var detailRows: some View {
        VStack(alignment: .leading, spacing: 10) {
            detailRow(L("服务器上的文件夹"), profile.remoteDirectoryDescription)
            detailRow(L("Finder 中的名称"), profile.mountFolderName)
            detailRow(L("Finder 中的位置"), localMountDirectory)
            detailRow(L("连接方式"), profile.usesOpenSSH ? L("SFTP · 这台 Mac 已有的 SSH 设置") : profile.kind.title)
            accountRows
            if profile.kind == .ftp { detailRow(L("加密"), profile.ftpTLS ? L("已加密（FTPS）") : L("未加密（FTP）")) }
            detailRow(L("速度设置"), speedDescription)
            detailRow(L("空间上限"), L("最多用 \(profile.cacheGiB) GiB，并始终给磁盘留出 2 GiB · 文件列表每 \(profile.directoryCacheSeconds) 秒更新"))
            detailRow(L("已下载文件的位置"), (snapshot?.engineVersion ?? 1) >= 2 ? model.paths.offline(profile.id).path : model.paths.cache(profile.id).path)
        }
    }

    @ViewBuilder private var accountRows: some View {
        if profile.usesOpenSSH, let options = profile.openSSH {
            detailRow(L("SSH 别名"), options.host)
            detailRow("SSH config", options.configFile.isEmpty ? L("~/.ssh/config（默认）") : options.configFile)
            detailRow("ControlPath", options.controlPath.isEmpty ? L("遵循 SSH config") : options.controlPath)
            detailRow(L("账号与密钥"), L("由这台 Mac 的 SSH 设置管理（/usr/bin/ssh）"))
            detailRow(L("服务器身份"), L("按 known_hosts 严格检查"))
        } else {
            detailRow(L("账号"), profile.username.isEmpty ? L("未设置") : profile.username)
        }
        if profile.kind == .sftp && !profile.usesOpenSSH {
            detailRow(L("服务器身份"), !profile.hostKeys.isEmpty ? L("已确认并记住") : (profile.knownHostsPath.isEmpty ? L("未设置") : profile.knownHostsPath))
        }
    }

    private var speedDescription: String {
        let version = snapshot?.engineVersion ?? profile.engineVersion ?? 1
        let transfers = version >= 2 ? profile.performance.offlineTransferDescription : L("\(profile.performance.transfers) 路传输")
        return L("\(profile.performance.title) · \(transfers) · \(profile.performance.readStreams) 路读取")
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 20) {
            Text(label).foregroundStyle(.secondary).frame(width: 130, alignment: .leading)
            Text(value).wrappingDescription()
        }
    }

    private var footer: some View {
        HStack(spacing: 16) {
            Button(action: logs) { Label(L("查看日志"), systemImage: "doc.text.magnifyingglass") }
            Button { model.showTroubleshooting() } label: { Label(L("查看帮助"), systemImage: "questionmark.circle") }
            Button { model.openTroubleshooter(profile.id) } label: { Label(L("排障助手"), systemImage: "stethoscope") }
            Spacer()
            StatusSampleTime(samples: model.statusSampleTimes, connectionID: profile.id)
        }
        .buttonStyle(.link).font(.callout)
        .padding(.horizontal, 4)
    }
}

private struct StatusSampleTime: View {
    @Environment(\.harborleafLocalizer) private var L
    @ObservedObject var samples: StatusSampleTimes
    let connectionID: UUID

    var body: some View {
        if let sampled = samples.dates[connectionID] {
            Text(L("状态更新于 \(DisplayFormat.date(sampled, time: .standard))"))
                .font(.caption).foregroundStyle(.tertiary)
        }
    }
}

private struct TrashPanel: View {
    @Environment(\.harborleafLocalizer) private var L
    @ObservedObject var model: AppModel
    let profile: ConnectionProfile
    private var items: [TrashItem] { model.trashItems[profile.id] ?? [] }
    private var loading: Bool { model.trashLoadingIDs.contains(profile.id) }
    @State private var confirmingAll = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(L("旧版回收记录")) {
                if loading { ProgressView().controlSize(.small) }
                if items.count > 1 {
                    Button(L("全部恢复…")) { confirmingAll = true }
                        .disabled(profile.readOnly || loading || model.isBusy(profile.id) || !model.trashRestoringIDs.isEmpty)
                }
                Button(L("刷新")) { Task { await model.refreshTrash(profile.id) } }
                    .disabled(loading || model.isBusy(profile.id))
            }
            VStack(alignment: .leading, spacing: 10) {
                Text(L("旧版本保留的回收内容可恢复到原路径；不会覆盖同名文件。"))
                    .font(.caption).foregroundStyle(.secondary).wrappingDescription()
                if let error = model.trashErrors[profile.id] {
                    Notice(error, symbol: "exclamationmark.triangle.fill", color: .orange)
                }
                ForEach(items) { item in
                    HStack(alignment: .center, spacing: 12) {
                        Image(systemName: item.isDirectory ? "folder" : "doc").foregroundStyle(.secondary).frame(width: 18)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.originalPath).font(.callout.weight(.medium)).wrappingDescription()
                            Text("\(item.isDirectory ? L("目录") : DisplayFormat.bytes(item.size)) · \(item.deletedAt)")
                                .font(.caption).foregroundStyle(.secondary).wrappingDescription()
                        }
                        if model.trashRestoringIDs.contains(item.id) { ProgressView().controlSize(.small) }
                        Button(L("恢复")) { Task { await model.restoreTrash(item, id: profile.id) } }
                            .disabled(profile.readOnly || model.isBusy(profile.id) || loading || model.trashRestoringIDs.contains(item.id))
                    }
                    if item.id != items.last?.id { Divider() }
                }
            }
            .card()
        }
        .confirmationDialog(L("把这 \(items.count) 项都恢复到原来的位置？"), isPresented: $confirmingAll, titleVisibility: .visible) {
            Button(L("全部恢复")) { Task { await model.restoreAllTrash(profile.id) } }
            Button(L("取消"), role: .cancel) {}
        } message: {
            Text(L("每一项都恢复到它原来的路径，不会覆盖同名文件。恢复不了的会留在列表里，并告诉你原因。"))
        }
    }
}
