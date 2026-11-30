import AppKit
import CloudMountCore
import SwiftUI

enum Theme {
    static let accent = Color(red: 0.04, green: 0.62, blue: 0.65)
    static func color(_ phase: MountPhase) -> Color {
        switch phase {
        case .mounted: return accent
        case .failed: return .red
        case .connecting, .recovering, .draining: return .orange
        case .disconnected: return .secondary
        }
    }
    static func color(_ snapshot: MountSnapshot?) -> Color {
        guard let snapshot else { return .secondary }
        if snapshot.lastSaveFailedAt != nil { return .red }
        if snapshot.identityBlocked || snapshot.actionableTransfers > 0 || snapshot.conflicts > 0 || snapshot.outOfSpace {
            return .orange
        }
        if snapshot.phase == .mounted && snapshot.engineVersion >= 2 && (!snapshot.online || snapshot.paused) {
            return .secondary
        }
        return color(snapshot.phase)
    }
    static func icon(_ kind: RemoteProtocol) -> String {
        switch kind {
        case .webdav: return "globe"
        case .ftp: return "arrow.up.arrow.down.square"
        case .sftp: return "lock.shield"
        }
    }
}

struct MainView: View {
    @ObservedObject var model: AppModel

    private var rootNotice: Binding<AppNotice?> {
        Binding(get: { model.editor == nil && model.recoveryID == nil ? model.notice : nil }, set: { model.notice = $0 })
    }
    private var logProfile: Binding<ConnectionProfile?> {
        Binding(get: { model.profiles.first { $0.id == model.logID } }, set: { model.logID = $0?.id })
    }
    private var recoveryProfile: Binding<ConnectionProfile?> {
        Binding(get: { model.profiles.first { $0.id == model.recoveryID } }, set: { model.recoveryID = $0?.id })
    }

    var body: some View {
        NavigationSplitView {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Image(systemName: "externaldrive.badge.icloud").font(.title2).foregroundStyle(Theme.accent)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("CloudMount").font(.headline)
                        Text("\(model.mountedCount) 个已连接").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                }.padding(18)
                List(selection: $model.selection) {
                    Section("连接") {
                        ForEach(model.profiles) { profile in
                            ConnectionRow(profile: profile, snapshot: model.snapshots[profile.id],
                                          busy: model.busyIDs.contains(profile.id))
                                .tag(profile.id)
                                .contextMenu {
                                    ConnectionActions(model: model, profile: profile, logs: { model.logID = profile.id })
                                }
                        }
                    }
                }.listStyle(.sidebar)
                Divider()
                VStack(spacing: 10) {
                    HStack {
                        Label("等待 / 正在上传", systemImage: "arrow.up.circle")
                        Spacer()
                        Text("\(model.pendingCount)").monospacedDigit()
                    }.font(.caption).foregroundStyle(.secondary)
                    if model.attentionCount > 0 {
                        HStack {
                            Label("需要你处理", systemImage: "exclamationmark.triangle")
                            Spacer()
                            Text("\(model.attentionCount)").monospacedDigit()
                        }.font(.caption).foregroundStyle(.red)
                    }
                    Button { model.newProfile() } label: {
                        Label("新建连接", systemImage: "plus").frame(maxWidth: .infinity)
                    }.disabled(!model.storageReady || model.blocked)
                }.padding(16)
            }.navigationSplitViewColumnWidth(min: 240, ideal: 260, max: 340)
        } detail: {
            if let fatal = model.fatalError {
                UnavailableView(title: "无法启动 CloudMount", message: fatal, fatal: true)
            } else if model.booting {
                VStack(spacing: 16) {
                    ProgressView().controlSize(.large)
                    Text(model.activity).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !model.storageReady {
                UnavailableView(title: "连接文件无法载入", message: "请检查连接文件与访问权限。为避免覆盖原文件，保存操作已停用。\n\(model.paths.profiles.path)", fatal: false)
            } else if let profile = model.selectedProfile {
                ConnectionDetail(model: model, profile: profile) { model.logID = profile.id }
            } else if model.profiles.isEmpty {
                OnboardingView(model: model)
            } else {
                ContentUnavailableView("选择一个连接", systemImage: "externaldrive.badge.icloud",
                                       description: Text("在左边选一个连接，查看它的状态和正在传输的文件。"))
            }
        }
        .navigationTitle(model.selectedProfile?.name ?? "CloudMount")
        .toolbar {
            // One button for what the connection needs now; everything else is under "更多".
            ToolbarItemGroup(placement: .primaryAction) {
                if let profile = model.selectedProfile {
                    if model.snapshots[profile.id]?.phase == .mounted {
                        Button { model.openFinder(profile.id) } label: { Label("在 Finder 中打开", systemImage: "folder") }
                            .help("在 Finder 里查看这个连接的文件").disabled(model.isBusy(profile.id))
                    } else {
                        Button { Task { await model.perform(.connect, id: profile.id) } } label: {
                            Label(model.isReconnection(profile.id) ? "重新连接" : "连接", systemImage: "link.circle")
                        }.help("连上服务器，让文件出现在 Finder 里").disabled(!model.canConnect(profile.id))
                    }
                    Menu {
                        ConnectionActions(model: model, profile: profile, logs: { model.logID = profile.id })
                    } label: { Label("更多", systemImage: "ellipsis.circle") }
                        .help("编辑、上传、断开连接等")
                }
                Button { model.newProfile() } label: { Label("新建连接", systemImage: "plus") }
                    .help("新建连接（⌘N）").disabled(!model.storageReady || model.blocked)
            }
        }
        .labelStyle(.titleAndIcon)
        .safeAreaInset(edge: .bottom) {
            if model.quitting {
                HStack(spacing: 12) {
                    ProgressView().controlSize(.small)
                    Text(model.activity)
                    Spacer()
                }.padding(14).background(.bar)
            }
        }
        .sheet(item: $model.editor) { ProfileEditor(model: model, draft: $0) }
        .sheet(item: recoveryProfile) { RecoveryPanel(model: model, profile: $0) }
        .sheet(item: logProfile) { LogViewer(profile: $0, paths: model.paths) }
        .sheet(isPresented: $model.showingGuide) {
            WelcomeGuide(start: { model.finishGuide(); model.newProfile() }, close: { model.finishGuide() })
        }
        .alert(item: rootNotice) { notice in
            Alert(title: Text(notice.title), message: Text(notice.message), dismissButton: .default(Text("知道了")))
        }
        .confirmationDialog(model.deletion.map { "删除“\($0.name)”？" } ?? "删除连接？",
                            isPresented: Binding(get: { model.deletion != nil }, set: { if !$0 { model.deletion = nil } }),
                            titleVisibility: .visible) {
            if let profile = model.deletion {
                Button("删除连接，保留已下载的文件") {
                    model.deletion = nil
                    Task { await model.deleteProfile(profile, keepCache: true) }
                }
                Button("删除连接，并把已下载的文件移到废纸篓", role: .destructive) {
                    model.deletion = nil
                    Task { await model.deleteProfile(profile, keepCache: false) }
                }
            }
            Button("取消", role: .cancel) { model.deletion = nil }
        } message: {
            Text("删除后，这个连接不再同步。这台 Mac 上可能还有没上传的修改，建议保留已下载的文件。这个操作只影响这台 Mac，服务器上的文件不会动。")
        }
        .tint(Theme.accent)
        .frame(minWidth: 960, minHeight: 650)
    }
}

/// Everything that can be done with one connection, in the same order wherever it is offered.
struct ConnectionActions: View {
    @ObservedObject var model: AppModel
    let profile: ConnectionProfile
    let logs: () -> Void

    var body: some View {
        let mounted = model.snapshots[profile.id]?.phase == .mounted
        Button(model.isReconnection(profile.id) ? "重新连接" : "连接") { Task { await model.perform(.connect, id: profile.id) } }
            .disabled(!model.canConnect(profile.id))
        Button("在 Finder 中打开") { model.openFinder(profile.id) }.disabled(!mounted || model.isBusy(profile.id))
        Button("断开连接") { Task { await model.perform(.disconnect, id: profile.id) } }
            .disabled(!model.hasConnection(profile.id) || model.isBusy(profile.id))
        Divider()
        Button("上传文件…") { model.chooseUpload(profile.id) }.disabled(!model.canUpload(profile.id))
        Button("刷新文件列表") { Task { await model.perform(.refresh, id: profile.id) } }
            .disabled(!model.hasConnection(profile.id) || model.isBusy(profile.id))
        Button("没传完的再试一次") { Task { await model.perform(.retry, id: profile.id) } }.disabled(!model.canRetry(profile.id))
        Divider()
        Button("编辑连接…") { Task { await model.editProfile(profile.id) } }.disabled(!model.canEdit(profile.id))
        Button("查看日志") { logs() }
        Button("查看帮助") { model.showTroubleshooting() }
        Divider()
        Button("删除连接…", role: .destructive) { model.deletion = profile }
            .disabled(model.isBusy(profile.id) || !model.storageReady)
    }
}

private struct ConnectionRow: View {
    let profile: ConnectionProfile
    let snapshot: MountSnapshot?
    let busy: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: Theme.icon(profile.kind)).font(.title3).foregroundStyle(Theme.accent)
                .frame(width: 28, height: 36)
            VStack(alignment: .leading, spacing: 5) {
                Text(profile.name).font(.system(.body, weight: .medium)).lineLimit(1)
                Text(profile.displayEndpoint).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                HStack(spacing: 5) {
                    Circle().fill(Theme.color(snapshot)).frame(width: 6, height: 6)
                    Text(snapshot?.statusTitle ?? "等待读取状态")
                    }.font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if busy { ProgressView().controlSize(.mini) }
            else if let snapshot, snapshot.queued + snapshot.uploading > 0 {
                Text("\(snapshot.queued + snapshot.uploading)").font(.caption.monospacedDigit())
                    .padding(.horizontal, 7).padding(.vertical, 3).background(.quaternary, in: Capsule())
            }
        }.padding(.vertical, 6)
    }
}

private struct OnboardingView: View {
    @ObservedObject var model: AppModel
    private let descriptions: [RemoteProtocol: String] = [
        .webdav: "网盘和很多 NAS 用这种方式。地址通常以 https:// 开头。",
        .ftp: "老式的文件服务器。你会有一个地址、用户名和密码。",
        .sftp: "学校、实验室和公司的服务器常用这种方式，也就是平时说的 SSH。"
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                Image(systemName: "externaldrive.badge.icloud")
                    .font(.system(size: 62, weight: .light)).foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 12) {
                    Text("让服务器上的文件，\n出现在 Finder 里。").font(.system(size: 34, weight: .semibold))
                    Text("只要三步：添加一个连接，点“连接”，然后像平常一样在 Finder 里打开和修改文件。修改会自动上传。")
                        .foregroundStyle(.secondary).font(.body).fixedSize(horizontal: false, vertical: true)
                    Button("看一遍使用引导") { model.showingGuide = true }.buttonStyle(.link)
                }
                Text("你的服务器是哪一种？").font(.headline)
                HStack(alignment: .top, spacing: 14) {
                    ForEach(RemoteProtocol.allCases, id: \.self) { kind in
                        Button { model.newProfile(kind: kind) } label: {
                            VStack(alignment: .leading, spacing: 16) {
                                Image(systemName: Theme.icon(kind)).font(.title).foregroundStyle(Theme.accent)
                                Text(kind.title).font(.headline).foregroundStyle(.primary)
                                Text(descriptions[kind] ?? "").font(.callout).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, minHeight: 72, alignment: .topLeading)
                                Label("添加这种连接", systemImage: "arrow.right").font(.callout.weight(.medium)).foregroundStyle(Theme.accent)
                            }.padding(22).frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 16))
                                .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.quaternary))
                        }.buttonStyle(.plain).disabled(model.blocked)
                    }
                }
                Label("不确定选哪种？问一下给你账号的人。关掉这个窗口后，CloudMount 仍在屏幕顶部的菜单栏里。", systemImage: "questionmark.circle")
                    .font(.caption).foregroundStyle(.secondary)
                if let error = model.engineError {
                    Label(error, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
                }
            }.padding(40).frame(maxWidth: 900, alignment: .leading).frame(maxWidth: .infinity)
        }
    }
}

private struct UnavailableView: View {
    let title: String
    let message: String
    let fatal: Bool

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "exclamationmark.lock").font(.system(size: 48)).foregroundStyle(.orange)
            Text(title).font(.title2.bold())
            Text(message).multilineTextAlignment(.center).textSelection(.enabled).foregroundStyle(.secondary)
                .frame(maxWidth: 530)
            if fatal { Button("退出此实例") { NSApp.terminate(nil) }.buttonStyle(.borderedProminent) }
        }.padding(36).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct ConnectionDetail: View {
    @ObservedObject var model: AppModel
    let profile: ConnectionProfile
    let logs: () -> Void
    private var snapshot: MountSnapshot? { model.snapshots[profile.id] }
    private var measuredSnapshot: MountSnapshot? {
        guard let snapshot, [.mounted, .draining].contains(snapshot.phase), !model.reconnectableIDs.contains(profile.id) else { return nil }
        return snapshot
    }
    private var isLive: Bool { model.hasConnection(profile.id) }
    @State private var showingDetails = false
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
                    nextStep
                    if let error = model.engineError { banner(error, systemImage: "exclamationmark.triangle", color: .orange) }
                    if let snapshot { statusMessages(snapshot) }
                    if let notice = model.finderNotice, notice.connectionID == profile.id {
                        HStack {
                            banner(notice.message, systemImage: "exclamationmark.triangle", color: .orange)
                            if let path = notice.filePath {
                                Button("在 Finder 中显示") { model.revealFiles([path], connectionID: profile.id) }
                            }
                            Button("知道了") { model.finderNotice = nil }
                        }
                    }
                    stats
                    if measuredSnapshot == nil {
                        Text("现在没有连上，所以这些数字显示为 —。已下载的文件和没上传的修改都还在，重新连接后会继续。")
                            .font(.caption).foregroundStyle(.secondary).wrappingDescription()
                    }
                    configuration
                    if let snapshot, snapshot.engineVersion >= 2 { offline(snapshot) }
                    if let snapshot, snapshot.engineVersion >= 2,
                       model.trashItems[profile.id]?.isEmpty == false || model.trashErrors[profile.id] != nil {
                        TrashPanel(model: model, profile: profile)
                    }
                    queue
                    HStack {
                        Button(action: logs) { Label("查看日志", systemImage: "doc.text.magnifyingglass") }
                        Spacer()
                        if let sampled = model.sampleDates[profile.id] {
                            Text("状态更新于 \(sampled.formatted(date: .omitted, time: .standard))")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                // Bound the content before asking Text for its full height. A
                // long description must not widen the vertical scroll content.
                .frame(width: max(0, min(viewport.size.width, 1200) - 60), alignment: .leading)
                .padding(30).frame(maxWidth: .infinity, alignment: .top)
            }
        }
        .task(id: "\(profile.id):\(snapshot?.engineVersion ?? 0):\(snapshot?.phase == .mounted)") {
            if let snapshot, snapshot.engineVersion >= 2, snapshot.phase == .mounted {
                await model.refreshTrash(profile.id)
            }
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 18) {
            Image(systemName: Theme.icon(profile.kind)).font(.system(size: 28)).foregroundStyle(Theme.accent)
                .frame(width: 62, height: 62).background(Theme.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 16))
            VStack(alignment: .leading, spacing: 8) {
                Text(profile.name).font(.title.bold()).wrappingDescription()
                Text(profile.displayEndpoint).foregroundStyle(.secondary).wrappingDescription()
                HStack(spacing: 8) {
                    Circle().fill(Theme.color(snapshot)).frame(width: 7, height: 7)
                    Text(snapshot?.statusTitle ?? "等待读取状态").font(.callout.weight(.medium))
                    if profile.readOnly { Text("· 只读").font(.callout).foregroundStyle(.secondary) }
                }
            }
            Spacer()
        }
    }

    /// The one thing most worth doing now. Other actions stay reachable, but
    /// only this one gets the prominent button.
    private enum Step { case reading, working, failed, connect, paused, saveFailed, conflicts, space, stuck, syncPaused, offline, uploading, ready }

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

    private var nextStep: some View {
        let id = profile.id
        let open: () -> Void = { model.openFinder(id) }
        let connect: () -> Void = { Task { await model.perform(.connect, id: id) } }
        let resume: () -> Void = { Task { await model.perform(.resume, id: id) } }
        let recover: () -> Void = { model.recoveryID = id }
        let help: () -> Void = { model.showTroubleshooting() }
        let makeRoom: () -> Void = { model.chooseOfflineItems(id, action: .evict) }
        let finder: (String, () -> Void)? = ("在 Finder 中打开", open)
        let look: (symbol: String, color: Color, title: String, detail: String, button: (String, () -> Void)?)
        switch step {
        case .reading:
            look = ("hourglass", .secondary, "正在读取状态…", "", nil)
        case .working:
            look = ("hourglass", .orange, model.busyLabels[profile.id] ?? "正在处理…", "请稍等。", nil)
        case .failed:
            look = ("exclamationmark.triangle", .orange, "没有连上",
                    snapshot?.message.isEmpty == false ? snapshot!.message : "请点“重新连接”再试一次；还是不行的话，点下面的“查看帮助”。",
                    model.canConnect(id) ? ("重新连接", connect) : nil)
        case .connect:
            let again = model.isReconnection(profile.id)
            look = ("link.circle", .secondary, "还没有连接",
                    again ? "点“重新连接”，继续使用已下载的文件，并上传还没传完的修改。" : "点“连接”后，服务器上的文件会出现在 Finder 里。",
                    model.canConnect(id) ? (again ? "重新连接" : "连接", connect) : nil)
        case .paused:
            look = ("pause.circle", .orange, "同步暂停了", "这次连到的服务器地址和上次不一样。已下载的文件仍可打开，新的修改暂时不会上传。",
                    ("查看怎么恢复", recover))
        case .saveFailed:
            let name = snapshot?.lastSaveFailurePath.map { "「\($0)」" } ?? "有个文件"
            look = ("exclamationmark.octagon", .red, "最近一次保存没有完成",
                    name + (snapshot?.lastSaveFailureCode == "local_space" ? "没有存上，因为这台 Mac 的空间不够。请先腾出空间，或在编辑它的应用里另存到别处。"
                            : "没有存上。如果它还开着，请先在编辑它的应用里另存到这台 Mac 的普通文件夹。"),
                    ("查看帮助", help))
        case .conflicts:
            look = ("arrow.triangle.branch", .orange, "\(snapshot?.conflicts ?? 0) 个文件等你选择",
                    "它们在服务器上和这台 Mac 上都被改过。两个版本都还在，选一下留哪个就行。", ("去选择", recover))
        case .space:
            let shortfall = snapshot?.spaceShortfallBytes.flatMap { $0 > 0 ? "请再腾出至少 \(DisplayFormat.bytes($0))。" : nil } ?? ""
            look = ("internaldrive", .orange, "这台 Mac 的空间不够了", "新的下载已暂停。" + shortfall,
                    ("腾出空间…", makeRoom))
        case .stuck:
            look = ("exclamationmark.triangle", .orange, "\(snapshot?.actionableTransfers ?? 0) 个文件没有传完",
                    "原因写在下面“正在传输的文件”里。", ("查看帮助", help))
        case .syncPaused:
            look = ("pause.circle", .secondary, "同步已暂停",
                    profile.readOnly ? "这个连接是只读的。" : "已下载的文件仍可打开和保存，修改会在继续同步后上传。",
                    ("继续同步", resume))
        case .offline:
            look = ("wifi.slash", .secondary, "现在连不上服务器", "已下载的文件照常可用，联网后会自动同步。", finder)
        case .uploading:
            let waiting = (snapshot?.queued ?? 0) + (snapshot?.uploading ?? 0)
            let detail = (snapshot?.verifying ?? 0) > 0 ? "正在确认服务器是否已收到文件，稍等即可。"
                : ((snapshot?.retrying ?? 0) > 0 ? "有修改上次没传成功，稍后会自动再试。" : "修改已保存在这台 Mac，会自动上传，不用等。")
            look = ("arrow.up.circle", Theme.accent, waiting > 0 ? "正在上传 \(waiting) 个文件" : "正在同步", detail, finder)
        case .ready:
            look = ("checkmark.circle", Theme.accent, "已连接，一切正常",
                    "文件在 Finder 里的“\(profile.mountFolderName)”。你的修改会自动上传。", finder)
        }
        return HStack(alignment: .center, spacing: 16) {
            if step == .working { ProgressView().frame(width: 34) }
            else { Image(systemName: look.symbol).font(.system(size: 26)).foregroundStyle(look.color).frame(width: 34) }
            VStack(alignment: .leading, spacing: 5) {
                Text(look.title).font(.title3.weight(.semibold)).wrappingDescription()
                if !look.detail.isEmpty { Text(look.detail).font(.callout).foregroundStyle(.secondary).wrappingDescription() }
            }
            if let button = look.button {
                Button(button.0, action: button.1).buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(model.isBusy(profile.id))
            }
        }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
            .background(look.color.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
    }

    /// Whatever else is going on besides the step shown in the card above.
    @ViewBuilder private func statusMessages(_ snapshot: MountSnapshot) -> some View {
        let step = self.step
        if step == .failed {
            HStack {
                Button("查看日志", action: logs)
                Button("查看帮助") { model.showTroubleshooting() }
            }
        }
        if snapshot.lastSaveFailedAt != nil, step != .saveFailed {
            HStack {
                banner("最近一次保存没有完成。连上以后这里会说明怎么办。", systemImage: "exclamationmark.octagon", color: .red)
                Button("查看帮助") { model.showTroubleshooting() }
            }
        }
        if snapshot.identityBlocked, step != .paused {
            HStack {
                banner("同步暂停了：这次连到的服务器地址和上次不一样。已下载的文件仍可打开，新的修改暂时不会上传。", systemImage: "pause.circle", color: .orange)
                Button("查看怎么恢复") { model.recoveryID = profile.id }
            }
        }
        if snapshot.phase == .mounted, snapshot.engineVersion >= 2 {
            if snapshot.paused, step != .syncPaused {
                banner(profile.readOnly ? "同步已暂停。这个连接是只读的。" : "同步已暂停。已下载的文件仍可打开和保存，修改会在继续同步后上传。",
                       systemImage: "pause.circle", color: .secondary)
            } else if !snapshot.online, step != .offline {
                banner("现在连不上服务器。已下载的文件照常可用，联网后会自动同步。", systemImage: "wifi.slash", color: .secondary)
            }
        } else if snapshot.engineVersion < 2 && !snapshot.lastError.isEmpty {
            banner(snapshot.lastError, systemImage: "exclamationmark.triangle", color: .orange)
        }
        if snapshot.conflicts > 0, !snapshot.identityBlocked, step != .conflicts {
            HStack {
                banner("\(snapshot.conflicts) 个文件在服务器上和这台 Mac 上都被改过，等你选择留哪个。", systemImage: "arrow.triangle.branch", color: .orange)
                Button("去选择") { model.recoveryID = profile.id }
            }
        }
        if snapshot.actionableTransfers > 0, !snapshot.identityBlocked, step != .stuck {
            HStack {
                banner("\(snapshot.actionableTransfers) 个文件没有传完。原因写在下面“正在传输的文件”里。",
                       systemImage: "exclamationmark.triangle", color: .orange)
                Button("查看帮助") { model.showTroubleshooting() }
            }
        }
        if snapshot.outOfSpace, step != .space {
            let shortfall = snapshot.spaceShortfallBytes.flatMap { bytes in
                bytes > 0 ? "请再腾出至少 \(DisplayFormat.bytes(bytes))。" : nil
            } ?? ""
            HStack {
                banner("这台 Mac 的空间不够了，新的下载已暂停。" + shortfall, systemImage: "internaldrive", color: .orange)
                Button("腾出空间…") { model.chooseOfflineItems(profile.id, action: .evict) }
                    .disabled(snapshot.phase != .mounted || model.isBusy(profile.id))
            }
        }
        if let cleaned = model.cleanedCopies[profile.id], cleaned > 0 {
            HStack {
                banner("有 \(cleaned) 个文件两边改成了完全一样的内容，CloudMount 已自动处理：多余的副本已从文件夹和服务器上删除，这台 Mac 的废纸篓里留有一份。",
                       systemImage: "checkmark.circle", color: Theme.accent)
                Button("知道了") { model.cleanedCopies[profile.id] = nil }
            }
        }
        if let outcome = model.recoveryResults[profile.id], !snapshot.identityBlocked {
            HStack {
                banner(RecoveryPanel.headline(outcome) + "。" + RecoveryPanel.summary(outcome.report), systemImage: "checkmark.circle", color: Theme.accent)
                Button("知道了") { model.dismissRecoveryResult(profile.id) }
            }
        }
        if !snapshot.migrationMessage.isEmpty {
            banner(snapshot.migrationMessage, systemImage: "info.circle", color: .secondary)
        }
    }

    private var stats: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                MetricCard(title: "等待上传", value: measuredSnapshot.map { String($0.queued) } ?? "—", symbol: "clock.arrow.circlepath")
                MetricCard(title: "正在上传", value: measuredSnapshot.map { String($0.uploading) } ?? "—", symbol: "arrow.up.circle")
                MetricCard(title: "需要你处理", value: measuredSnapshot.map { String($0.actionableTransfers + $0.conflicts) } ?? "—", symbol: "exclamationmark.triangle",
                           warning: (snapshot.map { $0.actionableTransfers + $0.conflicts } ?? 0) > 0)
            }
            HStack(spacing: 12) {
                MetricCard(title: "传输速度", value: measuredSnapshot.map { DisplayFormat.speed($0.speed) } ?? "—", symbol: "speedometer")
                MetricCard(title: "占用这台 Mac", value: measuredSnapshot.map { DisplayFormat.bytes($0.bytesUsed) } ?? "—", symbol: "internaldrive")
                MetricCard(title: "已传输", value: measuredSnapshot.map { DisplayFormat.bytes($0.bytesTransferred) } ?? "—", symbol: "arrow.up.arrow.down")
            }
        }
    }

    /// Settings a person rarely needs to read stay folded away.
    private var configuration: some View {
        DisclosureGroup(isExpanded: $showingDetails) {
            VStack(alignment: .leading, spacing: 12) {
                detailRow("服务器上的文件夹", profile.remoteDirectoryDescription)
                detailRow("Finder 中的名称", profile.mountFolderName)
                detailRow("Finder 中的位置", localMountDirectory)
                detailRow("连接方式", profile.usesOpenSSH ? "SFTP · 这台 Mac 已有的 SSH 设置" : profile.kind.title)
                if profile.usesOpenSSH, let options = profile.openSSH {
                    detailRow("SSH 别名", options.host)
                    detailRow("SSH config", options.configFile.isEmpty ? "~/.ssh/config（默认）" : options.configFile)
                    detailRow("ControlPath", options.controlPath.isEmpty ? "遵循 SSH config" : options.controlPath)
                    detailRow("账号与密钥", "由这台 Mac 的 SSH 设置管理（/usr/bin/ssh）")
                    detailRow("服务器身份", "按 known_hosts 严格检查")
                } else {
                    detailRow("账号", profile.username.isEmpty ? "未设置" : profile.username)
                }
                if profile.kind == .sftp && !profile.usesOpenSSH {
                    detailRow("服务器身份", !profile.hostKeys.isEmpty ? "已确认并记住" : (profile.knownHostsPath.isEmpty ? "未设置" : profile.knownHostsPath))
                }
                if profile.kind == .ftp { detailRow("加密", profile.ftpTLS ? "已加密（FTPS）" : "未加密（FTP）") }
                detailRow("速度设置", "\(profile.performance.title) · \((snapshot?.engineVersion ?? profile.engineVersion ?? 1) >= 2 ? profile.performance.offlineTransferDescription : "\(profile.performance.transfers) 路传输") · \(profile.performance.readStreams) 路读取")
                detailRow("空间上限", "最多用 \(profile.cacheGiB) GiB，并始终给磁盘留出 2 GiB · 文件列表每 \(profile.directoryCacheSeconds) 秒更新")
                detailRow("已下载文件的位置", (snapshot?.engineVersion ?? 1) >= 2 ? model.paths.offline(profile.id).path : model.paths.cache(profile.id).path)
            }.font(.callout).padding(.top, 12)
        } label: {
            Text("连接的详细信息").font(.headline)
        }.padding(22).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 16))
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 28) {
            Text(label).foregroundStyle(.secondary).frame(width: 130, alignment: .leading)
            Text(value).wrappingDescription()
        }
    }

    private var queue: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("正在传输的文件").font(.headline)
                Spacer()
                Button { model.chooseUpload(profile.id) } label: { Label("上传文件…", systemImage: "square.and.arrow.up") }
                    .disabled(!model.canUpload(profile.id))
                if model.canRetry(profile.id) {
                    Button { Task { await model.perform(.retry, id: profile.id) } } label: { Label("没传完的再试一次", systemImage: "arrow.clockwise") }
                }
            }
            if let snapshot, snapshot.engineVersion >= 2, !snapshot.transferItems.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(prioritizedTransfers(snapshot.transferItems).prefix(100)) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(item.path).wrappingDescription()
                                Spacer()
                                Text(transferLabel(item)).font(.caption).foregroundStyle(item.state == "conflict" ? Color.orange : Color.secondary)
                            }
                            if item.state == "conflict" {
                                ConflictDetails(model: model, profile: profile, snapshot: snapshot, item: item)
                            } else if let complete = snapshot.cached?[item.path], !item.isDirectory {
                                Text(complete ? "已完整下载到这台 Mac" : "还没有完整下载到这台 Mac")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            if item.total > 0 {
                                ProgressView(value: Double(item.bytes), total: Double(max(1, item.total)))
                                Text("\(DisplayFormat.bytes(item.bytes)) / \(DisplayFormat.bytes(item.total)) · 已试 \(item.tries) 次")
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                            if let code = item.reasonCode, let diagnosis = ConnectionDiagnosis(rawValue: code),
                               item.state != "conflict" {
                                Text(diagnosis.message).font(.caption).foregroundStyle(.secondary).wrappingDescription()
                            }
                        }.padding(12).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
                    }
                    if snapshot.transferItems.count > 100 {
                        Text("只显示前 100 个，需要你选择的排在最前。").font(.caption).foregroundStyle(.secondary)
                    }
                }
            } else if let snapshot, !snapshot.queue.isEmpty {
                Table(snapshot.queue) {
                    TableColumn("文件") { item in Text(item.name).lineLimit(1).help(item.name) }.width(min: 180, ideal: 330)
                    TableColumn("大小") { Text(DisplayFormat.bytes($0.size)).monospacedDigit() }.width(100)
                    TableColumn("状态") { item in
                        Text(item.uploading ? "正在上传" : (item.tries > 0 ? "等待重试" : "等待上传"))
                            .foregroundStyle(item.uploading ? Theme.accent : Color.secondary)
                    }.width(110)
                    TableColumn("已试次数") { Text(String($0.tries)).monospacedDigit() }.width(70)
                }.frame(height: min(300, max(150, CGFloat(snapshot.queue.count) * 30 + 40)))
            } else {
                HStack(spacing: 14) {
                    Image(systemName: "tray").font(.title2).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(offlineQueueUnverified ? "还不清楚有没有文件等待上传" : (snapshot == nil ? "正在读取…" : "现在没有正在传输的文件")).font(.callout.weight(.medium))
                        if offlineQueueUnverified {
                            Text("请点“连接”，连上后就能看到。").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                }.padding(20).frame(maxWidth: .infinity, alignment: .leading).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }

    private func prioritizedTransfers(_ items: [OfflineTransfer]) -> [OfflineTransfer] {
        // Preserve service order within each group before applying the display limit.
        items.filter { $0.state == "conflict" } + items.filter { $0.state == "verify" } +
            items.filter { $0.state != "conflict" && $0.state != "verify" }
    }

    private func offline(_ snapshot: MountSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("断网也能用的文件", systemImage: "arrow.down.circle")
                    .font(.headline)
            }
            if snapshot.pinTotal > 0 {
                ProgressView(value: Double(snapshot.pinReady), total: Double(snapshot.pinTotal))
                let missing = max(0, snapshot.pinTotal - snapshot.pinReady)
                let remaining = snapshot.identityBlocked ? "要等同步恢复" :
                    (snapshot.outOfSpace ? "要等腾出空间" :
                        (snapshot.paused ? "要等继续同步" : (snapshot.online ? "正在下载" : "要等联网")))
                Text(missing == 0 ? "\(snapshot.pinReady) 个文件和文件夹已下载，断网也能用" :
                    "已下载 \(snapshot.pinReady) / \(snapshot.pinTotal)，还有 \(missing) 项\(remaining)")
                    .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                if missing > 0, let paths = snapshot.missingPins, !paths.isEmpty {
                    DisclosureGroup("查看还没下载完的项目") {
                        ForEach(paths, id: \.self) { path in
                            Text(path.isEmpty ? "整个连接" : path).font(.caption).wrappingDescription()
                        }
                        if paths.count < missing {
                            Text("这里显示 \(paths.count) 项，共 \(missing) 项还没下载完。").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 16) {
                offlineItemButtons
                Button("查看某个文件的状态…") { model.inspectOfflineFile(profile.id) }
                if !snapshot.identityBlocked {
                    Button(snapshot.paused ? "继续同步" : "暂停同步") {
                        Task { await model.perform(snapshot.paused ? .resume : .pause, id: profile.id) }
                    }
                }
            }.disabled(snapshot.phase != .mounted || model.isBusy(profile.id))
            Text("在 Finder 或 Sheru 里右键点文件或文件夹，也能做同样的事。文件旁的小图标表示它是否已下载、是否已同步。")
                .font(.caption).foregroundStyle(.secondary).wrappingDescription()
            if !snapshot.conditionalWrites {
                Text("这类服务器不能在上传的同时核对版本，所以 CloudMount 在上传前先检查一次。万一两边同时改了同一个文件，服务器上的版本保持不动，你的修改会另存为旁边的副本，不会丢。")
                    .font(.caption).foregroundStyle(.secondary).wrappingDescription()
            }
        }.padding(22).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 16))
    }

    private var offlineItemButtons: some View {
        VStack(alignment: .leading, spacing: 16) {
            offlineItemRow(
                "下载到这台 Mac，断网也能用…",
                description: "选择文件或文件夹。下载完成后，没有网络时也能打开和修改，联网后自动同步。",
                action: .pin
            )
            offlineItemRow(
                "不再保留在这台 Mac…",
                description: "取消“断网也能用”。已下载的内容暂时还在，空间不够时会被自动清掉，需要时再从服务器下载。",
                action: .unpin
            )
            offlineItemRow(
                "腾出这台 Mac 的空间…",
                description: "只删除这台 Mac 上的副本，服务器上的文件不动，需要时会重新下载。还没上传的修改、冲突副本、设为“断网也能用”的内容和正在使用的文件都不会被删。",
                action: .evict
            )
        }
    }

    private func offlineItemRow(_ title: String, description: String, action: AppModel.ConnectionAction) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { model.chooseOfflineItems(profile.id, action: action) } label: {
                Text(title)
                    .lineLimit(nil).multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.buttonStyle(.bordered)
            Text(description).font(.caption).foregroundStyle(.secondary).wrappingDescription()
        }
    }

    private func transferLabel(_ item: OfflineTransfer) -> String {
        switch item.state {
        case "conflict": return "等你选择"
        case "verify": return "正在确认服务器是否已收到文件"
        case "retry":
            if let next = item.nextAttemptAt {
                return "等待自动重试 · " + Date(timeIntervalSince1970: Double(next)).formatted(date: .omitted, time: .shortened)
            }
            return "等待自动重试"
        case "uploading": return item.total > 0 && item.bytes >= item.total ? "正在确认服务器结果" : "正在同步"
        case "downloading": return "正在下载"
        default: return "等待同步"
        }
    }

    private func banner(_ text: String, systemImage: String, color: Color) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: systemImage)
            Text(text).wrappingDescription()
        }
            .font(.callout).foregroundStyle(color).padding(14)
            .background(color.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    }
}

extension View {
    func wrappingDescription() -> some View {
        self.lineLimit(nil).multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct MetricCard: View {
    let title: String
    let value: String
    let symbol: String
    var warning = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(title, systemImage: symbol).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.system(size: 24, weight: .semibold, design: .rounded)).monospacedDigit()
                .foregroundStyle(warning ? Color.red : Color.primary).lineLimit(1).minimumScaleFactor(0.65)
        }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.quaternary))
    }
}

private struct TrashPanel: View {
    @ObservedObject var model: AppModel
    let profile: ConnectionProfile
    private var items: [TrashItem] { model.trashItems[profile.id] ?? [] }
    private var loading: Bool { model.trashLoadingIDs.contains(profile.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("旧版回收记录", systemImage: "clock.arrow.circlepath").font(.headline)
                Spacer()
                if loading { ProgressView().controlSize(.small) }
                Button("刷新") { Task { await model.refreshTrash(profile.id) } }
                    .disabled(loading || model.isBusy(profile.id))
            }
            Text("旧版本保留的回收内容可恢复到原路径；不会覆盖同名文件。")
                .font(.caption).foregroundStyle(.secondary).wrappingDescription()
            if let error = model.trashErrors[profile.id] {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange).font(.callout).wrappingDescription()
            }
            ForEach(items) { item in
                HStack(alignment: .top, spacing: 12) {
                    Image(systemName: item.isDirectory ? "folder" : "doc").foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(item.originalPath).font(.callout.weight(.medium)).wrappingDescription()
                        Text("\(item.isDirectory ? "目录" : DisplayFormat.bytes(item.size)) · \(item.deletedAt)")
                            .font(.caption).foregroundStyle(.secondary).wrappingDescription()
                    }.frame(maxWidth: .infinity, alignment: .leading)
                    if model.trashRestoringIDs.contains(item.id) { ProgressView().controlSize(.small) }
                    Button("恢复") { Task { await model.restoreTrash(item, id: profile.id) } }
                        .disabled(profile.readOnly || model.isBusy(profile.id) || loading || model.trashRestoringIDs.contains(item.id))
                }.padding(.vertical, 8)
                if item.id != items.last?.id { Divider() }
            }
        }.padding(18)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(.quaternary))
    }
}

private struct LogViewer: View {
    let profile: ConnectionProfile
    let paths: AppPaths
    @Environment(\.dismiss) private var dismiss
    @State private var contents = ""
    @State private var reading = false
    @State private var rawContents = ""
    @State private var showRaw = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("\(profile.name) · 日志").font(.title2.bold())
                Spacer()
                if reading { ProgressView().controlSize(.small) }
                Button("刷新") { Task { await readLog() } }.disabled(reading)
                Button("显示完整日志文件") {
                    NSWorkspace.shared.activateFileViewerSelecting([paths.log(profile.id)])
                }.disabled(rawContents.isEmpty)
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let diagnosis = ConnectionDiagnosis.latestStartupCode(in: rawContents) {
                Label("最近一次记录的启动问题。\(diagnosis.message)", systemImage: "info.circle")
                    .font(.callout).wrappingDescription()
            }
            if profile.usesOpenSSH {
                Toggle("显示重复的 SSH 库提示", isOn: $showRaw).toggleStyle(.checkbox)
            }
            Text(paths.log(profile.id).path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
            ScrollView([.horizontal, .vertical]) {
                Text(showRaw ? rawContents : contents).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .topLeading).padding(16)
            }.background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 10))
            Text("这里显示日志的最后一部分（最多 64 KiB），排查问题时用。")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(24).frame(width: 800, height: 550).task { await readLog() }
    }

    @MainActor private func readLog() async {
        guard !reading else { return }
        reading = true
        let url = paths.log(profile.id)
        let log = await Task.detached(priority: .utility) {
            guard FileManager.default.fileExists(atPath: url.path) else { return "还没有日志。连接之后这里会有记录。" }
            do {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                let size = try handle.seekToEnd()
                try handle.seek(toOffset: size > 65_536 ? size - 65_536 : 0)
                return String(decoding: try handle.readToEnd() ?? Data(), as: UTF8.self)
            } catch { return "读取日志失败：\(error.localizedDescription)" }
        }.value
        rawContents = log
        if profile.usesOpenSSH {
            let warning = "No host key validation is being performed"
            let lines = log.split(separator: "\n", omittingEmptySubsequences: false)
            let filtered = lines.filter { !$0.contains(warning) }
            contents = filtered.joined(separator: "\n")
            let removed = lines.count - filtered.count
            if removed > 0 {
                contents = "已收起 \(removed) 条重复的提示。这个连接由这台 Mac 的 SSH 设置核对服务器身份。\n\n" + contents
            }
        } else { contents = log }
        reading = false
    }
}
