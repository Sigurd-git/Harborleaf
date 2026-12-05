import HarborleafCore
import FinderSync
import SwiftUI

/// Finder only shows the status badges and the right-click menu once the user
/// has switched the extension on in System Settings. Say so, and take them there.
struct FinderExtensionStatus: View {
    @Environment(\.harborleafLocalizer) private var L
    @State private var enabled = FIFinderSyncController.isExtensionEnabled

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L("Finder 状态图标与右键菜单")).font(.headline)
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
                Text(L("已启用却看不到图标时，通常是别的访达扩展（例如 iRightMenu Pro）占用了图标，在扩展管理里关闭它即可。右键菜单顶部始终会显示当前状态。"))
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
