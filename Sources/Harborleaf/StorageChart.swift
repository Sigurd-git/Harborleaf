import HarborleafCore
import SwiftUI

enum StorageCategory: String, CaseIterable, Identifiable {
    case offline, cache, protected, deleted, free, database, snapshots

    var id: Self { self }

    var title: HarborleafText {
        switch self {
        case .offline: return "离线保留"
        case .cache: return "普通缓存"
        case .protected: return "受保护的文件"
        case .deleted: return "已删除文件的残留"
        case .free: return "数据库空闲空间"
        case .database: return "数据库和日志"
        case .snapshots: return "上传快照"
        }
    }

    var explanation: HarborleafText {
        switch self {
        case .offline: return "这些文件设为“断网也能用”。保留整个文件夹时，新增文件也会自动下载。"
        case .cache: return "打开、预览或上传后留下的普通副本。释放后，下次打开时会重新下载。"
        case .protected: return "正在使用、尚未同步、有冲突或仍可能需要恢复的本机内容。两种清理都会保留。"
        case .deleted: return "已删除文件留下的本机副本。只有确认不再用于同步或恢复的部分才会计入。"
        case .free: return "同步记录腾出的空白页仍占磁盘空间。Harborleaf 会自动分批回收，也可以手动整理。"
        case .database: return "本机文件列表、同步记录、尚未上传的修改和写入日志。仅列出远端文件也会占少量空间。"
        case .snapshots: return "上传时保存的固定版本，可能来自已结束的任务。快照数量与待上传文件数可以不同。"
        }
    }

    var color: Color {
        switch self {
        case .offline: return Theme.adaptive(0xd9d1c2, 0xd6cbb4)
        case .cache: return Theme.adaptive(0x53708f, 0x83a9cf)
        case .protected: return Theme.adaptive(0x4f6b48, 0x8eae81)
        case .deleted: return Theme.adaptive(0xb98759, 0xd79b67)
        case .free: return Theme.adaptive(0x3c5d50, 0x65bba5)
        case .database: return Theme.adaptive(0xa8b8ab, 0x9aafa3)
        case .snapshots: return Theme.adaptive(0x6b7268, 0x9b9e95)
        }
    }

    func amount(_ report: StorageReport) -> Int64 {
        switch self {
        case .offline: return report.offlineBytes
        case .cache: return report.cacheBytes
        case .protected: return report.protectedBytes
        case .deleted: return report.deletedBytes
        case .free: return report.databaseFreeBytes
        case .database: return report.databaseBytes
        case .snapshots: return report.snapshotBytes
        }
    }
}

struct StorageChart: View {
    @Environment(\.harborleafLocalizer) private var L
    let report: StorageReport
    @Binding var selection: StorageCategory?
    @State private var hovered: StorageCategory?

    private var scale: Double {
        Double(max(1, StorageCategory.allCases.map { $0.amount(report) }.max() ?? 0))
    }

    var body: some View {
        let border = RoundedRectangle(cornerRadius: 8)
        HStack(spacing: 1) {
            ForEach(StorageCategory.allCases) { category in
                column(category)
            }
        }
        .background(Theme.hairline.opacity(0.5))
        .clipShape(border)
        .overlay(border.strokeBorder(Theme.hairline))
    }

    private func column(_ category: StorageCategory) -> some View {
        let amount = category.amount(report)
        let selected = selection == category
        let value = DisplayFormat.bytes(amount)
        return Button {
            selection = selected ? nil : category
        } label: {
            VStack(spacing: 0) {
                ZStack(alignment: .bottom) {
                    VStack(spacing: 0) {
                        ForEach(0..<9, id: \.self) { _ in
                            Spacer()
                            Rectangle().fill(Theme.hairline.opacity(0.36)).frame(height: 1)
                        }
                    }
                    Rectangle().fill(category.color)
                        .frame(height: amount == 0 ? 0 : max(1, 146 * Double(amount) / scale))
                        .padding(.horizontal, 9)
                }
                .frame(height: 171).background(Theme.surface)
                VStack(alignment: .leading, spacing: 4) {
                    Circle().fill(category.color).frame(width: 6, height: 6)
                    Text(L(category.title)).font(.system(size: 11, weight: .medium))
                        .multilineTextAlignment(.leading).lineLimit(2).minimumScaleFactor(0.87)
                }
                .padding(.horizontal, 5).padding(.top, 6)
                .frame(maxWidth: .infinity, minHeight: 46, maxHeight: 46, alignment: .topLeading)
                .background(Theme.canvas)
                Rectangle().fill(Theme.hairline.opacity(0.36)).frame(height: 1)
                Text(value).font(.system(size: 11, weight: .medium)).monospacedDigit()
                    .lineLimit(1).minimumScaleFactor(0.78).foregroundStyle(Theme.mutedInk)
                    .padding(.horizontal, 5).frame(maxWidth: .infinity, minHeight: 28, alignment: .trailing)
                    .background(Theme.canvas)
            }
            .contentShape(Rectangle())
            .overlay(Rectangle().strokeBorder(selected ? Theme.accent : hovered == category ? Theme.hairline : Color.clear,
                                               lineWidth: selected ? 2 : 1))
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { hovered = category } else if hovered == category { hovered = nil }
        }
        .accessibilityLabel(L(category.title)).accessibilityValue(value)
        .accessibilityHint(L(category.explanation)).accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("storage-category-\(category.rawValue)")
    }
}
