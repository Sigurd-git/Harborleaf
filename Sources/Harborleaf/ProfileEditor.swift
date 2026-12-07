import AppKit
import HarborleafCore
import SwiftUI

struct ProfileEditor: View {
    @Environment(\.harborleafLocalizer) private var L
    @ObservedObject var model: AppModel
    let draft: ProfileDraft
    @State private var profile: ConnectionProfile
    @State private var secret: ConnectionSecret
    @State private var openSSHOptions: OpenSSHOptions
    @State private var verification: HostVerification?
    @State private var scanning = false
    @State private var scanTask: Task<Void, Never>?
    @State private var saving = false
    @State private var testing = false
    @State private var testTask: Task<Void, Never>?
    @State private var testResult: String?
    @State private var testSucceeded = false
    /// Settings most people never change stay hidden until asked for.
    @State private var showingAdvanced = false

    init(model: AppModel, draft: ProfileDraft) {
        self.model = model
        self.draft = draft
        _profile = State(initialValue: draft.profile)
        _secret = State(initialValue: draft.secret)
        _openSSHOptions = State(initialValue: draft.profile.openSSH ?? OpenSSHOptions())
        // An existing connection that already uses one of them opens with them in view.
        let saved = draft.profile
        let customized = !saved.privateKeyPath.isEmpty || !saved.knownHostsPath.isEmpty || !(saved.mountName ?? "").isEmpty ||
            !(saved.localMountPath ?? "").isEmpty || saved.readOnly ||
            !(saved.openSSH?.configFile ?? "").isEmpty || !(saved.openSSH?.controlPath ?? "").isEmpty
        _showingAdvanced = State(initialValue: draft.original != nil && customized)
    }

    private var trustIdentity: [String] {
        [profile.kind.rawValue, profile.endpoint, profile.username, profile.remotePath, profile.privateKeyPath]
    }
    private var disabled: Bool { saving || scanning || testing || model.quitting }

    private var mountName: Binding<String> {
        Binding(get: { profile.mountName ?? "" }, set: { profile.mountName = $0 })
    }
    private var localMountPath: Binding<String> {
        Binding(get: { profile.localMountPath ?? "" }, set: { profile.localMountPath = $0 })
    }

    private var usesOpenSSH: Binding<Bool> {
        Binding(get: { profile.usesOpenSSH }, set: { enabled in
            guard !draft.identityLocked, !disabled else { return }
            if let options = profile.openSSH { openSSHOptions = options }
            profile.openSSH = enabled ? openSSHOptions : nil
            verification = nil
            scanTask?.cancel()
        })
    }

    private func openSSHField(_ keyPath: WritableKeyPath<OpenSSHOptions, String>) -> Binding<String> {
        Binding(get: { (profile.openSSH ?? openSSHOptions)[keyPath: keyPath] }, set: { value in
            guard profile.usesOpenSSH, !draft.identityLocked, !disabled else { return }
            openSSHOptions[keyPath: keyPath] = value
            profile.openSSH = openSSHOptions
        })
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 5) {
                Text(draft.original == nil ? L("新建连接") : L("编辑连接"))
                    .font(Theme.display(27)).foregroundStyle(Theme.ink).accessibilityAddTraits(.isHeader)
                Label(profile.usesOpenSSH ? L("账号和密钥沿用这台 Mac 已有的 SSH 设置") : L("密码保存在 macOS 钥匙串里，只有这台 Mac 能读取"),
                      systemImage: "lock.fill")
                    .font(.callout).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 24).padding(.vertical, 17)
            Rectangle().fill(Theme.hairline).frame(height: 1)
            Form {
                Section(L("连接到哪里")) {
                    editorField(L("名称")) {
                        TextField(L("名称"), text: $profile.name, prompt: Text(L("自己起一个，例如：实验室文件")))
                    }
                    editorField(L("服务器类型")) {
                        Picker(L("服务器类型"), selection: $profile.kind) {
                            ForEach(RemoteProtocol.allCases, id: \.self) { Text($0.title).tag($0) }
                        }.pickerStyle(.segmented).disabled(draft.identityLocked || disabled)
                    }
                    if profile.kind == .sftp {
                        editorField(L("登录方式")) {
                            Picker(L("登录方式"), selection: usesOpenSSH) {
                                Text(L("这台 Mac 已有的 SSH 设置")).tag(true)
                                Text(L("用户名和密码（或密钥文件）")).tag(false)
                            }.disabled(draft.identityLocked || disabled)
                        }
                    }
                    if profile.usesOpenSSH {
                        editorField(L("SSH 别名或主机")) {
                            TextField(L("SSH 别名或主机"), text: openSSHField(\.host), prompt: Text(L("和你在终端里 ssh 后面输入的一样")))
                                .disabled(draft.identityLocked || disabled)
                        }
                    } else {
                        editorField(L("服务器地址")) {
                            TextField(L("服务器地址"), text: $profile.endpoint, prompt: Text(profile.kind.placeholder))
                                .disabled(draft.identityLocked || disabled)
                        }
                    }
                    editorField(L("服务器上的文件夹")) {
                        TextField(L("服务器上的文件夹"), text: $profile.remotePath, prompt: Text(profile.kind == .sftp ? L("可以不填：不填就是登录后看到的文件夹") : L("可以不填：不填就是服务器的最外层")))
                            .disabled(draft.identityLocked || disabled)
                    }
                    Text(profile.usesOpenSSH
                         ? L("先在“终端”里用同一个别名连成功一次。Harborleaf 在后台连接时不会弹出密码框。")
                         : L("不知道该填什么？把这个窗口给发你账号的人看，请对方帮你填。填完可以点左下角的“测试连接”。"))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if draft.identityLocked {
                        Label(L("这个连接已经下载过文件，所以服务器地址、类型、文件夹、账号和登录方式不能再改。需要改时请新建一个连接，原来的连接和已下载的文件都会保留。"), systemImage: "lock.shield")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if !profile.usesOpenSSH {
                    Section(L("账号")) {
                        TextField(L("用户名"), text: $profile.username, prompt: Text(L("登录服务器用的账号")))
                            .disabled(draft.identityLocked || disabled)
                        SecureField(L("密码"), text: $secret.password, prompt: Text(profile.kind == .sftp ? L("用密钥文件登录时可以不填") : L("登录服务器用的密码")))
                        if profile.kind == .ftp {
                            Toggle(L("加密传输（FTPS）"), isOn: $profile.ftpTLS).disabled(draft.identityLocked || disabled)
                        }
                    }
                }
                if profile.kind == .sftp && !profile.usesOpenSSH {
                    Section(L("确认服务器身份")) {
                        HStack {
                            Label(profile.hostKeys.isEmpty ? (profile.knownHostsPath.isEmpty ? L("还没有确认") : L("使用已有的 known_hosts 文件")) : L("已确认并记住这台服务器"),
                                  systemImage: profile.hostKeys.isEmpty && profile.knownHostsPath.isEmpty ? "shield.lefthalf.filled" : "checkmark.shield")
                                .foregroundStyle(profile.hostKeys.isEmpty && profile.knownHostsPath.isEmpty ? Color.secondary : Theme.accent)
                            Spacer()
                            if scanning { ProgressView().controlSize(.small) }
                            Button(scanning ? L("正在读取…") : L("确认服务器身份…"), action: verifyHost)
                                .disabled(draft.identityLocked || disabled)
                        }
                        if !profile.hostKeys.isEmpty {
                            Text(profile.hostKeys).font(.caption.monospaced()).lineLimit(3).textSelection(.enabled)
                        }
                        Text(L("第一次连接前需要做一次，防止连到冒充的服务器。Harborleaf 会显示一串“指纹”，请和服务器管理员给你的对一下，一样再点“信任”。"))
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Section {
                    Toggle(L("打开 Harborleaf 时自动连接"), isOn: $profile.autoConnect)
                    Toggle(L("显示高级选项"), isOn: $showingAdvanced)
                } footer: {
                    if !showingAdvanced {
                        Text(L("高级选项一般不用改：在 Finder 里显示的名称和位置、只读、速度、占用空间上限，以及 SSH 的密钥和配置文件。"))
                            .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                if showingAdvanced {
                    if profile.usesOpenSSH {
                        Section(L("高级：SSH 设置")) {
                            pathField(L("SSH config 文件"), path: openSSHField(\.configFile), prompt: L("可以不填：不填就用 ~/.ssh/config"))
                            TextField("ControlPath", text: openSSHField(\.controlPath), prompt: Text(L("可以不填：不填就按 SSH config 里写的")))
                                .disabled(draft.identityLocked || disabled)
                            Text(L("账号、密钥、证书、跳板机和服务器身份都沿用这台 Mac 的 SSH 设置。已有 SSH 主连接时会复用它，断开 Harborleaf 后原来的连接和隧道不受影响。Harborleaf 不复制密钥，也不改写 SSH config。"))
                                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        }
                    } else if profile.kind == .sftp {
                        Section(L("高级：密钥登录")) {
                            pathField(L("SSH 私钥文件"), path: $profile.privateKeyPath, prompt: L("例如 ~/.ssh/id_ed25519"))
                            SecureField(L("私钥的口令"), text: $secret.keyPassphrase, prompt: Text(L("私钥没有设口令就不填")))
                            pathField(L("known_hosts 文件"), path: $profile.knownHostsPath, prompt: L("已有可信主机文件时可以选它，代替上面的“确认服务器身份”"))
                        }
                    }
                    Section(L("高级：在这台 Mac 上")) {
                        TextField(L("Finder 中的名称"), text: mountName, prompt: Text(L("可以不填：不填就用连接的名称")))
                        HStack {
                            TextField(L("Finder 中的位置"), text: localMountPath, prompt: Text(L("可以不填：不填就放在 ~/Harborleaf 里")))
                            Button(L("选择文件夹…")) {
                                let panel = NSOpenPanel()
                                panel.canChooseDirectories = true; panel.canChooseFiles = false
                                panel.canCreateDirectories = true; panel.allowsMultipleSelection = false
                                panel.prompt = L("选择")
                                panel.message = L("请选一个专门给它用的空文件夹。这是这台 Mac 上的位置，不是服务器上的文件夹。")
                                if panel.runModal() == .OK, let url = panel.url { localMountPath.wrappedValue = url.path }
                            }.disabled(disabled)
                            if !(profile.localMountPath ?? "").isEmpty {
                                Button(L("恢复默认")) { profile.localMountPath = "" }.disabled(disabled)
                            }
                        }
                        Text(L("现在的位置：\(model.paths.mount(profile).path)"))
                            .font(.caption.monospaced()).textSelection(.enabled)
                        Text(L("自己选的文件夹必须是空的，或者还不存在但上一级已经存在；不能是替身（符号链接）。修改已有连接前要先断开连接，下次连接时生效；已下载的文件和没上传的修改都会保留。"))
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        if (profile.engineVersion ?? 1) < 2 {
                            Text(L("这个连接还在用旧的连接方式，暂时用所选文件夹的名字；升级后会改用上面的名称。"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Section(L("高级：只读、速度和空间")) {
                        Toggle(L("只读（不允许在这台 Mac 上修改服务器的文件）"), isOn: $profile.readOnly)
                            .disabled(draft.identityLocked || disabled)
                        if draft.identityLocked {
                            Text(L("已经下载过文件的连接不能再切换只读。需要切换时请新建一个连接。")).font(.caption).foregroundStyle(.secondary)
                        }
                        Picker(L("速度"), selection: $profile.performance) {
                            ForEach(PerformanceMode.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                        Text(L("一般选“均衡”。\((profile.engineVersion ?? 1) >= 2 ? profile.performance.offlineTransferDescription : L("\(profile.performance.transfers) 路并发传输")) · \(profile.performance.readStreams) 路读取 · \(profile.performance.bufferMiB) MiB 缓冲。"))
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        Stepper(L("最多占用这台 Mac：\(profile.cacheGiB) GiB"), value: $profile.cacheGiB, in: 1...1024)
                        Stepper(L("文件列表每 \(profile.directoryCacheSeconds) 秒更新一次"), value: $profile.directoryCacheSeconds, in: 1...3600)
                        Text(L("超过空间上限时，Harborleaf 会自动清掉可以重新下载的内容；还没上传的修改永远不会被清掉。更新间隔越长，打开大文件夹越快，但别人的改动出现得越晚。"))
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .disabled(saving || testing || model.quitting)
            Rectangle().fill(Theme.hairline).frame(height: 1)
            if let testResult {
                Notice(testResult, symbol: testSucceeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
                       color: testSucceeded ? Theme.success : Theme.attention)
                    .padding(.horizontal, 20).padding(.top, 12)
            }
            HStack {
                if saving { ProgressView().controlSize(.small); Text(L("正在保存…")).foregroundStyle(.secondary) }
                if testing { ProgressView().controlSize(.small) }
                Button(L("测试连接"), action: testConnection).disabled(disabled)
                Spacer()
                Button(L("取消")) { scanTask?.cancel(); testTask?.cancel(); model.editor = nil }
                    .keyboardShortcut(.cancelAction).disabled(saving)
                Button(L("保存连接")) {
                    saving = true
                    Task {
                        _ = await model.save(profile, secret: secret, original: draft.original)
                        saving = false
                    }
                }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(disabled)
            }.padding(.horizontal, 24).padding(.vertical, 15).background(Theme.surface)
        }
        .frame(width: 600).frame(minHeight: 480, idealHeight: 660, maxHeight: 760)
        .background(Theme.canvas)
        .tint(Theme.controlAccent)
        .onChange(of: profile.kind) { _, kind in
            guard !draft.identityLocked else { return }
            if kind != .sftp {
                if let options = profile.openSSH { openSSHOptions = options }
                profile.openSSH = nil
            } else if draft.original == nil {
                profile.openSSH = openSSHOptions
            }
        }
        .onChange(of: trustIdentity) { _, _ in
            profile.hostKeys = ""
            verification = nil
            scanTask?.cancel()
        }
        .onChange(of: profile.knownHostsPath) { _, path in
            if !path.isEmpty { profile.hostKeys = ""; verification = nil }
        }
        .onChange(of: profile) { _, _ in testResult = nil }
        .onChange(of: secret.password) { _, _ in testResult = nil }
        .onChange(of: secret.keyPassphrase) { _, _ in testResult = nil }
        .onDisappear { scanTask?.cancel(); testTask?.cancel() }
        .sheet(item: $verification) { result in
            HostTrustConfirmation(verification: result) {
                // The captured identity must still be the one the user is inspecting.
                guard !profile.usesOpenSSH, profile.endpoint == result.endpoint, !draft.identityLocked else { return }
                profile.knownHostsPath = ""
                profile.hostKeys = result.keys
                verification = nil
            } cancel: { verification = nil }
        }
        .alert(item: $model.notice) { notice in
            Alert(title: Text(notice.title), message: Text(notice.message), dismissButton: .default(Text(L("知道了"))))
        }
    }

    private func editorField<Field: View>(_ title: String, @ViewBuilder field: () -> Field) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary).accessibilityHidden(true)
            field().labelsHidden().textFieldStyle(.roundedBorder).controlSize(.large)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func testConnection() {
        testResult = nil
        testing = true
        let candidate = profile
        let credentials = secret
        testTask = Task {
            defer { testing = false }
            do {
                try await model.testConnection(candidate, secret: credentials)
                guard !Task.isCancelled else { return }
                testSucceeded = true
                testResult = L("连接成功，可以看到服务器上的文件夹。")
            } catch {
                guard !Task.isCancelled else { return }
                testSucceeded = false
                testResult = error.localizedDescription
            }
        }
    }

    private func pathField(_ title: String, path: Binding<String>, prompt: String) -> some View {
        HStack {
            TextField(title, text: path, prompt: Text(prompt))
            Button(L("选择…")) {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = false
                panel.canChooseFiles = true
                panel.allowsMultipleSelection = false
                panel.showsHiddenFiles = true
                panel.prompt = L("选择")
                if panel.runModal() == .OK, let url = panel.url { path.wrappedValue = url.path }
            }
        }.disabled(draft.identityLocked || disabled)
    }

    private func verifyHost() {
        guard profile.kind == .sftp, !profile.usesOpenSSH, !draft.identityLocked, !disabled else { return }
        let candidate = profile
        let identity = trustIdentity
        scanning = true
        scanTask = Task {
            defer { scanning = false }
            do {
                let result = try await HostTrust.scan(candidate)
                guard !Task.isCancelled, trustIdentity == identity else { return }
                verification = result
            } catch {
                if !Task.isCancelled { model.showError(L("没能读取服务器身份"), error) }
            }
        }
    }
}

private struct HostTrustConfirmation: View {
    @Environment(\.harborleafLocalizer) private var L
    let verification: HostVerification
    let trust: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 12) {
                SymbolDisc(symbol: "checkmark.shield", size: 44)
                VStack(alignment: .leading, spacing: 3) {
                    Text(L("这是你要连的服务器吗？")).font(.title2.bold())
                    Text(verification.endpoint).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
            Text(L("下面是这台服务器的“指纹”，相当于它的身份证号。请和服务器管理员给你的指纹对一下：完全一样，再点“信任这台服务器”。对不上或拿不准时请点“取消”。"))
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text(verification.fingerprints).font(.system(.body, design: .monospaced))
                .textSelection(.enabled).inset(padding: 16)
            HStack {
                Button(L("取消"), action: cancel).keyboardShortcut(.cancelAction)
                Spacer()
                Button(L("信任这台服务器"), action: trust).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }.padding(28).frame(width: 580).tint(Theme.accent)
    }
}
