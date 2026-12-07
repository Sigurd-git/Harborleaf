import AppKit
import HarborleafCore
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
    /// Off until the user turns it on: asking an AI sends file names and text off this Mac.
    @Published private(set) var aiAdvice = UserDefaults.standard.bool(forKey: "aiAdviceEnabled")
    @Published private(set) var aiProvider = AIProvider(rawValue: UserDefaults.standard.string(forKey: "aiAdviceProvider") ?? "") ?? .claude
    @Published private(set) var claudeModel = UserDefaults.standard.string(forKey: "aiClaudeModel") ?? "sonnet"
    @Published private(set) var codexModel = UserDefaults.standard.string(forKey: "aiCodexModel") ?? ""
    @Published private(set) var aiAutomatic = UserDefaults.standard.object(forKey: "aiAdviceAutomatic") as? Bool ?? true
    /// Off unless switched on: a conflict copy identical to its original is cleared
    /// without asking. Clearing deletes the uploaded copy on the server too, so
    /// it is the person's choice, not a default.
    @Published private(set) var autoCleanIdentical = UserDefaults.standard.object(forKey: "autoCleanIdenticalCopies") as? Bool ?? false
    @Published private(set) var aiToolStates: [AIProvider: AIToolState] = [:]
    enum ModelCatalogState {
        case loading
        case ready(AIModelCatalog)
        case failed
    }
    @Published private(set) var modelCatalogs: [AIProvider: ModelCatalogState] = [:]
    @Published private(set) var aiTools: [AIProvider: AITool] = [:]
    private var catalogRequests: [AIProvider: UUID] = [:]
    private var toolDiscovery: Task<Void, Never>?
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
        case .authorized: return L("系统通知权限：已允许。")
        case .provisional: return L("系统通知权限：已临时允许。")
        case .denied: return L("系统通知权限：未允许。可在系统设置的通知中允许 Harborleaf。")
        case .notDetermined: return L("系统通知权限：尚未请求。开启批次通知时才会申请权限。")
        case nil: return L("正在读取系统通知权限…")
        @unknown default: return L("系统通知权限：未知。")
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
    }

    func setAIProvider(_ provider: AIProvider) {
        aiProvider = provider
        UserDefaults.standard.set(provider.rawValue, forKey: "aiAdviceProvider")
    }

    func aiModel(_ provider: AIProvider) -> String? {
        let value = (provider == .claude ? claudeModel : codexModel).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    func setAIModel(_ value: String, provider: AIProvider) {
        if provider == .claude { claudeModel = value } else { codexModel = value }
        UserDefaults.standard.set(value, forKey: provider == .claude ? "aiClaudeModel" : "aiCodexModel")
    }

    func setAutoCleanIdentical(_ enabled: Bool) {
        autoCleanIdentical = enabled
        UserDefaults.standard.set(enabled, forKey: "autoCleanIdenticalCopies")
    }

    func setAIAutomatic(_ enabled: Bool) {
        aiAutomatic = enabled
        UserDefaults.standard.set(enabled, forKey: "aiAdviceAutomatic")
    }

    private func locateAITools() async {
        if let pending = toolDiscovery { await pending.value; return }
        let task = Task { @MainActor in
            let path = await AIToolLocator.searchPath()
            for provider in AIProvider.allCases {
                let tool = AIToolLocator.find(provider, searchPath: path)
                if aiTools[provider] != tool {
                    aiToolStates[provider] = nil
                    aiTools[provider] = tool
                }
            }
            toolDiscovery = nil
        }
        toolDiscovery = task
        await task.value
    }

    func aiTool() async -> AITool? {
        let provider = aiProvider
        if aiTools[provider] == nil || toolDiscovery != nil { await locateAITools() }
        return aiTools[provider]
    }

    func refreshModelCatalog(for provider: AIProvider) async {
        let token = UUID()
        catalogRequests[provider] = token
        modelCatalogs[provider] = .loading
        aiToolStates[provider] = nil
        await locateAITools()
        func current() -> Bool {
            !Task.isCancelled && aiAdvice && aiProvider == provider && catalogRequests[provider] == token
        }
        guard current() else { return }
        guard let tool = aiTools[provider] else {
            aiToolStates[provider] = .missing
            modelCatalogs[provider] = .failed
            return
        }
        async let login = AIToolLocator.state(provider, tool: tool)
        do {
            let service = try AppResources.offlineServiceURL()
            let result = try await AIModelCatalogService.load(service: service, provider: provider, tool: tool)
            guard current(), aiTools[provider] == tool else { return }
            modelCatalogs[provider] = .ready(result)
        } catch {
            guard current(), aiTools[provider] == tool else { return }
            modelCatalogs[provider] = .failed
        }
        let state = await login
        if current(), aiTools[provider] == tool { aiToolStates[provider] = state }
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
        } catch { message = L("登录启动未生效：\(error.localizedDescription)") }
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
            } catch { if notifications { message = L("通知权限申请失败：\(error.localizedDescription)") } }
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
            let request = UNNotificationRequest(identifier: "harborleaf-" + id.uuidString, content: content, trigger: nil)
            do { try await UNUserNotificationCenter.current().add(request) }
            catch { NSLog("Harborleaf notification delivery failed") }
        }
    }
}

private struct SettingsStorage: View {
    @Environment(\.harborleafLocalizer) private var L
    @Environment(\.openWindow) private var openWindow
    @ObservedObject var model: AppModel

    var body: some View {
        if let profile = model.selectedProfile, let snapshot = model.snapshots[profile.id],
           [.mounted, .draining].contains(snapshot.phase), !model.reconnectableIDs.contains(profile.id) {
            Section {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L("占用这台 Mac")).font(.callout.weight(.semibold))
                        Text(profile.name + " · " + DisplayFormat.bytes(snapshot.bytesUsed))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Button(L("管理连接")) { openWindow(id: "main") }
                }
            }
        }
    }
}

/// General, Finder extension, and file conflict settings.
struct SettingsView: View {
    @Environment(\.harborleafLocalizer) private var L
    @AppStorage(HarborleafLanguage.preferenceKey) private var language = HarborleafLanguage.defaultLanguage
    enum Pane: Hashable { case general, conflicts }

    @ObservedObject var settings: AppSettings
    private let updater: AppUpdater?
    private let model: AppModel?
    @State private var refreshID = UUID()
    @State private var pane: Pane

    init(settings: AppSettings, pane: Pane = .general, updater: AppUpdater? = nil, model: AppModel? = nil) {
        self.settings = settings
        self.updater = updater
        self.model = model
        _pane = State(initialValue: pane)
    }

    var body: some View {
        let title = L("设置")
        VStack(spacing: 0) {
            HStack(spacing: 18) {
                Text(title).font(Theme.display(27)).foregroundStyle(Theme.ink).accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                Picker(title, selection: $pane) {
                    Text(L("通用")).tag(Pane.general)
                    Text(L("文件冲突")).tag(Pane.conflicts)
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 228)
            }
            .padding(.horizontal, 24).padding(.vertical, 16)
            Rectangle().fill(Theme.hairline).frame(height: 1)
            switch pane {
            case .general: general
            case .conflicts: conflicts
            }
        }
        .frame(width: 580, height: 540)
        .background(Theme.canvas)
        .tint(Theme.controlAccent)
        .task { await settings.refresh() }
        .task(id: [String(pane == .conflicts), settings.aiProvider.rawValue, String(settings.aiAdvice), refreshID.uuidString]) {
            if pane == .conflicts && settings.aiAdvice { await settings.refreshModelCatalog(for: settings.aiProvider) }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text).font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
    }

    private var general: some View {
        Form {
            Section {
                Picker(L("语言"), selection: $language) {
                    Text(L("跟随系统")).tag(HarborleafLanguage.system)
                    Text(verbatim: "English").tag(HarborleafLanguage.english)
                    Text(verbatim: "简体中文").tag(HarborleafLanguage.simplifiedChinese)
                }
            }
            Section {
                Toggle(L("登录时启动 Harborleaf"), isOn: Binding(get: { settings.launchAtLogin }, set: { enabled in Task { await settings.setLogin(enabled) } }))
                    .disabled(settings.loginChangeInProgress)
                if settings.loginChangeInProgress {
                    ProgressView(L("正在更新登录启动设置…")).controlSize(.small).font(.caption)
                }
                if settings.loginNeedsApproval {
                    HStack {
                        Label(L("登录启动仍需系统批准。"), systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Spacer()
                        Button(L("打开登录项设置")) { SMAppService.openSystemSettingsLoginItems() }
                    }
                }
            } footer: {
                note(L("默认关闭。打开后，设了“启动时自动连接”的连接会在开机登录后自己连上。"))
            }
            if let model { SettingsStorage(model: model) }
            Section {
                Toggle(L("显示批次完成、失败与冲突通知"), isOn: Binding(get: { settings.notifications }, set: { enabled in Task { await settings.setNotifications(enabled) } }))
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    note(L("通知按连接合并，重复失败不会逐文件弹出。"))
                    note(settings.notificationStatusMessage)
                }
            }
            Section { FinderExtensionStatus() }
            if let updater { UpdateSettingsSection(updater: updater) }
            if !settings.message.isEmpty {
                Section { Text(settings.message).foregroundStyle(.orange).textSelection(.enabled) }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    private var conflicts: some View {
        Form {
            Section {
                Toggle(L("两个版本内容完全一样时，自动处理并清理多余的副本"),
                       isOn: Binding(get: { settings.autoCleanIdentical }, set: { settings.setAutoCleanIdentical($0) }))
            } header: {
                Text(L("文件冲突"))
            } footer: {
                note(L("默认关闭。打开后，Harborleaf 会逐字节比较两个版本，完全一样时不用你选：多余的副本先在这台 Mac 的废纸篓里留一份，再从文件夹里删除，服务器上的这个副本也会一起删除。共用这个文件夹的其他人将看不到它。有任何不同都不会自动处理。"))
            }
            Section {
                Toggle(L("同一个文件两边都改了时，让 AI 帮我看看该留哪个"), isOn: Binding(get: { settings.aiAdvice }, set: { settings.setAIAdvice($0) }))
                if settings.aiAdvice {
                    Picker(L("使用哪个 AI"), selection: Binding(get: { settings.aiProvider }, set: { settings.setAIProvider($0) })) {
                        ForEach(AIProvider.allCases) { Text($0 == .claude ? "Claude" : "ChatGPT / Codex").tag($0) }
                    }.pickerStyle(.segmented)
                    HStack {
                        Text(L("模型 ID"))
                        TextField(settings.aiProvider == .claude ? L("留空使用 Sonnet") : L("留空使用 Codex 默认模型"), text: Binding(get: { settings.aiProvider == .claude ? settings.claudeModel : settings.codexModel }, set: { settings.setAIModel($0, provider: settings.aiProvider) }))
                            .frame(minWidth: 120)
                        Menu(L("模型列表")) {
                            Button(L("使用 Harborleaf 默认值")) { settings.setAIModel("", provider: settings.aiProvider) }
                            if case .ready(let catalog) = settings.modelCatalogs[settings.aiProvider] {
                                if !catalog.models.isEmpty { Divider() }
                                ForEach(catalog.models) { model in
                                    Button {
                                        settings.setAIModel(model.id, provider: settings.aiProvider)
                                    } label: {
                                        Text((model.name == model.id ? model.id : model.name + " — " + model.id)
                                             + (model.isDefault == true ? L("（CLI 推荐默认）") : ""))
                                    }.help(model.description ?? model.id)
                                }
                            }
                        }.fixedSize()
                    }
                    catalogStatus(settings.aiProvider)
                    aiStatus(settings.aiProvider)
                    Toggle(L("打开冲突页面时自动给出建议"), isOn: Binding(get: { settings.aiAutomatic }, set: { settings.setAIAutomatic($0) }))
                }
            } header: {
                Text(L("AI 冲突建议"))
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    note(L("AI 只给建议，也可以帮你把两个版本的文字合在一起；做不做都由你点按钮决定，它不会自己改动或删除任何文件。使用你已经登录的 Claude 或 ChatGPT 订阅，不需要另外付费或填写密钥。"))
                    if settings.aiAdvice {
                        note(L("关闭“自动给出建议”后，需要你在每个冲突上点“让 AI 看看”才会发送。"))
                        Label {
                            note(L("会发送给 \(settings.aiProvider.title) 的内容：这个文件的名称、大小、修改时间，以及两个版本里的文字（自动建议可能只发送节选；短文本合并会发送全文，长文本会分段发送差异和附近的文字）。在图片比较窗口单独同意后，会发送两张去除嵌入元数据的预览图、尺寸、像素差异和可用的修改、拍摄、生成时间。"))
                        } icon: { Image(systemName: "hand.raised.fill").font(.caption).foregroundStyle(.secondary) }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    @ViewBuilder private func catalogStatus(_ provider: AIProvider) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                switch settings.modelCatalogs[provider] {
                case .loading: Text(L("正在读取 CLI 模型列表…"))
                case .ready(let catalog):
                    if let recommended = catalog.models.first(where: { $0.isDefault == true }) {
                        Text(L("CLI 推荐模型：\(recommended.id)")).textSelection(.enabled)
                    } else if catalog.models.isEmpty {
                        Text(L("CLI 未返回可选模型，可手动输入模型 ID。"))
                    } else {
                        Text(L("模型列表来自当前 CLI。"))
                    }
                case .failed: Text(L("无法读取模型列表；请检查 CLI 或手动输入模型 ID。"))
                case nil: Text(L("尚未读取模型列表。"))
                }
                Spacer()
                Button(L("刷新模型列表")) { refreshID = UUID() }
                    .controlSize(.small)
            }
            if let path = settings.aiTools[provider]?.executable.path {
                HStack {
                    Text(L("使用的 CLI：")) + Text(verbatim: path)
                    Button(L("复制路径")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(path, forType: .string)
                    }.controlSize(.small)
                }.textSelection(.enabled)
            }
        }.font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func aiStatus(_ provider: AIProvider) -> some View {
        HStack(alignment: .firstTextBaseline) {
            switch settings.aiToolStates[provider] {
            case .ready(let detail):
                Label(L("已登录 \(provider.title)") + (detail.isEmpty ? "" : "（\(detail)）") + L("，可以使用"), systemImage: "checkmark.circle.fill").foregroundStyle(Theme.accent)
            case .installed:
                Label(L("已找到 \(provider.toolName)，第一次请求时会确认登录状态"), systemImage: "checkmark.circle").foregroundStyle(.secondary)
            case .signedOut:
                Label(L("\(provider.title) 还没有登录。\(provider.setupHint)"), systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            case .missing:
                Label(L("这台 Mac 上没有找到 \(provider.toolName)。\(provider.setupHint)"), systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            case nil:
                Label(L("正在检查…"), systemImage: "hourglass").foregroundStyle(.secondary)
            }
        }.font(.callout).fixedSize(horizontal: false, vertical: true)
    }
}
