import HarborleafCore
import SwiftUI

/// What one batch would do, fixed at the moment its button was clicked. The
/// review sheet lists exactly these steps; nothing else is ever carried out.
struct ConflictBatchPlan: Identifiable {
    enum Kind { case advice, keepDeleted, deleteAnyway, useServer, useMac }
    let id = UUID()
    let kind: Kind
    let steps: [ConflictApproval.Step]
    /// Conflicts of the same kind that cannot take this choice right now.
    var omitted = 0
}

/// One place to settle many conflicts at once. Every button opens a list of
/// the files it would touch; the user can untick any of them before confirming.
struct ConflictBatchBar: View {
    @Environment(\.harborleafLocalizer) private var L
    @ObservedObject var model: AppModel
    @ObservedObject private var settings: AppSettings
    let profile: ConnectionProfile
    let snapshot: MountSnapshot
    let items: [OfflineTransfer]
    @State private var plan: ConflictBatchPlan?
    @State private var showingGuidance = false
    @State private var confirmingAsk = false
    /// The files the "ask" dialog was opened for.
    @State private var toAsk: [OfflineTransfer] = []

    init(model: AppModel, profile: ConnectionProfile, snapshot: MountSnapshot, items: [OfflineTransfer]) {
        self.model = model; self.profile = profile; self.snapshot = snapshot; self.items = items
        _settings = ObservedObject(wrappedValue: model.settings)
    }

    private var deletions: [OfflineTransfer] { items.filter { $0.kind == "delete" } }
    private var edits: [OfflineTransfer] { items.filter { $0.kind != "delete" } }
    private var unavailable: String? {
        if snapshot.phase != .mounted { return L("这个连接还没有连上，请先在主窗口点“连接”。") }
        if profile.readOnly { return L("这个连接是只读的，不能在这里处理冲突。") }
        return nil
    }
    private var blocked: Bool { unavailable != nil || model.isBusy(profile.id) }

    var body: some View {
        if items.count > 1, settings.aiAdvice || deletions.count > 1 || edits.count > 1 {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 12) {
                    SymbolDisc(symbol: "checklist", size: 34)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(L("一起处理这 \(items.count) 个冲突")).font(.callout.weight(.semibold)).foregroundStyle(Theme.ink)
                        Text(makeup).font(.caption).foregroundStyle(Theme.mutedInk).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                if settings.aiAdvice { divider; adviceRow }
                if deletions.count > 1 {
                    divider
                    row(L("你删除过、服务器上还在的 \(deletions.count) 个"),
                        L("都保留服务器上的文件…"), .keepDeleted, L("都仍然删除…"), .deleteAnyway)
                }
                if edits.count > 1 {
                    divider
                    row(L("两边都改过的 \(edits.count) 个"),
                        L("都用服务器上的版本…"), .useServer, L("都用这台 Mac 上的版本…"), .useMac)
                }
                Text(unavailable ?? (snapshot.identityBlocked ? L("同步暂停期间还不能用这台 Mac 上的版本替换服务器上的。恢复同步后就可以选了。")
                                     : L("每个按钮都会先列出要处理的文件。你可以取消勾选其中任何一个，确认后才会执行。")))
                    .font(.caption).foregroundStyle(Theme.mutedInk).fixedSize(horizontal: false, vertical: true)
            }
            .card(padding: 14)
            .sheet(item: $plan) { plan in
                ConflictBatchReview(plan: plan) { steps in Task { await model.applySteps(steps, connectionID: profile.id) } }
            }
            .sheet(isPresented: $showingGuidance) {
                ConflictGuidanceSheet(scope: L("此连接的 \(items.count) 项冲突")) {
                    model.reconsiderConflicts(items, connectionID: profile.id, guidance: $0)
                }
            }
            .confirmationDialog(L("让 \(settings.aiProvider.title) 依次看看这 \(toAsk.count) 个文件？"), isPresented: $confirmingAsk, titleVisibility: .visible) {
                Button(L("开始询问")) { model.askAdvice(toAsk, connectionID: profile.id) }
                Button(L("取消"), role: .cancel) {}
            } message: {
                Text(L("会逐个询问，随时可以停止。一起询问时，大文本只发送开头的一段，不会发送完整内容。AI 只给建议，不会改动文件。"))
            }
        }
    }

    private var divider: some View { Rectangle().fill(Theme.hairline).frame(height: 1) }

    /// Says what the conflicts are, so the buttons below need no explanation.
    private var makeup: String {
        if edits.isEmpty { return L("它们都是你在这台 Mac 上删除、但服务器上还在的文件。") }
        if deletions.isEmpty { return L("它们都是服务器和这台 Mac 上都改过的文件。") }
        return L("其中 \(deletions.count) 个是你在这台 Mac 上删除、但服务器上还在的；\(edits.count) 个是服务器和这台 Mac 上都改过的。")
    }

    @ViewBuilder private var adviceRow: some View {
        let ready = model.adviceSteps(items, connectionID: profile.id)
        let rest = model.adviceCandidates(items)
        let waiting = model.adviceWaiting(items)
        VStack(alignment: .leading, spacing: 7) {
            Text(L("AI 建议")).font(.callout.weight(.medium)).foregroundStyle(Theme.ink)
            // Side by side where they fit; longer labels, as in English, stack instead of being cut off.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { adviceButtons(ready, rest, waiting); Spacer(minLength: 0) }
                VStack(alignment: .leading, spacing: 6) { adviceButtons(ready, rest, waiting) }
            }.controlSize(.small)
            if ready.isEmpty, rest.isEmpty, waiting.isEmpty {
                Text(L("这些文件目前没有可以一起采用的建议。图片需要打开比较窗口逐个查看。"))
                    .font(.caption).foregroundStyle(Theme.mutedInk).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    @ViewBuilder private func adviceButtons(_ ready: [ConflictApproval.Step], _ rest: [OfflineTransfer], _ waiting: [OfflineTransfer]) -> some View {
        if !ready.isEmpty {
            Button { plan = ConflictBatchPlan(kind: .advice, steps: ready) } label: {
                Label(L("核对并采用 \(ready.count) 条建议…"), systemImage: "checkmark")
            }.buttonStyle(.borderedProminent).disabled(blocked)
        }
        if !waiting.isEmpty {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(L("正在询问，还剩 \(waiting.count) 个")).font(.caption).foregroundStyle(Theme.mutedInk)
                Button(L("停止")) { model.cancelAdvice(items) }
            }
        } else if !rest.isEmpty {
            Button { toAsk = rest; confirmingAsk = true } label: {
                Label(L("让 \(settings.aiProvider.title) 看看还没有建议的 \(rest.count) 个…"), systemImage: "sparkles")
            }.disabled(unavailable != nil)
        }
        Button { showingGuidance = true } label: { Label(L("用提示词重新判断全部…"), systemImage: "sparkles") }
            .disabled(unavailable != nil)
    }

    private func row(_ title: String, _ safe: String, _ safeKind: ConflictBatchPlan.Kind,
                     _ risky: String, _ riskyKind: ConflictBatchPlan.Kind) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.callout.weight(.medium)).foregroundStyle(Theme.ink)
            HStack(spacing: 8) {
                Button(safe) { plan = make(safeKind) }
                Button(risky) { plan = make(riskyKind) }.disabled(snapshot.identityBlocked)
                Spacer(minLength: 0)
            }.controlSize(.small).disabled(blocked)
        }
    }

    private func make(_ kind: ConflictBatchPlan.Kind) -> ConflictBatchPlan {
        let deleting = kind == .keepDeleted || kind == .deleteAnyway
        let choice: ConflictAdvice.Choice = kind == .deleteAnyway || kind == .useMac ? .keepLocal : .keepRemote
        let steps = ConflictApproval.steps(items, resolution: choice, deletions: deleting,
                                           readOnly: profile.readOnly, identityBlocked: snapshot.identityBlocked)
        return ConflictBatchPlan(kind: kind, steps: steps, omitted: (deleting ? deletions : edits).count - steps.count)
    }
}

/// Lists every file a batch would touch and what would happen to it. Nothing
/// is done until the user confirms, and only for the files still ticked.
struct ConflictBatchReview: View {
    @Environment(\.harborleafLocalizer) private var L
    @Environment(\.dismiss) private var dismiss
    let plan: ConflictBatchPlan
    let confirm: ([ConflictApproval.Step]) -> Void
    @State private var chosen: Set<String>

    init(plan: ConflictBatchPlan, confirm: @escaping ([ConflictApproval.Step]) -> Void) {
        self.plan = plan; self.confirm = confirm
        _chosen = State(initialValue: Set(plan.steps.filter(\.preselected).map(\.id)))
    }

    private var selected: [ConflictApproval.Step] { plan.steps.filter { chosen.contains($0.id) } }
    private var risky: Int { selected.filter(\.changesServer).count }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                SymbolDisc(symbol: symbol, size: 34, color: dangerous ? Theme.attention : Theme.accent)
                VStack(alignment: .leading, spacing: 5) {
                    Text(title).font(Theme.display(22)).foregroundStyle(Theme.ink)
                        .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                    Text(consequence).font(.callout).foregroundStyle(Theme.mutedInk).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }.padding(.horizontal, 22).padding(.top, 20).padding(.bottom, 14)
            Rectangle().fill(Theme.hairline).frame(height: 1)
            HStack(spacing: 8) {
                Text(L("已选 \(selected.count) 个，共 \(plan.steps.count) 个")).font(.callout).monospacedDigit().foregroundStyle(Theme.ink)
                Spacer()
                Button(L("全选")) { chosen = Set(plan.steps.map(\.id)) }.disabled(selected.count == plan.steps.count)
                Button(L("全不选")) { chosen = [] }.disabled(selected.isEmpty)
            }.controlSize(.small).padding(.horizontal, 22).padding(.vertical, 9)
            Rectangle().fill(Theme.hairline).frame(height: 1)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if plan.steps.isEmpty {
                        Text(L("现在没有可以这样处理的文件。")).font(.callout).foregroundStyle(Theme.mutedInk).padding(.vertical, 14)
                    } else if plan.kind == .advice {
                        section(L("两个版本都保留"), L("已替你勾选。"), plan.steps.filter { !$0.changesServer && !$0.unsure })
                        section(L("会删除或替换服务器上的文件"), L("没有勾选。确实需要的话请自己勾上。"), plan.steps.filter { $0.changesServer && !$0.unsure })
                        section(L("AI 不太确定"), L("没有勾选。建议先看一下文件再决定。"), plan.steps.filter(\.unsure))
                    } else {
                        rows(plan.steps)
                    }
                    if plan.omitted > 0 {
                        Label(L("另有 \(plan.omitted) 个现在不能这样处理（例如文件夹，或这台 Mac 上的版本还没有保存完整）。它们保持原样。"), systemImage: "info.circle")
                            .font(.caption).foregroundStyle(Theme.mutedInk).fixedSize(horizontal: false, vertical: true).padding(.vertical, 10)
                    }
                }.padding(.horizontal, 22).padding(.vertical, 6)
            }.background(Theme.surface)
            Rectangle().fill(Theme.hairline).frame(height: 1)
            HStack(spacing: 10) {
                Label(risky > 0 ? warning : L("选中的文件都不会被删除或替换。"),
                      systemImage: risky > 0 ? "exclamationmark.triangle.fill" : "checkmark.shield")
                    .font(.caption).foregroundStyle(risky > 0 ? Theme.attention : Theme.mutedInk).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button(L("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                // A plain Return never deletes or replaces anything.
                Button(confirmTitle) { confirm(selected); dismiss() }
                    .buttonStyle(.borderedProminent).tint(risky > 0 ? Color.red : Theme.controlAccent)
                    .keyboardShortcut(risky > 0 ? nil : .defaultAction).disabled(selected.isEmpty)
            }.padding(.horizontal, 22).padding(.vertical, 13)
        }
        .frame(width: 640, height: 580).background(Theme.canvas).tint(Theme.controlAccent)
    }

    private var dangerous: Bool { plan.kind == .deleteAnyway || plan.kind == .useMac }
    private var warning: String {
        switch plan.kind {
        case .deleteAnyway: return L("选中的 \(risky) 个会从服务器上删除。")
        case .useMac: return L("选中的 \(risky) 个会替换服务器上现在的版本。")
        default: return L("选中的文件里有 \(risky) 个会从服务器上删除或被替换。")
        }
    }
    private var symbol: String {
        switch plan.kind {
        case .advice: return "sparkles"
        case .keepDeleted, .useServer: return "server.rack"
        case .deleteAnyway: return "trash"
        case .useMac: return "laptopcomputer"
        }
    }
    private var title: String {
        switch plan.kind {
        case .advice: return L("核对要采用的建议")
        case .keepDeleted: return L("保留服务器上的这些文件？")
        case .deleteAnyway: return L("仍然删除服务器上的这些文件？")
        case .useServer: return L("这些文件都用服务器上的版本？")
        case .useMac: return L("这些文件都用这台 Mac 上的版本？")
        }
    }
    private var consequence: String {
        switch plan.kind {
        case .advice: return L("每个文件会按它旁边写的方式处理。会删除或替换服务器文件的建议，以及 AI 不太确定的建议，需要你自己勾选。")
        case .keepDeleted: return L("服务器上的文件留在原位，Harborleaf 不再删除它们。")
        case .deleteAnyway:
            return L("选中的文件会从服务器上删除，之后无法通过 Harborleaf 找回。如果服务器上的文件在删除前又变了，Harborleaf 会再来问你。")
                + (plan.steps.contains { $0.item.isDirectory } ? L("文件夹只有在服务器上确认是空的才会删除。") : "")
        case .useServer: return L("服务器上的版本留在原位。这台 Mac 上改过的版本不会丢，仍保留为旁边的副本文件。")
        case .useMac: return L("服务器上现在的版本会被这台 Mac 上的版本替换。如果服务器上的文件在上传前又变了，Harborleaf 会再来问你。")
        }
    }
    private var confirmTitle: String {
        switch plan.kind {
        case .deleteAnyway: return L("删除这 \(selected.count) 个")
        case .useMac: return L("替换这 \(selected.count) 个")
        default: return L("处理这 \(selected.count) 个")
        }
    }

    @ViewBuilder private func section(_ title: String, _ detail: String, _ steps: [ConflictApproval.Step]) -> some View {
        if !steps.isEmpty {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title).font(.caption.weight(.semibold)).foregroundStyle(Theme.ink)
                Text(detail).font(.caption).foregroundStyle(Theme.mutedInk)
                Spacer(minLength: 0)
            }.padding(.top, 12).padding(.bottom, 2)
            rows(steps)
        }
    }

    private func rows(_ steps: [ConflictApproval.Step]) -> some View {
        ForEach(steps) { step in
            let path = step.item.conflictOriginal?.path ?? step.item.path
            let folder = (path as NSString).deletingLastPathComponent
            Toggle(isOn: Binding(get: { chosen.contains(step.id) },
                                 set: { if $0 { chosen.insert(step.id) } else { chosen.remove(step.id) } })) {
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text((path as NSString).lastPathComponent).font(.callout.weight(.medium)).foregroundStyle(Theme.ink)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(folder.isEmpty ? L("在这个连接的最外层") : L("在“\(folder)”文件夹里")).font(.caption).foregroundStyle(Theme.mutedInk)
                            .fixedSize(horizontal: false, vertical: true)
                        if !step.note.isEmpty {
                            Text(step.note).font(.caption).foregroundStyle(Theme.mutedInk).lineLimit(2)
                        }
                    }
                    Spacer(minLength: 8)
                    Chip(text: action(step), color: step.changesServer ? Theme.attention : Theme.accent)
                }.padding(.leading, 4)
            }
            .toggleStyle(.checkbox).padding(.vertical, 8)
            if step.id != steps.last?.id { Divider() }
        }
    }

    private func action(_ step: ConflictApproval.Step) -> String {
        if step.isDeletion { return step.changesServer ? L("从服务器上删除") : L("保留服务器上的文件") }
        switch step.resolution {
        case .keepRemote: return L("用服务器上的版本")
        case .keepLocal: return L("用这台 Mac 上的版本替换")
        case .keepBoth: return L("两个都留着")
        }
    }
}
