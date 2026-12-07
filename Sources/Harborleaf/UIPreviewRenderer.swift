#if DEBUG
import AppKit
import HarborleafCore
import SwiftUI

/// Debug builds only: draws the recovery, conflict and settings screens from
/// fixture state into PNG files, so their wording and layout can be reviewed
/// without a server, a mount, or the user's own connections.
/// Run the validation bundle's executable with `--render-ui <folder>`.
@MainActor
enum UIPreviewRenderer {
    private static func sample(_ chinese: String, _ english: String) -> String {
        HarborleafLanguage.selected.resolved == .english ? english : chinese
    }

    static func run(output: URL) -> Never {
        let application = NSApplication.shared
        application.setActivationPolicy(.accessory)
        do {
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            let profile = ConnectionProfile(id: UUID(), name: sample("实验室文件", "Lab Files"), kind: .sftp, remotePath: "/shared/papers/",
                                            openSSH: OpenSSHOptions(host: "lab-server"))
            for scene in scenes(profile) {
                let model = AppModel(previewProfiles: [profile], snapshots: [profile.id: scene.snapshot])
                model.previewSet(advice: scene.advice, recovery: scene.recovery.map { [profile.id: $0] } ?? [:],
                                 busy: scene.busy.map { [profile.id: $0] } ?? [:])
                try render(RecoveryPanel(model: model, profile: profile), size: CGSize(width: 720, height: 600),
                           to: output.appendingPathComponent("recovery-\(scene.name).png"))
                if ["paused", "advice", "recovered"].contains(scene.name) {
                    try render(MainView(model: model), size: CGSize(width: 1040, height: 720),
                               to: output.appendingPathComponent("main-\(scene.name).png"))
                }
            }
            try renderWholeApp(profile, output: output)
            let settings = AppSettings()
            let pane = CGSize(width: 580, height: 540)
            try render(SettingsView(settings: settings), size: pane, to: output.appendingPathComponent("settings-general.png"))
            let enabled = settings.aiAdvice
            settings.setAIAdvice(false)
            try render(SettingsView(settings: settings, pane: .conflicts), size: pane, to: output.appendingPathComponent("settings-ai-off.png"))
            settings.setAIAdvice(true)
            try render(SettingsView(settings: settings, pane: .conflicts), size: pane,
                       to: output.appendingPathComponent("settings-ai-on.png"), settle: 12)
            settings.setAIAdvice(enabled)
            print("Rendered UI previews to \(output.path)")
            exit(0)
        } catch {
            FileHandle.standardError.write(Data("UI preview failed: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    /// The screens outside the recovery panel: first run, the connection form,
    /// each state of the connection page, and the merge preview.
    private static func renderWholeApp(_ profile: ConnectionProfile, output: URL) throws {
        let window = CGSize(width: 1040, height: 720)
        for page in WelcomeGuide.pages.indices {
            try render(WelcomeGuide(page: page, start: {}, close: {}), size: CGSize(width: 520, height: 430),
                       to: output.appendingPathComponent("welcome-\(page + 1).png"))
        }
        try render(MainView(model: AppModel(previewProfiles: [], snapshots: [:])), size: window, to: output.appendingPathComponent("main-empty.png"))

        let empty = AppModel(previewProfiles: [], snapshots: [:])
        var fresh = ConnectionProfile(kind: .sftp)
        fresh.openSSH = nil
        for (name, draft) in [("editor-new-sftp", fresh), ("editor-new-webdav", ConnectionProfile(kind: .webdav))] {
            try render(ProfileEditor(model: empty, draft: ProfileDraft(original: nil, profile: draft, secret: ConnectionSecret(), identityLocked: false)),
                       size: CGSize(width: 640, height: 760), to: output.appendingPathComponent(name + ".png"))
        }
        var customized = profile
        customized.mountName = "论文"; customized.readOnly = true
        try render(ProfileEditor(model: empty, draft: ProfileDraft(original: customized, profile: customized, secret: ConnectionSecret(), identityLocked: true)),
                   size: CGSize(width: 640, height: 760), to: output.appendingPathComponent("editor-existing-advanced.png"))
        // A new connection with the fields already filled in, as just before "保存连接".
        try render(ProfileEditor(model: empty, draft: ProfileDraft(original: nil, profile: profile, secret: ConnectionSecret(), identityLocked: false)),
                   size: CGSize(width: 640, height: 760), to: output.appendingPathComponent("editor-filled-sftp.png"))

        var ready = MountSnapshot(phase: .mounted, mountPath: "/tmp/harborleaf-preview/Lab", online: true, initialized: true,
                                  pinTotal: 1615, pinReady: 1615, engineVersion: 2)
        ready.bytesUsed = 672_843_418
        var uploading = ready; uploading.queued = 3; uploading.uploading = 1
        uploading.speed = 2_411_724; uploading.bytesTransferred = 148_897_792
        uploading.transferItems = [
            transfer("7f1c0c1e-0000-4a11-9000-000000000011", "figures/Fig2_draft.ai", state: "uploading", bytes: 31_457_280, total: 52_428_800),
            transfer("7f1c0c1e-0000-4a11-9000-000000000012", "notes/meeting-11-28.md", state: "queued", bytes: 0, total: 18_240),
            transfer("7f1c0c1e-0000-4a11-9000-000000000013", "data/session03.h5", state: "queued", bytes: 0, total: 734_003_200),
            transfer("7f1c0c1e-0000-4a11-9000-000000000014", "figures/Fig3.pdf", state: "queued", bytes: 0, total: 2_411_724)
        ]
        var offline = ready; offline.online = false; offline.queued = 2
        offline.transferItems = Array(uploading.transferItems.suffix(2))
        var full = ready; full.outOfSpace = true; full.spaceShortfallBytes = 1_288_490_188
        var downloading = ready; downloading.pinTotal = 10; downloading.pinReady = 8
        downloading.missingPins = ["figures/Fig2_draft.ai", "data/session03.h5"]
        var nothingKept = ready; nothingKept.pinTotal = 0; nothingKept.pinReady = 0
        let failed = MountSnapshot(phase: .failed, message: "连不上服务器。请检查网络，或确认在“终端”里用同一个 SSH 别名能连上。", engineVersion: 2)
        let states: [(String, MountSnapshot, Int)] = [
            ("ready", ready, 0), ("ready-cleaned", ready, 2), ("uploading", uploading, 0), ("offline", offline, 0), ("space", full, 0),
            ("downloading", downloading, 0), ("nothing-kept", nothingKept, 0),
            ("disconnected", MountSnapshot(phase: .disconnected, engineVersion: 2), 0), ("failed", failed, 0)
        ]
        for (name, snapshot, cleaned) in states {
            let model = AppModel(previewProfiles: [profile], snapshots: [profile.id: snapshot])
            // The fixture has no saved session, so a connection that is not connected can be connected.
            if snapshot.phase != .mounted { model.previewForget(profile.id) }
            model.previewSet(advice: [:], cleaned: cleaned > 0 ? [profile.id: cleaned] : [:])
            try render(MainView(model: model), size: window, to: output.appendingPathComponent("main-\(name).png"))
            if name == "uploading" {
                for (label, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                    try render(MainView(model: model), size: window,
                               to: output.appendingPathComponent("main-uploading-\(label).png"), appearance: appearance)
                }
            }
        }

        // Several connections in different states: the sidebar and the menu bar panel.
        let nas = ConnectionProfile(id: UUID(), name: "家里的 NAS", kind: .webdav, endpoint: "https://nas.example/dav/")
        let archive = ConnectionProfile(id: UUID(), name: "旧项目归档", kind: .ftp, endpoint: "ftp://files.example:21", readOnly: true)
        let several = AppModel(previewProfiles: [profile, nas, archive],
                               snapshots: [profile.id: uploading, nas.id: full, archive.id: MountSnapshot(phase: .disconnected, engineVersion: 2)])
        several.previewForget(archive.id)
        several.previewSet(advice: [:])
        try render(MainView(model: several), size: window, to: output.appendingPathComponent("main-several.png"))
        try render(MenuBarPanel(model: several), size: CGSize(width: 360, height: 236), to: output.appendingPathComponent("menubar.png"))
        try render(MenuBarPanel(model: AppModel(previewProfiles: [], snapshots: [:])), size: CGSize(width: 360, height: 170),
                   to: output.appendingPathComponent("menubar-empty.png"))

        let item = conflict("92a85ddc-4da0-4a11-9000-000000000002", "notes/methods.md", serverSize: 18_240, mineSize: 18_911,
                            serverTime: 1_795_390_000, mineTime: 1_795_410_000)
        var conflicted = ready; conflicted.conflicts = 1; conflicted.transferItems = [item]
        let text = sample(
            "# 方法\n\n## 数据采集\n被试在隔音室内聆听 153 段自然声音，每段 2 秒。\n采样率 2000 Hz，在线参考电极为右侧乳突。\n\n## 统计方法\n对每个电极计算分半信度，并用置换检验（1000 次）估计显著性。\n多重比较采用 FDR 校正，q < 0.05。\n",
            "# Methods\n\n## Data acquisition\nParticipants heard 153 natural sounds, two seconds each, in a soundproof booth.\nSampling rate: 2000 Hz. Online reference: right mastoid.\n\n## Statistical methods\nWe calculated split-half reliability for each electrode and estimated significance using 1000 permutations.\nMultiple comparisons: FDR correction, q < 0.05.\n")
        func merge(missingServer: [String] = [], missingMine: [String] = []) -> ConflictMerge {
            ConflictMerge(text: text, summary: sample("合并后的文件保留了服务器上的版本新增的“统计方法”一节，也保留了这台 Mac 上的版本改写过的“数据采集”一节。", "The draft keeps the statistical methods from the server and the acquisition details from this Mac."),
                          notes: [sample("服务器上的版本新增了“统计方法”，这台 Mac 上的版本补充了“采样率”一行。", "The server added statistical methods. The local version added the sampling rate.")],
                          missingFromServer: missingServer, missingFromServerCount: missingServer.count,
                          missingFromMine: missingMine, missingFromMineCount: missingMine.count, provider: .claude)
        }
        let scenes: [(String, ConflictMergeState)] = [
            ("merge-loading", .loading), ("merge-ready", .ready(merge())),
            ("merge-missing-lines", .ready(merge(missingServer: ["多重比较采用 Bonferroni 校正。"], missingMine: ["采样率 1000 Hz。", "在线参考电极为左侧乳突。"]))),
            ("merge-failed", .failed("Claude 在 180 秒内没有回复，这次没有得到结果。请检查网络后再试。"))
        ]
        for (name, state) in scenes {
            let model = AppModel(previewProfiles: [profile], snapshots: [profile.id: conflicted])
            model.previewSet(advice: [item.id: .compared(.different)], merges: [item.id: state])
            try render(MergePreview(model: model, profile: profile, item: item, close: {}), size: CGSize(width: 720, height: 600),
                       to: output.appendingPathComponent(name + ".png"))
        }
        // The merge button on a conflict card needs AI advice switched on and both texts read.
        let model = AppModel(previewProfiles: [profile], snapshots: [profile.id: conflicted])
        let enabled = model.settings.aiAdvice
        model.settings.setAIAdvice(true)
        let side = ConflictEvidence.Side(path: "notes/methods.md", size: 18_240, modifiedAt: 1_795_390_000, complete: true, text: "a\n")
        var mine = side; mine.text = "b\n"; mine.path = item.conflictCopy?.path ?? ""
        model.previewSet(advice: [item.id: .ready(ConflictAdvice(recommendation: .keepBoth, confidence: .high,
            summary: sample("建议两个都留着，或者让 AI 把两个版本合在一起。两边各有对方没有的内容。", "Keep both versions or review a merged draft. Each version contains unique details."),
            reasons: [sample("服务器上的版本多出 12 行，集中在“统计方法”。", "The server has 12 additional lines on statistical methods."), sample("这台 Mac 上的版本多出 9 行，集中在“数据采集”。", "This Mac has 9 additional lines on data acquisition.")], source: .ai(.claude)))],
                         evidence: [item.id: ConflictEvidence(path: "notes/methods.md", kind: "upload", isDirectory: false, server: side, mine: mine,
                                                              comparison: .different, allowsKeepLocal: true)])
        try render(RecoveryPanel(model: model, profile: profile), size: CGSize(width: 720, height: 600),
                   to: output.appendingPathComponent("recovery-merge-offered.png"))
        model.settings.setAIAdvice(enabled)
    }

    private static func transfer(_ id: String, _ path: String, state: String, bytes: Int64, total: Int64) -> OfflineTransfer {
        OfflineTransfer(id: id, path: path, kind: "upload", state: state, bytes: bytes, total: total, tries: 1)
    }

    private struct Scene {
        var name: String
        var snapshot: MountSnapshot
        var advice: [String: ConflictAdviceState] = [:]
        var recovery: SharedDirectoryVerification?
        var busy: String?
    }

    private static func conflict(_ id: String, _ path: String, kind: String = "upload", serverSize: Int64, mineSize: Int64,
                                 serverTime: Int64, mineTime: Int64) -> OfflineTransfer {
        let dot = path.lastIndex(of: ".") ?? path.endIndex
        let marker = sample("Harborleaf 冲突", "Harborleaf conflict")
        let copy = path[..<dot] + " (\(marker) \(id.prefix(12)))" + path[dot...]
        let object: [String: Any] = [
            "id": id, "path": path, "kind": kind, "state": "conflict", "bytes": 0, "total": 0, "tries": 1,
            "conflictOriginal": ["path": path, "size": serverSize, "modifiedAt": serverTime, "isDirectory": false, "complete": true],
            "conflictCopy": kind == "delete" ? NSNull() : ["path": String(copy), "size": mineSize, "modifiedAt": mineTime, "isDirectory": false, "complete": true] as Any
        ]
        return try! JSONDecoder().decode(OfflineTransfer.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private static func scenes(_ profile: ConnectionProfile) -> [Scene] {
        var cached: [String: Bool] = [:]
        for index in 0..<1542 { cached["file\(index).ai"] = true }
        var paused = MountSnapshot(phase: .mounted, mountPath: "/tmp/harborleaf-preview/Lab", online: false, paused: true,
                                   initialized: true, identityBlocked: true, pinTotal: 1615, pinReady: 1615, engineVersion: 2)
        paused.cached = cached
        let items = [
            conflict("43d42e12-6240-4a11-9000-000000000001", "previews/Fig4.png", serverSize: 961_063, mineSize: 958_112, serverTime: 1_795_400_000, mineTime: 1_795_300_000),
            conflict("92a85ddc-4da0-4a11-9000-000000000002", "notes/methods.md", serverSize: 18_240, mineSize: 18_911, serverTime: 1_795_390_000, mineTime: 1_795_410_000),
            conflict("534e07de-b520-4a11-9000-000000000003", "data/summary.csv", serverSize: 40_112, mineSize: 40_112, serverTime: 1_795_380_000, mineTime: 1_795_370_000),
            conflict("c8213d96-1390-4a11-9000-000000000004", "drafts/old_outline.txt", kind: "delete", serverSize: 2_210, mineSize: 0, serverTime: 1_795_420_000, mineTime: 0)
        ]
        var pausedConflicts = paused
        pausedConflicts.conflicts = 2; pausedConflicts.transferItems = Array(items.prefix(2)); pausedConflicts.queued = 3
        var conflicts = MountSnapshot(phase: .mounted, mountPath: "/tmp/harborleaf-preview/Lab", online: true, initialized: true,
                                      pinTotal: 1615, pinReady: 1615, conflicts: 4, transferItems: items, engineVersion: 2)
        conflicts.cached = cached
        var healthy = conflicts
        healthy.conflicts = 0; healthy.transferItems = []
        let claude = ConflictAdvice.Source.ai(.claude)
        return [
            Scene(name: "paused", snapshot: paused),
            Scene(name: "paused-verifying", snapshot: paused, busy: "正在核对已下载的文件：已核对 1,050 个，共约 1,542 个（303.3 MB）。通过后会自动恢复同步…"),
            Scene(name: "paused-with-changes", snapshot: pausedConflicts, advice: [items[0].id: .compared(.different)]),
            Scene(name: "advice", snapshot: conflicts, advice: [
                items[0].id: .ready(ConflictAdvice(recommendation: .keepRemote, confidence: .medium,
                    summary: "建议用服务器上的版本。两张图大小接近，服务器上的版本改得更晚，这台 Mac 上的版本会保留为副本。",
                    reasons: ["这是图片文件，AI 只能看到大小和修改时间，看不到画面内容。", "服务器上的版本比这台 Mac 上的晚一天修改。"], source: claude)),
                items[1].id: .ready(ConflictAdvice(recommendation: .keepBoth, confidence: .high,
                    summary: "建议两个都留着再手动合并。服务器上的版本新增了“统计方法”一节，这台 Mac 上的版本改写了“数据采集”一节，两边各有对方没有的内容。",
                    reasons: [sample("服务器上的版本多出 12 行，集中在“统计方法”。", "The server has 12 additional lines on statistical methods."), sample("这台 Mac 上的版本多出 9 行，集中在“数据采集”。", "This Mac has 9 additional lines on data acquisition.")], source: claude)),
                items[2].id: .ready(ConflictAdvisor.localAdvice(ConflictEvidence(path: "data/summary.csv", kind: "upload", isDirectory: false,
                    server: nil, mine: nil, comparison: .identical, allowsKeepLocal: true))!),
                items[3].id: .loading(usingAI: true)
            ]),
            Scene(name: "advice-failed", snapshot: conflicts, advice: [
                items[0].id: .failed("这台 Mac 上的 Codex 版本太旧，ChatGPT 已不再支持。请先把 Codex 更新到最新版，然后再试。"),
                items[1].id: .compared(.different)
            ]),
            Scene(name: "recovered", snapshot: healthy,
                  recovery: SharedDirectoryVerification(verifiedFiles: 1482, verifiedBytes: 672_843_418, remoteUpdatedFiles: 56, remoteRemovedItems: 2))
        ]
    }

    /// An off-screen window draws AppKit-backed controls that `ImageRenderer` leaves blank.
    private static func render<Content: View>(_ view: Content, size: CGSize, to url: URL, appearance: NSAppearance.Name? = nil, settle: TimeInterval = 1.5) throws {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height)
            .harborleafLanguage(.selected)
            .background(Color(nsColor: .windowBackgroundColor)).tint(Theme.accent))
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        if let appearance { window.appearance = NSAppearance(named: appearance) }
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderBack(nil)
        RunLoop.main.run(until: Date().addingTimeInterval(settle))
        host.layoutSubtreeIfNeeded()
        guard let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
            throw HarborleafError.engine("no bitmap for \(url.lastPathComponent)")
        }
        host.cacheDisplay(in: host.bounds, to: bitmap)
        guard let data = bitmap.representation(using: .png, properties: [:]) else {
            throw HarborleafError.engine("no PNG for \(url.lastPathComponent)")
        }
        try data.write(to: url)
        window.orderOut(nil)
    }
}
#endif
