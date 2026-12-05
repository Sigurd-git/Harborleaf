import HarborleafCore
import Combine
import Foundation
import SwiftUI

#if canImport(Sparkle)
import Sparkle
#endif

@MainActor
final class AppUpdater: ObservableObject {
    @Published private(set) var isAvailable = false
    @Published private(set) var canCheckForUpdates = false
    @Published private(set) var automaticallyChecksForUpdates = false

    #if canImport(Sparkle)
    private var controller: SPUStandardUpdaterController?
    #endif

    func start() {
        #if canImport(Sparkle)
        guard controller == nil,
              Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") is String,
              Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") is String else { return }
        let controller = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: nil, userDriverDelegate: nil)
        self.controller = controller
        controller.startUpdater()
        controller.updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheckForUpdates)
        controller.updater.publisher(for: \.automaticallyChecksForUpdates).assign(to: &$automaticallyChecksForUpdates)
        isAvailable = true
        #endif
    }

    func checkForUpdates() {
        #if canImport(Sparkle)
        guard canCheckForUpdates else { return }
        controller?.checkForUpdates(nil)
        #endif
    }

    func setAutomaticallyChecksForUpdates(_ enabled: Bool) {
        #if canImport(Sparkle)
        controller?.updater.automaticallyChecksForUpdates = enabled
        #endif
    }
}

struct CheckForUpdatesButton: View {
    @AppStorage(HarborleafLanguage.preferenceKey) private var language = HarborleafLanguage.defaultLanguage
    private var L: HarborleafLocalizer { HarborleafLocalizer(language: language) }
    @ObservedObject var updater: AppUpdater

    var body: some View {
        if updater.isAvailable {
            Button(L("检查更新…"), action: updater.checkForUpdates)
                .disabled(!updater.canCheckForUpdates)
        }
    }
}

struct UpdateSettingsSection: View {
    @Environment(\.harborleafLocalizer) private var L
    @ObservedObject var updater: AppUpdater

    var body: some View {
        if updater.isAvailable {
            Section {
                Toggle(L("自动检查更新"), isOn: Binding(get: { updater.automaticallyChecksForUpdates },
                                                   set: { updater.setAutomaticallyChecksForUpdates($0) }))
                CheckForUpdatesButton(updater: updater)
            } header: {
                Text(L("软件更新"))
            } footer: {
                Text(L("发现新版本时会提示你。确认后，Harborleaf 会下载更新，并在安全退出后安装和重新打开。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
