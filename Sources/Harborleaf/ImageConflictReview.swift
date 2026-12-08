import AppKit
import HarborleafCore
import SwiftUI

struct ImageConflictReview: View {
    @Environment(\.harborleafLocalizer) private var L
    @ObservedObject var model: AppModel
    let profile: ConnectionProfile
    let snapshot: MountSnapshot
    let item: OfflineTransfer
    let close: () -> Void
    @State private var review: ImageReview?
    @State private var serverImage: NSImage?
    @State private var localImage: NSImage?
    @State private var differenceImage: NSImage?
    @State private var pendingReview: ImageReview?
    @State private var pendingProvider: AIProvider?
    @State private var pendingModel: String?
    @State private var advice: ImageAdvice?
    @State private var loading = false
    @State private var asking = false
    @State private var error: String?
    @State private var zoom = 1.0
    @State private var mode = 0
    @State private var authorizing = false
    @State private var confirmingLocal = false
    @State private var showingGuidance = false
    @State private var requestID = UUID()

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L("比较图片版本")).font(Theme.display(27)).foregroundStyle(Theme.ink)
                            .accessibilityAddTraits(.isHeader)
                        Text(item.conflictOriginal?.path ?? item.path)
                            .font(.callout).foregroundStyle(.secondary).wrappingDescription()
                    }
                    Spacer()
                    Button(L("关闭"), action: close).keyboardShortcut(.cancelAction)
                }
                Rectangle().fill(Theme.hairline).frame(height: 1)
                if let review {
                    comparison(review)
                } else if loading {
                    ProgressView(L("正在读取并比较图片…"))
                } else {
                    Button(L("重试")) { load() }
                    Button(L("在 Finder 里看看")) {
                        model.revealFiles([item.conflictOriginal?.path ?? item.path, item.conflictCopy?.path].compactMap { $0 }, connectionID: profile.id)
                    }
                }
                if let error { Text(error).font(.caption).foregroundStyle(.orange).textSelection(.enabled) }
            }
            .padding(20).frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minWidth: 760, idealWidth: 900, minHeight: 460, idealHeight: 720)
        .background(Theme.canvas).tint(Theme.controlAccent)
        .task { load() }
        .onDisappear { requestID = UUID() }
        .sheet(isPresented: $showingGuidance) {
            ConflictGuidanceSheet(scope: (item.path as NSString).lastPathComponent) { guidance in
                if let review {
                    let provider = model.settings.aiProvider
                    ask(review, provider: provider, modelID: model.settings.aiModel(provider), guidance: guidance)
                }
            }
        }
        .onChange(of: AppModel.adviceBasis(item)) { _, _ in load() }
        .confirmationDialog(L("发送图片供 AI 分析？"), isPresented: $authorizing, titleVisibility: .visible) {
            Button(L("同意发送并分析")) {
                if let pendingReview, let pendingProvider { ask(pendingReview, provider: pendingProvider, modelID: pendingModel) }
            }
            Button(L("取消"), role: .cancel) {}
        } message: {
            let selection = [pendingProvider?.toolName, pendingModel].compactMap { $0 }.joined(separator: " · ")
            Text(L("将向 \(selection) 发送两张去除元数据的缩略图、图片尺寸、像素差异和可用的修改、拍摄及生成时间；不会发送原图或文件路径。"))
        }
        .confirmationDialog(L("用这台 Mac 的版本替换服务器版本？"), isPresented: $confirmingLocal, titleVisibility: .visible) {
            Button(L("替换"), role: .destructive) { if let pendingReview { resolve("keepLocal", pendingReview) } }
            Button(L("取消"), role: .cancel) {}
        } message: { Text(L("服务器上的版本将被替换。如果两边内容已变化，请重新比较。")) }
    }

    @ViewBuilder private func comparison(_ review: ImageReview) -> some View {
        Text(L("预览最长边不超过 768 像素；尺寸和像素差异来自原图。时间来自文件或图片元数据，较晚不一定更好。"))
            .font(.caption).foregroundStyle(.secondary)
        HStack {
            Picker(L("显示"), selection: $mode) {
                Text(L("并排")).tag(0)
                if review.compared {
                    Text(L("叠加")).tag(1)
                    Text(L("差异")).tag(2)
                }
            }.pickerStyle(.segmented).frame(width: 240)
            Text(L("缩放"))
            Slider(value: $zoom, in: 0.5...3).frame(width: 140).accessibilityLabel(Text(L("缩放")))
        }
        .card(padding: 10)
        ScrollView([.horizontal, .vertical]) {
            if mode == 0 {
                HStack(alignment: .top, spacing: 12) {
                    side(review.server, image: serverImage, title: L("服务器上的版本"))
                    side(review.local, image: localImage, title: L("这台 Mac 上的版本"))
                }
            } else if mode == 1 && review.compared {
                ZStack {
                    picture(serverImage)
                    picture(localImage).opacity(0.5)
                }.frame(width: 360 * zoom, height: 300 * zoom)
            } else if mode == 2 && review.compared {
                picture(differenceImage).frame(width: 360 * zoom, height: 300 * zoom)
            } else {
                Text(L("两张图片尺寸不同，无法逐像素比较。"))
            }
        }.frame(minHeight: 250, maxHeight: 440)
        if review.compared {
            Text(L("不同像素：\(review.changedPixels) / \(review.totalPixels)"))
                .font(.caption)
            if let bounds = review.changedBounds {
                Text(L("差异区域（原图像素，左上角为原点）：x \(bounds.x)，y \(bounds.y)，宽 \(bounds.width)，高 \(bounds.height)"))
                    .font(.caption)
            }
        } else {
            Text(L("尺寸不同，未进行逐像素比较。")).font(.caption)
        }
        let sharedAdvice: ImageAdvice? = {
            if case .image(let result) = model.currentAdvice(item) { return result }
            return nil
        }()
        if let advice = advice ?? sharedAdvice, !asking {
            let choice = advice.recommendation == .keepLocal ? L("建议保留这台 Mac 的版本") : advice.recommendation == .keepRemote ? L("建议保留服务器版本") : L("无法判断，请自行选择")
            Text(choice).font(.headline)
            Text(advice.summary).textSelection(.enabled)
            ForEach(Array(advice.reasons.enumerated()), id: \.offset) { _, reason in Text("• " + reason).font(.caption).textSelection(.enabled) }
            Text(L("AI 可能出错，请检查图片后自行选择。")).font(.caption).foregroundStyle(.secondary)
        }
        HStack {
            Button {
                pendingReview = review
                pendingProvider = model.settings.aiProvider
                pendingModel = model.settings.aiModel(model.settings.aiProvider)
                authorizing = true
            } label: { Label(L("请 AI 看看…"), systemImage: "sparkles") }
                .disabled(asking || !model.settings.aiAdvice)
            Button(L("用提示词重新判断…")) { showingGuidance = true }.disabled(asking || !model.settings.aiAdvice)
            if asking { ProgressView().controlSize(.small) }
            Spacer()
            Group {
                Button(L("两个都留着")) { resolve("keepBoth", review) }
                Button(L("用服务器上的版本")) { resolve("keepRemote", review) }
                Button(L("用这台 Mac 上的版本…")) { pendingReview = review; confirmingLocal = true }
                    .disabled(AppModel.keepLocalBlockedReason(item, profile: profile, snapshot: snapshot) != nil)
            }.disabled(profile.readOnly || asking)
        }.disabled(loading)
    }

    private func picture(_ image: NSImage?) -> some View {
        Group {
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
            } else { Text(L("无法显示预览")) }
        }
    }

    private func side(_ side: ImageReview.Side, image: NSImage?, title: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.callout.weight(.semibold)).accessibilityAddTraits(.isHeader)
            picture(image).frame(width: 330 * zoom, height: 260 * zoom)
                .background(Theme.field, in: RoundedRectangle(cornerRadius: Theme.rowRadius))
            Text("\(side.width) × \(side.height) · \(side.format) · " + (side.hasTransparency ? L("含透明像素") : L("无透明像素"))).font(.caption)
            Text(L("文件修改时间：") + (side.modifiedAt > 0 ? DisplayFormat.date(Date(timeIntervalSince1970: side.modifiedAt), date: .abbreviated) + " (" + TimeZone.current.identifier + ")" : L("未知"))).font(.caption)
            Text(L("拍摄时间：") + (side.capturedAt ?? L("未知"))).font(.caption)
            Text(L("生成时间：") + (side.generatedAt ?? L("未知"))).font(.caption)
            Text(L("拍摄及生成时间照原始元数据显示，可能不含时区。")).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(width: 330 * zoom, alignment: .leading)
        .padding(8)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.cardRadius))
        .overlay(RoundedRectangle(cornerRadius: Theme.cardRadius).strokeBorder(Theme.hairline))
    }

    private func load() {
        let token = UUID()
        requestID = token
        authorizing = false
        confirmingLocal = false
        pendingReview = nil
        pendingProvider = nil
        pendingModel = nil
        mode = 0
        loading = true; asking = false; error = nil; review = nil; advice = nil
        Task {
            do {
                let result = try await model.imageReview(profile.id, operationID: item.id)
                guard requestID == token else { return }
                func preview(_ value: String) -> NSImage? {
                    guard let data = Data(base64Encoded: value) else { return nil }
                    return NSImage(data: data)
                }
                serverImage = preview(result.server.previewPNG)
                localImage = preview(result.local.previewPNG)
                differenceImage = result.compared ? preview(result.differencePNG) : nil
                review = result
            } catch {
                guard requestID == token else { return }
                self.error = L("无法读取图片。请确认连接可用且两份文件完整，然后重试：") + error.localizedDescription
            }
            loading = false
        }
    }

    private func ask(_ review: ImageReview, provider: AIProvider, modelID: String?, guidance: String? = nil) {
        let token = requestID
        asking = true; error = nil; advice = nil
        Task {
            do {
                let result = try await model.imageAdvice(review, provider: provider, modelID: modelID, guidance: guidance)
                guard requestID == token else { return }
                advice = result
            } catch {
                guard requestID == token else { return }
                self.error = L("AI 分析未完成，可以重试或自行选择：") + error.localizedDescription
            }
            asking = false
        }
    }

    private func resolve(_ choice: String, _ review: ImageReview) {
        loading = true; error = nil
        Task {
            do { try await model.resolveImage(profile.id, operationID: item.id, resolution: choice, review: review); close() }
            catch { self.error = L("处理未完成，文件可能已经变化。请重新比较后再选择：") + error.localizedDescription; self.review = nil }
            loading = false
        }
    }
}
