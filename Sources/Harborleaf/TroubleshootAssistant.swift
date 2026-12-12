import AppKit
import HarborleafCore
import SwiftUI

/// One conversation with the troubleshooting assistant. AppModel keeps it, so
/// closing the window does not lose what was found.
@MainActor
final class TroubleshootSession: ObservableObject {
    struct Round: Identifiable {
        let id = UUID()
        var plan: TroubleshootPlan
        var provider: AIProvider
        /// Harborleaf's own judgement of each proposed command, by step id.
        var assessments: [String: CommandAssessment] = [:]
        /// What the person added before asking again.
        var note = ""
    }

    enum StepState: Equatable {
        case running, done, opened
        case failed(String)
        case ran(CommandResult)
    }

    static let roundLimit = 6

    @Published var description = ""
    /// Nil asks about every connection.
    @Published var connection: UUID?
    @Published var includeLog = true
    @Published var followUp = ""
    @Published var error: String?
    @Published var shared: Set<String> = []
    @Published private(set) var asking = false
    @Published private(set) var rounds: [Round] = []
    @Published private(set) var states: [String: StepState] = [:]
    private var task: Task<Void, Never>?
    /// Changes whenever the conversation starts over, so late results are dropped.
    private var generation = UUID()

    func key(_ round: Int, _ step: TroubleshootPlan.Step) -> String { "\(round)/\(step.id)" }
    var canAskAgain: Bool { rounds.count < Self.roundLimit }

    func reset() {
        task?.cancel(); task = nil; generation = UUID()
        asking = false; error = nil; rounds = []; states = [:]; shared = []; followUp = ""
    }

    func cancel() { task?.cancel(); task = nil; asking = false }

    #if DEBUG
    func preview(description: String, rounds: [Round], states: [String: StepState] = [:], shared: Set<String> = [], followUp: String = "") {
        self.description = description; self.rounds = rounds; self.states = states; self.shared = shared; self.followUp = followUp
    }
    #endif

    /// Earlier rounds as they are repeated to the AI. Command output is
    /// included only where the person ticked it.
    func history(note: String) -> [TroubleshootTurn] {
        rounds.enumerated().map { index, round in
            var results: [TroubleshootTurn.Result] = []
            for step in round.plan.options.flatMap(\.steps) {
                let key = key(index, step)
                guard let state = states[key] else { continue }
                var command: String?
                if case .command(let text) = step.kind { command = text }
                switch state {
                case .running: continue
                case .done: results.append(.init(title: step.title, command: command, outcome: "done"))
                case .opened: results.append(.init(title: step.title, outcome: "the person opened this page; what they chose there shows in the state summary"))
                case .failed(let message):
                    results.append(.init(title: step.title, command: command, outcome: "failed: " + Troubleshooter.redact(message)))
                case .ran(let result):
                    results.append(.init(title: step.title, command: command,
                                         outcome: result.status.map { "exit \($0)" } ?? "stopped after the time limit",
                                         output: shared.contains(key) ? Troubleshooter.shareable(result.output) : nil))
                }
            }
            return TroubleshootTurn(diagnosis: round.plan.diagnosis, results: results, note: index == rounds.count - 1 ? note : round.note)
        }
    }

    func ask(_ model: AppModel) {
        let description = description.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !asking, !description.isEmpty, canAskAgain, model.settings.aiAdvice else { return }
        let note = followUp.trimmingCharacters(in: .whitespacesAndNewlines)
        let history = history(note: note), first = rounds.isEmpty, connection = connection, includeLog = includeLog
        let generation = generation
        asking = true; error = nil
        task = Task { [weak self] in
            let context = await model.troubleshootContext(scope: connection, includeLog: includeLog)
            let scope = model.commandScope()
            let provider = model.settings.aiProvider
            var failure: String?, plan: TroubleshootPlan?
            if let tool = await model.settings.aiTool(refresh: first) {
                do {
                    plan = try await Troubleshooter.ask(description: description, context: context, history: history, scope: scope,
                                                        provider: provider, tool: tool, model: model.settings.aiModel(provider))
                } catch is CancellationError {
                } catch { failure = error.localizedDescription }
            } else {
                failure = L("无法使用此 AI 账号。请在 Harborleaf 设置的「文件冲突」中检查 CLI 和登录状态。")
            }
            guard let self, self.generation == generation, !Task.isCancelled else { return }
            self.asking = false; self.error = failure
            guard let plan else { return }
            if !self.rounds.isEmpty { self.rounds[self.rounds.count - 1].note = note }
            self.rounds.append(Self.round(plan, provider: provider, scope: scope))
            self.followUp = ""
            Troubleshooter.audit("asked", fields: ["provider": provider.rawValue, "round": String(self.rounds.count),
                                                   "options": String(plan.options.count)], root: model.paths.root)
        }
    }

    static func round(_ plan: TroubleshootPlan, provider: AIProvider, scope: CommandScope) -> Round {
        var assessments: [String: CommandAssessment] = [:]
        for step in plan.options.flatMap(\.steps) {
            if case .command(let command) = step.kind { assessments[step.id] = Troubleshooter.assess(command, scope: scope) }
        }
        return Round(plan: plan, provider: provider, assessments: assessments)
    }

    /// Runs a command the person has just approved. It is judged once more
    /// against the connections as they are now.
    func runCommand(_ command: String, key: String, model: AppModel) {
        guard states[key] != .running else { return }
        let assessment = Troubleshooter.assess(command, scope: model.commandScope())
        guard assessment.level != .refused else {
            states[key] = .failed(L("Harborleaf 不运行这条命令。"))
            return
        }
        states[key] = .running
        let root = model.paths.root, generation = generation
        Troubleshooter.audit("command.approved", fields: ["command": command, "level": assessment.level.rawValue], root: root)
        Task { [weak self] in
            let result = await Troubleshooter.run(command)
            Troubleshooter.audit("command.finished", fields: ["command": command, "status": result.status.map { String($0) } ?? "timeout",
                                                              "seconds": String(format: "%.1f", result.seconds)], root: root)
            guard let self, self.generation == generation else { return }
            self.states[key] = .ran(result)
        }
    }

    /// Carries out one of Harborleaf's own actions on a connection.
    func runAction(_ action: TroubleshootPlan.Action, connection id: UUID, key: String, model: AppModel) {
        guard states[key] != .running else { return }
        let kind: AppModel.ConnectionAction, blocked: String?
        switch action {
        case .refresh: kind = .refresh; blocked = model.hasConnection(id) ? nil : L("这个连接现在没有连上。")
        case .retry: kind = .retry; blocked = model.canRetry(id) ? nil : L("现在没有可以再试的上传。")
        case .pause: kind = .pause; blocked = model.hasConnection(id) ? nil : L("这个连接现在没有连上。")
        case .resume: kind = .resume; blocked = model.hasConnection(id) ? nil : L("这个连接现在没有连上。")
        case .connect: kind = .connect; blocked = model.canConnect(id) ? nil : L("这个连接已经连着，或者暂时不能连接。")
        case .disconnect: kind = .disconnect; blocked = model.hasConnection(id) ? nil : L("这个连接现在没有连上。")
        case .openConflicts, .reviewFolderRemainder, .showLog, .openGuide: return
        }
        if let blocked { states[key] = .failed(blocked); return }
        states[key] = .running
        let root = model.paths.root, generation = generation
        Troubleshooter.audit("action.approved", fields: ["action": action.rawValue, "connection": id.uuidString], root: root)
        Task { [weak self] in
            let failure = await model.performQuietly(kind, id: id)
            Troubleshooter.audit("action.finished", fields: ["action": action.rawValue, "connection": id.uuidString,
                                                             "result": failure == nil ? "done" : "failed"], root: root)
            guard let self, self.generation == generation else { return }
            self.states[key] = failure.map { .failed($0) } ?? .done
        }
    }

    func mark(_ key: String, _ state: StepState, action: TroubleshootPlan.Action? = nil, model: AppModel) {
        states[key] = state
        if let action { Troubleshooter.audit("action.opened", fields: ["action": action.rawValue], root: model.paths.root) }
    }
}

extension AppModel {
    func openTroubleshooter(_ connection: UUID? = nil) {
        if troubleshooter.rounds.isEmpty, let connection, profiles.contains(where: { $0.id == connection }) {
            troubleshooter.connection = connection
        }
        showingTroubleshooter = true
    }

    /// Where commands may and may not reach: Harborleaf's own data, every
    /// connection's local folder, and the servers of the person's own connections.
    func commandScope() -> CommandScope {
        var hosts: Set<String> = []
        for profile in profiles {
            if profile.usesOpenSSH, let host = profile.openSSH?.host { hosts.insert(host) }
            else if let host = profile.serverURL?.host { hosts.insert(host) }
        }
        return CommandScope(dataRoot: paths.root.standardizedFileURL.path,
                            folders: profiles.map { .init(name: $0.name, path: paths.mount($0).standardizedFileURL.path) }, hosts: hosts)
    }

    /// The summary the assistant is given. With every connection in scope, a
    /// log is attached only for the ones that have something wrong.
    func troubleshootContext(scope: UUID?, includeLog: Bool) async -> TroubleshootContext {
        let chosen = profiles.filter { $0.id == scope }
        var connections: [TroubleshootContext.Connection] = []
        for profile in chosen.isEmpty ? profiles : chosen {
            let snapshot = snapshots[profile.id]
            let troubled = snapshot.map { ConnectionPresentation.attentionCount($0) > 0 || $0.phase == .failed || !$0.lastError.isEmpty } ?? false
            var log = ""
            if includeLog, !chosen.isEmpty || troubled { log = await Self.logTail(paths.log(profile.id)) }
            connections.append(Troubleshooter.connection(profile, snapshot: snapshot, localFolder: paths.mount(profile).path, logTail: log))
        }
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?", build = info?["CFBundleVersion"] as? String ?? "?"
        return TroubleshootContext(app: "Harborleaf \(version) (\(build))",
                                   system: "macOS " + ProcessInfo.processInfo.operatingSystemVersionString, connections: connections)
    }

    private static func logTail(_ url: URL) async -> String {
        await Task.detached(priority: .utility) {
            guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
            defer { try? handle.close() }
            guard let size = try? handle.seekToEnd(), (try? handle.seek(toOffset: size > 65_536 ? size - 65_536 : 0)) != nil else { return "" }
            return String(decoding: (try? handle.readToEnd()) ?? Data(), as: UTF8.self)
        }.value
    }
}

/// "排障助手": the person describes what is wrong, an AI reads a summary of the
/// connections and proposes several ways out, and every step waits for an
/// approval here. Commands are judged by Harborleaf, never by the AI.
struct TroubleshootView: View {
    private enum Panel: Identifiable {
        case conflicts(ConnectionProfile), log(ConnectionProfile), remainder(ConnectionProfile, OfflineTransfer)
        var id: String {
            switch self {
            case .conflicts(let profile): return "conflicts/" + profile.id.uuidString
            case .log(let profile): return "log/" + profile.id.uuidString
            case .remainder(let profile, let item): return "remainder/" + profile.id.uuidString + "/" + item.id
            }
        }
    }

    private struct Pending: Identifiable {
        let id = UUID()
        var key: String
        var command: String
        var reasons: [String]
    }

    @Environment(\.harborleafLocalizer) private var L
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: AppModel
    @ObservedObject private var session: TroubleshootSession
    @ObservedObject private var settings: AppSettings
    @State private var panel: Panel?
    @State private var pending: Pending?
    @State private var showingSummary: Bool
    @State private var summary: String?
    @State private var copied: String?
    private let height: CGFloat

    /// "summary" and "height" are for rendered previews: a fixed state summary, and room to show a whole answer.
    init(model: AppModel, summary: String? = nil, height: CGFloat = 680) {
        self.model = model; session = model.troubleshooter; settings = model.settings; self.height = height
        _summary = State(initialValue: summary); _showingSummary = State(initialValue: summary != nil)
    }

    private var notice: Binding<AppNotice?> {
        Binding(get: { panel == nil ? model.notice : nil }, set: { model.notice = $0 })
    }

    // The body is split into small pieces: as one expression it exceeds the type checker's budget.
    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            SymbolDisc(symbol: "stethoscope", size: 36)
            VStack(alignment: .leading, spacing: 4) {
                Text(L("排障助手")).font(Theme.display(24)).foregroundStyle(Theme.ink).accessibilityAddTraits(.isHeader)
                Text(L("说说哪里不对劲。AI 只读一份状态摘要，然后提出几种办法；它自己什么都做不了，每一步都要你点了才会执行。"))
                    .font(.callout).foregroundStyle(Theme.mutedInk).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            Button(L("完成")) { dismiss() }.keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 22).padding(.top, 18).padding(.bottom, 14)
    }

    private var hairline: some View { Rectangle().fill(Theme.hairline).frame(height: 1) }

    @ViewBuilder private var answers: some View {
        if !settings.aiAdvice { aiOff }
        if session.rounds.isEmpty { intake } else { conversation }
        if let error = session.error {
            Notice(error, symbol: "exclamationmark.triangle.fill", color: Theme.attention)
        }
        Color.clear.frame(height: 1).id("end")
    }

    private var content: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) { answers }.padding(22)
            }
            .onChange(of: session.rounds.count) { _, _ in withAnimation { proxy.scrollTo("latest", anchor: .top) } }
        }
    }

    private var page: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            hairline
            content
            hairline
            footer.padding(.horizontal, 22).padding(.vertical, 12).background(Theme.surface)
        }
        .frame(width: 760, height: height).background(Theme.canvas).tint(Theme.controlAccent)
    }

    @ViewBuilder private func sheet(_ panel: Panel) -> some View {
        switch panel {
        case .conflicts(let profile): RecoveryPanel(model: model, profile: profile, offersAssistant: false)
        case .log(let profile): LogViewer(profile: profile, paths: model.paths)
        case .remainder(let profile, let item):
            DeleteRemainderReview(model: model, profile: profile, item: item) { self.panel = nil }
        }
    }

    private var confirming: Binding<Bool> {
        Binding(get: { pending != nil }, set: { if !$0 { pending = nil } })
    }

    private func warning(_ pending: Pending) -> String {
        var lines: [String] = [pending.command, ""]
        lines.append(contentsOf: pending.reasons)
        lines.append("")
        lines.append(L("命令做过的事，Harborleaf 没法帮你撤销。"))
        return lines.joined(separator: "\n")
    }

    private var summaryKey: [String] {
        let connection: String = session.connection?.uuidString ?? ""
        return [String(showingSummary), connection, String(session.includeLog), String(session.rounds.count)]
    }

    private func refreshSummary() async {
        guard showingSummary, session.rounds.isEmpty, !Self.isPreview(summary) else { return }
        let context = await model.troubleshootContext(scope: session.connection, includeLog: session.includeLog)
        summary = Self.pretty(context)
    }

    private var dialogs: some View {
        page
            .sheet(item: $panel) { sheet($0) }
            .confirmationDialog(L("仍要运行这条命令？"), isPresented: confirming, titleVisibility: .visible, presenting: pending) { pending in
                Button(L("运行"), role: .destructive) { session.runCommand(pending.command, key: pending.key, model: model) }
                Button(L("取消"), role: .cancel) {}
            } message: { pending in
                Text(warning(pending))
            }
    }

    var body: some View {
        dialogs
            .alert(item: notice) { notice in
                Alert(title: Text(notice.title), message: Text(notice.message), dismissButton: .default(Text(L("知道了"))))
            }
            .task(id: summaryKey) { await refreshSummary() }
    }

    /// A summary handed in for a rendered preview stays as it is.
    private static func isPreview(_ summary: String?) -> Bool {
        #if DEBUG
        return summary != nil && Bundle.main.bundleIdentifier == "com.sigurd.harborleaf.validation"
        #else
        return false
        #endif
    }

    private static func pretty(_ context: TroubleshootContext) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(context)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }

    // MARK: Before the first answer

    private var aiOff: some View {
        Notice(L("排障助手用的是设置「文件冲突」里选的 AI，现在还没有打开。打开以后回到这里就能用。"), symbol: "sparkles", color: Theme.attention) {
            SettingsLink { Text(L("打开设置")) }
        }
    }

    private var intake: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("遇到了什么情况？")).font(.headline).foregroundStyle(Theme.ink)
            ZStack(alignment: .topLeading) {
                TextEditor(text: $session.description).font(.body).scrollContentBackground(.hidden)
                    .accessibilityLabel(Text(L("遇到了什么情况？")))
                if session.description.isEmpty {
                    Text(L("例如：我删掉了一个文件夹，但它一直回到“需要你处理”里，怎么选都删不掉。"))
                        .font(.body).foregroundStyle(Theme.mutedInk.opacity(0.8)).padding(.leading, 5).allowsHitTesting(false)
                }
            }
            .padding(8).frame(height: 112)
            .background(Theme.field, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Theme.hairline))
            HStack(spacing: 16) {
                Picker(L("看哪个连接"), selection: $session.connection) {
                    Text(L("全部连接")).tag(UUID?.none)
                    ForEach(model.profiles) { Text($0.name).tag(Optional($0.id)) }
                }.frame(maxWidth: 300)
                Toggle(L("附上最近的日志"), isOn: $session.includeLog).toggleStyle(.checkbox)
                Spacer(minLength: 0)
            }
            DisclosureGroup(isExpanded: $showingSummary) {
                ScrollView {
                    Text(summary ?? L("正在整理…")).font(.caption.monospaced()).foregroundStyle(Theme.ink).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                }
                .frame(height: 170)
                .background(Theme.field, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .padding(.top, 6)
            } label: {
                Text(L("看看会发给 \(settings.aiProvider.title) 的状态摘要")).font(.callout)
            }
            Label(L("会发送：你写的这段话，以及连接的名称、地址、文件夹、数量、出问题的文件路径和错误信息；勾选时还有日志的最后一段。不会发送文件内容、密码和密钥。"),
                  systemImage: "lock.shield").font(.caption).foregroundStyle(Theme.mutedInk).fixedSize(horizontal: false, vertical: true)
        }.card()
    }

    // MARK: Rounds

    @ViewBuilder private var conversation: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(L("你的描述")).font(.caption).foregroundStyle(Theme.mutedInk)
            Text(session.description).font(.callout).foregroundStyle(Theme.ink).lineLimit(4).textSelection(.enabled)
        }.inset()
        ForEach(Array(session.rounds.enumerated()), id: \.element.id) { index, round in
            if index < session.rounds.count - 1 { earlier(index, round) } else { latest(index, round).id("latest") }
        }
    }

    private func earlier(_ index: Int, _ round: TroubleshootSession.Round) -> some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 6) {
                Text(round.plan.diagnosis).font(.callout).foregroundStyle(Theme.ink).wrappingDescription()
                if !round.note.isEmpty {
                    Text(L("你补充的：\(round.note)")).font(.callout).foregroundStyle(Theme.mutedInk).wrappingDescription()
                }
            }.padding(.top, 6)
        } label: {
            Text(L("第 \(index + 1) 轮的判断")).font(.callout).foregroundStyle(Theme.mutedInk)
        }.padding(.horizontal, 4)
    }

    @ViewBuilder private func latest(_ index: Int, _ round: TroubleshootSession.Round) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 8) {
                Image(systemName: "sparkles").foregroundStyle(Theme.accent)
                Text(L("\(round.provider.title) 的判断")).font(.headline).foregroundStyle(Theme.ink)
                Chip(text: confidence(round.plan.confidence), color: round.plan.confidence == .low ? Theme.attention : Theme.accent)
                Spacer(minLength: 0)
                if session.rounds.count > 1 { Text(L("第 \(index + 1) 轮")).font(.caption).foregroundStyle(Theme.mutedInk) }
            }
            Text(round.plan.diagnosis).font(.body).foregroundStyle(Theme.ink).wrappingDescription()
            if !round.plan.questions.isEmpty {
                Text(L("它还想知道（可以在最下面回答）：")).font(.callout.weight(.medium)).foregroundStyle(Theme.ink).padding(.top, 2)
                ForEach(round.plan.questions, id: \.self) { question in
                    Label(question, systemImage: "questionmark.circle").font(.callout).foregroundStyle(Theme.ink).wrappingDescription()
                }
            }
            Text(L("AI 可能判断错。下面每一步都只在你点了以后才执行，命令的风险由 Harborleaf 自己判断。"))
                .font(.caption).foregroundStyle(Theme.mutedInk).fixedSize(horizontal: false, vertical: true)
        }.card()
        if round.plan.options.isEmpty {
            Notice(L("这次没有给出可以执行的办法。可以在下面补充说明后再问一次，或者查看帮助。"), symbol: "info.circle", color: .secondary) {
                Button(L("查看帮助")) { model.showTroubleshooting() }
            }
        }
        ForEach(Array(round.plan.options.enumerated()), id: \.element.id) { number, option in
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(L("办法 \(number + 1)")).font(.caption.weight(.semibold)).foregroundStyle(Theme.mutedInk)
                    Text(option.title).font(.headline).foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 8)
                    Chip(text: effect(option.effect), color: option.effect == .none ? Theme.accent : Theme.attention)
                    if option.effect != .none {
                        Chip(text: option.reversible ? L("可以恢复原状") : L("做了就改不回来"), color: option.reversible ? .secondary : Theme.attention)
                    }
                }
                if !option.summary.isEmpty {
                    Text(option.summary).font(.callout).foregroundStyle(Theme.mutedInk).wrappingDescription()
                }
                ForEach(Array(option.steps.enumerated()), id: \.element.id) { position, step in
                    row(step, number: position + 1, key: session.key(index, step), assessment: round.assessments[step.id])
                }
            }.card()
        }
    }

    private func confidence(_ value: TroubleshootPlan.Confidence) -> String {
        switch value {
        case .high: return L("比较确定")
        case .medium: return L("有些把握")
        case .low: return L("不太确定")
        }
    }

    private func effect(_ value: TroubleshootPlan.Effect) -> String {
        switch value {
        case .none: return L("只查看，不改动")
        case .thisMac: return L("会改动这台 Mac")
        case .server: return L("会改动服务器")
        case .both: return L("会改动这台 Mac 和服务器")
        }
    }

    // MARK: Steps

    private func row(_ step: TroubleshootPlan.Step, number: Int, key: String, assessment: CommandAssessment?) -> some View {
        let state = session.states[key]
        return HStack(alignment: .top, spacing: 10) {
            Text("\(number)").font(.caption.weight(.semibold).monospacedDigit()).foregroundStyle(Theme.mutedInk)
                .frame(width: 20, height: 20).background(Color.primary.opacity(0.07), in: Circle()).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 7) {
                Text(step.title).font(.callout.weight(.medium)).foregroundStyle(Theme.ink).wrappingDescription()
                if !step.detail.isEmpty {
                    Text(step.detail).font(.callout).foregroundStyle(Theme.mutedInk).wrappingDescription()
                }
                switch step.kind {
                case .builtin(let action, let connection, let operation):
                    builtin(action, connection: connection, operation: operation, key: key, state: state)
                case .command(let command):
                    self.command(command, key: key, state: state, assessment: assessment ?? CommandAssessment(level: .changes, reasons: [.unchecked]))
                case .manual:
                    HStack(spacing: 10) {
                        Chip(text: L("需要你自己做"))
                        if state == nil { Button(L("我已经做了")) { session.mark(key, .done, model: model) }.controlSize(.small) }
                    }
                }
                outcome(state)
            }
        }.inset(padding: 11)
    }

    @ViewBuilder private func outcome(_ state: TroubleshootSession.StepState?) -> some View {
        switch state {
        case .running:
            HStack(spacing: 7) { ProgressView().controlSize(.small); Text(L("正在执行…")).font(.caption).foregroundStyle(Theme.mutedInk) }
        case .done:
            Label(L("已完成"), systemImage: "checkmark.circle.fill").font(.caption).foregroundStyle(Theme.success)
        case .opened:
            Label(L("已打开"), systemImage: "checkmark.circle").font(.caption).foregroundStyle(Theme.success)
        case .failed(let message):
            Label(message, systemImage: "xmark.octagon").font(.caption).foregroundStyle(Theme.attention).wrappingDescription()
        case .ran, nil: EmptyView()
        }
    }

    @ViewBuilder private func builtin(_ action: TroubleshootPlan.Action, connection: UUID?, operation: String?, key: String,
                                      state: TroubleshootSession.StepState?) -> some View {
        let profile = model.profiles.first { $0.id == connection }
        let name = profile.map { L("（“\($0.name)”）") } ?? ""
        Label(L("Harborleaf 会做的是：\(action.title)\(name)。\(action.consequence)"), systemImage: "checkmark.shield")
            .font(.caption).foregroundStyle(Theme.mutedInk).fixedSize(horizontal: false, vertical: true)
        Button(action.title + (opens(action) ? "…" : "")) { perform(action, profile: profile, operation: operation, key: key) }
            .controlSize(.small).disabled(state == .running || (action != .openGuide && profile == nil))
    }

    private func opens(_ action: TroubleshootPlan.Action) -> Bool {
        [.openConflicts, .reviewFolderRemainder, .showLog].contains(action)
    }

    private func perform(_ action: TroubleshootPlan.Action, profile: ConnectionProfile?, operation: String?, key: String) {
        switch action {
        case .openGuide:
            model.showTroubleshooting()
            session.mark(key, .opened, action: action, model: model)
        case .openConflicts:
            guard let profile else { return }
            panel = .conflicts(profile)
            session.mark(key, .opened, action: action, model: model)
        case .showLog:
            guard let profile else { return }
            panel = .log(profile)
            session.mark(key, .opened, action: action, model: model)
        case .reviewFolderRemainder:
            guard let profile else { return }
            guard let item = model.snapshots[profile.id]?.transferItems.first(where: { $0.id == operation }),
                  item.state == "conflict", ConflictApproval.isFolderDeletion(item) else {
                session.mark(key, .failed(L("这一项已经不在等你处理的列表里了。")), model: model)
                return
            }
            panel = .remainder(profile, item)
            session.mark(key, .opened, action: action, model: model)
        case .refresh, .retry, .pause, .resume, .connect, .disconnect:
            guard let profile else { return }
            session.runAction(action, connection: profile.id, key: key, model: model)
        }
    }

    @ViewBuilder private func command(_ command: String, key: String, state: TroubleshootSession.StepState?,
                                      assessment: CommandAssessment) -> some View {
        Text(command).font(.callout.monospaced()).foregroundStyle(Theme.ink).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
            .padding(9).background(Theme.field, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.hairline))
        ForEach(Array(assessment.reasons.enumerated()), id: \.offset) { _, reason in
            Label(reason.text, systemImage: assessment.level == .refused ? "hand.raised" : "exclamationmark.circle")
                .font(.caption).foregroundStyle(Theme.attention).fixedSize(horizontal: false, vertical: true)
        }
        if assessment.level == .refused {
            Text(L("Harborleaf 不会运行这条命令。想清楚后果以后，可以复制到“终端”里自己运行。"))
                .font(.caption).foregroundStyle(Theme.mutedInk).fixedSize(horizontal: false, vertical: true)
        }
        HStack(spacing: 8) {
            switch assessment.level {
            case .readOnly:
                Chip(text: L("只读取信息"), color: Theme.accent)
                Button(L("批准并运行")) { session.runCommand(command, key: key, model: model) }.disabled(state == .running)
            case .changes:
                Chip(text: L("可能会改动内容"), color: Theme.attention)
                Button(L("仍要运行…")) { pending = Pending(key: key, command: command, reasons: assessment.reasons.map(\.text)) }
                    .disabled(state == .running)
            case .refused:
                Chip(text: L("不运行"), color: .red)
            }
            Button(copied == key ? L("已复制") : L("复制命令")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
                copied = key
            }
            Spacer(minLength: 0)
        }.controlSize(.small)
        if case .ran(let result) = state {
            Label(status(result), systemImage: result.status == 0 ? "checkmark.circle.fill" : "exclamationmark.circle")
                .font(.caption).foregroundStyle(result.status == 0 ? Theme.success : Theme.attention)
            if !result.output.isEmpty {
                ScrollView {
                    Text(result.output).font(.caption.monospaced()).foregroundStyle(Theme.ink).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(9)
                }
                .frame(maxHeight: 150)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.hairline))
            }
            Toggle(L("继续分析时，把这段输出发给 AI（看起来像密码和密钥的内容会先去掉）"),
                   isOn: Binding(get: { session.shared.contains(key) },
                                 set: { if $0 { session.shared.insert(key) } else { session.shared.remove(key) } }))
                .toggleStyle(.checkbox).font(.caption)
        }
    }

    private func status(_ result: CommandResult) -> String {
        let seconds = String(format: "%.1f", result.seconds)
        guard let status = result.status else { return L("运行了 \(seconds) 秒还没结束，已停止。") }
        let cut = result.truncated ? L("输出太长，只留下了开头。") : ""
        if status == 0 { return L("运行完了，用了 \(seconds) 秒。") + cut }
        return L("运行结束，但命令报告了错误（退出码 \(status)）。") + cut
    }

    // MARK: Footer

    @ViewBuilder private var footer: some View {
        if session.rounds.isEmpty {
            HStack(spacing: 10) {
                if session.asking { progress } else {
                    Text(L("通常要等一两分钟。")).font(.caption).foregroundStyle(Theme.mutedInk)
                }
                Spacer(minLength: 8)
                if session.asking { Button(L("取消")) { session.cancel() } }
                Button(L("开始分析")) { session.ask(model) }.buttonStyle(.borderedProminent)
                    .disabled(session.asking || !settings.aiAdvice || session.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                TextField(L("补充说明，或者回答上面的问题（可以不填）"), text: $session.followUp, axis: .vertical)
                    .lineLimit(1...3).textFieldStyle(.roundedBorder).disabled(session.asking || !session.canAskAgain)
                HStack(spacing: 10) {
                    if session.asking { progress } else {
                        Text(session.canAskAgain
                             ? L("继续分析会发送：最新的状态摘要、你做过哪些步骤和结果，以及你勾选的命令输出。")
                             : L("已经分析了 \(TroubleshootSession.roundLimit) 轮。请重新开始，或者查看帮助。"))
                            .font(.caption).foregroundStyle(Theme.mutedInk).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 8)
                    if session.asking { Button(L("取消")) { session.cancel() } }
                    Button(L("重新开始")) { session.reset(); summary = nil }.disabled(session.asking)
                    Button(L("带着结果继续分析")) { session.ask(model) }.buttonStyle(.borderedProminent)
                        .disabled(session.asking || !settings.aiAdvice || !session.canAskAgain)
                }
            }
        }
    }

    private var progress: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(L("正在请 \(settings.aiProvider.title) 分析，通常要等一两分钟…")).font(.caption).foregroundStyle(Theme.mutedInk)
        }
    }
}

