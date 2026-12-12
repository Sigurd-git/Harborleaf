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
            if CommandLine.arguments.contains("--check-archive") {
                try renderArchiveGallery(output: output)
                if CommandLine.arguments.contains("--check-gallery-space") {
                    try ArchiveGallerySmoke.run(output: output)
                }
                exit(0)
            }
            if CommandLine.arguments.contains("--check-repairs") {
                try renderRepairs(output: output)
                exit(0)
            }
            if CommandLine.arguments.contains("--check-assistant") {
                try renderAssistant(output: output)
                exit(0)
            }
            let profile = ConnectionProfile(id: UUID(), name: sample("项目文件", "Project Files"), kind: .sftp, remotePath: "/shared/project/",
                                            openSSH: OpenSSHOptions(host: "team-server"))
            for scene in scenes(profile) {
                let model = AppModel(previewProfiles: [profile], snapshots: [profile.id: scene.snapshot])
                model.previewSet(advice: scene.advice, recovery: scene.recovery.map { [profile.id: $0] } ?? [:],
                                 busy: scene.busy.map { [profile.id: $0] } ?? [:])
                try render(RecoveryPanel(model: model, profile: profile), size: CGSize(width: 720, height: 600),
                           to: output.appendingPathComponent("recovery-\(scene.name).png"))
                if ["paused", "advice", "recovered", "batch"].contains(scene.name) {
                    try render(MainView(model: model), size: CGSize(width: 1040, height: 720),
                               to: output.appendingPathComponent("main-\(scene.name).png"))
                }
                if scene.name == "batch" { try renderBatchReviews(model, profile, scene.snapshot, output: output) }
            }
            try renderWholeApp(profile, output: output)
            try renderAssistant(output: output)
            try renderArchiveGallery(output: output)
            if CommandLine.arguments.contains("--check-gallery-space") {
                try ArchiveGallerySmoke.run(output: output)
            }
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

    private static func renderRepairs(output: URL) throws {
        let profile = ConnectionProfile(name: "WebDAV Fixture", kind: .webdav, endpoint: "http://127.0.0.1:9/")
        let folder = OfflineTransfer(id: UUID().uuidString, path: "Workshop/attachments", kind: "delete",
                                     state: "conflict", isDirectory: true)
        let note = conflict(UUID().uuidString, "Workshop/notes.md", serverSize: 100, mineSize: 102,
                            serverTime: 1_795_390_000, mineTime: 1_795_410_000)
        let snapshot = MountSnapshot(phase: .mounted, mountPath: "/tmp/harborleaf-ui-fixture", conflicts: 2,
                                     transferItems: [folder, note], engineVersion: 2)
        let model = AppModel(previewProfiles: [profile], snapshots: [profile.id: snapshot])
        let previous = model.settings.aiAdvice
        model.settings.setAIAdvice(true)
        defer { model.settings.setAIAdvice(previous) }
        model.previewSet(advice: [folder.id: .failed(sample("当前账号不能用所选的 ChatGPT 模型。", "The selected ChatGPT model is unavailable to this account."))])
        try render(RecoveryPanel(model: model, profile: profile), size: CGSize(width: 720, height: 630),
                   to: output.appendingPathComponent("repair-conflict.png"))
        try render(ConflictGuidanceSheet(scope: sample("此连接的 2 项冲突", "2 conflicts on this connection")) { _ in },
                   size: CGSize(width: 490, height: 357), to: output.appendingPathComponent("repair-prompt.png"))
        var policy = ArchivePolicy()
        policy.scheduled = true
        policy.connectionID = profile.id
        var archive = ArchiveController.Snapshot()
        archive.policy = policy
        archive.busy = true
        archive.progress = .fileBytes(index: 8, total: 19, name: "Workshop notes.pdf", phase: .verifyFinal, done: 1_731_000, size: 2_910_000)
        let controller = ArchiveController(preview: profile, snapshot: archive, root: output.appendingPathComponent("archive-fixture"))
        try render(AttachmentArchivePanel(controller: controller, profile: profile).padding(14),
                   size: CGSize(width: 700, height: 288), to: output.appendingPathComponent("repair-archive.png"))
    }


    /// The folder review page and the troubleshooting assistant, from fixture
    /// state: nothing is asked of an AI and no command runs.
    private static func renderAssistant(output: URL) throws {
        let profile = ConnectionProfile(id: UUID(), name: sample("论文图表", "Paper Figures"), kind: .sftp, remotePath: "/shared/paper/",
                                        openSSH: OpenSSHOptions(host: "lab-server"))
        var folder = OfflineTransfer(id: "5f0c6c1e-7a44-4a11-9000-0000000000a1", path: "versions/2026-12-05_v2/assets", kind: "delete",
                                     state: "conflict", tries: 4, isDirectory: true)
        folder.reasonCode = "folder_not_empty"
        let snapshot = MountSnapshot(phase: .mounted, mountPath: "/tmp/harborleaf-preview/Paper", online: true, initialized: true,
                                     conflicts: 1, transferItems: [folder], engineVersion: 2)
        let base = folder.path
        let remainder = DeleteRemainder(operationID: folder.id, path: base, exists: true, entries: [
            .init(path: base + "/fig4_layout_v2", isDirectory: true, modifiedAt: 1_795_420_000),
            .init(path: base + "/fig4_layout_v2/fig4a_UR16_48.png", isDirectory: false, size: 412_880, modifiedAt: 1_795_420_000),
            .init(path: base + "/fig4_layout_v2/fig4c_spectral_revised.png", isDirectory: false, size: 388_102, modifiedAt: 1_795_421_200),
            .init(path: base + "/notes.txt", isDirectory: false, size: 2_210, modifiedAt: 1_795_300_000, blocked: "local_pending"),
            .init(path: base + "/raw", isDirectory: true, modifiedAt: 1_795_100_000),
            .init(path: base + "/raw/session_03.h5", isDirectory: false, size: 73_400_320, modifiedAt: 1_795_100_000)
        ], token: "preview", isolatedPath: nil)
        let review = CGSize(width: 660, height: 600)
        func model() -> AppModel { AppModel(previewProfiles: [profile], snapshots: [profile.id: snapshot]) }
        try render(DeleteRemainderReview(model: model(), profile: profile, item: folder, preview: remainder, close: {}), size: review,
                   to: output.appendingPathComponent("remainder-all.png"))
        try render(DeleteRemainderReview(model: model(), profile: profile, item: folder, preview: remainder,
                                         unticked: [base + "/raw/session_03.h5"], close: {}), size: review,
                   to: output.appendingPathComponent("remainder-keep-some.png"))
        try render(DeleteRemainderReview(model: model(), profile: profile, item: folder, preview: remainder,
                                         unticked: [base + "/raw/session_03.h5"], close: {}), size: review,
                   to: output.appendingPathComponent("remainder-keep-some-dark.png"), appearance: .darkAqua)
        let cards = model()
        try render(RecoveryPanel(model: cards, profile: profile), size: CGSize(width: 720, height: 600),
                   to: output.appendingPathComponent("remainder-card.png"))

        let sheet = CGSize(width: 760, height: 680)
        let intake = model()
        let enabled = intake.settings.aiAdvice
        intake.settings.setAIAdvice(false)
        intake.troubleshooter.preview(description: "", rounds: [])
        try render(TroubleshootView(model: intake), size: sheet, to: output.appendingPathComponent("assistant-ai-off.png"))
        intake.settings.setAIAdvice(true)
        defer { intake.settings.setAIAdvice(enabled) }
        intake.troubleshooter.connection = profile.id
        intake.troubleshooter.preview(description: sample("我删掉了 assets 文件夹，但它一直回到“需要你处理”里，怎么选都删不掉。",
                                                           "I deleted the assets folder, but it keeps coming back under Needs attention whatever I choose."), rounds: [])
        let context = TroubleshootContext(app: "Harborleaf 0.2.45 (51)", system: "macOS 15.2", connections: [
            Troubleshooter.connection(profile, snapshot: snapshot, localFolder: NSHomeDirectory() + "/Harborleaf/Paper Figures")
        ])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let summary = String(decoding: try encoder.encode(context), as: UTF8.self)
        try render(TroubleshootView(model: intake, summary: summary), size: sheet, to: output.appendingPathComponent("assistant-intake.png"))

        let local = intake.paths.mount(profile).path
        let look = TroubleshootPlan.Option(id: "0", title: sample("先看清楚服务器上还剩什么", "See what the server still holds"),
            summary: sample("只读取信息。看过清单以后，由你决定删哪些。", "Reads only. You decide what to delete after seeing the list."),
            effect: .none, reversible: true, steps: [
                .init(id: "0.0", kind: .builtin(.refresh, connection: profile.id, operation: nil), title: sample("重新读取服务器上的文件列表", "Read the server's file list again"),
                      detail: sample("确认这台 Mac 看到的是最新情况。", "Makes sure this Mac sees the current state.")),
                .init(id: "0.1", kind: .command("ls -la '\(local)/versions/2026-12-05_v2'"), title: sample("看看这台 Mac 上这个位置现在有什么", "Look at this location on this Mac"),
                      detail: sample("只列出名称和日期。", "Lists names and dates only.")),
                .init(id: "0.2", kind: .builtin(.reviewFolderRemainder, connection: profile.id, operation: folder.id),
                      title: sample("打开清单，勾选要删除的内容", "Open the list and tick what to delete"),
                      detail: sample("服务器上的 assets 里还有这台 Mac 没见过的文件，所以之前的删除每次都被拦下。", "The server's assets folder holds files this Mac has not seen, which is why each deletion was stopped."))
            ])
        let risky = TroubleshootPlan.Option(id: "1", title: sample("在服务器上自己删除", "Delete it yourself on the server"),
            summary: sample("绕过 Harborleaf，直接处理服务器上的文件夹。", "Goes around Harborleaf and handles the folder on the server directly."),
            effect: .both, reversible: false, steps: [
                .init(id: "1.0", kind: .command("ssh lab-server ls -la /shared/paper/versions/2026-12-05_v2/assets"),
                      title: sample("在服务器上列出这个文件夹", "List the folder on the server"), detail: ""),
                .init(id: "1.1", kind: .command("rm -rf '\(local)/versions'"), title: sample("删掉这台 Mac 上的上一级文件夹", "Delete the parent folder on this Mac"),
                      detail: sample("会连同里面的其他版本一起删除。", "Removes the other versions inside it as well.")),
                .init(id: "1.2", kind: .command("sudo sqlite3 ~/Library/Application\\ Support/Harborleaf/Offline/state.sqlite 'delete from operations'"),
                      title: sample("清空同步队列", "Clear the sync queue"), detail: ""),
                .init(id: "1.3", kind: .manual, title: sample("请服务器管理员确认这个文件夹没有人在用", "Ask the server's administrator whether anyone still uses this folder"), detail: "")
            ])
        func plan(_ options: [TroubleshootPlan.Option]) -> TroubleshootPlan {
            TroubleshootPlan(diagnosis: sample("最可能的情况：你在这台 Mac 上删除了 assets，但服务器上的 assets 里后来又多了文件。Harborleaf 不会删除它没见过的内容，所以每次都把这次删除退回来等你决定。\n我不确定这些文件是谁放进去的。",
                                               "Most likely you deleted assets on this Mac, and files were added to it on the server afterwards. Harborleaf never deletes content it has not seen, so the deletion comes back for you to decide each time.\nI cannot tell who added those files."),
                             confidence: .medium, questions: [sample("服务器上还有别人在往这个文件夹里写东西吗？", "Is anyone else still writing to this folder on the server?")],
                             options: options)
        }
        let listing = "total 0\ndrwxr-xr-x  3 sigurd  staff   96 Dec  8 18:02 .\ndrwxr-xr-x  5 sigurd  staff  160 Dec  8 18:02 ..\ndrwxr-xr-x  4 sigurd  staff  128 Dec  5 21:40 figures\n"
        // The tall ones show a whole answer at once; the sheet itself is 680 high and scrolls.
        for (name, options, appearance, height) in [("assistant-plan", [look, risky], NSAppearance.Name.aqua, 680.0),
                                                    ("assistant-plan-whole", [look, risky], .aqua, 1900.0),
                                                    ("assistant-plan-whole-dark", [risky, look], .darkAqua, 1900.0)] {
            let answered = model()
            answered.settings.setAIAdvice(true)
            let round = TroubleshootSession.round(plan(options), provider: .claude, scope: answered.commandScope())
            answered.troubleshooter.preview(description: intake.troubleshooter.description, rounds: [round],
                states: ["0/0.0": .done, "0/0.1": .ran(CommandResult(output: listing, status: 0, seconds: 0.2)),
                         "0/1.0": .ran(CommandResult(output: "ssh: connect to host lab-server port 22: Operation timed out\n", status: 255, seconds: 12.0)),
                         "0/1.3": .done],
                shared: ["0/0.1"])
            try render(TroubleshootView(model: answered, height: height), size: CGSize(width: 760, height: height),
                       to: output.appendingPathComponent(name + ".png"), appearance: appearance)
        }
    }

    private static func renderArchiveGallery(output: URL) throws {
        let profile = ConnectionProfile(name: sample("资料归档", "Document Archive"), kind: .webdav, endpoint: "https://dav.example/")
        var policy = ArchivePolicy()
        policy.connectionID = profile.id
        policy.sources = [.wechat, .whatsapp]
        let fixture: [(String, String, Int64)] = [
            ("whatsapp", sample("项目计划.pdf", "Project plan.pdf"), 238_214),
            ("whatsapp", sample("会议照片.jpg", "Meeting photo.jpg"), 2_411_384),
            ("whatsapp", sample("演示视频.mp4", "Demo.mp4"), 12_740_601),
            ("whatsapp", sample("讨论录音.m4a", "Discussion.m4a"), 5_249_841),
            ("wechat", sample("季度报告.pdf", "Quarterly report.pdf"), 808_311),
            ("wechat", sample("整理清单.txt", "Inventory.txt"), 2_749)
        ]
        var rows = try fixture.enumerated().map { index, entry in
            if index == 1 {
                let asset = Bundle.main.resourceURL?.appendingPathComponent("HarborCoast.jpg")
                if let asset, let photo = try? Data(contentsOf: asset) {
                    return try ArchiveGallerySmoke.installImage(photo, named: entry.1, profile: profile, policy: policy, root: output).0
                }
                return try ArchiveGallerySmoke.installImage(try ArchiveGallerySmoke.markerPNG(),
                                                            named: sample("会议照片.png", "Meeting photo.png"),
                                                            profile: profile, policy: policy, root: output).0
            }
            let path = entry.0 == "wechat" ? "fixture/msg/file/2026-12/" + entry.1 : "fixture/ab/cd/" + entry.1
            let stamp: [String: Any] = ["device": 0, "inode": index, "size": entry.2, "blocks": 1, "links": 1,
                                         "mtime": 1_795_390_000, "mnanos": 0, "ctime": 1_795_390_000, "cnanos": 0]
            let value: [String: Any] = [
                "id": "43272128-ee65-4120-8364-58b390cb201\(index)", "source": entry.0, "paths": [path],
                "bytes": entry.2, "sha256": String(repeating: "0", count: 64), "archived": 816_000_000,
                "stamp": stamp, "target": "preview"
            ]
            return try JSONDecoder().decode(ArchiveRecord.self, from: JSONSerialization.data(withJSONObject: value))
        }
        let checkThumbnail = CommandLine.arguments.contains("--check-gallery-space")
        if checkThumbnail {
            let sample = try ArchiveGallerySmoke.installImage(try ArchiveGallerySmoke.markerPNG(),
                                                               named: "Thumbnail pixel fixture.png",
                                                               profile: profile, policy: policy, root: output).0
            rows.insert(sample, at: 2)
        }
        var snapshot = ArchiveController.Snapshot()
        snapshot.policy = policy
        snapshot.replaceRows(rows)
        snapshot.presence[rows[1].id] = .restored
        snapshot.presence[rows[4].id] = .changed
        let controller = ArchiveController(preview: profile, snapshot: snapshot, root: output)
        for (name, width) in [("narrow", 520.0), ("wide", 720.0)] {
            try render(AttachmentArchivePanel(controller: controller, profile: profile).padding(14),
                       size: CGSize(width: width, height: 335),
                       to: output.appendingPathComponent("attachment-archive-\(name).png"))
        }
        try render(ArchiveGallery(controller: controller, profile: profile, policy: policy, findWeChat: true),
                   size: CGSize(width: 650, height: 500), to: output.appendingPathComponent("archive-find-wechat.png"))
        for (name, size) in [("narrow", CGSize(width: 570, height: 470)), ("wide", CGSize(width: 920, height: 650))] {
            let screenshot = output.appendingPathComponent("archive-gallery-\(name).png")
            try render(ArchiveGallery(controller: controller, profile: profile, policy: policy), size: size,
                       to: screenshot)
            if checkThumbnail, name == "wide" {
                try ArchiveGallerySmoke.checkThumbnail(screenshot: screenshot, output: output)
            }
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
        customized.mountName = sample("项目资料", "Project Documents"); customized.readOnly = true
        try render(ProfileEditor(model: empty, draft: ProfileDraft(original: customized, profile: customized, secret: ConnectionSecret(), identityLocked: true)),
                   size: CGSize(width: 640, height: 760), to: output.appendingPathComponent("editor-existing-advanced.png"))
        // A new connection with the fields already filled in, as just before "保存连接".
        try render(ProfileEditor(model: empty, draft: ProfileDraft(original: nil, profile: profile, secret: ConnectionSecret(), identityLocked: false)),
                   size: CGSize(width: 640, height: 760), to: output.appendingPathComponent("editor-filled-sftp.png"))

        var ready = MountSnapshot(phase: .mounted, mountPath: "/tmp/harborleaf-preview/Project", online: true, initialized: true,
                                  pinTotal: 1615, pinReady: 1615, engineVersion: 2)
        ready.bytesUsed = 672_843_418
        var uploading = ready; uploading.queued = 3; uploading.uploading = 1
        uploading.speed = 2_411_724; uploading.bytesTransferred = 148_897_792
        uploading.transferItems = [
            transfer("7f1c0c1e-0000-4a11-9000-000000000011", "assets/banner-draft.png", state: "uploading", bytes: 31_457_280, total: 52_428_800),
            transfer("7f1c0c1e-0000-4a11-9000-000000000012", "notes/meeting.md", state: "queued", bytes: 0, total: 18_240),
            transfer("7f1c0c1e-0000-4a11-9000-000000000013", "assets/product-demo.mov", state: "queued", bytes: 0, total: 734_003_200),
            transfer("7f1c0c1e-0000-4a11-9000-000000000014", "docs/project-plan.pdf", state: "queued", bytes: 0, total: 2_411_724)
        ]
        var offline = ready; offline.online = false; offline.queued = 2
        offline.transferItems = Array(uploading.transferItems.suffix(2))
        var full = ready; full.outOfSpace = true; full.spaceShortfallBytes = 1_288_490_188
        var downloading = ready; downloading.pinTotal = 10; downloading.pinReady = 8
        downloading.missingPins = ["assets/banner-draft.png", "assets/product-demo.mov"]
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

        let item = conflict("92a85ddc-4da0-4a11-9000-000000000002", "notes/handoff.md", serverSize: 18_240, mineSize: 18_911,
                            serverTime: 1_795_390_000, mineTime: 1_795_410_000)
        var conflicted = ready; conflicted.conflicts = 1; conflicted.transferItems = [item]
        let text = sample(
            "# 项目交接\n\n## 交付文件\n将最终图片导出为 PNG，统一放在 assets/final/。\n在项目计划中标出本次交付的版本。\n\n## 后续安排\n把项目链接附在交接说明里。\n请接手的同事确认可以打开这些文件。\n",
            "# Project handoff\n\n## Deliverables\nExport the final images as PNG and place them in assets/final/.\nRecord the delivery version in the project plan.\n\n## Next steps\nAdd the project links to the handoff note.\nAsk the next owner to confirm they can open the files.\n")
        func merge(missingServer: [String] = [], missingMine: [String] = []) -> ConflictMerge {
            ConflictMerge(text: text, summary: sample("合并后的文件保留了服务器上的版本新增的“后续安排”一节，也保留了这台 Mac 上的版本改写过的“交付文件”一节。", "The draft keeps the next steps from the server and the delivery details from this Mac."),
                          notes: [sample("服务器上的版本新增了“后续安排”，这台 Mac 上的版本补充了“导出格式”一行。", "The server added next steps. The local version added the export format.")],
                          missingFromServer: missingServer, missingFromServerCount: missingServer.count,
                          missingFromMine: missingMine, missingFromMineCount: missingMine.count, provider: .claude)
        }
        let scenes: [(String, ConflictMergeState)] = [
            ("merge-loading", .loading), ("merge-ready", .ready(merge())),
            ("merge-missing-lines", .ready(merge(missingServer: ["在周五前把交接说明发给团队。"], missingMine: ["另外导出一份低分辨率预览。", "预览放在 assets/previews/。"]))),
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
        let side = ConflictEvidence.Side(path: "notes/handoff.md", size: 18_240, modifiedAt: 1_795_390_000, complete: true, text: "a\n")
        var mine = side; mine.text = "b\n"; mine.path = item.conflictCopy?.path ?? ""
        model.previewSet(advice: [item.id: .ready(ConflictAdvice(recommendation: .keepBoth, confidence: .high,
            summary: sample("建议两个都留着，或者让 AI 把两个版本合在一起。两边各有对方没有的内容。", "Keep both versions or review a merged draft. Each version contains unique details."),
            reasons: [sample("服务器上的版本多出 12 行，集中在“后续安排”。", "The server has 12 additional lines on next steps."), sample("这台 Mac 上的版本多出 9 行，集中在“交付文件”。", "This Mac has 9 additional lines on deliverables.")], source: .ai(.claude)))],
                         evidence: [item.id: ConflictEvidence(path: "notes/handoff.md", kind: "upload", isDirectory: false, server: side, mine: mine,
                                                              comparison: .different, allowsKeepLocal: true)])
        try render(RecoveryPanel(model: model, profile: profile), size: CGSize(width: 720, height: 600),
                   to: output.appendingPathComponent("recovery-merge-offered.png"))
        model.settings.setAIAdvice(enabled)
    }

    private static func transfer(_ id: String, _ path: String, state: String, bytes: Int64, total: Int64) -> OfflineTransfer {
        OfflineTransfer(id: id, path: path, kind: "upload", state: state, bytes: bytes, total: total, tries: 1)
    }

    /// The lists a batch button opens, drawn from the same steps the app would build.
    private static func renderBatchReviews(_ model: AppModel, _ profile: ConnectionProfile, _ snapshot: MountSnapshot, output: URL) throws {
        let items = snapshot.transferItems.filter { $0.state == "conflict" }
        let size = CGSize(width: 640, height: 580)
        let deletions = ConflictApproval.steps(items, resolution: .keepLocal, deletions: true, readOnly: false, identityBlocked: false)
        let plans: [(String, ConflictBatchPlan)] = [
            ("advice", ConflictBatchPlan(kind: .advice, steps: model.adviceSteps(items, connectionID: profile.id))),
            ("delete", ConflictBatchPlan(kind: .deleteAnyway, steps: deletions)),
            ("use-mac", ConflictBatchPlan(kind: .useMac, steps: ConflictApproval.steps(items, resolution: .keepLocal, deletions: false,
                                                                                   readOnly: false, identityBlocked: false), omitted: 1))
        ]
        for (name, plan) in plans {
            try render(ConflictBatchReview(plan: plan) { _ in }, size: size, to: output.appendingPathComponent("batch-review-\(name).png"))
        }
        try render(ConflictBatchReview(plan: plans[1].1) { _ in }, size: size,
                   to: output.appendingPathComponent("batch-review-delete-dark.png"), appearance: .darkAqua)
        // The bar alone, with AI advice on: no conflict card is drawn, so nothing is asked of an AI.
        let enabled = model.settings.aiAdvice
        model.settings.setAIAdvice(true)
        defer { model.settings.setAIAdvice(enabled) }
        for (label, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            try render(ConflictBatchBar(model: model, profile: profile, snapshot: snapshot, items: items).padding(20).background(Theme.canvas),
                       size: CGSize(width: 712, height: 400), to: output.appendingPathComponent("batch-bar-\(label).png"), appearance: appearance)
        }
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
        var paused = MountSnapshot(phase: .mounted, mountPath: "/tmp/harborleaf-preview/Project", online: false, paused: true,
                                   initialized: true, identityBlocked: true, pinTotal: 1615, pinReady: 1615, engineVersion: 2)
        paused.cached = cached
        let items = [
            conflict("43d42e12-6240-4a11-9000-000000000001", "assets/cover.png", serverSize: 961_063, mineSize: 958_112, serverTime: 1_795_400_000, mineTime: 1_795_300_000),
            conflict("92a85ddc-4da0-4a11-9000-000000000002", "notes/handoff.md", serverSize: 18_240, mineSize: 18_911, serverTime: 1_795_390_000, mineTime: 1_795_410_000),
            conflict("534e07de-b520-4a11-9000-000000000003", "docs/budget.csv", serverSize: 40_112, mineSize: 40_112, serverTime: 1_795_380_000, mineTime: 1_795_370_000),
            conflict("c8213d96-1390-4a11-9000-000000000004", "drafts/old_outline.txt", kind: "delete", serverSize: 2_210, mineSize: 0, serverTime: 1_795_420_000, mineTime: 0)
        ]
        var pausedConflicts = paused
        pausedConflicts.conflicts = 2; pausedConflicts.transferItems = Array(items.prefix(2)); pausedConflicts.queued = 3
        var conflicts = MountSnapshot(phase: .mounted, mountPath: "/tmp/harborleaf-preview/Project", online: true, initialized: true,
                                      pinTotal: 1615, pinReady: 1615, conflicts: 4, transferItems: items, engineVersion: 2)
        conflicts.cached = cached
        var healthy = conflicts
        healthy.conflicts = 0; healthy.transferItems = []
        let claude = ConflictAdvice.Source.ai(.claude)
        // Many conflicts at once, as after deleting a folder of figures that the server still holds.
        let figures = (1...4).map { index in
            conflict("d0a1b2c3-00\(index)0-4a11-9000-00000000001\(index)", "figures/v2/fig4c_panel_\(index).png", kind: "delete",
                     serverSize: Int64(180_000 + index * 9_100), mineSize: 0, serverTime: 1_795_420_000 + Int64(index) * 60, mineTime: 0)
        }
        var many = conflicts
        many.transferItems = items + figures; many.conflicts = many.transferItems.count
        return [
            Scene(name: "paused", snapshot: paused),
            Scene(name: "paused-verifying", snapshot: paused, busy: "正在核对已下载的文件：已核对 1,050 个，共约 1,542 个（303.3 MB）。通过后会自动恢复同步…"),
            Scene(name: "paused-with-changes", snapshot: pausedConflicts, advice: [items[0].id: .compared(.different)]),
            Scene(name: "advice", snapshot: conflicts, advice: [
                items[0].id: .ready(ConflictAdvice(recommendation: .keepRemote, confidence: .medium,
                    summary: "建议用服务器上的版本。两张图大小接近，服务器上的版本改得更晚，这台 Mac 上的版本会保留为副本。",
                    reasons: ["这是图片文件，AI 只能看到大小和修改时间，看不到画面内容。", "服务器上的版本比这台 Mac 上的晚一天修改。"], source: claude)),
                items[1].id: .ready(ConflictAdvice(recommendation: .keepBoth, confidence: .high,
                    summary: "建议两个都留着再手动合并。服务器上的版本新增了“后续安排”一节，这台 Mac 上的版本改写了“交付文件”一节，两边各有对方没有的内容。",
                    reasons: [sample("服务器上的版本多出 12 行，集中在“后续安排”。", "The server has 12 additional lines on next steps."), sample("这台 Mac 上的版本多出 9 行，集中在“交付文件”。", "This Mac has 9 additional lines on deliverables.")], source: claude)),
                items[2].id: .ready(ConflictAdvisor.localAdvice(ConflictEvidence(path: "docs/budget.csv", kind: "upload", isDirectory: false,
                    server: nil, mine: nil, comparison: .identical, allowsKeepLocal: true))!),
                items[3].id: .loading(usingAI: true)
            ]),
            Scene(name: "advice-failed", snapshot: conflicts, advice: [
                items[0].id: .failed("这台 Mac 上的 Codex 版本太旧，ChatGPT 已不再支持。请先把 Codex 更新到最新版，然后再试。"),
                items[1].id: .compared(.different)
            ]),
            Scene(name: "batch", snapshot: many, advice: [
                items[1].id: .ready(ConflictAdvice(recommendation: .keepBoth, confidence: .high,
                    summary: sample("两边各有对方没有的内容，建议两个都留着再手动合并。", "Each side has content the other lacks. Keep both and merge by hand."), reasons: [], source: claude)),
                items[2].id: .ready(ConflictAdvice(recommendation: .keepLocal, confidence: .high,
                    summary: sample("这台 Mac 上的版本补全了第四季度的数字，服务器上的版本只改了表头。", "This Mac's version completes the Q4 figures; the server's only changes the header."), reasons: [], source: claude)),
                items[3].id: .ready(ConflictAdvice(recommendation: .keepRemote, confidence: .low,
                    summary: sample("服务器上的提纲在你删除之后又加了两节，可能还有人在用。", "Two sections were added on the server after you deleted the outline. Someone may still be using it."), reasons: [], source: claude)),
                figures[0].id: .ready(ConflictAdvice(recommendation: .keepRemote, confidence: .medium,
                    summary: sample("服务器上的图在你删除之后重新生成过，建议先保留。", "The figure was regenerated on the server after you deleted it. Keep it for now."), reasons: [], source: claude)),
                figures[1].id: .failed(sample("连不上 Claude。请检查网络后再试。", "Could not reach Claude. Check the network and try again."))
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
