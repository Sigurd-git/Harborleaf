import AppKit
import CloudMountCore
import Combine
import ServiceManagement
import SwiftUI
import UserNotifications

@MainActor
final class AppSettings: ObservableObject {
    @Published private(set) var launchAtLogin = [.enabled, .requiresApproval].contains(SMAppService.mainApp.status)
    @Published private(set) var loginNeedsApproval = SMAppService.mainApp.status == .requiresApproval
    @Published private(set) var loginChangeInProgress = false
    @Published private(set) var notifications = UserDefaults.standard.bool(forKey: "notificationsEnabled")
    @Published private(set) var notificationAuthorization: UNAuthorizationStatus?
    @Published private(set) var message = ""
    @Published private(set) var sheruCompatibility: SheruCompatibilityResult?
    @Published private(set) var sheruChecking = false
    @Published private(set) var sheruRestoring = false
    @Published private(set) var sheruMessage = ""
    /// Off until the user turns it on: asking an AI sends file names and text off this Mac.
    @Published private(set) var aiAdvice = UserDefaults.standard.bool(forKey: "aiAdviceEnabled")
    @Published private(set) var aiProvider = AIProvider(rawValue: UserDefaults.standard.string(forKey: "aiAdviceProvider") ?? "") ?? .claude
    @Published private(set) var aiAutomatic = UserDefaults.standard.object(forKey: "aiAdviceAutomatic") as? Bool ?? true
    /// Off unless switched on: a conflict copy identical to its original is cleared
    /// without asking. Clearing deletes the uploaded copy on the server too, so
    /// it is the person's choice, not a default.
    @Published private(set) var autoCleanIdentical = UserDefaults.standard.object(forKey: "autoCleanIdenticalCopies") as? Bool ?? false
    @Published private(set) var aiToolStates: [AIProvider: AIToolState] = [:]
    @Published private(set) var aiChecking = false
    private var aiTools: [AIProvider: AITool] = [:]
    private var aiSearchPath: String?
    private var activationObserver: AnyCancellable?

    init() {
        activationObserver = NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in Task { @MainActor in await self?.refresh() } }
        Task { [weak self] in await self?.refresh() }
    }

    var notificationsAuthorized: Bool {
        notificationAuthorization == .authorized || notificationAuthorization == .provisional
    }

    var notificationStatusMessage: String {
        switch notificationAuthorization {
        case .authorized: return "系统通知权限：已允许。"
        case .provisional: return "系统通知权限：已临时允许。"
        case .denied: return "系统通知权限：未允许。可在系统设置的通知中允许 CloudMount。"
        case .notDetermined: return "系统通知权限：尚未请求。开启批次通知时才会申请权限。"
        case nil: return "正在读取系统通知权限…"
        @unknown default: return "系统通知权限：未知。"
        }
    }

    private func refreshLoginStatus() {
        let status = SMAppService.mainApp.status
        launchAtLogin = status == .enabled || status == .requiresApproval
        loginNeedsApproval = status == .requiresApproval
    }

    func refresh() async {
        refreshLoginStatus()
        notificationAuthorization = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    func setAIAdvice(_ enabled: Bool) {
        aiAdvice = enabled
        UserDefaults.standard.set(enabled, forKey: "aiAdviceEnabled")
        if enabled { Task { await refreshAITools() } }
    }

    func setAIProvider(_ provider: AIProvider) {
        aiProvider = provider
        UserDefaults.standard.set(provider.rawValue, forKey: "aiAdviceProvider")
    }

    func setAutoCleanIdentical(_ enabled: Bool) {
        autoCleanIdentical = enabled
        UserDefaults.standard.set(enabled, forKey: "autoCleanIdenticalCopies")
    }

    func setAIAutomatic(_ enabled: Bool) {
        aiAutomatic = enabled
        UserDefaults.standard.set(enabled, forKey: "aiAdviceAutomatic")
    }

    /// Looks for both command-line tools and asks each whether an account is signed in.
    func refreshAITools() async {
        guard !aiChecking else { return }
        aiChecking = true
        defer { aiChecking = false }
        let path = await AIToolLocator.searchPath()
        aiSearchPath = path
        for provider in AIProvider.allCases {
            let tool = AIToolLocator.find(provider, searchPath: path)
            aiTools[provider] = tool
            aiToolStates[provider] = await AIToolLocator.state(provider, tool: tool)
        }
    }

    /// The tool for the chosen service, looked up on first use.
    func aiTool() async -> AITool? {
        if aiSearchPath == nil { await refreshAITools() }
        return aiTools[aiProvider]
    }

    func refreshSheru() async {
        guard !sheruChecking, !sheruRestoring else { return }
        sheruChecking = true
        defer { sheruChecking = false }
        sheruCompatibility = await SheruCompatibility.inspect()
    }

    func restoreSheru() async {
        guard !sheruRestoring, !sheruChecking, sheruCompatibility?.canRestore == true else { return }
        sheruRestoring = true
        sheruMessage = ""
        do {
            let result = try await SheruCompatibility.restoreOfficialBackup()
            sheruMessage = "已恢复官方 Sheru。" + (result.preservedApplication.map { "原应用已保留在 \($0.path)" } ?? "")
        } catch { sheruMessage = error.localizedDescription }
        sheruRestoring = false
        await refreshSheru()
    }

    func setLogin(_ enabled: Bool) async {
        guard !loginChangeInProgress else { return }
        loginChangeInProgress = true
        message = ""
        defer {
            refreshLoginStatus()
            loginChangeInProgress = false
        }
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try await SMAppService.mainApp.unregister() }
        } catch { message = "登录启动未生效：\(error.localizedDescription)" }
    }

    func setNotifications(_ enabled: Bool) async {
        // The toggle is the user's preference; system authorization is shown separately.
        notifications = enabled
        UserDefaults.standard.set(enabled, forKey: "notificationsEnabled")
        message = ""
        if enabled {
            do {
                let center = UNUserNotificationCenter.current()
                let status = await center.notificationSettings().authorizationStatus
                if notifications, status == .notDetermined {
                    _ = try await center.requestAuthorization(options: [.alert, .sound])
                }
            } catch { if notifications { message = "通知权限申请失败：\(error.localizedDescription)" } }
        }
        await refresh()
    }

    func notify(id: UUID, title: String, body: String) {
        guard notifications else { return }
        Task { [weak self] in
            guard let self else { return }
            // Refresh authorization before delivery, including changes made in System Settings.
            await self.refresh()
            guard self.notifications, self.notificationsAuthorized else { return }
            let content = UNMutableNotificationContent(); content.title = title; content.body = body
            // The same connection identifier replaces a still-pending batch notice.
            let request = UNNotificationRequest(identifier: "cloudmount-" + id.uuidString, content: content, trigger: nil)
            do { try await UNUserNotificationCenter.current().add(request) }
            catch { NSLog("CloudMount notification delivery failed") }
        }
    }
}

/// Three short panes instead of one long page: what the app does on its own,
/// how file conflicts are handled, and the Sheru bridge.
struct SettingsView: View {
    enum Pane: Hashable { case general, conflicts, sheru }

    @ObservedObject var settings: AppSettings
    @State private var pane: Pane
    @State private var confirmingSheruRestore = false

    init(settings: AppSettings, pane: Pane = .general) {
        self.settings = settings
        _pane = State(initialValue: pane)
    }

    var body: some View {
        TabView(selection: $pane) {
            general.tabItem { Label("通用", systemImage: "gearshape") }.tag(Pane.general)
            conflicts.tabItem { Label("文件冲突", systemImage: "arrow.triangle.branch") }.tag(Pane.conflicts)
            sheru.tabItem { Label("Sheru", systemImage: "puzzlepiece.extension") }.tag(Pane.sheru)
        }
        .frame(width: 580, height: 540)
        .tint(Theme.accent)
        .task { await settings.refresh(); await settings.refreshSheru() }
        .task { if settings.aiAdvice { await settings.refreshAITools() } }
        .alert("恢复官方 Sheru 备份？", isPresented: $confirmingSheruRestore) {
            Button("取消", role: .cancel) {}
            Button("恢复官方备份") { Task { await settings.restoreSheru() } }
        } message: {
            Text("将验证官方备份并恢复 Sheru 0.1.17。当前应用会保留在 Applications 下，CloudMount 的连接和离线文件不受影响。")
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
    }

    private var general: some View {
        Form {
            Section {
                Toggle("登录时启动 CloudMount", isOn: Binding(get: { settings.launchAtLogin }, set: { enabled in Task { await settings.setLogin(enabled) } }))
                    .disabled(settings.loginChangeInProgress)
                if settings.loginChangeInProgress {
                    ProgressView("正在更新登录启动设置…").controlSize(.small).font(.caption)
                }
                if settings.loginNeedsApproval {
                    HStack {
                        Label("登录启动仍需系统批准。", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Spacer()
                        Button("打开登录项设置") { SMAppService.openSystemSettingsLoginItems() }
                    }
                }
            } footer: {
                note("默认关闭。打开后，设了“启动时自动连接”的连接会在开机登录后自己连上。")
            }
            Section {
                Toggle("显示批次完成、失败与冲突通知", isOn: Binding(get: { settings.notifications }, set: { enabled in Task { await settings.setNotifications(enabled) } }))
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    note("通知按连接合并，重复失败不会逐文件弹出。")
                    note(settings.notificationStatusMessage)
                }
            }
            if !settings.message.isEmpty {
                Section { Text(settings.message).foregroundStyle(.orange).textSelection(.enabled) }
            }
        }
        .formStyle(.grouped)
    }

    private var conflicts: some View {
        Form {
            Section {
                Toggle("两个版本内容完全一样时，自动处理并清理多余的副本",
                       isOn: Binding(get: { settings.autoCleanIdentical }, set: { settings.setAutoCleanIdentical($0) }))
            } header: {
                Text("文件冲突")
            } footer: {
                note("默认关闭。打开后，CloudMount 会逐字节比较两个版本，完全一样时不用你选：多余的副本先在这台 Mac 的废纸篓里留一份，再从文件夹里删除，服务器上的这个副本也会一起删除。共用这个文件夹的其他人将看不到它。有任何不同都不会自动处理。")
            }
            Section {
                Toggle("同一个文件两边都改了时，让 AI 帮我看看该留哪个", isOn: Binding(get: { settings.aiAdvice }, set: { settings.setAIAdvice($0) }))
                if settings.aiAdvice {
                    Picker("使用哪个 AI", selection: Binding(get: { settings.aiProvider }, set: { settings.setAIProvider($0) })) {
                        ForEach(AIProvider.allCases) { Text($0.title).tag($0) }
                    }.pickerStyle(.segmented)
                    aiStatus(settings.aiProvider)
                    Toggle("打开冲突页面时自动给出建议", isOn: Binding(get: { settings.aiAutomatic }, set: { settings.setAIAutomatic($0) }))
                }
            } header: {
                Text("AI 冲突建议")
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    note("AI 只给建议，也可以帮你把两个版本的文字合在一起；做不做都由你点按钮决定，它不会自己改动或删除任何文件。使用你已经登录的 Claude 或 ChatGPT 订阅，不需要另外付费或填写密钥。")
                    if settings.aiAdvice {
                        note("关闭“自动给出建议”后，需要你在每个冲突上点“让 AI 看看”才会发送。")
                        Label {
                            note("会发送给 \(settings.aiProvider.title) 的内容：这个文件的名称、大小、修改时间，以及两个版本里的文字（每个版本最多约 48 KB）。图片、图件等非文字文件只发送名称、大小和时间，不发送文件内容。其他文件不会被发送。")
                        } icon: { Image(systemName: "hand.raised.fill").font(.caption).foregroundStyle(.secondary) }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var sheru: some View {
        Form {
            Section {
                if let compatibility = settings.sheruCompatibility {
                    Label(sheruTitle(compatibility.state), systemImage: compatibility.state == .loaded ? "checkmark.circle.fill" : "info.circle")
                        .foregroundStyle(compatibility.state == .loaded ? Theme.accent : Color.secondary)
                    Text(compatibility.detail).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                } else {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在检查应用版本、桥接签名与进程载入状态").font(.callout).foregroundStyle(.secondary)
                    }
                }
                HStack {
                    Button(settings.sheruChecking ? "正在检查" : "重新检查兼容状态") { Task { await settings.refreshSheru() } }
                        .disabled(settings.sheruChecking || settings.sheruRestoring)
                    Button(settings.sheruRestoring ? "正在恢复" : "恢复官方 Sheru 备份") { confirmingSheruRestore = true }
                        .disabled(settings.sheruCompatibility?.canRestore != true || settings.sheruChecking || settings.sheruRestoring)
                    Spacer()
                }
                if !settings.sheruMessage.isEmpty {
                    Text(settings.sheruMessage).font(.caption).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                Text("Sheru 原生模式兼容")
            } footer: {
                note("恢复前请正常退出 Sheru。恢复会关闭 CloudMount 在 Sheru 中的菜单与状态图标；当前应用副本会保留，连接数据不变。")
            }
        }
        .formStyle(.grouped)
    }

    @ViewBuilder private func aiStatus(_ provider: AIProvider) -> some View {
        HStack(alignment: .firstTextBaseline) {
            switch settings.aiToolStates[provider] {
            case .ready(let detail):
                Label("已登录 \(provider.title)" + (detail.isEmpty ? "" : "（\(detail)）") + "，可以使用", systemImage: "checkmark.circle.fill").foregroundStyle(Theme.accent)
            case .installed:
                Label("已找到 \(provider.toolName)，第一次请求时会确认登录状态", systemImage: "checkmark.circle").foregroundStyle(.secondary)
            case .signedOut:
                Label("\(provider.title) 还没有登录。\(provider.setupHint)", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            case .missing:
                Label("这台 Mac 上没有找到 \(provider.toolName)。\(provider.setupHint)", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            case nil:
                Label(settings.aiChecking ? "正在检查…" : "尚未检查", systemImage: "hourglass").foregroundStyle(.secondary)
            }
            Spacer()
            Button(settings.aiChecking ? "正在检查" : "重新检查") { Task { await settings.refreshAITools() } }.disabled(settings.aiChecking)
                .controlSize(.small)
        }.font(.callout).fixedSize(horizontal: false, vertical: true)
    }

    private func sheruTitle(_ state: SheruCompatibilityState) -> String {
        switch state {
        case .loaded: return "桥接已载入"
        case .installedNotRunning: return "桥接已安装，等待 Sheru 启动"
        case .missing: return "未安装 Sheru"
        case .unsupported: return "兼容状态需要处理"
        }
    }
}
