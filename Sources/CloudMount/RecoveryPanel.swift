import CloudMountCore
import SwiftUI

struct RecoveryPanel: View {
    @ObservedObject var model: AppModel
    let profile: ConnectionProfile
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingDirectory = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("\(profile.name) · 恢复选项").font(.title2.bold())
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 16) {
                    if let snapshot = model.snapshots[profile.id] {
                        overview(snapshot)
                        if let report = model.recoveryResults[profile.id] {
                            Text("已核验 \(report.verifiedFiles) 个文件（\(DisplayFormat.bytes(report.verifiedBytes))），\(report.remoteUpdatedFiles) 个文件的旧缓存已作废。")
                        }
                        if snapshot.identityBlocked { identityOptions(snapshot) }
                        if snapshot.conflicts > 0 { conflicts(snapshot) }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                if let message = model.busyLabels[profile.id] {
                    ProgressView().controlSize(.small)
                    Text(message).font(.callout)
                }
                Spacer()
                Button("排错说明") { model.showTroubleshooting() }
            }
        }.padding(24).frame(width: 670, height: 460)
        .confirmationDialog("确认连接的是原共享目录？", isPresented: $confirmingDirectory, titleVisibility: .visible) {
            Button("验证文件内容并恢复连接") { Task { await model.perform(.rebindSharedDirectory, id: profile.id) } }
            Button("取消", role: .cancel) {}
        } message: {
            Text("确认更换的只是计算节点，账号和共享目录与之前相同。CloudMount 会先安全卸载，核验目录和已缓存的内容，通过后才采用新目标并重新挂载。")
        }
        .alert(item: $model.notice) { notice in
            Alert(title: Text(notice.title), message: Text(notice.message), dismissButton: .default(Text("知道了")))
        }
    }

    private func overview(_ snapshot: MountSnapshot) -> some View {
        let complete = snapshot.cached?.values.filter { $0 }.count
        return VStack(alignment: .leading, spacing: 7) {
            if let complete { Text("\(complete) 个文件有完整缓存") }
            Text("\(snapshot.queued + snapshot.uploading) 项待同步 · \(snapshot.conflicts) 个冲突 · \(max(0, snapshot.pinTotal - snapshot.pinReady)) 项固定内容未就绪")
        }.font(.callout).foregroundStyle(.secondary)
    }

    private func identityOptions(_ snapshot: MountSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("已下载文件仍可打开，暂时无法保存到原位置。").font(.headline)
            Text("也可以在编辑器中将已打开的文档另存到本机文件夹。").font(.callout)
            HStack {
                Button("导出未同步修改到本机…") { model.chooseExport(profile.id) }
                    .disabled(!snapshot.hasLocalChanges)
                Button("原 SSH 目标已恢复，重试") { Task { await model.perform(.resume, id: profile.id) } }
            }
            if profile.usesOpenSSH {
                Button("验证原共享目录…") { confirmingDirectory = true }.disabled(snapshot.hasLocalChanges)
                if snapshot.hasLocalChanges {
                    Text("还有未同步项目或冲突。请先处理下方的冲突。旧节点无法恢复时，可导出本机修改，再为新目标建立独立连接。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }.disabled(snapshot.phase != .mounted || model.isBusy(profile.id))
    }

    private func conflicts(_ snapshot: MountSnapshot) -> some View {
        let items = snapshot.transferItems.filter { $0.state == "conflict" }
        return VStack(alignment: .leading, spacing: 10) {
            Text("等待选择的冲突").font(.headline)
            ForEach(items) { item in
                ConflictDetails(model: model, profile: profile, snapshot: snapshot, item: item)
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
            }
            if items.count < snapshot.conflicts {
                Text("显示 \(items.count) 个，共 \(snapshot.conflicts) 个冲突。").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct ConflictDetails: View {
    @ObservedObject var model: AppModel
    let profile: ConnectionProfile
    let snapshot: MountSnapshot
    let item: OfflineTransfer
    @State private var confirmingOverwrite = false
    private var isDelete: Bool { item.kind == "delete" }
    private var localChoice: String { isDelete ? "重新排入永久删除" : "用本地副本覆盖原路径" }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            versionRow("原位置", version: item.conflictOriginal, fallback: item.path)
            if let copy = item.conflictCopy {
                versionRow("本地冲突副本", version: copy, fallback: copy.path)
            }
            HStack {
                Button(item.conflictCopy == nil ? "在 Finder 中显示原位置" : "在 Finder 中显示两个位置") {
                    model.revealFiles([item.conflictOriginal?.path ?? item.path, item.conflictCopy?.path].compactMap { $0 },
                                      connectionID: profile.id)
                }.disabled(snapshot.phase != .mounted)
                Menu("处理冲突") {
                    Button("保留双方，确认已处理") { resolve("keepBoth") }
                    Button("使用远端版本，保留本地冲突副本") { resolve("keepRemote") }
                    Button(localChoice + "…", role: .destructive) { confirmingOverwrite = true }
                        .disabled(item.isDirectory || snapshot.identityBlocked || (!isDelete && item.conflictCopy?.complete == false))
                }.disabled(snapshot.phase != .mounted || profile.readOnly || model.isBusy(profile.id))
            }.controlSize(.small)
        }
        .confirmationDialog(localChoice + "？", isPresented: $confirmingOverwrite, titleVisibility: .visible) {
            Button(localChoice, role: .destructive) { resolve("keepLocal") }
            Button("取消", role: .cancel) {}
        } message: {
            Text(isDelete ? "CloudMount 会再次排队删除远端文件。成功后无法通过 CloudMount 撤销。" :
                "CloudMount 会把本地版本排入上传队列。如果服务器上的文件再次变化，仍会检查冲突。")
        }
    }

    private func versionRow(_ label: String, version: OfflineTransfer.Version?, fallback: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label + "　" + (version?.path ?? fallback)).font(.callout).textSelection(.enabled).wrappingDescription()
            if let version, !version.isDirectory {
                Text([DisplayFormat.bytes(version.size),
                      version.modifiedAt > 0 ? Date(timeIntervalSince1970: Double(version.modifiedAt)).formatted(date: .abbreviated, time: .shortened) : nil,
                      version.complete ? "本机内容完整" : "本机内容尚不完整"].compactMap { $0 }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func resolve(_ resolution: String) {
        Task { await model.resolveConflict(profile.id, operationID: item.id, resolution: resolution) }
    }
}
