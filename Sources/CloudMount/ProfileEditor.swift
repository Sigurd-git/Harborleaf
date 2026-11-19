import AppKit
import CloudMountCore
import SwiftUI

struct ProfileEditor: View {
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

    init(model: AppModel, draft: ProfileDraft) {
        self.model = model
        self.draft = draft
        _profile = State(initialValue: draft.profile)
        _secret = State(initialValue: draft.secret)
        _openSSHOptions = State(initialValue: draft.profile.openSSH ?? OpenSSHOptions())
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
            HStack(spacing: 12) {
                Image(systemName: "externaldrive.badge.icloud")
                    .font(.system(size: 28)).foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 4) {
                    Text(draft.original == nil ? "新建连接" : "编辑连接").font(.title2.bold())
                    Text(profile.usesOpenSSH ? "认证与主机信任由本机 OpenSSH 配置管理" : "凭据保存在 macOS 钥匙串中")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }.padding(24)
            Divider()
            Form {
                Section("连接") {
                    TextField("名称", text: $profile.name, prompt: Text("例如：工作文件"))
                    Picker("协议", selection: $profile.kind) {
                        ForEach(RemoteProtocol.allCases, id: \.self) { Text($0.title).tag($0) }
                    }.disabled(draft.identityLocked || disabled)
                    if profile.kind == .sftp {
                        Picker("SSH 模式", selection: usesOpenSSH) {
                            Text("本机 OpenSSH").tag(true)
                            Text("内置 SSH").tag(false)
                        }.disabled(draft.identityLocked || disabled)
                    }
                    if profile.usesOpenSSH {
                        TextField("SSH 别名 / 主机", text: openSSHField(\.host), prompt: Text("bluehive_compute3 或 server.example"))
                            .disabled(draft.identityLocked || disabled)
                        pathField("SSH config", path: openSSHField(\.configFile), prompt: "可选，留空使用 ~/.ssh/config")
                        TextField("ControlPath", text: openSSHField(\.controlPath), prompt: Text("可选，留空遵循 SSH config"))
                            .disabled(draft.identityLocked || disabled)
                    } else {
                        TextField("服务器地址", text: $profile.endpoint, prompt: Text(profile.kind.placeholder))
                            .disabled(draft.identityLocked || disabled)
                    }
                    TextField("远端目录（服务器内）", text: $profile.remotePath, prompt: Text(profile.kind == .sftp ? "留空使用登录账户主目录" : "留空使用服务器根目录"))
                        .disabled(draft.identityLocked || disabled)
                    if draft.identityLocked {
                        Label("此连接已有缓存，远端身份已锁定。更换协议、SSH 模式、地址、目录、账户、主机信任或 OpenSSH 参数请新建连接，原缓存会保留。", systemImage: "lock.shield")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if profile.usesOpenSSH {
                    Section("本机 SSH 认证与信任") {
                        Text("使用本机 SSH 配置中的账户、密钥、证书、跳板机和主机信任。先在终端用同一别名成功连接，并解锁所需密钥；后台挂载不弹出密码提示。")
                        Text("两个可选路径留空即可遵循现有配置。有可用的 SSH master 时复用原连接，推出磁盘后原连接与隧道继续保留。应用不复制密钥、不改写 SSH config。")
                    }.font(.caption).foregroundStyle(.secondary)
                } else {
                    Section("认证") {
                        TextField("用户名", text: $profile.username, prompt: Text("请输入账户"))
                            .disabled(draft.identityLocked || disabled)
                        SecureField("密码", text: $secret.password, prompt: Text("请输入密码"))
                        if profile.kind == .ftp {
                            Toggle("使用 FTPS（显式 TLS）", isOn: $profile.ftpTLS).disabled(draft.identityLocked || disabled)
                        }
                        if profile.kind == .sftp {
                            pathField("SSH 私钥", path: $profile.privateKeyPath, prompt: "可选，例如 ~/.ssh/id_ed25519")
                            SecureField("私钥口令", text: $secret.keyPassphrase, prompt: Text("可选"))
                        }
                    }
                }
                if profile.kind == .sftp && !profile.usesOpenSSH {
                    Section("SFTP 主机信任") {
                        pathField("known_hosts", path: $profile.knownHostsPath, prompt: "选择已有可信主机文件，或验证主机")
                        HStack {
                            Label(profile.hostKeys.isEmpty ? (profile.knownHostsPath.isEmpty ? "尚未确认主机身份" : "使用已有 known_hosts") : "已固定主机密钥",
                                  systemImage: profile.hostKeys.isEmpty && profile.knownHostsPath.isEmpty ? "shield.lefthalf.filled" : "checkmark.shield")
                                .foregroundStyle(profile.hostKeys.isEmpty && profile.knownHostsPath.isEmpty ? Color.secondary : Theme.accent)
                            Spacer()
                            if scanning { ProgressView().controlSize(.small) }
                            Button(scanning ? "正在验证…" : "验证主机", action: verifyHost)
                                .disabled(draft.identityLocked || disabled)
                        }
                        if !profile.hostKeys.isEmpty {
                            Text(profile.hostKeys).font(.caption.monospaced()).lineLimit(3).textSelection(.enabled)
                        }
                        Text("扫描会展示 SHA256 指纹。请通过服务器管理员或其他可信渠道核对后，再选择“信任此主机”。")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Section("本地挂载") {
                    TextField("挂载名称", text: mountName, prompt: Text("留空跟随连接名称"))
                    HStack {
                        TextField("本地挂载目录", text: localMountPath, prompt: Text("留空使用 ~/CloudMount/挂载名称"))
                        Button("选择挂载目录") {
                            let panel = NSOpenPanel()
                            panel.canChooseDirectories = true; panel.canChooseFiles = false
                            panel.canCreateDirectories = true; panel.allowsMultipleSelection = false
                            panel.prompt = "选择挂载目录"
                            panel.message = "请选择专用空目录。这里是本机目录，不是服务器上的远端目录。"
                            if panel.runModal() == .OK, let url = panel.url { localMountPath.wrappedValue = url.path }
                        }.disabled(disabled)
                        if !(profile.localMountPath ?? "").isEmpty {
                            Button("恢复默认") { profile.localMountPath = "" }.disabled(disabled)
                        }
                    }
                    Text("本地位置：\(model.paths.mount(profile).path)")
                        .font(.caption.monospaced()).textSelection(.enabled)
                    Text("挂载名称用于卷名和默认目录名，可独立于连接名称设置。自定义目录须为空，或仅最后一级尚不存在且父目录已存在；不允许符号链接。更改现有连接前须正常推出，修改在下次挂载时生效，原缓存和待同步任务保留。")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if (profile.engineVersion ?? 1) < 2 {
                        Text("旧引擎使用所选本地目录名；卷的导出名称在迁移到离线引擎后使用挂载名称。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("挂载与性能") {
                    Toggle("只读挂载", isOn: $profile.readOnly)
                        .disabled(draft.identityLocked || disabled)
                    if draft.identityLocked {
                        Text("已有缓存的连接不能切换只读/读写；如需切换，请新建连接。").font(.caption).foregroundStyle(.secondary)
                    }
                    Toggle("启动时自动连接", isOn: $profile.autoConnect)
                    Picker("性能模式", selection: $profile.performance) {
                        ForEach(PerformanceMode.allCases, id: \.self) { Text($0.title).tag($0) }
                    }
                    Text("\((profile.engineVersion ?? 1) >= 2 ? profile.performance.offlineTransferDescription : "\(profile.performance.transfers) 路并发传输") · \(profile.performance.readStreams) 路读取 · \(profile.performance.bufferMiB) MiB 缓冲。均衡适用于 WebDAV 和 SFTP 的日常小文件访问。")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Stepper("缓存上限：\(profile.cacheGiB) GiB", value: $profile.cacheGiB, in: 1...1024)
                    Stepper("目录缓存：\(profile.directoryCacheSeconds) 秒", value: $profile.directoryCacheSeconds, in: 1...3600)
                    Text("目录缓存减少小文件目录的重复请求；并发传输可提高批量写回效率。缓存上限不会丢弃未上传文件。")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .formStyle(.grouped)
            .disabled(saving || testing || model.quitting)
            Divider()
            if let testResult {
                Label(testResult, systemImage: testSucceeded ? "checkmark.circle" : "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(testSucceeded ? Theme.accent : Color.orange)
                    .wrappingDescription().padding(.horizontal, 20).padding(.top, 12)
            }
            HStack {
                if saving { ProgressView().controlSize(.small); Text("正在保存…").foregroundStyle(.secondary) }
                if testing { ProgressView().controlSize(.small) }
                Button("测试连接", action: testConnection).disabled(disabled)
                Spacer()
                Button("取消") { scanTask?.cancel(); testTask?.cancel(); model.editor = nil }
                    .keyboardShortcut(.cancelAction).disabled(saving)
                Button("保存连接") {
                    saving = true
                    Task {
                        _ = await model.save(profile, secret: secret, original: draft.original)
                        saving = false
                    }
                }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(disabled)
            }.padding(20)
        }
        .frame(width: 640, height: 760)
        .tint(Theme.accent)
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
            Alert(title: Text(notice.title), message: Text(notice.message), dismissButton: .default(Text("知道了")))
        }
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
                testResult = "连接成功，可以读取远端目录。"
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
            Button("选择…") {
                let panel = NSOpenPanel()
                panel.canChooseDirectories = false
                panel.canChooseFiles = true
                panel.allowsMultipleSelection = false
                panel.showsHiddenFiles = true
                panel.prompt = "选择"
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
                if !Task.isCancelled { model.showError("无法验证主机", error) }
            }
        }
    }
}

private struct HostTrustConfirmation: View {
    let verification: HostVerification
    let trust: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Label("核对主机指纹", systemImage: "checkmark.shield").font(.title2.bold()).foregroundStyle(Theme.accent)
            Text(verification.endpoint).font(.headline).textSelection(.enabled)
            Text("扫描已完成。请通过可信渠道核对以下 SHA256 指纹，再授权固定这些主机密钥。")
                .foregroundStyle(.secondary)
            Text(verification.fingerprints).font(.system(.body, design: .monospaced))
                .textSelection(.enabled).padding(16).frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 12))
            HStack {
                Button("取消", action: cancel).keyboardShortcut(.cancelAction)
                Spacer()
                Button("信任此主机", action: trust).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }.padding(28).frame(width: 580).tint(Theme.accent)
    }
}
