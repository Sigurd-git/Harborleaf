import AppKit
import CloudMountCore
import SwiftUI

@MainActor
final class CloudMountAppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // An unbundled `swift run` executable also needs a regular macOS activation policy.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        model?.requestTermination(sender) ?? .terminateNow
    }
}

@main
enum CloudMountLauncher {
    static func main() {
        #if DEBUG
        if let index = CommandLine.arguments.firstIndex(of: "--render-ui"), index + 1 < CommandLine.arguments.count {
            MainActor.assumeIsolated { UIPreviewRenderer.run(output: URL(fileURLWithPath: CommandLine.arguments[index + 1], isDirectory: true)) }
        }
        #endif
        CloudMountApp.main()
    }
}

struct CloudMountApp: App {
    @NSApplicationDelegateAdaptor(CloudMountAppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup("CloudMount", id: "main") {
            MainView(model: model)
                .onAppear {
                    appDelegate.model = model
                    model.start()
                }
        }
        .defaultSize(width: 1160, height: 790)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("新建连接…") { model.newProfile() }.keyboardShortcut("n")
                    .disabled(!model.storageReady || model.blocked)
            }
            CommandGroup(replacing: .help) {
                Button("使用引导") { model.showingGuide = true }
                Button("查看帮助") { model.showTroubleshooting() }
            }
            CommandMenu("连接") {
                if let profile = model.selectedProfile {
                    ConnectionActions(model: model, profile: profile, logs: { model.logID = profile.id })
                }
            }
        }

        MenuBarExtra {
            MenuBarPanel(model: model)
                .onAppear {
                    appDelegate.model = model
                    model.start()
                }
        } label: {
            Image(systemName: model.quitting ? "arrow.up.circle" :
                    (model.attentionCount > 0 || model.finderNotice != nil ? "exclamationmark.circle" : "externaldrive.badge.icloud"))
        }
        .menuBarExtraStyle(.window)

        Settings { SettingsView(settings: model.settings) }
    }
}

private struct MenuBarPanel: View {
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Image(systemName: "externaldrive.badge.icloud").font(.title2).foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 3) {
                    Text("CloudMount").font(.headline)
                    Text("\(model.mountedCount) 个已连接 · \(model.pendingCount) 个文件等待或正在上传")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            if let notice = model.notice {
                VStack(alignment: .leading, spacing: 8) {
                    Text(notice.title).font(.callout.weight(.semibold))
                    Text(notice.message).font(.caption).lineLimit(6).textSelection(.enabled)
                    HStack {
                        Button("查看详情") {
                            openWindow(id: "main")
                            NSApp.activate(ignoringOtherApps: true)
                        }
                        Spacer()
                        Button("知道了") { model.notice = nil }
                    }.controlSize(.small)
                }.foregroundStyle(.orange).padding(12)
                    .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            }
            if let notice = model.finderNotice {
                VStack(alignment: .leading, spacing: 8) {
                    Text(notice.title).font(.callout.weight(.semibold))
                    Text(notice.message).font(.caption).lineLimit(6)
                    HStack {
                        if let id = notice.connectionID {
                            Button("查看连接") {
                                model.selection = id
                                openWindow(id: "main")
                                NSApp.activate(ignoringOtherApps: true)
                            }
                            if let path = notice.filePath {
                                Button("在 Finder 中显示") { model.revealFiles([path], connectionID: id) }
                            }
                        }
                        Spacer()
                        Button("知道了") { model.finderNotice = nil }
                    }.controlSize(.small)
                }.padding(12).background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            }
            if let fatal = model.fatalError {
                Text(fatal).font(.callout).foregroundStyle(.orange)
            } else if model.booting || model.quitting {
                HStack { ProgressView().controlSize(.small); Text(model.activity).font(.caption) }
            } else if model.profiles.isEmpty {
                Text("还没有连接。点“管理连接”添加一个，服务器上的文件就会出现在 Finder 里。")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(spacing: 12) {
                        ForEach(model.profiles) { profile in
                            connection(profile)
                            if profile.id != model.profiles.last?.id { Divider() }
                        }
                    }
                }.frame(maxHeight: 340)
            }
            Divider()
            HStack {
                Button("管理连接") {
                    openWindow(id: "main")
                    NSApp.activate(ignoringOtherApps: true)
                }
                Spacer()
                Button(model.quitting ? "正在退出…" : "退出") { NSApp.terminate(nil) }.disabled(model.quitting)
            }
        }.padding(18).frame(width: 370).tint(Theme.accent)
    }

    private func connection(_ profile: ConnectionProfile) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Circle().fill(Theme.color(model.snapshots[profile.id])).frame(width: 7, height: 7)
                Text(profile.name).font(.callout.weight(.medium)).lineLimit(1)
                Spacer()
                if model.busyIDs.contains(profile.id) { ProgressView().controlSize(.mini) }
                else { Text(model.snapshots[profile.id]?.statusTitle ?? "等待读取状态").font(.caption).foregroundStyle(.secondary) }
            }
            if let snapshot = model.snapshots[profile.id] {
                Text("等待上传 \(snapshot.queued) · 正在上传 \(snapshot.uploading) · 需要你处理 \(snapshot.conflicts + snapshot.actionableTransfers)")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                if snapshot.identityBlocked || snapshot.conflicts > 0 {
                    Button(snapshot.identityBlocked ? "查看怎么恢复" : "去选择留哪个版本") {
                        model.selection = profile.id
                        model.recoveryID = profile.id
                        openWindow(id: "main")
                        NSApp.activate(ignoringOtherApps: true)
                    }.controlSize(.small)
                }
            }
            HStack(spacing: 10) {
                if model.canConnect(profile.id) {
                    Button(model.isReconnection(profile.id) ? "重新连接" : "连接") {
                        Task { await model.perform(.connect, id: profile.id) }
                    }
                }
                Button("打开文件夹") { model.openFinder(profile.id) }
                    .disabled(model.snapshots[profile.id]?.phase != .mounted || model.isBusy(profile.id))
                Button("断开") { Task { await model.perform(.disconnect, id: profile.id) } }
                    .disabled(!model.hasConnection(profile.id) || model.isBusy(profile.id))
                Spacer()
            }.controlSize(.small)
            if let label = model.busyLabels[profile.id] {
                Text(label).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
    }
}
