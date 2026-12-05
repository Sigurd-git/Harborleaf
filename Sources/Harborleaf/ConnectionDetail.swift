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
                VStack(alignment: .leading, spacing: 24) {
                    header
                    VStack(alignment: .leading, spacing: 8) {
                        statusCard
                        if let error = model.engineError {
                            Notice(error, symbol: "exclamationmark.triangle.fill", color: .orange)
                        }
                        if let snapshot { statusMessages(snapshot) }
                        finderNotice
                    }
                    if let measured = measuredSnapshot { stats(measured) }
                    queue
                    // Nothing here can be used until the connection is up, so it stays out of the way.
                    if let snapshot, snapshot.engineVersion >= 2, snapshot.phase == .mounted { offline(snapshot) }
                    if let snapshot, snapshot.engineVersion >= 2,
                       model.trashItems[profile.id]?.isEmpty == false || model.trashErrors[profile.id] != nil {
                        TrashPanel(model: model, profile: profile)
                    }
                    configuration
                    footer
                }
                // Bound the content before asking Text for its full height. A
                // long description must not widen the vertical scroll content.
                .frame(width: max(0, min(viewport.size.width, 840) - 64), alignment: .leading)
                .padding(.horizontal, 32).padding(.vertical, 26).frame(maxWidth: .infinity, alignment: .top)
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
        HStack(alignment: .center, spacing: 14) {
            IconTile(symbol: Theme.icon(profile.kind), size: 52, color: Theme.color(snapshot))
            VStack(alignment: .leading, spacing: 4) {
                Text(profile.name).font(.title.bold()).wrappingDescription()
                Text(subtitle).font(.callout).foregroundStyle(.secondary).wrappingDescription()
            }
            StatusPill(text: snapshot?.statusTitle ?? L("等待读取状态"), color: Theme.color(snapshot))
        }
    }

    private var subtitle: String {
        var parts = [profile.displayEndpoint, profile.kind.title]
        if profile.readOnly { parts.append(L("只读")) }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    // MARK: Status card

    /// The one thing most worth doing now. Other actions stay reachable, but
    /// only this one gets the prominent button.
    private enum Step { case reading, working, failed, connect, paused, saveFailed, conflicts, space, stuck, syncPaused, offline, uploading, ready }

    private struct StatusLook {
        var symbol: String
        var color: Color
        var title: String
        var detail: String
        var button: (String, () -> Void)?
    }

    private var step: Step {
        guard let snapshot else { return .reading }
        if model.isBusy(profile.id) || [.connecting, .recovering, .draining].contains(snapshot.phase) { return .working }
        if snapshot.phase == .failed { return .failed }
        if snapshot.phase != .mounted { return .connect }
        if snapshot.identityBlocked { return .paused }
        if snapshot.lastSaveFailedAt != nil { return .saveFailed }
        if snapshot.conflicts > 0 { return .conflicts }
        if snapshot.outOfSpace { return .space }
        if snapshot.actionableTransfers > 0 { return .stuck }
        guard snapshot.engineVersion >= 2 else { return .ready }
        if snapshot.paused { return .syncPaused }
        if !snapshot.online { return .offline }
        if snapshot.queued + snapshot.uploading + (snapshot.retrying ?? 0) + (snapshot.verifying ?? 0) > 0 { return .uploading }
        return .ready
    }

    private func look(_ step: Step) -> StatusLook {
        let id = profile.id
        let open: () -> Void = { model.openFinder(id) }
        let connect: () -> Void = { Task { await model.perform(.connect, id: id) } }
        let resume: () -> Void = { Task { await model.perform(.resume, id: id) } }
        let recover: () -> Void = { model.recoveryID = id }
        let help: () -> Void = { model.showTroubleshooting() }
        let makeRoom: () -> Void = { model.chooseItemsToFreeSpace(id) }
        let finder: (String, () -> Void)? = (L("在 Finder 中打开"), open)
        switch step {
        case .reading:
            return StatusLook(symbol: "hourglass", color: .secondary, title: L("正在读取状态…"), detail: "", button: nil)
        case .working:
            return StatusLook(symbol: "hourglass", color: .orange, title: model.busyLabels[profile.id] ?? L("正在处理…"), detail: L("请稍等。"), button: nil)
        case .failed:
            let message = snapshot?.message ?? ""
            return StatusLook(symbol: "exclamationmark.triangle.fill", color: .red, title: L("没有连上"),
                              detail: message.isEmpty ? L("请点“重新连接”再试一次；还是不行的话，点下面的“查看帮助”。") : message,
                              button: model.canConnect(id) ? (L("重新连接"), connect) : nil)
        case .connect:
            let again = model.isReconnection(profile.id)
            return StatusLook(symbol: "link", color: .secondary, title: L("还没有连接"),
                              detail: again ? L("点“重新连接”，继续使用已下载的文件，并上传还没传完的修改。") : L("点“连接”后，服务器上的文件会出现在 Finder 里。"),
                              button: model.canConnect(id) ? (again ? L("重新连接") : L("连接"), connect) : nil)
        case .paused:
            return StatusLook(symbol: "pause.fill", color: .orange, title: L("同步暂停了"),
                              detail: L("这次连到的服务器地址和上次不一样。已下载的文件仍可打开，新的修改暂时不会上传。"),
                              button: (L("查看怎么恢复"), recover))
        case .saveFailed:
            let name = snapshot?.lastSaveFailurePath.map { "「\($0)」" } ?? L("有个文件")
            let reason = snapshot?.lastSaveFailureCode == "local_space"
                ? L("没有存上，因为这台 Mac 的空间不够。请先腾出空间，或在编辑它的应用里另存到别处。")
                : L("没有存上。如果它还开着，请先在编辑它的应用里另存到这台 Mac 的普通文件夹。")
            return StatusLook(symbol: "exclamationmark.octagon.fill", color: .red, title: L("最近一次保存没有完成"),
                              detail: name + reason, button: (L("查看帮助"), help))
        case .conflicts:
            return StatusLook(symbol: "arrow.triangle.branch", color: .orange, title: L("\(snapshot?.conflicts ?? 0) 个文件等你选择"),
                              detail: L("它们在服务器上和这台 Mac 上都被改过。两个版本都还在，选一下留哪个就行。"), button: (L("去选择"), recover))
        case .space:
            let shortfall = snapshot?.spaceShortfallBytes.flatMap { $0 > 0 ? L("请再腾出至少 \(DisplayFormat.bytes($0))。") : nil } ?? ""
            return StatusLook(symbol: "internaldrive.fill", color: .orange, title: L("这台 Mac 的空间不够了"),
                              detail: L("新的下载已暂停。") + shortfall, button: (L("腾出空间…"), makeRoom))
        case .stuck:
            return StatusLook(symbol: "exclamationmark.triangle.fill", color: .orange, title: L("\(snapshot?.actionableTransfers ?? 0) 个文件没有传完"),
                              detail: L("原因写在下面“正在传输的文件”里。"), button: (L("查看帮助"), help))
        case .syncPaused:
            return StatusLook(symbol: "pause.fill", color: .secondary, title: L("同步已暂停"),
                              detail: profile.readOnly ? L("这个连接是只读的。") : L("已下载的文件仍可打开和保存，修改会在继续同步后上传。"),
                              button: (L("继续同步"), resume))
        case .offline:
            return StatusLook(symbol: "wifi.slash", color: .secondary, title: L("现在连不上服务器"),
                              detail: L("已下载的文件照常可用，联网后会自动同步。"), button: finder)
        case .uploading:
            let waiting = (snapshot?.queued ?? 0) + (snapshot?.uploading ?? 0)
            let detail = (snapshot?.verifying ?? 0) > 0 ? L("正在确认服务器是否已收到文件，稍等即可。")
                : ((snapshot?.retrying ?? 0) > 0 ? L("有修改上次没传成功，稍后会自动再试。") : L("修改已保存在这台 Mac，会自动上传，不用等。"))
            return StatusLook(symbol: "arrow.up", color: Theme.accent, title: waiting > 0 ? L("正在上传 \(waiting) 个文件") : L("正在同步"),
                              detail: detail, button: finder)
        case .ready:
            return StatusLook(symbol: "checkmark", color: Theme.accent, title: L("已连接，一切正常"),
                              detail: L("文件在 Finder 里的“\(profile.mountFolderName)”。你的修改会自动上传。"), button: finder)
        }
    }

    private var statusCard: some View {
        let step = self.step
        let look = self.look(step)
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return HStack(alignment: .center, spacing: 16) {
            if step == .working {
                Circle().fill(look.color.opacity(0.15)).frame(width: 46, height: 46)
                    .overlay { ProgressView().controlSize(.small) }
            } else {
                SymbolDisc(symbol: look.symbol, size: 46, color: look.color)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(look.title).font(.title3.weight(.semibold)).wrappingDescription()
                if !look.detail.isEmpty {
                    Text(look.detail).font(.callout).foregroundStyle(.secondary).wrappingDescription()
                }
            }
            if let button = look.button {
                Button(button.0, action: button.1).buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(model.isBusy(profile.id))
            }
        }
        .padding(18).frame(maxWidth: .infinity, alignment: .leading)
        .background(look.color.opacity(0.09), in: shape)
        .overlay(shape.strokeBorder(look.color.opacity(0.16)))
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
        if snapshot.identityBlocked, step != .paused {
            Notice(L("同步暂停了：这次连到的服务器地址和上次不一样。已下载的文件仍可打开，新的修改暂时不会上传。"), symbol: "pause.circle.fill", color: .orange) {
                Button(L("查看怎么恢复")) { model.recoveryID = profile.id }
            }
        }
        connectivityMessage(snapshot, step: step)
        if snapshot.conflicts > 0, !snapshot.identityBlocked, step != .conflicts {
            Notice(L("\(snapshot.conflicts) 个文件在服务器上和这台 Mac 上都被改过，等你选择留哪个。"), symbol: "arrow.triangle.branch", color: .orange) {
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
        if snapshot.identityBlocked {
            // A sync paused by a changed server address is already explained above;
            // "paused" and "offline" would only repeat it in other words.
            EmptyView()
        } else if snapshot.phase == .mounted, snapshot.engineVersion >= 2 {
            if snapshot.paused, step != .syncPaused {
                Notice(profile.readOnly ? L("同步已暂停。这个连接是只读的。") : L("同步已暂停。已下载的文件仍可打开和保存，修改会在继续同步后上传。"),
                       symbol: "pause.circle.fill", color: .secondary)
            } else if !snapshot.online, step != .offline {
                Notice(L("现在连不上服务器。已下载的文件照常可用，联网后会自动同步。"), symbol: "wifi.slash", color: .secondary)
            }
        } else if snapshot.engineVersion < 2 && !snapshot.lastError.isEmpty {
            Notice(snapshot.lastError, symbol: "exclamationmark.triangle.fill", color: .orange)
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
        return HStack(spacing: 0) {
            stat(L("等待上传"), String(snapshot.queued))
            Divider()
            stat(L("正在上传"), String(snapshot.uploading))
            Divider()
            stat(L("需要你处理"), String(attention), warning: attention > 0)
            Divider()
            stat(L("传输速度"), DisplayFormat.speed(snapshot.speed))
            Divider()
            stat(L("占用这台 Mac"), DisplayFormat.bytes(snapshot.bytesUsed))
            Divider()
            stat(L("已传输"), DisplayFormat.bytes(snapshot.bytesTransferred))
        }
        .fixedSize(horizontal: false, vertical: true)
        .card(padding: 0)
    }

    private func stat(_ title: String, _ value: String, warning: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value).font(.system(size: 18, weight: .semibold, design: .rounded)).monospacedDigit()
                .foregroundStyle(warning ? Color.orange : Color.primary).lineLimit(1).minimumScaleFactor(0.6)
            Text(title).font(.caption).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12).padding(.vertical, 12)
    }

    // MARK: Files in flight

    private var queue: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(L("正在传输的文件")) {
                if model.canRetry(profile.id) {
                    Button { Task { await model.perform(.retry, id: profile.id) } } label: { Label(L("没传完的再试一次"), systemImage: "arrow.clockwise") }
                }
                Button { model.chooseUpload(profile.id) } label: { Label(L("上传文件…"), systemImage: "square.and.arrow.up") }
                    .disabled(!model.canUpload(profile.id))
            }
            if let snapshot, snapshot.engineVersion >= 2, !snapshot.transferItems.isEmpty {
                transfers(snapshot)
            } else if let snapshot, !snapshot.queue.isEmpty {
                legacyQueue(snapshot)
            } else {
                emptyQueue
            }
        }
    }

    private func transfers(_ snapshot: MountSnapshot) -> some View {
        let shown = Array(prioritizedTransfers(snapshot.transferItems).prefix(100))
        return VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(shown) { item in
                    transferRow(item, snapshot)
                    if item.id != shown.last?.id { Divider() }
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 4)
            .card(padding: 0)
            if snapshot.transferItems.count > 100 {
                Text(L("只显示前 100 个，需要你选择的排在最前。")).font(.caption).foregroundStyle(.secondary).padding(.horizontal, 4)
            }
        }
    }

    private func transferRow(_ item: OfflineTransfer, _ snapshot: MountSnapshot) -> some View {
        let conflict = item.state == "conflict"
        return VStack(alignment: .leading, spacing: 6) {
            if conflict {
                HStack {
                    Spacer()
                    Chip(text: transferLabel(item), color: .orange)
                }
                ConflictDetails(model: model, profile: profile, snapshot: snapshot, item: item)
            } else {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: transferSymbol(item)).foregroundStyle(Theme.accent).frame(width: 18)
                    Text(item.path).font(.callout).wrappingDescription()
                    Text(transferLabel(item)).font(.caption).foregroundStyle(.secondary)
                }
                transferFacts(item, snapshot).padding(.leading, 28)
            }
        }
        .padding(.vertical, 10)
    }

    @ViewBuilder private func transferFacts(_ item: OfflineTransfer, _ snapshot: MountSnapshot) -> some View {
        if item.total > 0, item.bytes > 0 {
            ProgressView(value: Double(min(item.bytes, item.total)), total: Double(item.total))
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
        .clipShape(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous).strokeBorder(Theme.hairline))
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
        .card(padding: 14)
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
        switch item.state {
        case "conflict": return L("等你选择")
        case "verify": return L("正在确认服务器是否已收到文件")
        case "retry":
            if let next = item.nextAttemptAt {
                return L("等待自动重试 · ") + Date(timeIntervalSince1970: Double(next)).formatted(date: .omitted, time: .shortened)
            }
            return L("等待自动重试")
        case "uploading": return item.total > 0 && item.bytes >= item.total ? L("正在确认服务器结果") : L("正在同步")
        case "downloading": return L("正在下载")
        default: return L("等待同步")
        }
    }

    // MARK: Files kept for offline use

    private func offline(_ snapshot: MountSnapshot) -> some View {
        let unavailable = snapshot.phase != .mounted || model.isBusy(profile.id)
        return VStack(alignment: .leading, spacing: 10) {
            SectionHeader(L("断网也能用的文件")) {
                if !snapshot.identityBlocked {
                    Button { Task { await model.perform(snapshot.paused ? .resume : .pause, id: profile.id) } } label: {
                        Label(snapshot.paused ? L("继续同步") : L("暂停同步"), systemImage: snapshot.paused ? "play.fill" : "pause.fill")
                    }
                    .disabled(unavailable)
                }
            }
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
            .card()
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
        let remaining = snapshot.identityBlocked ? L("要等同步恢复") :
            (snapshot.outOfSpace ? L("要等腾出空间") :
                (snapshot.paused ? L("要等继续同步") : (snapshot.online ? L("正在下载") : L("要等联网"))))
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: missing == 0 ? "checkmark.circle.fill" : "arrow.down.circle")
                    .foregroundStyle(missing == 0 ? Theme.accent : Color.secondary)
                Text(missing == 0 ? L("\(snapshot.pinReady) 个文件和文件夹已下载，断网也能用") :
                    L("已下载 \(snapshot.pinReady) / \(snapshot.pinTotal)，还有 \(missing) 项\(remaining)"))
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
            Spacer()
            if let sampled = model.sampleDates[profile.id] {
                Text(L("状态更新于 \(sampled.formatted(date: .omitted, time: .standard))"))
                    .font(.caption).foregroundStyle(.tertiary)
            }
        }
        .buttonStyle(.link).font(.callout)
        .padding(.horizontal, 4)
    }
}

private struct TrashPanel: View {
    @Environment(\.harborleafLocalizer) private var L
    @ObservedObject var model: AppModel
    let profile: ConnectionProfile
    private var items: [TrashItem] { model.trashItems[profile.id] ?? [] }
    private var loading: Bool { model.trashLoadingIDs.contains(profile.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionHeader(L("旧版回收记录")) {
                if loading { ProgressView().controlSize(.small) }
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
    }
}
