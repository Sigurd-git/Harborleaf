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

struct SettingsView: View {
    @ObservedObject var settings: AppSettings
    @State private var confirmingSheruRestore = false
    var body: some View {
        ScrollView { Form {
            Toggle("登录时启动 CloudMount", isOn: Binding(get: { settings.launchAtLogin }, set: { enabled in Task { await settings.setLogin(enabled) } }))
                .disabled(settings.loginChangeInProgress)
            if settings.loginChangeInProgress {
                ProgressView("正在更新登录启动设置…").controlSize(.small).font(.caption)
            }
            Text("默认关闭。启动后按各连接的“自动连接”设置挂载。").font(.caption).foregroundStyle(.secondary)
            Toggle("显示批次完成、失败与冲突通知", isOn: Binding(get: { settings.notifications }, set: { enabled in Task { await settings.setNotifications(enabled) } }))
            Text("通知按连接合并，重复失败不会逐文件弹出。").font(.caption).foregroundStyle(.secondary)
            Text(settings.notificationStatusMessage).font(.caption).foregroundStyle(.secondary)
            if settings.loginNeedsApproval { Text("登录启动仍需系统批准。").font(.caption).foregroundStyle(.orange) }
            if settings.loginNeedsApproval { Button("打开登录项设置") { SMAppService.openSystemSettingsLoginItems() } }
            if !settings.message.isEmpty { Text(settings.message).foregroundStyle(.orange).textSelection(.enabled) }
            Divider().padding(.vertical, 8)
            Text("Sheru 原生模式兼容").font(.headline)
            if let compatibility = settings.sheruCompatibility {
                Label(sheruTitle(compatibility.state), systemImage: compatibility.state == .loaded ? "checkmark.circle.fill" : "info.circle")
                    .foregroundStyle(compatibility.state == .loaded ? Color.green : Color.secondary)
                Text(compatibility.detail).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            } else {
                Text("正在检查应用版本、桥接签名与进程载入状态").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button(settings.sheruChecking ? "正在检查" : "重新检查兼容状态") { Task { await settings.refreshSheru() } }
                    .disabled(settings.sheruChecking || settings.sheruRestoring)
                Button(settings.sheruRestoring ? "正在恢复" : "恢复官方 Sheru 备份") { confirmingSheruRestore = true }
                    .disabled(settings.sheruCompatibility?.canRestore != true || settings.sheruChecking || settings.sheruRestoring)
            }.fixedSize()
            Text("恢复前请正常退出 Sheru。恢复会关闭 CloudMount 在 Sheru 中的菜单与状态图标；当前应用副本会保留，连接数据不变。").font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if !settings.sheruMessage.isEmpty {
                Text(settings.sheruMessage).font(.caption).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }.padding(24) }.frame(width: 590, height: 540)
            .task { await settings.refresh(); await settings.refreshSheru() }
            .alert("恢复官方 Sheru 备份？", isPresented: $confirmingSheruRestore) {
                Button("取消", role: .cancel) {}
                Button("恢复官方备份") { Task { await settings.restoreSheru() } }
            } message: {
                Text("将验证官方备份并恢复 Sheru 0.1.17。当前应用会保留在 Applications 下，CloudMount 的连接和离线文件不受影响。")
            }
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
