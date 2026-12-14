import AppKit
import HarborleafCore
import SwiftUI

struct MainView: View {
    @Environment(\.harborleafLocalizer) private var L
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var model: AppModel

    private var rootNotice: Binding<AppNotice?> {
        Binding(get: { model.editor == nil && model.recoveryID == nil && model.storageID == nil && !model.showingTroubleshooter ? model.notice : nil },
                set: { model.notice = $0 })
    }
    private var logProfile: Binding<ConnectionProfile?> {
        Binding(get: { model.profiles.first { $0.id == model.logID } }, set: { model.logID = $0?.id })
    }
    private var recoveryProfile: Binding<ConnectionProfile?> {
        Binding(get: { model.profiles.first { $0.id == model.recoveryID } }, set: { model.recoveryID = $0?.id })
    }
    private var storageProfile: Binding<ConnectionProfile?> {
        Binding(get: { model.profiles.first { $0.id == model.storageID } }, set: { model.storageID = $0?.id })
    }

    var body: some View {
        NavigationSplitView {
            Sidebar(model: model).navigationSplitViewColumnWidth(min: 206, ideal: 260, max: 300)
        } detail: {
            detail.background(Theme.canvas)
        }
        // Let the split view carry its colors through the light titlebar.
        .toolbarBackground(colorScheme == .light ? .hidden : .automatic, for: .windowToolbar)
        .navigationTitle("Harborleaf")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if let profile = model.selectedProfile {
                    if model.snapshots[profile.id]?.phase == .mounted {
                        Button { model.openFinder(profile.id) } label: { Label(L("在 Finder 中打开"), systemImage: "folder") }
                            .help(L("在 Finder 里查看这个连接的文件")).disabled(model.isBusy(profile.id))
                    } else {
                        Button { Task { await model.perform(.connect, id: profile.id) } } label: {
                            Label(model.isReconnection(profile.id) ? L("重新连接") : L("连接"), systemImage: "link.circle")
                        }.help(L("连上服务器，让文件出现在 Finder 里")).disabled(!model.canConnect(profile.id))
                    }
                    if model.hasConnection(profile.id) {
                        Button { Task { await model.perform(.disconnect, id: profile.id) } } label: {
                            Label(L("一键断开"), systemImage: "eject")
                        }
                        .help(L("断开“\(profile.name)”并保留本地文件"))
                        .disabled(model.isBusy(profile.id))
                    }
                    Menu {
                        ConnectionActions(model: model, profile: profile, logs: { model.logID = profile.id })
                    } label: { Label(L("更多"), systemImage: "ellipsis.circle") }
                        .help(L("编辑、上传、断开连接等"))
                }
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
        .sheet(item: storageProfile) { StorageSheet(model: model, profile: $0) }
        .sheet(item: logProfile) { LogViewer(profile: $0, paths: model.paths) }
        .sheet(isPresented: $model.showingTroubleshooter) { TroubleshootView(model: model) }
        .sheet(isPresented: $model.showingGuide) {
            WelcomeGuide(start: { model.finishGuide(); model.newProfile() }, close: { model.finishGuide() })
        }
        .alert(item: rootNotice) { notice in
            Alert(title: Text(notice.title), message: Text(notice.message), dismissButton: .default(Text(L("知道了"))))
        }
        .confirmationDialog(model.deletion.map { L("删除“\($0.name)”？") } ?? L("删除连接？"),
                            isPresented: Binding(get: { model.deletion != nil }, set: { if !$0 { model.deletion = nil } }),
                            titleVisibility: .visible) {
            if let profile = model.deletion {
                Button(L("删除连接，保留已下载的文件")) {
                    model.deletion = nil
                    Task { await model.deleteProfile(profile, keepCache: true) }
                }
                Button(L("删除连接，并把已下载的文件移到废纸篓"), role: .destructive) {
                    model.deletion = nil
                    Task { await model.deleteProfile(profile, keepCache: false) }
                }
            }
            Button(L("取消"), role: .cancel) { model.deletion = nil }
        } message: {
            Text(L("删除后，这个连接不再同步。这台 Mac 上可能还有没上传的修改，建议保留已下载的文件。这个操作只影响这台 Mac，服务器上的文件不会动。"))
        }
        .tint(Theme.controlAccent)
        .frame(minWidth: 860, minHeight: 600)
    }

    @ViewBuilder private var detail: some View {
        if let fatal = model.fatalError {
            UnavailableView(title: L("无法启动 Harborleaf"), message: fatal, fatal: true)
        } else if model.booting {
            VStack(spacing: 16) {
                ProgressView().controlSize(.large)
                Text(model.activity).foregroundStyle(.secondary)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if !model.storageReady {
            UnavailableView(title: L("连接文件无法载入"), message: L("请检查连接文件与访问权限。为避免覆盖原文件，保存操作已停用。\n\(model.paths.profiles.path)"), fatal: false)
        } else if let profile = model.selectedProfile {
            ConnectionDetail(model: model, profile: profile) { model.logID = profile.id }.id(profile.id)
        } else if model.profiles.isEmpty {
            OnboardingView(model: model)
        } else {
            ContentUnavailableView(L("选择一个连接"), systemImage: "externaldrive.badge.icloud",
                                   description: Text(L("在左边选一个连接，查看它的状态和正在传输的文件。")))
        }
    }
}

/// The list of connections and the shortcuts to create, review, and manage them.
private struct Sidebar: View {
    @Environment(\.harborleafLocalizer) private var L
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(spacing: 0) {
            CoastalBrand()
            Rectangle().fill(Theme.hairline).frame(height: 1)
            List(selection: $model.selection) {
                Section {
                    ForEach(model.profiles) { profile in
                        ConnectionRow(profile: profile, snapshot: model.snapshots[profile.id],
                                      busy: model.busyIDs.contains(profile.id))
                            .tag(profile.id)
                            .contextMenu {
                                ConnectionActions(model: model, profile: profile, logs: { model.logID = profile.id })
                            }
                    }
                    Button { model.newProfile() } label: {
                        Label(L("新建连接"), systemImage: "plus")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10).padding(.vertical, 7)
                            .overlay(RoundedRectangle(cornerRadius: Theme.rowRadius)
                                .strokeBorder(Theme.hairline, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(Theme.accent)
                    .help(L("新建连接（⌘N）"))
                    .disabled(!model.storageReady || model.blocked)
                } header: {
                    Text(L("连接")).tracking(0.5).textCase(.uppercase)
                        .foregroundStyle(Theme.mutedInk).accessibilityAddTraits(.isHeader)
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { footer }
        .background(Theme.sidebar)
        .tint(Theme.accent)
        .environment(\.colorScheme, .dark)
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            Rectangle().fill(Theme.hairline).frame(height: 1)
            VStack(alignment: .leading, spacing: 6) {
                if model.pendingCount > 0 {
                    summary(L("等待 / 正在上传"), count: model.pendingCount, symbol: "arrow.up.circle", color: .secondary)
                }
                if model.attentionCount > 0 {
                    summary(L("需要你处理"), count: model.attentionCount, symbol: "exclamationmark.triangle.fill", color: Theme.attention)
                }
                Button { model.openTroubleshooter(model.selection) } label: {
                    Label(L("排障助手"), systemImage: "stethoscope")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.borderless)
                .help(L("描述遇到的问题，让 AI 看看状态并提出几种办法"))
                .disabled(model.blocked)
                SettingsLink {
                    Label(L("设置"), systemImage: "gearshape")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.borderless)
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
        }
        .background(Theme.sidebar)
    }

    private func summary(_ title: String, count: Int, symbol: String, color: Color) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol).frame(width: 16)
            Text(title)
            Spacer()
            Text("\(count)").monospacedDigit()
        }
        .font(.caption).foregroundStyle(color)
    }
}

/// Everything that can be done with one connection, in the same order wherever it is offered.
struct ConnectionActions: View {
    @Environment(\.harborleafLocalizer) private var L
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var model: AppModel
    let profile: ConnectionProfile
    let logs: () -> Void

    var body: some View {
        let mounted = model.snapshots[profile.id]?.phase == .mounted
        Button(model.isReconnection(profile.id) ? L("重新连接") : L("连接")) { Task { await model.perform(.connect, id: profile.id) } }
            .disabled(!model.canConnect(profile.id))
        Button(L("在 Finder 中打开")) { model.openFinder(profile.id) }.disabled(!mounted || model.isBusy(profile.id))
        Button(L("断开连接")) { Task { await model.perform(.disconnect, id: profile.id) } }
            .disabled(!model.hasConnection(profile.id) || model.isBusy(profile.id))
        Divider()
        Button(L("上传文件…")) { model.chooseUpload(profile.id) }.disabled(!model.canUpload(profile.id))
        Button(L("刷新文件列表")) { Task { await model.perform(.refresh, id: profile.id) } }
            .disabled(!model.hasConnection(profile.id) || model.isBusy(profile.id))
        Button(L("没传完的再试一次")) { Task { await model.perform(.retry, id: profile.id) } }.disabled(!model.canRetry(profile.id))
        if model.snapshots[profile.id]?.engineVersion == 2 {
            Button(L("管理存储空间…")) {
                openWindow(id: "main")
                model.storageID = profile.id
            }.disabled(!model.canManageStorage(profile.id) || model.storageID != nil)
        }
        Divider()
        Button(L("编辑连接…")) { Task { await model.editProfile(profile.id) } }.disabled(!model.canEdit(profile.id))
        Button(L("查看日志")) { logs() }
        Button(L("查看帮助")) { model.showTroubleshooting() }
        Button(L("排障助手…")) { model.openTroubleshooter(profile.id) }
        Divider()
        Button(L("删除连接…"), role: .destructive) { model.deletion = profile }
            .disabled(model.isBusy(profile.id) || !model.storageReady)
    }
}

/// The tile takes the colour of the connection's state, so the list can be read at a glance.
private struct ConnectionRow: View {
    @Environment(\.harborleafLocalizer) private var L
    let profile: ConnectionProfile
    let snapshot: MountSnapshot?
    let busy: Bool

    private var waiting: Int { (snapshot?.queued ?? 0) + (snapshot?.uploading ?? 0) }
    private var attention: Int { snapshot.map(ConnectionPresentation.attentionCount) ?? 0 }
    private var color: Color {
        guard let snapshot else { return .secondary }
        if attention > 0 { return snapshot.lastSaveFailedAt != nil || snapshot.phase == .failed ? .red : Theme.attention }
        if snapshot.phase == .mounted, snapshot.online, !snapshot.paused { return Theme.success }
        return Theme.color(snapshot)
    }

    var body: some View {
        HStack(spacing: 10) {
            Circle().fill(color).frame(width: 8, height: 8).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(profile.name).font(.callout.weight(.medium)).lineLimit(1)
                Text([snapshot?.statusTitle ?? L("等待读取状态"), profile.kind.title].joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
            if busy {
                ProgressView().controlSize(.small)
            } else if attention > 0 {
                Chip(text: attention.formatted(.number.locale(L.language.locale)), color: Theme.attention)
                    .help(L("需要你处理 \(attention)"))
            } else if waiting > 0 {
                Chip(text: waiting.formatted(.number.locale(L.language.locale)))
                    .help(L("\(waiting) 个文件等待或正在上传"))
            }
        }
        .padding(.vertical, 5)
        .help(profile.displayEndpoint)
    }
}

private struct OnboardingView: View {
    @Environment(\.harborleafLocalizer) private var L
    @ObservedObject var model: AppModel
    private static let descriptions: [RemoteProtocol: HarborleafText] = [
        .webdav: "网盘和很多 NAS 用这种方式。地址通常以 https:// 开头。",
        .ftp: "老式的文件服务器。你会有一个地址、用户名和密码。",
        .sftp: "学校、实验室和公司的服务器常用这种方式，也就是平时说的 SSH。"
    ]

    var body: some View {
        GeometryReader { viewport in
            ScrollView {
                page.frame(maxWidth: .infinity, minHeight: viewport.size.height)
            }
        }
    }

    private var page: some View {
        VStack(spacing: 30) {
            VStack(spacing: 14) {
                AppMark(size: 68)
                Text(L("让服务器上的文件，出现在 Finder 里")).font(Theme.display(29)).foregroundStyle(Theme.ink)
                    .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                Text(L("只要三步：添加一个连接，点“连接”，然后像平常一样在 Finder 里打开和修改文件。修改会自动上传。"))
                    .font(.title3).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: 560)
                HStack(spacing: 12) {
                    Button(L("新建连接")) { model.newProfile() }
                        .buttonStyle(.borderedProminent).disabled(model.blocked)
                    Button(L("看一遍使用引导")) { model.showingGuide = true }.buttonStyle(.link)
                }
            }
            VStack(spacing: 14) {
                Text(L("你的服务器是哪一种？")).font(.headline)
                HStack(alignment: .top, spacing: 14) {
                    ForEach(RemoteProtocol.allCases, id: \.self) { kind in
                        Button { model.newProfile(kind: kind) } label: { choice(kind) }
                            .buttonStyle(CardButtonStyle()).disabled(model.blocked)
                    }
                }
                Label(L("不确定选哪种？问一下给你账号的人。关掉这个窗口后，Harborleaf 仍在屏幕顶部的菜单栏里。"), systemImage: "questionmark.circle")
                    .font(.caption).foregroundStyle(.secondary).padding(.top, 4)
            }
            if let error = model.engineError {
                Notice(error, symbol: "exclamationmark.triangle.fill", color: .orange)
            }
        }
        .padding(40).frame(maxWidth: 820)
    }

    private func choice(_ kind: RemoteProtocol) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            IconTile(symbol: Theme.icon(kind), size: 40)
            Text(kind.title).font(.title3.weight(.semibold)).foregroundStyle(.primary)
            Text(L(Self.descriptions[kind] ?? "")).font(.callout).foregroundStyle(.secondary)
                .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 58, alignment: .topLeading)
            HStack(spacing: 4) {
                Text(L("添加这种连接"))
                Image(systemName: "arrow.right")
            }
            .font(.callout.weight(.medium)).foregroundStyle(Theme.accent)
        }
        .padding(20).frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

private struct UnavailableView: View {
    @Environment(\.harborleafLocalizer) private var L
    let title: String
    let message: String
    let fatal: Bool

    var body: some View {
        VStack(spacing: 18) {
            SymbolDisc(symbol: "exclamationmark.lock", size: 72, color: .orange)
            Text(title).font(Theme.display(25)).foregroundStyle(Theme.ink)
            Text(message).multilineTextAlignment(.center).textSelection(.enabled).foregroundStyle(.secondary)
                .frame(maxWidth: 530)
            if fatal { Button(L("退出此实例")) { NSApp.terminate(nil) }.buttonStyle(.borderedProminent).controlSize(.large) }
        }.padding(36).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct LogViewer: View {
    @Environment(\.harborleafLocalizer) private var L
    let profile: ConnectionProfile
    let paths: AppPaths
    @Environment(\.dismiss) private var dismiss
    @State private var contents = ""
    @State private var reading = false
    @State private var rawContents = ""
    @State private var showRaw = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                SymbolDisc(symbol: "doc.text.magnifyingglass", size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("\(profile.name) · 日志")).font(.title3.bold())
                    Text(L("这里显示日志的最后一部分（最多 64 KiB），排查问题时用。")).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if reading { ProgressView().controlSize(.small) }
                Button(L("刷新")) { Task { await readLog() } }.disabled(reading)
                Button(L("完成")) { dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(.borderedProminent)
            }
            if let diagnosis = ConnectionDiagnosis.latestStartupCode(in: rawContents) {
                Notice(L("最近一次记录的启动问题。\(diagnosis.message)"), symbol: "info.circle.fill", color: .orange)
            }
            ScrollView([.horizontal, .vertical]) {
                Text(showRaw ? rawContents : contents).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .topLeading).padding(14)
            }
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.hairline))
            HStack(spacing: 12) {
                Text(paths.log(profile.id).path).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 8)
                if profile.usesOpenSSH {
                    Toggle(L("显示重复的 SSH 库提示"), isOn: $showRaw).toggleStyle(.checkbox)
                }
                Button(L("显示完整日志文件")) {
                    NSWorkspace.shared.activateFileViewerSelecting([paths.log(profile.id)])
                }.disabled(rawContents.isEmpty)
            }
            .controlSize(.small)
        }.padding(22).frame(width: 800, height: 550).tint(Theme.accent).task { await readLog() }
    }

    @MainActor private func readLog() async {
        guard !reading else { return }
        reading = true
        let url = paths.log(profile.id)
        let log = await Task.detached(priority: .utility) { [L] in
            guard FileManager.default.fileExists(atPath: url.path) else { return L("还没有日志。连接之后这里会有记录。") }
            do {
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                let size = try handle.seekToEnd()
                try handle.seek(toOffset: size > 65_536 ? size - 65_536 : 0)
                return String(decoding: try handle.read(upToCount: 65_536) ?? Data(), as: UTF8.self)
            } catch { return L("读取日志失败：\(error.localizedDescription)") }
        }.value
        rawContents = log
        if profile.usesOpenSSH {
            let warning = "No host key validation is being performed"
            let lines = log.split(separator: "\n", omittingEmptySubsequences: false)
            let filtered = lines.filter { !$0.contains(warning) }
            contents = filtered.joined(separator: "\n")
            let removed = lines.count - filtered.count
            if removed > 0 {
                contents = L("已收起 \(removed) 条重复的提示。这个连接由这台 Mac 的 SSH 设置核对服务器身份。\n\n") + contents
            }
        } else { contents = log }
        reading = false
    }
}
