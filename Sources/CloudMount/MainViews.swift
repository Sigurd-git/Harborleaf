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
    @State private var logProfile: ConnectionProfile?

    private var rootNotice: Binding<AppNotice?> {
        Binding(get: { model.editor == nil && model.recoveryID == nil ? model.notice : nil }, set: { model.notice = $0 })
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
                        Text("\(model.mountedCount) 个已挂载").font(.caption).foregroundStyle(.secondary)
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
                                    Button("编辑连接") { Task { await model.editProfile(profile.id) } }
                                        .disabled(!model.canEdit(profile.id))
                                    Button("在 Finder 中打开") { model.openFinder(profile.id) }
                                        .disabled(model.snapshots[profile.id]?.phase != .mounted || model.isBusy(profile.id))
                                    Button("查看日志") { logProfile = profile }
                                    Divider()
                                    Button("删除连接…", role: .destructive) { model.deletion = profile }
                                        .disabled(model.isBusy(profile.id) || !model.storageReady)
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
                            Label("写回失败", systemImage: "exclamationmark.triangle")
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
                ConnectionDetail(model: model, profile: profile) { logProfile = profile }
            } else if model.profiles.isEmpty {
                OnboardingView(model: model)
            } else {
                ContentUnavailableView("选择一个连接", systemImage: "externaldrive.badge.icloud",
                                       description: Text("在侧边栏查看挂载状态、上传队列与本地缓存。"))
            }
        }
        .navigationTitle(model.selectedProfile?.name ?? "CloudMount")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button { model.newProfile() } label: { Label("新建连接", systemImage: "plus") }
                    .help("新建连接（⌘N）").disabled(!model.storageReady || model.blocked)
                if let profile = model.selectedProfile {
                    Button { Task { await model.editProfile(profile.id) } } label: { Label("编辑", systemImage: "slider.horizontal.3") }
                        .help("编辑连接").disabled(!model.canEdit(profile.id))
                    Button { Task { await model.perform(.connect, id: profile.id) } } label: {
                        Label(model.isReconnection(profile.id) ? "重新挂载" : "挂载", systemImage: "externaldrive.badge.plus")
                    }.help("挂载连接").disabled(!model.canConnect(profile.id))
                    Button { model.openFinder(profile.id) } label: { Label("Finder", systemImage: "folder") }
                        .help("在 Finder 中打开").disabled(model.snapshots[profile.id]?.phase != .mounted || model.isBusy(profile.id))
                    Button { model.chooseUpload(profile.id) } label: { Label("批量上传", systemImage: "square.and.arrow.up") }
                        .help("选择文件或目录，确认目标后上传").disabled(!model.canUpload(profile.id))
                    Button { Task { await model.perform(.disconnect, id: profile.id) } } label: {
                        Label("安全推出", systemImage: "eject")
                    }.help("卸载并持久保存本地任务；旧引擎会等待远端写回")
                        .disabled(!model.hasConnection(profile.id) || model.isBusy(profile.id))
                }
            }
        }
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
        .sheet(item: $logProfile) { LogViewer(profile: $0, paths: model.paths) }
        .alert(item: rootNotice) { notice in
            Alert(title: Text(notice.title), message: Text(notice.message), dismissButton: .default(Text("知道了")))
        }
        .confirmationDialog(model.deletion.map { "删除“\($0.name)”？" } ?? "删除连接？",
                            isPresented: Binding(get: { model.deletion != nil }, set: { if !$0 { model.deletion = nil } }),
                            titleVisibility: .visible) {
            if let profile = model.deletion {
                Button("删除连接并保留缓存") {
                    model.deletion = nil
                    Task { await model.deleteProfile(profile, keepCache: true) }
                }
                Button("删除连接并将缓存移到废纸篓", role: .destructive) {
                    model.deletion = nil
                    Task { await model.deleteProfile(profile, keepCache: false) }
                }
            }
            Button("取消", role: .cancel) { model.deletion = nil }
        } message: {
            Text("删除后，此连接的同步将停止。缓存可能含有尚未同步的修改，建议保留。此操作只影响这台 Mac。")
        }
        .tint(Theme.accent)
        .frame(minWidth: 960, minHeight: 650)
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
                    Text("· \(profile.usesOpenSSH ? "SFTP · 本机 SSH" : profile.kind.title)")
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
        .webdav: "用目录缓存减少小文件请求，并发写回文件到你的 WebDAV 服务。",
        .ftp: "访问 FTP 或 FTPS 文件，通过本地缓存管理上传队列。",
        .sftp: "复用本机 SSH 别名、密钥和已有连接，访问远端文件。"
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                Image(systemName: "externaldrive.badge.icloud")
                    .font(.system(size: 62, weight: .light)).foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 12) {
                    Text("让远端文件，\n出现在 Finder 中。").font(.system(size: 34, weight: .semibold))
                    Text("连接你的服务器，用本地缓存处理小文件访问与并发上传。挂载状态、实际传输速度和写回队列都能在这里查看。")
                        .foregroundStyle(.secondary).font(.body).fixedSize(horizontal: false, vertical: true)
                }
                HStack(alignment: .top, spacing: 14) {
                    ForEach(RemoteProtocol.allCases, id: \.self) { kind in
                        Button { model.newProfile(kind: kind) } label: {
                            VStack(alignment: .leading, spacing: 16) {
                                Image(systemName: Theme.icon(kind)).font(.title).foregroundStyle(Theme.accent)
                                Text(kind.title).font(.headline).foregroundStyle(.primary)
                                Text(descriptions[kind] ?? "").font(.callout).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, minHeight: 72, alignment: .topLeading)
                                Label("新建连接", systemImage: "arrow.right").font(.callout.weight(.medium)).foregroundStyle(Theme.accent)
                            }.padding(22).frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 16))
                                .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(.quaternary))
                        }.buttonStyle(.plain).disabled(model.blocked)
                    }
                }
                Label("默认使用均衡性能。关闭窗口后，仍可从菜单栏管理挂载和上传。", systemImage: "menubar.rectangle")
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
                        Text("当前没有有效的传输观测，统计显示 —。本地缓存会继续保留，重新挂载后可恢复写回状态。")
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
                    Text("· \(profile.usesOpenSSH ? "SFTP · 本机 OpenSSH" : profile.kind.title) · \(profile.readOnly ? "只读" : "读写")")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if model.busyIDs.contains(profile.id) {
                VStack(spacing: 8) {
                    ProgressView()
                    Text(model.busyLabels[profile.id] ?? "正在处理…").font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }.frame(maxWidth: 180)
            }
        }
    }

    @ViewBuilder private func statusMessages(_ snapshot: MountSnapshot) -> some View {
        if let timestamp = snapshot.lastSaveFailedAt {
            let time = Date(timeIntervalSince1970: Double(timestamp)).formatted(date: .omitted, time: .shortened)
            let name = snapshot.lastSaveFailurePath.map { "「\($0)」" } ?? "文件"
            let next = snapshot.lastSaveFailureCode == "local_space" ? "请释放本机空间，或在编辑器中另存。" : "如果文档仍打开，请先在编辑器中另存到普通本机目录。"
            HStack {
                banner("\(time) \(name)保存未完成。\(next)", systemImage: "exclamationmark.octagon", color: .red)
                Button("排错说明") { model.showTroubleshooting() }
            }
        }
        if snapshot.identityBlocked {
            HStack {
                banner("已下载文件仍可打开，暂时无法保存到原位置。", systemImage: "lock.shield", color: .orange)
                Button("查看恢复选项") { model.recoveryID = profile.id }.buttonStyle(.borderedProminent)
            }
        } else if snapshot.phase == .failed {
            banner(snapshot.message.isEmpty ? "连接未能挂载。请查看日志后重试。" : snapshot.message,
                   systemImage: "exclamationmark.triangle", color: .orange)
            HStack {
                Button("查看日志", action: logs)
                Button("排错说明") { model.showTroubleshooting() }
            }
        } else if snapshot.phase == .mounted, snapshot.engineVersion >= 2 {
            if snapshot.paused {
                banner(profile.readOnly ? "已暂停同步。此连接为只读。" : "已暂停上传，本地仍可保存已完整缓存的文件。",
                       systemImage: "pause.circle", color: .secondary)
            } else if (snapshot.verifying ?? 0) > 0 {
                banner("正在确认服务器是否已收到文件。应用会自动核验。", systemImage: "clock", color: .secondary)
            } else if !snapshot.online {
                banner("已下载的文件可离线使用。恢复联网后自动同步。", systemImage: "wifi.slash", color: .secondary)
            } else if (snapshot.retrying ?? 0) > 0 {
                banner("本机修改等待自动重试。", systemImage: "clock.arrow.circlepath", color: .secondary)
            } else if snapshot.queued > 0 {
                banner("已保存在本机，等待同步。", systemImage: "clock", color: .secondary)
            }
        } else if snapshot.engineVersion < 2 && !snapshot.lastError.isEmpty {
            banner(snapshot.lastError, systemImage: "exclamationmark.triangle", color: .orange)
        }
        if snapshot.conflicts > 0 && !snapshot.identityBlocked {
            HStack {
                banner("\(snapshot.conflicts) 个文件冲突等待选择。", systemImage: "arrow.triangle.branch", color: .orange)
                Button("查看冲突") { model.recoveryID = profile.id }
            }
        }
        if snapshot.actionableTransfers > 0 && !snapshot.identityBlocked {
            HStack {
                banner("\(snapshot.actionableTransfers) 项传输需要处理。请查看传输列表中的原因。",
                       systemImage: "exclamationmark.triangle", color: .orange)
                Button("排错说明") { model.showTroubleshooting() }
            }
        }
        if snapshot.outOfSpace {
            let shortfall = snapshot.spaceShortfallBytes.flatMap { bytes in
                bytes > 0 ? "请再释放至少 \(DisplayFormat.bytes(bytes))。" : nil
            } ?? ""
            HStack {
                banner("本地空间不足，新增下载已暂停。" + shortfall, systemImage: "internaldrive", color: .orange)
                Button("管理缓存") { model.chooseOfflineItems(profile.id, action: .evict) }
                    .disabled(snapshot.phase != .mounted || model.isBusy(profile.id))
            }
        }
        if let result = model.recoveryResults[profile.id], !snapshot.identityBlocked {
            banner("已核验 \(result.verifiedFiles) 个文件（\(DisplayFormat.bytes(result.verifiedBytes))），\(result.remoteUpdatedFiles) 个已更新的文件将按离线设置重新下载。",
                   systemImage: "checkmark.circle", color: Theme.accent)
        }
        if !snapshot.migrationMessage.isEmpty {
            banner(snapshot.migrationMessage, systemImage: "info.circle", color: .secondary)
        }
    }

    private var stats: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                MetricCard(title: "待同步", value: measuredSnapshot.map { String($0.queued) } ?? "—", symbol: "clock.arrow.circlepath")
                MetricCard(title: "正在上传", value: measuredSnapshot.map { String($0.uploading) } ?? "—", symbol: "arrow.up.circle")
                MetricCard(title: "需处理的传输", value: measuredSnapshot.map { String($0.actionableTransfers + $0.conflicts) } ?? "—", symbol: "exclamationmark.triangle",
                           warning: (snapshot.map { $0.actionableTransfers + $0.conflicts } ?? 0) > 0)
            }
            HStack(spacing: 12) {
                MetricCard(title: "实际传输速度", value: measuredSnapshot.map { DisplayFormat.speed($0.speed) } ?? "—", symbol: "speedometer")
                MetricCard(title: "本地缓存", value: measuredSnapshot.map { DisplayFormat.bytes($0.bytesUsed) } ?? "—", symbol: "internaldrive")
                MetricCard(title: "累计传输", value: measuredSnapshot.map { DisplayFormat.bytes($0.bytesTransferred) } ?? "—", symbol: "arrow.up.arrow.down")
            }
        }
    }

    private var configuration: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("连接与性能").font(.headline)
            VStack(alignment: .leading, spacing: 12) {
                detailRow("远端目录", profile.remoteDirectoryDescription)
                if profile.usesOpenSSH, let options = profile.openSSH {
                    detailRow("SSH 模式", "本机 OpenSSH · /usr/bin/ssh")
                    detailRow("SSH 别名", options.host)
                    detailRow("SSH config", options.configFile.isEmpty ? "~/.ssh/config（默认）" : options.configFile)
                    detailRow("ControlPath", options.controlPath.isEmpty ? "遵循 SSH config" : options.controlPath)
                    detailRow("账户与密钥", "由 OpenSSH 配置与 agent 管理")
                    detailRow("主机信任", "OpenSSH known_hosts · 严格检查")
                    detailRow("认证方式", "已解锁的密钥或现有 SSH 连接")
                } else {
                    detailRow("账户", profile.username.isEmpty ? "未设置" : profile.username)
                }
                detailRow("性能模式", "\(profile.performance.title) · \((snapshot?.engineVersion ?? profile.engineVersion ?? 1) >= 2 ? profile.performance.offlineTransferDescription : "\(profile.performance.transfers) 路传输") · \(profile.performance.readStreams) 路读取")
                detailRow("缓存设置", "\(profile.cacheGiB) GiB 目标 · 最低空闲 2 GiB · 目录缓存 \(profile.directoryCacheSeconds) 秒")
                detailRow("缓存位置", (snapshot?.engineVersion ?? 1) >= 2 ? model.paths.offline(profile.id).path : model.paths.cache(profile.id).path)
                detailRow("挂载名称", profile.mountFolderName)
                detailRow("本地挂载目录", localMountDirectory)
                if profile.kind == .sftp && !profile.usesOpenSSH {
                    detailRow("SSH 模式", "内置 SSH")
                    detailRow("主机信任", !profile.hostKeys.isEmpty ? "已固定主机密钥" : (profile.knownHostsPath.isEmpty ? "未设置" : profile.knownHostsPath))
                }
                if profile.kind == .ftp { detailRow("传输安全", profile.ftpTLS ? "FTPS · 显式 TLS" : "FTP") }
            }.font(.callout)
        }.padding(22).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 16))
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 28) {
            Text(label).foregroundStyle(.secondary).frame(width: 84, alignment: .leading)
            Text(value).wrappingDescription()
        }
    }

    private var queue: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("传输与同步任务").font(.headline)
                Spacer()
                Button { model.chooseUpload(profile.id) } label: { Label("批量上传", systemImage: "square.and.arrow.up") }
                    .disabled(!model.canUpload(profile.id))
                Button { Task { await model.perform(.retry, id: profile.id) } } label: { Label("重试上传", systemImage: "arrow.clockwise") }
                    .disabled(!model.canRetry(profile.id))
                Button { Task { await model.perform(.refresh, id: profile.id) } } label: { Label("刷新目录", systemImage: "arrow.triangle.2.circlepath") }
                    .disabled(!isLive || model.isBusy(profile.id))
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
                                Text(complete ? "本机有完整内容" : "本机内容尚不完整")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            if item.total > 0 {
                                ProgressView(value: Double(item.bytes), total: Double(max(1, item.total)))
                                Text("\(DisplayFormat.bytes(item.bytes)) / \(DisplayFormat.bytes(item.total)) · 尝试 \(item.tries) 次")
                                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                            if let code = item.reasonCode, let diagnosis = ConnectionDiagnosis(rawValue: code),
                               item.state != "conflict" {
                                Text(diagnosis.message).font(.caption).foregroundStyle(.secondary).wrappingDescription()
                            }
                        }.padding(12).background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 10))
                    }
                    if snapshot.transferItems.count > 100 {
                        Text("显示前 100 项，冲突和结果核验优先。").font(.caption).foregroundStyle(.secondary)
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
                    TableColumn("尝试次数") { Text(String($0.tries)).monospacedDigit() }.width(70)
                }.frame(height: min(300, max(150, CGFloat(snapshot.queue.count) * 30 + 40)))
            } else {
                HStack(spacing: 14) {
                    Image(systemName: "tray").font(.title2).foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(offlineQueueUnverified ? "离线队列状态尚未确认" : (snapshot == nil ? "等待读取队列" : "当前没有可显示的排队文件")).font(.callout.weight(.medium))
                        if offlineQueueUnverified {
                            Text("请重新连接核对离线队列。").font(.caption).foregroundStyle(.secondary)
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
                Label("离线内容", systemImage: "externaldrive")
                    .font(.headline)
            }
            if snapshot.pinTotal > 0 {
                ProgressView(value: Double(snapshot.pinReady), total: Double(snapshot.pinTotal))
                let missing = max(0, snapshot.pinTotal - snapshot.pinReady)
                let remaining = snapshot.identityBlocked ? "等待恢复连接" :
                    (snapshot.outOfSpace ? "等待释放空间" :
                        (snapshot.paused ? "等待继续同步" : (snapshot.online ? "尚待下载" : "等待联网")))
                Text(missing == 0 ? "\(snapshot.pinReady) 个文件和目录已离线可用" :
                    "已准备 \(snapshot.pinReady) / \(snapshot.pinTotal)，\(missing) 项\(remaining)")
                    .font(.callout.monospacedDigit()).foregroundStyle(.secondary)
                if missing > 0, let paths = snapshot.missingPins, !paths.isEmpty {
                    DisclosureGroup("查看尚未就绪的项目") {
                        ForEach(paths, id: \.self) { path in
                            Text(path.isEmpty ? "连接根目录" : path).font(.caption).wrappingDescription()
                        }
                        if paths.count < missing {
                            Text("显示 \(paths.count) 项，共 \(missing) 项尚未就绪。").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 16) {
                offlineItemButtons
                Button("查看文件状态…") { model.inspectOfflineFile(profile.id) }
                if !snapshot.identityBlocked {
                    Button(snapshot.paused ? "继续同步" : "暂停同步") {
                        Task { await model.perform(snapshot.paused ? .resume : .pause, id: profile.id) }
                    }
                }
            }.disabled(snapshot.phase != .mounted || model.isBusy(profile.id))
            Text("在 Finder 或 Sheru 原生视图中选中文件或文件夹，右键可执行相同操作；文件旁的状态图标会显示离线和同步状态。")
                .font(.caption).foregroundStyle(.secondary).wrappingDescription()
            if !snapshot.conditionalWrites {
                Text("此连接使用上传前版本检查，检查与提交之间仍有竞争窗口。出现冲突时，原路径保留远端版本，本地修改保存为同目录冲突副本。")
                    .font(.caption).foregroundStyle(.secondary).wrappingDescription()
            }
        }.padding(22).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 16))
    }

    private var offlineItemButtons: some View {
        VStack(alignment: .leading, spacing: 16) {
            offlineItemRow(
                "选择文件或文件夹并使其离线可用",
                description: "下载并固定所选文件或文件夹，下载完成后可断网使用。",
                action: .pin
            )
            offlineItemRow(
                "选择文件或文件夹并设为仅在线",
                description: "取消所选项目的固定规则。现有缓存可继续保留，也可被自动清理；需要时会重新下载。",
                action: .unpin
            )
            offlineItemRow(
                "选择文件或文件夹并释放本地空间",
                description: "仅清除所选项目中可淘汰的本地缓存，不删除远端内容。未同步修改、冲突副本、独立固定的子项和正在使用的内容均会保留。",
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
            Text("显示日志末尾最多 64 KiB。日志内容来自本地引擎文件。")
                .font(.caption).foregroundStyle(.secondary)
        }.padding(24).frame(width: 800, height: 550).task { await readLog() }
    }

    @MainActor private func readLog() async {
        guard !reading else { return }
        reading = true
        let url = paths.log(profile.id)
        let log = await Task.detached(priority: .utility) {
            guard FileManager.default.fileExists(atPath: url.path) else { return "尚无日志。挂载后可在此查看引擎记录。" }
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
                contents = "已折叠 \(removed) 条库提示。此连接使用本机 OpenSSH 校验主机。\n\n" + contents
            }
        } else { contents = log }
        reading = false
    }
}
