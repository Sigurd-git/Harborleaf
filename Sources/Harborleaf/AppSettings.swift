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
    @Published private(set) var codexMode = CodexAccountMode(rawValue: UserDefaults.standard.string(forKey: "aiPrivateCodexMode") ?? "") ?? .subscription
    @Published private(set) var claudeModel = UserDefaults.standard.string(forKey: "aiPrivateClaudeModel") ?? ""
    @Published private(set) var codexModel = UserDefaults.standard.string(forKey: "aiPrivateCodexModel." + (CodexAccountMode(rawValue: UserDefaults.standard.string(forKey: "aiPrivateCodexMode") ?? "") ?? .subscription).rawValue) ?? ""
    @Published private(set) var accountBusy = false
    @Published private(set) var accountNotice = ""
    private var accountTask: Task<Void,Never>?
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
        guard !accountBusy else { return }
        accountNotice = ""
        aiProvider = provider
        UserDefaults.standard.set(provider.rawValue, forKey: "aiAdviceProvider")
    }

    func aiModel(_ provider: AIProvider) -> String? {
        let value = (provider == .claude ? claudeModel : codexModel).trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private func accountText(_ zh: String, _ en: String) -> String {
        HarborleafLanguage.selected.resolved == .english ? en : zh
    }

    func setCodexMode(_ mode: CodexAccountMode) {
        guard !accountBusy else { return }
        codexMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: "aiPrivateCodexMode")
        codexModel = UserDefaults.standard.string(forKey: "aiPrivateCodexModel." + mode.rawValue) ?? ""
        catalogRequests[.chatgpt] = nil; aiToolStates[.chatgpt] = nil; modelCatalogs[.chatgpt] = nil
        accountNotice = ""
    }

    func setAIModel(_ value: String, provider: AIProvider) {
        if provider == .claude { claudeModel = value } else { codexModel = value }
        UserDefaults.standard.set(value, forKey: provider == .claude ? "aiPrivateClaudeModel" : "aiPrivateCodexModel." + codexMode.rawValue)
    }

    private func isolatedTool(_ provider: AIProvider) -> AITool? {
        guard let tool = aiTools[provider] else { return nil }
        return try? AIAccounts.isolate(tool, provider: provider, mode: codexMode)
    }

    private func authorized(_ tool: AITool, _ provider: AIProvider) async -> AITool? {
        if provider == .claude { return try? AIAccounts.authenticatedTool(tool, provider: provider) }
        guard case .ready = await AIToolLocator.state(.chatgpt, tool: tool) else { return nil }
        return tool
    }

    /// The browser, if needed, is opened by Codex itself. Only its exit status
    /// leaves this task. Neither CLI diagnostics nor a key may reach the UI/logs.
    func manageAccount(key: String? = nil, signOut: Bool = false) {
        guard !accountBusy else { return }
        let provider = aiProvider, mode = codexMode
        accountBusy = true; accountNotice = ""
        accountTask = Task {
            defer { accountBusy = false; accountTask = nil }
            await locateAITools()
            guard let tool = isolatedTool(provider) else {
                accountNotice = accountText("找不到 CLI，或无法打开 Harborleaf 的账号目录。", "The CLI or Harborleaf’s private account folder is unavailable.")
                return
            }
            do {
                if provider == .claude {
                    if signOut { try AIAccounts.removeClaude() }
                    else if let key, !key.isEmpty { try AIAccounts.saveClaude(key) }
                    else { throw CocoaError(.userCancelled) }
                } else {
                    let args: [String]
                    if signOut { args = ["logout"] }
                    else if mode == .api { guard let key, !key.isEmpty else { return }; args = ["login", "--with-api-key"] }
                    else {
                        args = ["login"]
                        accountNotice = accountText("请在浏览器中完成 ChatGPT 登录，再返回 Harborleaf。", "Complete the ChatGPT sign-in in your browser, then return here.")
                    }
                    let result = try await AIAccounts.codex(tool, args, key: key, timeout: !signOut && mode == .subscription ? 300 : 30)
                    guard result.status == 0 else { throw CocoaError(.executableRuntimeMismatch) }
                }
                guard !Task.isCancelled else { return }
                accountNotice = signOut ? accountText("此 Harborleaf 账号已退出。","Signed out of this Harborleaf account.")
                    : accountText("凭据已保存，正在刷新这个账号的模型。", "Credentials saved. Refreshing this account’s models.")
                await refreshModelCatalog(for: provider)
                if !signOut { accountNotice = "" }
            } catch {
                accountNotice = Task.isCancelled ? accountText("已取消登录。","Sign-in canceled.")
                    : accountText("未能完成账号操作。请检查网络、CLI 和凭据后重试。","Could not complete the account action. Check your connection, CLI and credentials, then try again.")
            }
        }
    }

    func cancelAccountLogin() { accountTask?.cancel() }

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

    func aiTool(refresh: Bool = false) async -> AITool? {
        let provider = aiProvider
        if refresh || aiTools[provider] == nil || toolDiscovery != nil { await locateAITools() }
        let mode = codexMode
        guard !accountBusy, let tool = isolatedTool(provider), let result = await authorized(tool, provider),
              aiProvider == provider, provider == .claude || mode == codexMode else { return nil }
        return result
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
        guard let base = isolatedTool(provider) else {
            aiToolStates[provider] = .missing
            modelCatalogs[provider] = .failed
            return
        }
        guard let tool = await authorized(base, provider) else {
            guard current() else { return }
            aiToolStates[provider] = .signedOut; modelCatalogs[provider] = nil
            return
        }
        guard current() else { return }
        do {
            let service = try AppResources.offlineServiceURL()
            let result = try await AIModelCatalogService.load(service: service, provider: provider, tool: tool)
            guard current() else { return }
            modelCatalogs[provider] = .ready(result)
            aiToolStates[provider] = .ready(detail: provider == .claude || codexMode == .api ? "API" : "ChatGPT")
        } catch {
            guard current() else { return }
            modelCatalogs[provider] = .failed; aiToolStates[provider] = .installed
        }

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
    @State private var managedProfile: ConnectionProfile?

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
                    if snapshot.engineVersion == 2 && snapshot.phase == .mounted {
                        Button(L("管理存储空间…")) { managedProfile = profile }
                            .disabled(!model.canManageStorage(profile.id))
                            .accessibilityIdentifier("settings-storage")
                    } else {
                        Button(L("管理连接")) { openWindow(id: "main") }
                    }
                }
            }
            .sheet(item: $managedProfile) { StorageSheet(model: model, profile: $0) }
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
    @State private var apiKey = ""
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
        .onChange(of: settings.aiProvider) { _, _ in apiKey = "" }
        .onChange(of: settings.codexMode) { _, _ in apiKey = "" }
        .onDisappear { apiKey = "" }
        .frame(width: 580, height: 540)
        .background(Theme.canvas)
        .tint(Theme.controlAccent)
        .task { await settings.refresh() }
        .task(id: [String(pane == .conflicts), settings.aiProvider.rawValue, settings.codexMode.rawValue, String(settings.aiAdvice), refreshID.uuidString]) {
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
            FinderMetadataSettings()
            if let model { SettingsStorage(model: model) }
            Section {
                Toggle(L("显示批次完成、失败与冲突通知"), isOn: Binding(get: { settings.notifications }, set: { enabled in Task { await settings.setNotifications(enabled) } }))
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    note(L("通知按连接合并，重复失败不会逐文件弹出。"))
                    note(settings.notificationStatusMessage)
                }
            }
            Section { FinderExtensionStatus { model?.resumeFinderIntegration() } }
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
                    }.pickerStyle(.segmented).disabled(settings.accountBusy)
                    accountControls
                    HStack {
                        Text(L("模型 ID"))
                        Menu {
                            Button(L("使用 Harborleaf 默认值")) { settings.setAIModel("", provider: settings.aiProvider) }
                            if case .ready(let catalog) = settings.modelCatalogs[settings.aiProvider] {
                                ForEach(catalog.models) { model in
                                    Button(model.name == model.id ? model.id : model.name + " — " + model.id) {
                                        settings.setAIModel(model.id, provider: settings.aiProvider)
                                    }
                                }
                            }
                        } label: {
                            Text(settings.aiModel(settings.aiProvider) ?? (settings.aiProvider == .claude
                                ? ui("Sonnet（默认）", "Sonnet (default)") : ui("CLI 默认模型", "CLI default model")))
                        }.disabled(settings.accountBusy)
                    }
                    catalogStatus(settings.aiProvider)
                    aiStatus(settings.aiProvider)
                    Toggle(L("打开冲突页面时自动给出建议"), isOn: Binding(get: { settings.aiAutomatic }, set: { settings.setAIAutomatic($0) }))
                }
            } header: {
                Text(L("AI 冲突建议"))
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    note(ui("AI 只给建议或草拟合并文字，文件改动由你确认。Harborleaf 使用独立账号；API 调用按所填密钥计费。","AI suggests actions or drafts a merge; you approve file changes. Harborleaf uses separate accounts. API usage is billed to your key."))
                    if settings.aiAdvice {
                        note(L("关闭“自动给出建议”后，需要你在每个冲突上点“让 AI 看看”才会发送。"))
                        Label {
                            let destination = settings.aiProvider.title
                            note(L("发送给 \(destination) 的信息包括文件名称、大小、修改时间和比较所需的文字。提交提示词时也会发送提示词。确认图片分析后，会发送去除元数据的缩略图、尺寸、差异和可用的时间。"))
                        } icon: { Image(systemName: "hand.raised.fill").font(.caption).foregroundStyle(.secondary) }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    private func ui(_ zh: String, _ en: String) -> String { L.language == .english ? en : zh }

    @ViewBuilder private var accountControls: some View {
        if settings.aiProvider == .chatgpt {
            Picker(ui("Codex 登录方式","Codex sign-in"), selection: Binding(get: { settings.codexMode }, set: { settings.setCodexMode($0) })) {
                Text(ui("ChatGPT 订阅","ChatGPT subscription")).tag(CodexAccountMode.subscription)
                Text("OpenAI API").tag(CodexAccountMode.api)
            }.disabled(settings.accountBusy)
        }
        if settings.aiProvider == .claude || settings.codexMode == .api {
            HStack {
                SecureField(settings.aiProvider == .claude ? "Anthropic API Key" : "OpenAI API Key", text: $apiKey)
                Button(ui("保存密钥","Save key")) {
                    let value = apiKey.trimmingCharacters(in: .whitespacesAndNewlines); apiKey = ""
                    settings.manageAccount(key: value)
                }.disabled(settings.accountBusy || apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        } else if settings.accountBusy {
            Button(ui("取消登录","Cancel sign-in")) { settings.cancelAccountLogin() }
        } else {
            Button(ui("用浏览器登录 ChatGPT","Sign in to ChatGPT in browser")) { settings.manageAccount() }
        }
        if case .ready = settings.aiToolStates[settings.aiProvider] {
            Button(ui("退出此 Harborleaf 账号","Sign out of this Harborleaf account")) { settings.manageAccount(signOut: true) }
                .disabled(settings.accountBusy)
        } else if case .installed = settings.aiToolStates[settings.aiProvider] {
            Button(ui("清除此 Harborleaf 凭据","Clear this Harborleaf credential")) { settings.manageAccount(signOut: true) }
                .disabled(settings.accountBusy)
        }
        note(ui("只复用这台 Mac 的 CLI 程序。登录仅用于 Harborleaf，不会读取或更改终端里的账号。","Only the installed CLI is shared. Signing in here does not read or change your terminal account."))
        if !settings.accountNotice.isEmpty { note(settings.accountNotice) }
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
                        Text(ui("这个账号没有返回可用的 CLI 模型。","No available CLI models were returned for this account."))
                    } else {
                        Text(L("模型列表来自当前 CLI。"))
                    }
                case .failed: Text(ui("无法核实账号的模型列表。请检查密钥或登录状态、网络和 CLI 后刷新。","Could not verify the account’s model list. Check your key or login, network and CLI, then refresh."))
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
                Label(ui("未能核实登录状态或模型目录。","The sign-in status or model catalog could not be verified."), systemImage: "checkmark.circle").foregroundStyle(.secondary)
            case .signedOut:
                Label(ui("尚未在 Harborleaf 配置此账号。","This account is not configured in Harborleaf."), systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            case .missing:
                Label(L("这台 Mac 上没有找到 \(provider.toolName)。\(provider.setupHint)"), systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            case nil:
                Label(L("正在检查…"), systemImage: "hourglass").foregroundStyle(.secondary)
            }
        }.font(.callout).fixedSize(horizontal: false, vertical: true)
    }
}
