import HarborleafCore
import FinderSync
import SwiftUI

/// Finder only shows the status badges and the right-click menu once the user
/// has switched the extension on in System Settings. Say so, and take them there.
struct FinderExtensionStatus: View {
    @Environment(\.harborleafLocalizer) private var L
    let resume: () -> Void
    @AppStorage(FinderBridge.denialKey) private var suspended = false
    @State private var enabled = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L("Finder 状态图标与右键菜单")).font(.headline)
            if !FinderBridge.available {
                Text(L("此构建不提供 Finder 徽标和右键菜单。你仍可在 Finder 打开挂载文件夹，文件会照常同步。"))
                    .font(.callout)
            } else {
                controls
            }
        }
    }

    @ViewBuilder private var controls: some View {
        VStack(alignment: .leading, spacing: 6) {
            if suspended {
                Label(L("共享容器访问已暂停。挂载和同步仍可用。"), systemImage: "pause.circle")
                Button(L("重试主程序的 Finder 集成")) { resume() }
            }
            HStack(spacing: 10) {
                Label(enabled ? L("已在 Finder 中启用") : L("尚未启用，Finder 不会显示同步状态"),
                      systemImage: enabled ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                    .foregroundStyle(enabled ? Color.green : Color.orange)
                Spacer()
                Button(enabled ? L("管理扩展…") : L("去启用…")) { FIFinderSyncController.showExtensionManagementInterface() }
            }
            Text(L("启用后，文件和文件夹图标上会显示是否已下载、是否还在等待上传；文件夹里有内容没同步完时，文件夹本身也会标出来。"))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if enabled {
                Text(L("如果 Finder 扩展的访问也被拒绝，请在 Finder 工具栏的 Harborleaf 菜单中重试。"))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        // The switch lives in System Settings; re-read it when the user returns.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            enabled = FIFinderSyncController.isExtensionEnabled
        }
        .onAppear { enabled = FIFinderSyncController.isExtensionEnabled }
    }
}
