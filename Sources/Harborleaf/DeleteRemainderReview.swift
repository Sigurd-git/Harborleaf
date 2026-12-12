import HarborleafCore
import SwiftUI

/// Shows what the server still holds inside a folder this Mac deleted, and
/// deletes only what the user leaves ticked. Opening it changes nothing.
struct DeleteRemainderReview: View {
    @Environment(\.harborleafLocalizer) private var L
    @ObservedObject var model: AppModel
    let profile: ConnectionProfile
    let item: OfflineTransfer
    let close: () -> Void
    @State private var remainder: DeleteRemainder?
    @State private var unticked: Set<String> = []
    @State private var loading = false
    @State private var working = false
    @State private var message: String?
    @State private var requestID = UUID()

    init(model: AppModel, profile: ConnectionProfile, item: OfflineTransfer, preview: DeleteRemainder? = nil,
         unticked: Set<String> = [], close: @escaping () -> Void) {
        self.model = model; self.profile = profile; self.item = item; self.close = close
        _remainder = State(initialValue: preview); _unticked = State(initialValue: unticked)
    }

    private var folderName: String { (item.path as NSString).lastPathComponent }
    private var plan: DeleteRemainder.Plan? { remainder?.plan(unticked: unticked) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                SymbolDisc(symbol: "folder.badge.questionmark", size: 34, color: Theme.attention)
                VStack(alignment: .leading, spacing: 5) {
                    Text(L("“\(folderName)”里还剩什么")).font(Theme.display(22)).foregroundStyle(Theme.ink)
                        .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
                    Text(explanation).font(.callout).foregroundStyle(Theme.mutedInk).fixedSize(horizontal: false, vertical: true)
                    Text(item.path).font(.caption.monospaced()).foregroundStyle(Theme.mutedInk).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }.padding(.horizontal, 22).padding(.top, 20).padding(.bottom, 14)
            Rectangle().fill(Theme.hairline).frame(height: 1)
            if let remainder, let plan, !remainder.entries.isEmpty {
                HStack(spacing: 8) {
                    Text(L("删除 \(plan.deleting) 项，保留 \(remainder.entries.count - plan.deleting) 项")).font(.callout).monospacedDigit().foregroundStyle(Theme.ink)
                    Spacer()
                    Button(L("全选")) { unticked = [] }.disabled(unticked.isEmpty)
                    Button(L("全不选")) { unticked = Set(remainder.entries.map(\.path)) }.disabled(plan.deleting == 0)
                    Button { load() } label: { Label(L("重新查看"), systemImage: "arrow.clockwise") }
                }.controlSize(.small).disabled(loading || working).padding(.horizontal, 22).padding(.vertical, 9)
                Rectangle().fill(Theme.hairline).frame(height: 1)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let remainder, let plan {
                        if !remainder.exists {
                            note("checkmark.circle", L("服务器上已经没有这个文件夹了。确认后 Harborleaf 会把这次删除记为完成。"))
                        } else if remainder.entries.isEmpty {
                            note("checkmark.circle", L("服务器上的这个文件夹现在是空的，可以直接删除。"))
                        }
                        ForEach(remainder.entries) { entry in row(entry, remainder: remainder, plan: plan) }
                        if remainder.truncated {
                            note("exclamationmark.triangle", L("这里只列出了前 \(remainder.entries.count) 项，里面还有更多。Harborleaf 不会删除没有列出来的内容：请先处理里面的子文件夹，或者在服务器上直接删除。"))
                        }
                        if let isolated = remainder.isolatedPath {
                            note("info.circle", L("上一次删除被打断，服务器上留下了一个隔离文件夹“\(isolated)”。Harborleaf 不会自动删除它；确认里面没有需要的内容后，可以在服务器上手动删除。"))
                        }
                    } else if loading {
                        HStack(spacing: 8) { ProgressView().controlSize(.small); Text(L("正在向服务器查看这个文件夹…")).font(.callout).foregroundStyle(Theme.mutedInk) }
                            .padding(.vertical, 16)
                    } else {
                        Button(L("再试一次")) { load() }.padding(.vertical, 14)
                    }
                }.padding(.horizontal, 22).padding(.vertical, 6)
            }.background(Theme.surface)
            Rectangle().fill(Theme.hairline).frame(height: 1)
            if let message {
                Label(message, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(Theme.attention)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    .padding(.horizontal, 22).padding(.top, 10)
            }
            HStack(spacing: 10) {
                Label(consequence, systemImage: deletes ? "exclamationmark.triangle.fill" : "checkmark.shield")
                    .font(.caption).foregroundStyle(deletes ? Theme.attention : Theme.mutedInk).fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                if working { ProgressView().controlSize(.small) }
                Button(L("取消"), action: close).keyboardShortcut(.cancelAction)
                if let remainder, let plan, plan.deleting == 0, !remainder.entries.isEmpty {
                    Button(L("都留在服务器上")) { keepEverything() }.buttonStyle(.borderedProminent).tint(Theme.controlAccent)
                } else {
                    // A plain Return never deletes anything.
                    Button(confirmTitle) { confirm() }.buttonStyle(.borderedProminent).tint(Color.red)
                        .disabled(remainder == nil || (remainder?.truncated == true && plan?.deleting == 0))
                }
            }.disabled(loading || working).padding(.horizontal, 22).padding(.vertical, 13)
        }
        .frame(width: 660, height: 600).background(Theme.canvas).tint(Theme.controlAccent)
        .task { if remainder == nil { load() } }
        .onDisappear { requestID = UUID() }
    }

    private var deletes: Bool { (plan?.deleting ?? 0) > 0 || plan?.removesFolder == true }

    private var explanation: String {
        if item.reasonCode == "delete_unconfirmed" {
            return L("上一次删除的结果没能确认，所以 Harborleaf 把服务器上的内容留了下来。下面是服务器上现在的内容，打勾的会被删除。")
        }
        return L("你在这台 Mac 上删除了这个文件夹，但服务器上的它里面还有这台 Mac 没见过的内容，所以 Harborleaf 没有删除。下面是服务器上现在的内容，打勾的会被删除。")
    }

    private var consequence: String {
        guard let remainder, let plan else { return L("查看不会改动任何内容。") }
        if !deletes { return L("这些内容都留在服务器上，文件夹也会保留。") }
        let size = plan.deletingBytes > 0 ? L("（约 \(DisplayFormat.bytes(plan.deletingBytes))）") : ""
        if plan.removesFolder {
            return remainder.entries.isEmpty ? L("文件夹会从服务器上删除，之后无法通过 Harborleaf 找回。")
                : L("打勾的 \(plan.deleting) 项\(size)和文件夹本身会从服务器上删除，之后无法通过 Harborleaf 找回。")
        }
        return L("打勾的 \(plan.deleting) 项\(size)会从服务器上删除，之后无法通过 Harborleaf 找回。因为有内容要保留，文件夹本身会留下。")
    }

    private var confirmTitle: String {
        guard let remainder, let plan else { return L("删除") }
        if remainder.entries.isEmpty { return remainder.exists ? L("删除这个空文件夹") : L("记为已删除") }
        return plan.removesFolder ? L("删除这 \(plan.deleting) 项和文件夹") : L("删除这 \(plan.deleting) 项")
    }

    private func note(_ symbol: String, _ text: String) -> some View {
        Label(text, systemImage: symbol).font(.callout).foregroundStyle(Theme.mutedInk)
            .fixedSize(horizontal: false, vertical: true).padding(.vertical, 12)
    }

    private func row(_ entry: DeleteRemainder.Entry, remainder: DeleteRemainder, plan: DeleteRemainder.Plan) -> some View {
        let relative = String(entry.path.dropFirst(remainder.path.count + 1))
        let depth = relative.split(separator: "/").count - 1
        let kept = plan.kept.contains(entry.path)
        let explicit = unticked.contains(entry.path)
        return VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 9) {
                Toggle(isOn: Binding(get: { !kept }, set: { toggle(entry, on: $0, remainder: remainder) })) { EmptyView() }
                    .toggleStyle(.checkbox).labelsHidden().disabled(entry.blocked != nil)
                    .accessibilityLabel(Text(L("删除“\(relative)”")))
                Image(systemName: entry.isDirectory ? "folder" : "doc").foregroundStyle(.secondary).frame(width: 18)
                VStack(alignment: .leading, spacing: 2) {
                    Text((relative as NSString).lastPathComponent).font(.callout).foregroundStyle(Theme.ink)
                        .strikethrough(!kept, color: Theme.attention.opacity(0.7))
                        .lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                    Text(detail(entry, kept: kept, explicit: explicit)).font(.caption).foregroundStyle(Theme.mutedInk)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Chip(text: kept ? L("保留") : L("删除"), color: kept ? Theme.accent : Theme.attention)
            }
            .padding(.leading, CGFloat(min(depth, 8)) * 18).padding(.vertical, 7)
            Rectangle().fill(Theme.hairline.opacity(0.5)).frame(height: 1)
        }
    }

    private func detail(_ entry: DeleteRemainder.Entry, kept: Bool, explicit: Bool) -> String {
        var parts: [String] = []
        if !entry.isDirectory { parts.append(DisplayFormat.bytes(entry.size)) }
        if entry.modifiedAt > 0 {
            parts.append(L("修改于 ") + DisplayFormat.date(Date(timeIntervalSince1970: Double(entry.modifiedAt)), date: .abbreviated))
        }
        if entry.blocked != nil { parts.append(L("这台 Mac 上还有没同步完的改动，这次不会删除")) }
        else if kept, !explicit, entry.isDirectory { parts.append(L("里面有要保留的内容，所以文件夹也会留下")) }
        return parts.joined(separator: " · ")
    }

    private func toggle(_ entry: DeleteRemainder.Entry, on: Bool, remainder: DeleteRemainder) {
        let inside = remainder.entries.map(\.path).filter { $0.hasPrefix(entry.path + "/") }
        if on {
            // Ticking an item also clears whatever kept it: itself, what it contains, and the folders above it.
            unticked.remove(entry.path)
            unticked.subtract(inside)
            unticked = unticked.filter { !entry.path.hasPrefix($0 + "/") }
        } else {
            unticked.insert(entry.path)
            if entry.isDirectory { unticked.subtract(inside) }
        }
    }

    private func load() {
        let request = UUID()
        requestID = request; loading = true; message = nil
        Task {
            do {
                let listing = try await model.deleteRemainder(profile.id, operationID: item.id)
                guard requestID == request else { return }
                let known = Set(listing.entries.map(\.path))
                remainder = listing; unticked = unticked.intersection(known)
            } catch {
                guard requestID == request else { return }
                remainder = nil; message = error.localizedDescription
            }
            loading = false
        }
    }

    private func confirm() {
        guard let remainder, let plan, !working else { return }
        working = true; message = nil
        Task {
            do {
                _ = try await model.confirmDeleteRemainder(profile.id, remainder: remainder, excluded: plan.excluded)
                close()
            } catch DeleteRemainderError.changed {
                message = DeleteRemainderError.changed.localizedDescription
                working = false
                load()
                return
            } catch { message = error.localizedDescription }
            working = false
        }
    }

    private func keepEverything() {
        working = true
        Task {
            await model.resolveConflict(profile.id, operationID: item.id, resolution: "keepRemote")
            close()
        }
    }
}
