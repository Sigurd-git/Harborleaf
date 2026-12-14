import HarborleafCore
import SwiftUI

struct StorageSheet: View {
    @ObservedObject var model: AppModel
    let profile: ConnectionProfile

    var body: some View {
        StoragePanel(name: profile.name, snapshot: model.snapshots[profile.id],
                     available: model.canManageStorage(profile.id)) { action in
            try await model.manageStorage(profile.id, action: action)
        }
        .id(profile.id)
    }
}

/// Keep the operation bound to the sheet's connection, even if the selected
/// connection changes in another window. No offline controls live here.
struct StoragePanel: View {
    @Environment(\.harborleafLocalizer) private var L
    @Environment(\.dismiss) private var dismiss
    let name: String
    let snapshot: MountSnapshot?
    let available: Bool
    let perform: @MainActor (StorageAction) async throws -> StorageReport
    @State private var report: StorageReport?
    @State private var running: StorageAction?
    @State private var confirmingRelease = false
    @State private var selection: StorageCategory?
    @State private var failure: String?
    @State private var result: String?

    private var busy: Bool { running != nil }
    private var blocked: Bool { report?.identityBlocked == true || snapshot?.identityBlocked == true }
    private var canClean: Bool { !busy && available && !blocked && failure == nil }
    private var stateColor: Color {
        if blocked || snapshot?.paused == true { return Theme.attention }
        return snapshot?.online == true ? Theme.success : Theme.mutedInk
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            VStack(alignment: .leading, spacing: 12) {
                overview
                if let report, failure == nil {
                    notice(report)
                    StorageChart(report: report, selection: $selection)
                    explanation(report)
                    Spacer(minLength: 0)
                    footer(report)
                } else {
                    emptyState
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(Theme.adaptive(0xf2eee2, 0x172724), in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.hairline.opacity(0.4)))
            .padding([.horizontal, .bottom], 12)
        }
        .frame(width: 620, height: 610)
        .background(Theme.surface)
        .foregroundStyle(Theme.ink)
        .tint(Theme.controlAccent)
        .interactiveDismissDisabled(busy && running != .report)
        .task { await run(.report) }
        .alert(L("释放“\(name)”的普通缓存？"), isPresented: $confirmingRelease) {
            Button(L("取消"), role: .cancel) {}
            Button(L("释放普通缓存")) { Task { await run(.releaseCache) } }
        } message: {
            let amount = DisplayFormat.bytes(report?.cacheBytes ?? 0)
            Text(L("当前约 \(amount)。下次打开这些文件时需要联网重新下载。服务器文件、离线保留和待上传的修改都会保留。"))
        }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            Text(L("存储空间")).font(Theme.display(17).weight(.semibold)).accessibilityAddTraits(.isHeader)
            HStack(spacing: 6) {
                Circle().fill(stateColor).frame(width: 6, height: 6)
                Text(name).lineLimit(1).truncationMode(.middle).help(name)
            }
            .font(.system(size: 12, weight: .medium)).foregroundStyle(Theme.mutedInk)
            .padding(.horizontal, 9).frame(height: 24)
            .background(Theme.canvas, in: Capsule())
            .overlay(Capsule().strokeBorder(Theme.hairline.opacity(0.4)))
            Spacer(minLength: 8)
            Button { Task { await run(.report) } } label: {
                Image(systemName: "arrow.clockwise").frame(width: 26, height: 28).contentShape(Rectangle())
            }
            .buttonStyle(.plain).keyboardShortcut("r").disabled(busy || !available)
            .accessibilityLabel(L("刷新")).help(L("刷新")).accessibilityIdentifier("storage-refresh")
            Button(L("完成")) { dismiss() }.keyboardShortcut(.cancelAction)
                .buttonStyle(StorageButtonStyle(kind: .done)).disabled(busy && running != .report)
                .accessibilityIdentifier("storage-done")
        }.padding(.horizontal, 18).frame(height: 48)
    }

    private var overview: some View {
        HStack(alignment: .bottom, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text((report?.bytesUsed ?? snapshot?.bytesUsed).map(DisplayFormat.bytes) ?? "—")
                    .font(.system(size: 32, weight: .semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.65)
                    .accessibilityIdentifier("storage-total")
                Text(L("占用这台 Mac")).font(.system(size: 12)).foregroundStyle(Theme.mutedInk)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 0)
            Button(L("回收多余空间")) { Task { await run(.reclaim) } }
                .buttonStyle(StorageButtonStyle(kind: .primary)).disabled(!canClean || (report?.reclaimable ?? 0) == 0)
                .help(L("清理已删除文件的残留和数据库空闲空间。"))
                .accessibilityIdentifier("storage-reclaim")
            Button(L("释放普通缓存")) { confirmingRelease = true }
                .buttonStyle(StorageButtonStyle(kind: .secondary)).disabled(!canClean || (report?.cacheBytes ?? 0) == 0)
                .help(L("释放未设置离线保留的本机副本。再次打开时需要联网。"))
                .accessibilityIdentifier("storage-release")
        }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            if let failure {
                Image(systemName: "exclamationmark.triangle").font(.title).foregroundStyle(Theme.attention)
                Text(failure).multilineTextAlignment(.center).frame(maxWidth: 420)
                Button(L("重试")) { Task { await run(.report) } }.disabled(!available || busy)
            } else {
                ProgressView().controlSize(.small)
                Text(L("正在统计本机用量…"))
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func notice(_ report: StorageReport) -> some View {
        HStack(spacing: 7) {
            if let running {
                ProgressView().controlSize(.mini)
                Text(running == .report ? L("正在统计本机用量…") : L("正在整理本机存储空间…"))
            } else if !available {
                Label(L("连接暂不可用。请在连接恢复后刷新。"), systemImage: "exclamationmark.triangle")
            } else if blocked {
                Label(L("请先核对连接身份，再清理本机数据。"), systemImage: "lock")
            } else if let reason = report.databaseDeferred {
                Label(reason == .busy ? L("数据库整理已延后。请等同步完成并关闭正在使用的文件，再刷新。")
                      : L("本机临时空间不足，数据库整理已延后。请腾出空间后刷新。"), systemImage: "clock")
            } else if let result {
                Label(result, systemImage: "checkmark.circle")
            } else {
                Label(L("只清理这台 Mac，保留“断网也能用”设置和待上传的修改。"), systemImage: "checkmark.shield")
            }
        }
        .font(.system(size: 12)).foregroundStyle(Theme.mutedInk)
        .padding(.horizontal, 10).frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
        .background(Theme.surface.opacity(0.85), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.hairline.opacity(0.4)))
    }

    private func explanation(_ report: StorageReport) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(summary(report))
                .font(.system(size: 12, weight: .medium)).monospacedDigit()
            Text(selection.map { L($0.explanation) } ?? L("浏览或上传也会产生本机副本。点按上方分类查看详情。"))
                .font(.system(size: 12)).foregroundStyle(Theme.mutedInk).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 2).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func summary(_ report: StorageReport) -> String {
        if blocked { return L("当前仅可查看本机用量。") }
        switch (report.reclaimable > 0, report.cacheBytes > 0) {
        case (true, true):
            return L("可回收约 \(DisplayFormat.bytes(report.reclaimable))，另有 \(DisplayFormat.bytes(report.cacheBytes)) 普通缓存可释放。")
        case (true, false):
            return L("可回收约 \(DisplayFormat.bytes(report.reclaimable)) 的多余空间。")
        case (false, true):
            return L("可释放 \(DisplayFormat.bytes(report.cacheBytes)) 普通缓存。")
        case (false, false):
            return L("目前没有可清理的内容。")
        }
    }

    private func footer(_ report: StorageReport) -> some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text(L("同步与保留")).font(.system(size: 13, weight: .semibold)).accessibilityAddTraits(.isHeader)
                HStack(spacing: 6) {
                    Image(systemName: "pin.fill").foregroundStyle(Theme.accent)
                    Text(report.rootPinned ? L("整卷离线保留，\(report.exclusions) 条排除规则")
                         : L("离线保留规则 \(report.pinRules) 条，排除规则 \(report.exclusions) 条"))
                }
                HStack(spacing: 6) {
                    Circle().fill(stateColor).frame(width: 6, height: 6)
                    Text(connectionState)
                    if let snapshot, snapshot.pinTotal > 0 {
                        Text(L("· 已就绪 \(snapshot.pinReady)/\(snapshot.pinTotal)"))
                    }
                }.foregroundStyle(Theme.mutedInk)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: "arrow.up.circle.fill").font(.system(size: 23)).foregroundStyle(Theme.mutedInk)
                VStack(alignment: .leading, spacing: 5) {
                    Text(L("上传快照")).fontWeight(.semibold)
                    Text(L("\(report.snapshotCount) 个文件 · \(DisplayFormat.bytes(report.snapshotBytes))")).monospacedDigit()
                    Text(L("可能包含历史任务，清理时保留。")).font(.system(size: 11)).foregroundStyle(Theme.mutedInk)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 12).frame(width: 248, height: 82, alignment: .leading)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Theme.hairline.opacity(0.4)))
        }.font(.system(size: 12))
    }

    private var connectionState: String {
        if blocked { return L("需要核对身份") }
        if snapshot?.paused == true { return L("同步已暂停") }
        return snapshot?.online == true ? L("已连接") : L("暂时离线")
    }

    @MainActor private func run(_ action: StorageAction) async {
        guard !busy, action == .report || canClean else { return }
        running = action
        failure = nil
        result = nil
        defer { running = nil }
        do {
            let updated = try await perform(action)
            report = updated
            if action != .report {
                selection = nil
                result = updated.releasedBytes > 0 ? L("本机占用减少了 \(DisplayFormat.bytes(updated.releasedBytes))。离线设置保持不变。")
                    : L("已重新核对，本机占用没有减少。")
            }
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }
}

private struct StorageButtonStyle: ButtonStyle {
    enum Kind { case primary, secondary, done }
    let kind: Kind
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 6)
        let fill = kind == .primary ? Theme.controlAccent : kind == .secondary ? Theme.adaptive(0xe2ede6, 0x29483e) : Theme.surface
        configuration.label.font(.system(size: 12, weight: .medium))
            .lineLimit(1).fixedSize().padding(.horizontal, 12).frame(height: kind == .done ? 28 : 30)
            .foregroundStyle(kind == .primary ? Color.white : kind == .secondary ? Theme.accent : Theme.ink)
            .background(fill, in: shape)
            .overlay(shape.strokeBorder(kind == .primary ? Color.clear : Theme.hairline))
            .opacity(!enabled ? 0.5 : configuration.isPressed ? 0.75 : 1)
            .contentShape(shape)
    }
}
