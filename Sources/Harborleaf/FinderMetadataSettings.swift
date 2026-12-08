import HarborleafCore
import SwiftUI

struct FinderMetadataSettings: View {
    @Environment(\.harborleafLocalizer) private var L
    @AppStorage(FinderMetadataPreference.key) private var enabled = true

    var body: some View {
        Section {
            Toggle(L.language == .english ? "Ignore Finder .DS_Store files" : "忽略 Finder 的 .DS_Store 文件", isOn: $enabled)
        } footer: {
            Text(L.language == .english
                ? "Applies next time the connection starts. Finder view settings are not uploaded or downloaded, and past uploads stop retrying. Existing server files are kept. You can still delete them explicitly, including as part of a folder."
                : "下次重新连接时生效。不传输 Finder 的视图设置文件，旧上传任务也不再重试。已有服务器文件会保留；主动删除文件或文件夹时，仍可删除这些文件。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }
}
