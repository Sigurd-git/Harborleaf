import AppKit
import HarborleafCore
import SwiftUI

@MainActor
final class HarborleafAppDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?
    let updater = AppUpdater()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // An unbundled `swift run` executable also needs a regular macOS activation policy.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        updater.start()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        model?.requestTermination(sender) ?? .terminateNow
    }
}

@main
enum HarborleafLauncher {
    static func main() {
        #if DEBUG
        if let index = CommandLine.arguments.firstIndex(of: "--render-ui"), index + 1 < CommandLine.arguments.count {
            MainActor.assumeIsolated { UIPreviewRenderer.run(output: URL(fileURLWithPath: CommandLine.arguments[index + 1], isDirectory: true)) }
        }
        #endif
        #if DEBUG
        if TitlebarQA.directory != nil {
            let dark = ProcessInfo.processInfo.environment["HARBORLEAF_TITLEBAR_APPEARANCE"] == "dark"
            NSApplication.shared.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        }
        #endif
        HarborleafApp.main()
    }
}

struct HarborleafApp: App {
    @NSApplicationDelegateAdaptor(HarborleafAppDelegate.self) private var appDelegate
    #if DEBUG
    @StateObject private var model = TitlebarQA.model()
    #else
    @StateObject private var model = AppModel()
    #endif
    @AppStorage(HarborleafLanguage.preferenceKey) private var language = HarborleafLanguage.defaultLanguage

    private var L: HarborleafLocalizer { HarborleafLocalizer(language: language) }

    var body: some Scene {
        WindowGroup("Harborleaf", id: "main") {
            MainView(model: model)
                .harborleafLanguage(language)
                .onAppear {
                    #if DEBUG
                    if TitlebarQA.directory != nil {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { TitlebarQA.capture() }
                        return
                    }
                    #endif
                    appDelegate.model = model
                    model.start()
                }
        }
        .defaultSize(width: 1040, height: 720)
        .windowToolbarStyle(.unifiedCompact)
        .commands {
            CommandGroup(after: .appInfo) {
                CheckForUpdatesButton(updater: appDelegate.updater)
            }
            CommandGroup(replacing: .newItem) {
                Button(L("新建连接…")) { model.newProfile() }.keyboardShortcut("n")
                    .disabled(!model.storageReady || model.blocked)
            }
            CommandGroup(replacing: .help) {
                Button(L("使用引导")) { model.showingGuide = true }
                Button(L("查看帮助")) { model.showTroubleshooting() }
            }
            CommandMenu(L("连接")) {
                if let profile = model.selectedProfile {
                    ConnectionActions(model: model, profile: profile, logs: { model.logID = profile.id })
                        .harborleafLanguage(language)
                }
            }
        }

        MenuBarExtra {
            MenuBarPanel(model: model)
                .harborleafLanguage(language)
                .onAppear {
                    appDelegate.model = model
                    model.start()
                }
        } label: {
            Group {
                if model.quitting {
                    Image(systemName: "arrow.up.circle").accessibilityLabel(Text("Harborleaf · " + L("正在退出…")))
                } else if model.attentionCount > 0 || model.finderNotice != nil {
                    Image(systemName: "exclamationmark.circle").accessibilityLabel(Text("Harborleaf · " + L("需要你处理")))
                } else if let image = Self.menuIcon {
                    Image(nsImage: image).accessibilityLabel("Harborleaf")
                } else {
                    Image(systemName: "leaf").accessibilityLabel("Harborleaf")
                }
            }
        }
        .menuBarExtraStyle(.window)

        Settings { SettingsView(settings: model.settings, updater: appDelegate.updater, model: model).harborleafLanguage(language) }
    }

    @MainActor private static let menuIcon: NSImage? = {
        guard let url = Bundle.main.url(forResource: "HarborleafMenu", withExtension: "png"),
              let image = NSImage(contentsOf: url) else { return nil }
        image.isTemplate = true
        image.size = NSSize(width: 18, height: 18)
        return image
    }()
}

/// The panel under the menu bar icon: every connection with its state and the
/// two or three things most often done with it, without opening the window.
struct MenuBarPanel: View {
    @Environment(\.harborleafLocalizer) private var L
    @ObservedObject var model: AppModel
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                AppMark(size: 32)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Harborleaf").font(Theme.display(20)).foregroundStyle(Theme.ink)
                    Text(L("\(model.mountedCount) 个已连接 · \(model.pendingCount) 个文件等待或正在上传"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            Rectangle().fill(Theme.hairline).frame(height: 1)
            VStack(alignment: .leading, spacing: 10) {
                notices
                connections
            }
            .padding(10)
            Rectangle().fill(Theme.hairline).frame(height: 1)
            HStack {
                Button { showWindow() } label: { Label(L("管理连接"), systemImage: "macwindow") }
                Spacer()
                Button(model.quitting ? L("正在退出…") : L("退出")) { NSApp.terminate(nil) }.disabled(model.quitting)
            }
            .buttonStyle(.borderless).labelStyle(.titleAndIcon)
            .padding(.horizontal, 14).padding(.vertical, 10)
        }
        .frame(width: 360).background(Theme.canvas).tint(Theme.controlAccent)
    }

    private func showWindow() {
        openWindow(id: "main")
        NSApp.activate(ignoringOtherApps: true)
    }

    @ViewBuilder private var notices: some View {
        if let notice = model.notice {
            VStack(alignment: .leading, spacing: 6) {
                Label(notice.title, systemImage: "exclamationmark.triangle.fill").font(.callout.weight(.semibold)).foregroundStyle(.orange)
                Text(notice.message).font(.caption).lineLimit(6).textSelection(.enabled)
                HStack {
                    Button(L("查看详情")) { showWindow() }
                    Spacer()
                    Button(L("知道了")) { model.notice = nil }
                }.controlSize(.small)
            }
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        if let notice = model.finderNotice {
            VStack(alignment: .leading, spacing: 6) {
                Label(notice.title, systemImage: "exclamationmark.triangle.fill").font(.callout.weight(.semibold)).foregroundStyle(.orange)
                Text(notice.message).font(.caption).lineLimit(6)
                HStack {
                    if let id = notice.connectionID {
                        Button(L("查看连接")) {
                            model.selection = id
                            showWindow()
                        }
                        if let path = notice.filePath {
                            Button(L("在 Finder 中显示")) { model.revealFiles([path], connectionID: id) }
                        }
                    }
                    Spacer()
                    Button(L("知道了")) { model.finderNotice = nil }
                }.controlSize(.small)
            }
            .padding(10).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    @ViewBuilder private var connections: some View {
        if let fatal = model.fatalError {
            Label(fatal, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.orange).padding(6)
        } else if model.booting || model.quitting {
            HStack(spacing: 8) { ProgressView().controlSize(.small); Text(model.activity).font(.callout) }.padding(6)
        } else if model.profiles.isEmpty {
            Text(L("还没有连接。点“管理连接”添加一个，服务器上的文件就会出现在 Finder 里。"))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(6)
        } else if model.profiles.count > 5 {
            ScrollView { rows }.frame(height: 340)
        } else {
            rows
        }
    }

    private var rows: some View {
        VStack(spacing: 2) {
            ForEach(model.profiles) { profile in MenuBarRow(model: model, profile: profile, showWindow: showWindow) }
        }
    }
}

private struct MenuBarRow: View {
    @Environment(\.harborleafLocalizer) private var L
    @ObservedObject var model: AppModel
    let profile: ConnectionProfile
    let showWindow: () -> Void
    @State private var hovering = false

    private var snapshot: MountSnapshot? { model.snapshots[profile.id] }

    /// The state, then only the counts that are not zero.
    private var status: String {
        ConnectionPresentation.menuSummary(snapshot, busyLabel: model.busyLabels[profile.id], localize: L)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                // The name and state open this connection's page in the main window.
                Button {
                    model.selection = profile.id
                    showWindow()
                } label: {
                    HStack(spacing: 10) {
                        IconTile(symbol: Theme.icon(profile.kind), size: 28, color: Theme.color(snapshot))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(profile.name).font(.callout.weight(.medium)).lineLimit(1)
                            Text(status).font(.caption.monospacedDigit()).foregroundStyle(.secondary).lineLimit(2)
                                .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 4)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain).help(L("在主窗口查看这个连接"))
                if model.busyIDs.contains(profile.id) { ProgressView().controlSize(.small) } else { buttons }
            }
            if let label = ConnectionPresentation.menuRecoveryLabel(snapshot, localize: L) {
                Button(label) {
                    model.selection = profile.id
                    model.recoveryID = profile.id
                    showWindow()
                }
                .controlSize(.small).padding(.leading, 38)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
        .background(hovering ? Color.primary.opacity(0.06) : Color.clear, in: RoundedRectangle(cornerRadius: Theme.rowRadius, style: .continuous))
        .onHover { hovering = $0 }
    }

    @ViewBuilder private var buttons: some View {
        HStack(spacing: 6) {
            if model.canConnect(profile.id) {
                Button(model.isReconnection(profile.id) ? L("重新连接") : L("连接")) {
                    Task { await model.perform(.connect, id: profile.id) }
                }.buttonStyle(.borderedProminent)
            }
            if snapshot?.phase == .mounted {
                Button(L("打开文件夹")) { model.openFinder(profile.id) }.disabled(model.isBusy(profile.id))
            }
            if model.hasConnection(profile.id) {
                Button(L("断开")) { Task { await model.perform(.disconnect, id: profile.id) } }.disabled(model.isBusy(profile.id))
            }
        }
        .controlSize(.small)
    }
}
