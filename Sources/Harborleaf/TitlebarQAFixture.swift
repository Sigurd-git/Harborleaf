#if DEBUG
import AppKit
import HarborleafCore
import SwiftUI

@MainActor
enum TitlebarQA {
    static let directory = ProcessInfo.processInfo.environment["HARBORLEAF_TITLEBAR_QA"]
    static let variant = ProcessInfo.processInfo.environment["HARBORLEAF_TITLEBAR_VARIANT"] ?? "baseline"

    static func model() -> AppModel {
        guard directory != nil else { return AppModel() }
        let profile = ConnectionProfile(name: HarborleafLanguage.selected.resolved == .english ? "Lab Files" : "实验室文件", kind: .sftp, remotePath: "/shared/papers/",
                                        openSSH: OpenSSHOptions(host: "lab-server"))
        let snapshot = MountSnapshot(phase: .mounted, mountPath: "/tmp/harborleaf-preview/Lab",
                                     online: true, initialized: true, pinTotal: 10, pinReady: 10, engineVersion: 2)
        return AppModel(previewProfiles: [profile], snapshots: [profile.id: snapshot])
    }

    static func capture(remainingAttempts: Int = 20) {
        guard let directory else { return }
        guard let window = NSApp.windows.first(where: { $0.toolbar != nil }),
              let frameView = window.contentView?.superview else {
            for window in NSApp.windows {
                print("window: \(window.title), visible: \(window.isVisible), toolbar: \(String(describing: window.toolbar))")
            }
            guard remainingAttempts > 0 else { exit(2) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { capture(remainingAttempts: remainingAttempts - 1) }
            return
        }
        let split = findSplit(in: frameView)
        if variant == "transparent" { window.titlebarAppearsTransparent = true }
        let appearance = ProcessInfo.processInfo.environment["HARBORLEAF_TITLEBAR_APPEARANCE"] == "dark"
        window.appearance = NSAppearance(named: appearance ? .darkAqua : .aqua)
        window.setFrameOrigin(.init(x: 30, y: 40))
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        print("window toolbar=\(String(describing: window.toolbar)) titlebarAppearsTransparent=\(window.titlebarAppearsTransparent)")
        dumpViews(frameView, in: frameView)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            save(window, to: directory + "/default")
            split?.setPosition(206, ofDividerAt: 0)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                dumpViews(frameView, in: frameView)
                save(window, to: directory + "/narrow")
                split?.setPosition(300, ofDividerAt: 0)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    dumpViews(frameView, in: frameView)
                    save(window, to: directory + "/wide")
                    exit(0)
                }
            }
        }
    }

    private static func findSplit(in view: NSView) -> NSSplitView? {
        if let split = view as? NSSplitView, split.isVertical && split.subviews.count >= 2 { return split }
        return view.subviews.lazy.compactMap { findSplit(in: $0) }.first
    }

    private static func dumpViews(_ view: NSView, in frameView: NSView, level: Int = 0) {
        guard level <= 8 else { return }
        let name = String(describing: type(of: view))
        if level < 5 || name.contains("Split") || name.contains("Toolbar") || name.contains("Titlebar") {
            print(String(repeating: "  ", count: level) + name + " \(view.convert(view.bounds, to: frameView)) hidden=\(view.isHidden)")
        }
        for child in view.subviews { dumpViews(child, in: frameView, level: level + 1) }
    }

    private static func save(_ window: NSWindow, to path: String) {
        let screenshot = Process()
        screenshot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        screenshot.arguments = ["-x", "-o", "-l", String(window.windowNumber), path + ".png"]
        try? screenshot.run()
        screenshot.waitUntilExit()
        if let frame = window.contentView?.superview, let bitmap = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) {
            frame.cacheDisplay(in: frame.bounds, to: bitmap)
            try? bitmap.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path + "-view.png"))
        }
    }
}
#endif
