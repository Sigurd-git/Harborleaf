import HarborleafCore
import SwiftUI

/// One place for "something needs you": a paused connection and files that were
/// changed in two places. Every action says in plain words what it will do.
struct RecoveryPanel: View {
    @Environment(\.harborleafLocalizer) private var L
    @ObservedObject var model: AppModel
    let profile: ConnectionProfile
    /// Off when the panel is opened from the assistant itself.
    var offersAssistant = true
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingDirectory = false

    private var snapshot: MountSnapshot? { model.snapshots[profile.id] }
    private var busy: Bool { model.isBusy(profile.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(snapshot?.identityBlocked == true ? L("同步已暂停") : L("文件冲突"))
                        .font(Theme.display(27)).foregroundStyle(Theme.ink).accessibilityAddTraits(.isHeader)
                    Text(profile.name).font(.callout).foregroundStyle(.secondary)
                }
                Spacer()
                Button(L("完成")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 24).padding(.vertical, 16)
            Rectangle().fill(Theme.hairline).frame(height: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let snapshot {
                        Notice(title, symbol: titleSymbol, color: titleColor)
                        if snapshot.identityBlocked {
                            pausedExplanation
                            checklist(snapshot)
                            choices(snapshot)
                        } else if let outcome = model.recoveryResults[profile.id] {
                            recovered(outcome)
                        }
                        if snapshot.conflicts > 0 { conflicts(snapshot) }
                    } else {
                        Notice(L("正在读取连接状态…"), symbol: "hourglass", color: .secondary)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(24)
            }
            Rectangle().fill(Theme.hairline).frame(height: 1)
            HStack {
                if let message = model.busyLabels[profile.id] {
                    ProgressView().controlSize(.small)
                    Text(message).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                if offersAssistant {
                    Button {
                        // One sheet at a time: this panel leaves before the assistant opens.
                        dismiss()
                        let id = profile.id
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { model.openTroubleshooter(id) }
                    } label: { Label(L("还是解决不了？问问排障助手"), systemImage: "stethoscope") }
                        .buttonStyle(.link)
                }
                Button { model.showTroubleshooting() } label: { Label(L("查看帮助"), systemImage: "questionmark.circle") }
                    .buttonStyle(.link)
            }.padding(.horizontal, 24).padding(.vertical, 13).background(Theme.surface)
        }
        .frame(width: 720, height: 600).background(Theme.canvas).tint(Theme.controlAccent)
        .confirmationDialog(L("核对并恢复“\(profile.name)”的同步？"), isPresented: $confirmingDirectory, titleVisibility: .visible) {
            Button(L("开始核对")) { Task { await model.perform(.rebindSharedDirectory, id: profile.id) } }
            Button(L("取消"), role: .cancel) {}
        } message: {
            Text(L("请确认账号和文件夹都和以前一样，只是换了连接的节点。\n\nHarborleaf 会先暂时断开这个连接，逐个核对已下载的文件，通过后自动重新连上。这几分钟里，Finder 中的这个文件夹会暂时消失。服务器上的文件不会被改动。"))
        }
        .alert(item: $model.notice) { notice in
            Alert(title: Text(notice.title), message: Text(notice.message), dismissButton: .default(Text(L("知道了"))))
        }
    }

    private var title: String {
        ConnectionPresentation.recoveryTitle(snapshot, name: profile.name, localize: L)
    }

    private var titleSymbol: String { ConnectionPresentation.recoverySymbol(snapshot) }
    private var titleColor: Color {
        ConnectionPresentation.recoveryTone(snapshot) == .accent ? Theme.success : Theme.color(ConnectionPresentation.recoveryTone(snapshot))
    }

    private var pausedExplanation: some View {
        let explanation = ConnectionPresentation.recoveryExplanation(usesOpenSSH: profile.usesOpenSSH, localize: L)
        return VStack(alignment: .leading, spacing: 8) {
            Text(explanation.reason).font(.callout).fixedSize(horizontal: false, vertical: true)
            Notice(explanation.availability, symbol: "checkmark.shield.fill", color: Theme.accent)
        }
    }

    private func checklist(_ snapshot: MountSnapshot) -> some View {
        let downloaded = snapshot.downloadedFileCount
        let waiting = snapshot.queued + snapshot.uploading
        let notReady = max(0, snapshot.pinTotal - snapshot.pinReady)
        return VStack(alignment: .leading, spacing: 6) {
            if let downloaded { fact(true, L("\(downloaded.formatted()) 个文件已下载到这台 Mac，可以照常打开")) }
            fact(waiting == 0, waiting == 0 ? L("没有还没上传的修改") : L("有 \(waiting) 项修改还没上传，恢复同步后会继续"))
            if snapshot.conflicts > 0 { fact(false, L("有 \(snapshot.conflicts) 个文件两边都改过，等你在下面选择")) }
            if notReady > 0 { fact(false, L("有 \(notReady) 项“离线可用”的内容还没下载完，恢复同步后会继续")) }
        }.font(.callout).inset(padding: 14)
    }

    private func fact(_ good: Bool, _ text: String) -> some View {
        Label { Text(text).fixedSize(horizontal: false, vertical: true) } icon: {
            Image(systemName: good ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                .foregroundStyle(good ? Color.green : Color.orange)
        }
    }

    @ViewBuilder private func choices(_ snapshot: MountSnapshot) -> some View {
        let unavailable = snapshot.phase != .mounted ? L("这个连接还没有连上。请先在主窗口点“连接”，再回到这里。") : nil
        VStack(alignment: .leading, spacing: 12) {
            Text(L("接下来怎么做？选符合你情况的一项")).font(.headline)
            if profile.usesOpenSSH {
                ChoiceCard(
                    symbol: "arrow.triangle.2.circlepath", recommended: !snapshot.hasLocalChanges,
                    title: L("还是原来那个文件夹，只是换了节点"),
                    detail: L("Harborleaf 会把这台 Mac 上已下载的文件和服务器上的逐个核对，通过后恢复同步。服务器上被改过或删掉的文件会自动跟着更新。整个过程只读取，不改动服务器上的任何文件，大约需要几分钟。"),
                    button: L("核对并恢复同步"),
                    blocked: unavailable ?? (snapshot.hasLocalChanges
                        ? L("还不能用：这台 Mac 上有没上传的修改或没选择的冲突。请先处理下面的冲突，或用最后一项把修改保存到这台 Mac。") : nil),
                    busy: busy) { confirmingDirectory = true }
            }
            ChoiceCard(
                symbol: "arrow.uturn.backward", recommended: false,
                title: profile.usesOpenSSH ? L("我已经把 SSH 设置改回原来的样子") : L("我已经把服务器设置改回原来的样子"),
                detail: L("如果设置被改动过，现在已经改回去了，让 Harborleaf 重新检查一次。检查通过就会继续同步。"),
                button: L("重新检查"), blocked: unavailable, busy: busy) {
                    Task { await model.perform(.resume, id: profile.id) }
                }
            if snapshot.hasLocalChanges {
                ChoiceCard(
                    symbol: "square.and.arrow.down", recommended: false,
                    title: L("先把还没上传的修改保存到这台 Mac"),
                    detail: L("把还没上传的文件复制到你选的一个普通文件夹里。这样无论之后怎么处理，这些修改都不会丢。"),
                    button: L("选择文件夹并保存…"), blocked: unavailable, busy: busy) { model.chooseExport(profile.id) }
            }
            Text(L("正在编辑的文档，也可以直接在编辑软件里用“另存为”存到这台 Mac 的其他文件夹。"))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func recovered(_ outcome: RecoveryOutcome) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(Self.headline(outcome), systemImage: "checkmark.circle.fill").font(.headline).foregroundStyle(Theme.accent)
            Text(Self.summary(outcome.report)).font(.callout).fixedSize(horizontal: false, vertical: true)
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    /// Says when it happened: the result stays on screen for a while afterwards.
    static func headline(_ outcome: RecoveryOutcome) -> String {
        HarborleafCore.L("同步已在 \(DisplayFormat.date(outcome.finishedAt)) 恢复")
    }

    /// Only what the check found at that moment, in the past tense. Nothing
    /// here promises what will happen next, so it cannot go out of date.
    static func summary(_ report: SharedDirectoryVerification) -> String {
        var parts = [HarborleafCore.L("当时核对了 \(report.verifiedFiles.formatted()) 个文件（\(DisplayFormat.bytes(report.verifiedBytes))），内容都和服务器上的一致。")]
        if report.remoteUpdatedFiles > 0 { parts.append(HarborleafCore.L("服务器上有 \(report.remoteUpdatedFiles.formatted()) 个文件在暂停期间更新过，这台 Mac 已改用它们的新版本。")) }
        if report.remoteRemovedItems > 0 { parts.append(HarborleafCore.L("有 \(report.remoteRemovedItems.formatted()) 个文件或文件夹在暂停期间已从服务器上删除，这台 Mac 上也随之移除。")) }
        return parts.joined(separator: "")
    }

    private func conflicts(_ snapshot: MountSnapshot) -> some View {
        let items = snapshot.transferItems.filter { $0.state == "conflict" }
        return VStack(alignment: .leading, spacing: 10) {
            Text(L("需要你选择的项目")).font(.headline)
            Text(L("请查看每项冲突的原因，再选择保留哪个版本，或是否继续删除。"))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ConflictBatchBar(model: model, profile: profile, snapshot: snapshot, items: items)
            ForEach(items) { item in
                ConflictDetails(model: model, profile: profile, snapshot: snapshot, item: item).card(padding: 14)
            }
            if items.count < snapshot.conflicts {
                Text(L("这里先显示 \(items.count) 个，共 \(snapshot.conflicts) 个。处理完这些后，其余的会接着出现。"))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// A choice the user can read like a sentence: what the situation is, what
/// will happen, and when it cannot be used, why not.
private struct ChoiceCard: View {
    @Environment(\.harborleafLocalizer) private var L
    let symbol: String
    let recommended: Bool
    let title: String
    let detail: String
    let button: String
    let blocked: String?
    let busy: Bool
    let action: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            SymbolDisc(symbol: symbol, size: 34)
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(title).font(.callout.weight(.semibold))
                    if recommended { Chip(text: L("最常见"), color: Theme.accent) }
                }
                Text(detail).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if let blocked {
                    Label(blocked, systemImage: "info.circle").font(.caption).foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if recommended {
                    Button(button, action: action).buttonStyle(.borderedProminent).disabled(blocked != nil || busy).padding(.top, 2)
                } else {
                    Button(button, action: action).disabled(blocked != nil || busy).padding(.top, 2)
                }
            }
            Spacer(minLength: 0)
        }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                .strokeBorder(recommended ? Theme.accent.opacity(0.55) : Theme.hairline, lineWidth: recommended ? 1.5 : 1))
    }
}

struct ConflictDetails: View {
    @Environment(\.harborleafLocalizer) private var L
    @ObservedObject var model: AppModel
    @ObservedObject private var settings: AppSettings
    let profile: ConnectionProfile
    let snapshot: MountSnapshot
    let item: OfflineTransfer
    @State private var confirmingOverwrite = false
    /// The two versions as they were when the replacement dialog opened.
    @State private var overwriteBasis = ""
    @State private var showingMerge = false
    @State private var showingImages = false
    @State private var showingGuidance = false
    @State private var showingRemainder = false

    init(model: AppModel, profile: ConnectionProfile, snapshot: MountSnapshot, item: OfflineTransfer) {
        self.model = model; self.profile = profile; self.snapshot = snapshot; self.item = item
        _settings = ObservedObject(wrappedValue: model.settings)
    }

    private var isDelete: Bool { item.kind == "delete" }
    /// A deleted folder is settled by reviewing what the server still holds in it.
    private var isFolderDeletion: Bool { ConflictApproval.isFolderDeletion(item) }
    private var advice: ConflictAdviceState? { model.currentAdvice(item) }
    private var unavailable: String? {
        if snapshot.phase != .mounted { return L("这个连接还没有连上，请先在主窗口点“连接”。") }
        if profile.readOnly { return L("这个连接是只读的，不能在这里处理冲突。") }
        return nil
    }
    private var keepLocalBlocked: String? {
        isFolderDeletion ? nil : AppModel.keepLocalBlockedReason(item, profile: profile, snapshot: snapshot)
    }
    /// Why the deletion did not go through, from the reason the service recorded.
    private var deletionReason: String {
        switch item.reasonCode {
        case "folder_not_empty": return L("服务器上的这个文件夹里还有这台 Mac 没见过的内容，所以没有删除。看一下里面剩下什么，再决定删除还是保留。")
        case "delete_unconfirmed": return L("上一次删除的结果没能确认，所以服务器上的内容留了下来。看一下现在还剩什么，再决定删除还是保留。")
        case "missing_baseline": return L("Harborleaf 没有这个文件可靠的原始记录，无法确认服务器上的它没被改过，所以没有删除。请选择保留，或确认仍要删除。")
        default:
            return item.isDirectory ? L("服务器上的这个文件夹还没有删除。看一下里面剩下什么，再决定删除还是保留。")
                : L("Harborleaf 无法确认可以安全删除这个文件。请选择保留服务器文件，或确认仍要删除。")
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                SymbolDisc(symbol: item.isDirectory ? "folder" : "doc", size: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(fileName).font(.callout.weight(.semibold)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    Text(folder.isEmpty ? L("在这个连接的最外层") : L("在“\(folder)”文件夹里")).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if isDelete {
                        Text(deletionReason).font(.caption).foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if isFolderDeletion {
                HStack(spacing: 8) {
                    Button { showingRemainder = true } label: { Label(L("查看剩余内容并删除…"), systemImage: "list.bullet.rectangle") }
                        .buttonStyle(.borderedProminent).disabled(snapshot.identityBlocked)
                    Button(L("保留服务器上的文件夹")) { resolve("keepRemote") }
                    Spacer(minLength: 0)
                    Button { model.revealFiles([item.path], connectionID: profile.id) } label: { Label(L("在 Finder 里看看"), systemImage: "folder") }
                        .disabled(snapshot.phase != .mounted)
                }.controlSize(.small).disabled(unavailable != nil || model.isBusy(profile.id))
                Text(unavailable ?? L("查看只会读取服务器上的清单，不会改动任何内容。你确认之前什么都不会删除。"))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
            fileChoices
            }
        }
        .sheet(isPresented: $showingRemainder) {
            DeleteRemainderReview(model: model, profile: profile, item: item) { showingRemainder = false }
        }
        .sheet(isPresented: $showingGuidance) {
            ConflictGuidanceSheet(scope: fileName) { model.reconsiderConflicts([item], connectionID: profile.id, guidance: $0) }
        }
        .sheet(isPresented: $showingImages) {
            ImageConflictReview(model: model, profile: profile, snapshot: snapshot, item: item) { showingImages = false }
        }
        .sheet(isPresented: $showingMerge) {
            MergePreview(model: model, profile: profile, item: item) { showingMerge = false }
        }
        // Asked again whenever either version changes, so advice never describes older files.
        .task(id: AppModel.adviceBasis(item) + item.id) { model.requestAdvice(item, connectionID: profile.id, automatic: true) }
        .confirmationDialog(isDelete ? L("仍然删除服务器上的这个文件？") : L("用这台 Mac 上的版本替换服务器上的版本？"),
                            isPresented: $confirmingOverwrite, titleVisibility: .visible) {
            // Carried out only if both versions are still the ones this dialog was opened for.
            Button(isDelete ? L("删除") : L("替换"), role: .destructive) { resolve("keepLocal", basis: overwriteBasis) }
            Button(L("取消"), role: .cancel) {}
        } message: {
            Text(isDelete ? L("服务器上的这个文件会被删除，之后无法通过 Harborleaf 找回。")
                 : L("服务器上现在的版本会被这台 Mac 上的版本替换。如果服务器上的文件在上传前又变了，Harborleaf 会再来问你。"))
        }
    }

    /// The two versions and the choices between them, for everything except a deleted folder.
    @ViewBuilder private var fileChoices: some View {
            // The two versions side by side, so they can be compared at a glance.
            HStack(alignment: .top, spacing: 8) {
                version("server.rack", L("服务器上的版本"), item.conflictOriginal,
                        note: isDelete && item.conflictOriginal == nil ? L("尚未确认服务器版本") : L("就在原来的位置"), newer: newer(item.conflictOriginal, than: item.conflictCopy))
                if let copy = item.conflictCopy {
                    version("laptopcomputer", L("这台 Mac 上的版本"), copy,
                            note: L("已另存为旁边的副本：") + (copy.path as NSString).lastPathComponent, newer: newer(copy, than: item.conflictOriginal))
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            if AppModel.isImageConflict(item) {
                Button { showingImages = true } label: { Label(L("比较图片并选择…"), systemImage: "photo.on.rectangle") }
                    .disabled(snapshot.phase != .mounted || model.isBusy(profile.id))
                switch advice {
                case .image, .failed, .loading(usingAI: true): adviceView
                default: EmptyView()
                }
            } else {
                adviceView
            }
            if settings.aiAdvice {
                Button { showingGuidance = true } label: { Label(L("用提示词重新判断…"), systemImage: "sparkles") }
                    .controlSize(.small).disabled(unavailable != nil)
            }
            HStack(spacing: 8) {
                Button(isDelete ? L("保留服务器上的文件") : L("用服务器上的版本")) { resolve("keepRemote") }
                Button(isDelete ? L("仍然删除…") : L("用这台 Mac 上的版本…")) { confirmOverwrite() }
                    .disabled(keepLocalBlocked != nil)
                if !isDelete { Button(L("两个都留着")) { resolve("keepBoth") } }
                Spacer(minLength: 0)
                Button {
                    model.revealFiles([item.conflictOriginal?.path ?? item.path, item.conflictCopy?.path].compactMap { $0 },
                                      connectionID: profile.id)
                } label: { Label(L("在 Finder 里看看"), systemImage: "folder") }.disabled(snapshot.phase != .mounted)
            }.controlSize(.small).disabled(unavailable != nil || model.isBusy(profile.id))
            if let reason = unavailable ?? keepLocalBlocked {
                Text(reason).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if model.canMerge(item) {
                HStack(spacing: 8) {
                    Button {
                        model.requestMerge(item, connectionID: profile.id)
                        showingMerge = true
                    } label: { Label(L("让 \(settings.aiProvider.title) 把两个版本合在一起…"), systemImage: "arrow.triangle.merge") }
                        .controlSize(.small).disabled(unavailable != nil || model.isBusy(profile.id))
                    Text(L("点击后会完整读取两个版本。长文本仅分段发送差异和附近的文字。请核对草稿后再保存。")).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
    }

    /// One click carries out the advice. Replacing or deleting the server's
    /// file still states its consequence first.
    private func approve(_ advice: ConflictAdvice) {
        if advice.recommendation == .keepLocal { confirmOverwrite() }
        else { Task { await model.applySteps([ConflictApproval.Step(item: item, resolution: advice.recommendation)], connectionID: profile.id) } }
    }

    private func newer(_ version: OfflineTransfer.Version?, than other: OfflineTransfer.Version?) -> Bool {
        guard let version, let other, version.modifiedAt > 0, other.modifiedAt > 0 else { return false }
        return version.modifiedAt > other.modifiedAt
    }

    private var originalPath: String { item.conflictOriginal?.path ?? item.path }
    private var fileName: String { (originalPath as NSString).lastPathComponent }
    private var folder: String { (originalPath as NSString).deletingLastPathComponent }

    private func version(_ symbol: String, _ label: String, _ version: OfflineTransfer.Version?,
                         note: String, newer: Bool) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 20)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(label).font(.callout.weight(.medium))
                    if newer { Chip(text: L("改得更晚"), color: Theme.accent) }
                }
                if let version, !version.isDirectory {
                    Text([DisplayFormat.bytes(version.size),
                          version.modifiedAt > 0 ? L("修改于 ") + DisplayFormat.date(Date(timeIntervalSince1970: Double(version.modifiedAt)), date: .abbreviated) : nil,
                          version.complete ? nil : L("还没有完整下载到这台 Mac")].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text(note).font(.caption).foregroundStyle(.secondary)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(10).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    @ViewBuilder private var adviceView: some View {
        switch advice {
        case .loading(let usingAI):
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(usingAI ? L("正在请 \(settings.aiProvider.title) 看看这两个版本…") : L("正在比较两个版本…"))
                    .font(.caption).foregroundStyle(.secondary)
                if usingAI { Button(L("取消")) { model.cancelAdvice(item) }.controlSize(.small) }
            }
        case .ready(let advice):
            adviceCard(advice)
        case .image(let advice):
            VStack(alignment: .leading, spacing: 4) {
                Text(advice.summary).font(.callout).textSelection(.enabled)
                ForEach(Array(advice.reasons.enumerated()), id: \.offset) { _, reason in
                    Text(reason).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
        case .failed(let message):
            HStack(alignment: .firstTextBaseline) {
                Label(message, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if !AppModel.isImageConflict(item) {
                    Button(L("再试一次")) { model.requestAdvice(item, connectionID: profile.id, automatic: false) }.controlSize(.small)
                }
            }
        case .compared(let comparison):
            askRow(comparison)
        case .none:
            askRow(.unknown)
        }
    }

    @ViewBuilder private func askRow(_ comparison: ConflictEvidence.Comparison) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if comparison == .different {
                Text(L("两个版本的内容不一样。")).font(.caption).foregroundStyle(.secondary)
            }
            if settings.aiAdvice {
                Button { model.requestAdvice(item, connectionID: profile.id, automatic: false) } label: {
                    Label(L("让 \(settings.aiProvider.title) 看看该留哪个"), systemImage: "sparkles")
                }.controlSize(.small)
                Text(L("主动询问大文本时，会完整读取两个版本，向 AI 分段发送差异及附近的文字。")).font(.caption).foregroundStyle(.secondary)
            } else {
                SettingsLink { Label(L("拿不准？可以在设置里开启 AI 建议"), systemImage: "sparkles") }
                    .buttonStyle(.link).font(.caption)
            }
        }
    }

    private func adviceCard(_ advice: ConflictAdvice) -> some View {
        let fromAI: AIProvider? = { if case .ai(let provider) = advice.source { return provider }; return nil }()
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Label((fromAI.map { L("\($0.title) 的建议：") } ?? L("建议：")) + choiceTitle(advice.recommendation),
                      systemImage: fromAI == nil ? "equal.circle" : "sparkles")
                    .font(.callout.weight(.semibold)).foregroundStyle(Theme.accent)
                Chip(text: confidenceTitle(advice.confidence))
            }
            Text(advice.summary).font(.callout).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            ForEach(Array(advice.reasons.enumerated()), id: \.offset) { _, reason in
                Label { Text(reason).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: "circle.fill").font(.system(size: 4)) }
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                Button { approve(advice) } label: { Label(L("同意，按建议处理"), systemImage: "checkmark") }
                    .buttonStyle(.borderedProminent).controlSize(.small)
                    .disabled(unavailable != nil || model.isBusy(profile.id) || (advice.recommendation == .keepLocal && keepLocalBlocked != nil))
                if fromAI != nil {
                    Button(L("重新询问")) { model.requestAdvice(item, connectionID: profile.id, automatic: false) }
                        .buttonStyle(.link).font(.caption)
                }
                Spacer(minLength: 0)
            }.padding(.top, 2)
            Text(fromAI == nil ? L("由 Harborleaf 在这台 Mac 上比较得出，没有发送任何内容。")
                 : L("自动建议可能只基于开头节选；主动询问大文本会读取完整版本。AI 可能出错，请自行核对后选择。"))
                .font(.caption2).foregroundStyle(.tertiary).fixedSize(horizontal: false, vertical: true)
        }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func choiceTitle(_ choice: ConflictAdvice.Choice) -> String {
        switch choice {
        case .keepRemote: return isDelete ? L("保留服务器上的文件") : L("用服务器上的版本")
        case .keepLocal: return isDelete ? L("仍然删除") : L("用这台 Mac 上的版本")
        case .keepBoth: return L("两个都留着")
        }
    }

    private func confidenceTitle(_ confidence: ConflictAdvice.Confidence) -> String {
        switch confidence { case .high: return L("把握较大"); case .medium: return L("有一定把握"); case .low: return L("不太确定") }
    }

    private func confirmOverwrite() {
        overwriteBasis = AppModel.adviceBasis(item)
        confirmingOverwrite = true
    }

    private func resolve(_ resolution: String, basis: String? = nil) {
        Task { await model.resolveConflict(profile.id, operationID: item.id, resolution: resolution, basis: basis) }
    }
}

struct ConflictGuidanceSheet: View {
    @Environment(\.harborleafLocalizer) private var L
    @Environment(\.dismiss) private var dismiss
    let scope: String
    let submit: (String) -> Void
    @State private var guidance = ""
    @FocusState private var editing: Bool

    var body: some View {
        let trimmed = guidance.trimmingCharacters(in: .whitespacesAndNewlines)
        VStack(alignment: .leading, spacing: 12) {
            Text(L("让 AI 重新判断")).font(.title2).accessibilityAddTraits(.isHeader)
            Text(scope).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
            Text(L("告诉 AI 你在意什么。例如：优先保留批注；如果两个版本各有新增，就建议都留。"))
                .font(.callout)
            TextEditor(text: $guidance).font(.body).focused($editing)
                .frame(minHeight: 105, maxHeight: 160)
                .accessibilityLabel(Text(L("给 AI 的提示词")))
            Text(L("提示词和比较所需的内容将发送给所选 AI（图片只发送缩略图和比较数据）。AI 只给建议，不会改动文件。"))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Text("\(trimmed.count) / 4000").font(.caption).monospacedDigit()
                    .foregroundStyle(trimmed.count > 4000 ? Color.orange : Color.secondary)
                Spacer()
                Button(L("取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(L("重新判断")) { submit(trimmed); dismiss() }.keyboardShortcut(.defaultAction)
                    .disabled(trimmed.isEmpty || trimmed.count > 4000)
            }
        }
        .padding(22).frame(width: 490)
        .onAppear { editing = true }
    }
}

/// Shows the merged text in full before anything is saved. The person reads it,
/// sees which of their lines it left out, and only then decides.
struct MergePreview: View {
    @Environment(\.harborleafLocalizer) private var L
    @ObservedObject var model: AppModel
    @ObservedObject private var settings: AppSettings
    let profile: ConnectionProfile
    let item: OfflineTransfer
    let close: () -> Void
    @State private var confirming = false

    init(model: AppModel, profile: ConnectionProfile, item: OfflineTransfer, close: @escaping () -> Void) {
        self.model = model; self.profile = profile; self.item = item; self.close = close
        _settings = ObservedObject(wrappedValue: model.settings)
    }

    private var fileName: String { ((item.conflictOriginal?.path ?? item.path) as NSString).lastPathComponent }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                SymbolDisc(symbol: "arrow.triangle.merge", size: 32)
                Text(L("合并“\(fileName)”的两个版本")).font(Theme.display(27)).foregroundStyle(Theme.ink)
                    .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                Spacer()
                Button(L("取消")) { model.discardMerge(item.id); close() }.keyboardShortcut(.cancelAction)
            }
            Rectangle().fill(Theme.hairline).frame(height: 1)
            switch model.merges[item.id] {
            case .ready(let merge): ready(merge)
            case .failed(let message):
                Notice(message, symbol: "exclamationmark.triangle.fill", color: .orange)
                Button(L("再试一次")) { model.discardMerge(item.id); model.requestMerge(item, connectionID: profile.id) }
                Spacer()
            case .loading, .none:
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(L("正在读取完整版本并请 \(settings.aiProvider.title) 合并。大文件可能需要更长时间，内容可能分多次发送。"))
                }.foregroundStyle(.secondary)
                Spacer()
            }
        }.padding(24).frame(width: 720, height: 600).background(Theme.canvas).tint(Theme.controlAccent)
        .confirmationDialog(L("用合并后的内容替换服务器上的版本？"), isPresented: $confirming, titleVisibility: .visible) {
            Button(L("替换"), role: .destructive) {
                Task { if await model.applyMerge(item, connectionID: profile.id) { close() } }
            }
            Button(L("取消"), role: .cancel) {}
        } message: {
            Text(L("服务器上现在的版本会被合并后的内容替换。这台 Mac 上的版本仍保留为旁边的副本文件，不会被删除。保存前 Harborleaf 会再核对一次：两个版本要是又变了，就不会保存。"))
        }
        .alert(item: $model.notice) { notice in
            Alert(title: Text(notice.title), message: Text(notice.message), dismissButton: .default(Text(L("知道了"))))
        }
    }

    @ViewBuilder private func ready(_ merge: ConflictMerge) -> some View {
        Text(merge.summary).fixedSize(horizontal: false, vertical: true)
        ForEach(merge.notes, id: \.self) { note in
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "hand.point.right").font(.caption)
                Text(note).font(.callout).fixedSize(horizontal: false, vertical: true)
            }.foregroundStyle(.secondary)
        }
        if merge.missingFromServerCount + merge.missingFromMineCount == 0 {
            Notice(L("两个版本里的每一行，都能在合并结果里找到。"), symbol: "checkmark.circle.fill", color: Theme.accent)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Label(L("合并结果里少了一些原有的行：服务器上的版本 \(merge.missingFromServerCount) 行，这台 Mac 上的版本 \(merge.missingFromMineCount) 行。请看一下是不是你想要的。"),
                      systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                DisclosureGroup(L("查看少了哪些行")) {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            missing(L("服务器上的版本"), merge.missingFromServer, total: merge.missingFromServerCount)
                            missing(L("这台 Mac 上的版本"), merge.missingFromMine, total: merge.missingFromMineCount)
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 110)
                }.font(.callout)
            }.padding(12).background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        Text(L("合并结果（保存前不会改动任何文件）")).font(.caption).foregroundStyle(.secondary)
        ScrollView {
            Text(merge.text).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .topLeading).padding(12)
        }.background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.hairline))
        HStack {
            Text(L("AI 的合并可能出错，请先读一遍。")).font(.caption).foregroundStyle(.tertiary)
            Spacer()
            Button(L("重新合并")) { model.discardMerge(item.id); model.requestMerge(item, connectionID: profile.id) }
            Button(L("用合并后的内容…")) { confirming = true }.buttonStyle(.borderedProminent)
                .disabled(model.isBusy(profile.id))
        }
    }

    @ViewBuilder private func missing(_ title: String, _ lines: [String], total: Int) -> some View {
        if total > 0 {
            Text(L("\(title)（\(total) 行）")).font(.caption.weight(.semibold))
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Text(line).font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary).lineLimit(2)
            }
            if lines.count < total { Text(L("…还有 \(total - lines.count) 行没有列出")).font(.caption).foregroundStyle(.secondary) }
        }
    }
}
