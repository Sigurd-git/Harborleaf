#if DEBUG
import AppKit
import CryptoKit
import HarborleafCore
import ImageIO
import Quartz
import SwiftUI

/// Runs against the SwiftUI grid and the system panel with only an isolated, verified cache fixture.
@MainActor
enum ArchiveGallerySmoke {
    // SwiftUI's native NSButton has no title when its label is drawn in a separate view.
    struct ShortcutMarker: NSViewRepresentable {
        final class Marker: NSView {}
        func makeNSView(context: Context) -> Marker { Marker() }
        func updateNSView(_ nsView: Marker, context: Context) {}
    }
    static func run(output: URL) throws {
        let result: [String: String]
        do {
            result = try exercise(output: output)
        } catch {
            result = ["status": "failed", "stage": "fixture", "detail": error.localizedDescription]
        }
        let data = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: output.appendingPathComponent("archive-gallery-keyboard.json"))
        print("Archive gallery keyboard: \(result["status"] ?? "unknown") [\(result["stage"] ?? "complete")]")
    }

    private static func exercise(output: URL) throws -> [String: String] {
        let root = output.appendingPathComponent("archive-interaction-fixture", isDirectory: true)
        let profile = ConnectionProfile(name: "Archive keyboard check", kind: .webdav, endpoint: "http://127.0.0.1:9/")
        var policy = ArchivePolicy()
        policy.connectionID = profile.id
        policy.sources = [.whatsapp]
        let (row, local) = try installImage(try markerPNG(), named: "Quick Look keyboard fixture.png",
                                            profile: profile, policy: policy, root: root)
        let id = row.id
        var snapshot = ArchiveController.Snapshot()
        snapshot.policy = policy
        snapshot.replaceRows([row])
        snapshot.busy = true
        snapshot.backingUp = true
        let controller = ArchiveController(preview: profile, snapshot: snapshot, root: root)

        let size = CGSize(width: 720, height: 520)
        let window = NSWindow(contentRect: CGRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: ArchiveGallery(controller: controller, profile: profile, policy: policy)
            .harborleafLanguage(.selected))
        window.contentView = host
        window.center()
        let activationPolicy = NSApp.activationPolicy()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        defer {
            previewPanel?.orderOut(nil)
            window.close()
            NSApp.setActivationPolicy(activationPolicy)
        }
        guard wait(timeout: 5, until: { controller.snapshots[profile.id]?.presence[id] != nil }) else {
            return ["status": "failed", "stage": "gallery-load", "detail": "The gallery did not load the selected fixture"]
        }
        guard wait(timeout: 3, until: { window.isKeyWindow }) else {
            return ["status": "blocked", "stage": "gallery-window", "detail": "The gallery loaded the fixture, but the runner did not give its window keyboard focus"]
        }
        guard sendSpace(window) else {
            return ["status": "blocked", "stage": "keyboard-event", "detail": "AppKit declined to create a synthetic key event"]
        }
        guard wait(timeout: 5, until: { controller.snapshots[profile.id]?.previewVersion[id] == 1 }) else {
            return ["status": "failed", "stage": "open-from-space", "detail": controller.snapshots[profile.id]?.previewNotice?.message ?? "The gallery did not retrieve the selected fixture during backup"]
        }
        guard wait(timeout: 6, until: {
            guard let panel = previewPanel, panel.isVisible, let url = panel.currentPreviewItem?.previewItemURL else { return false }
            return url.resolvingSymlinksInPath() == local.resolvingSymlinksInPath()
        }), let panel = previewPanel else {
            return ["status": "failed", "stage": "native-preview", "detail": "The verified fixture was retrieved but its Quick Look item did not become visible"]
        }
        guard sendSpace(panel), wait(timeout: 3, until: { !panel.isVisible }) else {
            return ["status": "failed", "stage": "close-from-space", "detail": "The Quick Look panel stayed visible after the second space"]
        }
        // Exercise the real WeChat shortcut, including focus and typed filename filtering.
        func wechatRow(_ name: String) throws -> ArchiveRecord {
            guard var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(row)) as? [String: Any]
                else { throw HarborleafError.engine("Invalid gallery fixture") }
            json["id"] = UUID().uuidString
            json["source"] = "wechat"
            json["paths"] = ["fixture/msg/file/2026-12/" + name]
            return try JSONDecoder().decode(ArchiveRecord.self, from: JSONSerialization.data(withJSONObject: json))
        }
        let first = try wechatRow("notes.txt"), wanted = try wechatRow("Budget Q4.txt")
        snapshot.replaceRows([row, first, wanted])
        let finder = ArchiveController(preview: profile, snapshot: snapshot, root: root)
        let panelHost = NSHostingView(rootView: AttachmentArchivePanel(controller: finder, profile: profile)
            .padding().harborleafLanguage(.selected))
        window.contentView = panelHost
        window.makeKeyAndOrderFront(nil)
        func descendants(_ view: NSView) -> [NSView] {
            [view] + view.subviews.flatMap { descendants($0) }
        }
        guard wait(timeout: 3, until: {
            let views = descendants(panelHost)
            guard let marker = views.compactMap({ $0 as? ShortcutMarker.Marker }).first,
                  !marker.bounds.isEmpty else { return false }
            let point = marker.convert(NSPoint(x: marker.bounds.midX, y: marker.bounds.midY), to: panelHost)
            guard let button = views.compactMap({ $0 as? NSButton }).first(where: {
                $0.isEnabled && $0.convert($0.bounds, to: panelHost).contains(point)
            }) else { return false }
            button.performClick(nil)
            return true
        }) else {
            return ["status": "failed", "stage": "wechat-shortcut"]
        }
        guard wait(timeout: 4, until: {
            window.attachedSheet?.firstResponder is NSTextView && finder.snapshots[profile.id]?.presence[first.id] != nil
        }), let editor = window.attachedSheet?.firstResponder as? NSTextView else {
            return ["status": "failed", "stage": "wechat-focus"]
        }
        editor.insertText("微信 budget", replacementRange: editor.selectedRange())
        guard wait(timeout: 4, until: { finder.snapshots[profile.id]?.presence[wanted.id] != nil }) else {
            return ["status": "failed", "stage": "wechat-search"]
        }
        return ["status": "passed", "stage": "closed", "detail": "Space toggled Quick Look during backup. Find WeChat Files focused search and selected the matching document."]
    }

    static func markerPNG() throws -> Data {
        let image = NSImage(size: CGSize(width: 320, height: 220), flipped: false) { bounds in
            NSColor(srgbRed: 0.98, green: 0.06, blue: 0.78, alpha: 1).setFill()
            NSBezierPath(rect: bounds).fill()
            NSColor.white.setFill()
            NSBezierPath(ovalIn: bounds.insetBy(dx: 100, dy: 50)).fill()
            return true
        }
        guard let tiff = image.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff),
              let payload = bitmap.representation(using: .png, properties: [:]) else {
            throw HarborleafError.engine("Cannot encode the synthetic gallery image")
        }
        return payload
    }

    static func installImage(_ payload: Data, named fileName: String, profile: ConnectionProfile,
                             policy: ArchivePolicy, root: URL) throws -> (ArchiveRecord, URL) {
        guard var base = profile.serverURL else { throw HarborleafError.engine("Missing gallery fixture endpoint") }
        let manager = FileManager.default
        base.appendPathComponent(policy.directory, isDirectory: true)
        base.appendPathComponent("harborleaf-v1", isDirectory: true)
        let id = UUID()
        let fixture: [String: Any] = [
            "id": id.uuidString, "source": "whatsapp", "paths": ["fixture/ab/cd/" + fileName],
            "bytes": payload.count, "sha256": digest(payload), "archived": 816_000_000,
            "stamp": ["device": 0, "inode": 1, "size": payload.count, "blocks": 1, "links": 1,
                      "mtime": 1_795_390_000, "mnanos": 0, "ctime": 1_795_390_000, "cnanos": 0],
            "target": digest(Data((base.absoluteString + "\u{0}" + profile.username).utf8))
        ]
        let manifest = try JSONSerialization.data(withJSONObject: fixture)
        let row = try JSONDecoder().decode(ArchiveRecord.self, from: manifest)
        let library = root.appendingPathComponent("AttachmentArchive/" + profile.id.uuidString, isDirectory: true)
        let records = library.appendingPathComponent("records", isDirectory: true)
        let cache = library.appendingPathComponent("preview/" + id.uuidString, isDirectory: true)
        let local = cache.appendingPathComponent(fileName)
        try manager.createDirectory(at: records, withIntermediateDirectories: true)
        try manager.createDirectory(at: cache, withIntermediateDirectories: true)
        try manifest.write(to: records.appendingPathComponent(id.uuidString + ".json"))
        try payload.write(to: local)
        return (row, local)
    }

    static func checkThumbnail(screenshot: URL, output: URL) throws {
        let bytes = try Data(contentsOf: screenshot)
        try bytes.write(to: output.appendingPathComponent("archive-gallery-automatic-thumbnail.png"))
        let samples = markerSamples(bytes)
        let appeared = samples >= 32
        let result: [String: Any] = [
            "status": appeared ? "passed" : "failed",
            "markerSamples": samples,
            "detail": appeared ? "The PNG's pixels appeared on the gallery card before any key was sent." : "The PNG's pixels did not appear before preview."
        ]
        let data = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: output.appendingPathComponent("archive-gallery-thumbnail.json"))
        print("Archive gallery automatic thumbnail: \(appeared ? "passed" : "failed") [\(samples) marker samples]")
    }

    private static func markerSamples(_ data: Data) -> Int {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let color = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: color, bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue),
              let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return 0 }
        context.draw(image, in: CGRect(x: 0, y: 0, width: CGFloat(image.width), height: CGFloat(image.height)))
        var count = 0
        for y in stride(from: 0, to: image.height, by: 4) {
            for x in stride(from: 0, to: image.width, by: 4) {
                let offset = y * context.bytesPerRow + x * 4
                if pixels[offset] > 205, pixels[offset + 1] < 75, pixels[offset + 2] > 150 {
                    count += 1
                }
            }
        }
        return count
    }

    private static var previewPanel: QLPreviewPanel? {
        QLPreviewPanel.sharedPreviewPanelExists() ? QLPreviewPanel.shared() : nil
    }

    private static func sendSpace(_ window: NSWindow) -> Bool {
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [],
                                              timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                              context: nil, characters: " ", charactersIgnoringModifiers: " ",
                                              isARepeat: false, keyCode: 49) else { return false }
            NSApp.postEvent(event, atStart: false)
        }
        return true
    }

    private static func wait(timeout: TimeInterval, until condition: () -> Bool) -> Bool {
        let start = ProcessInfo.processInfo.systemUptime
        while !condition(), ProcessInfo.processInfo.systemUptime - start < timeout {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
            if let event = NSApp.nextEvent(matching: .any, until: .distantPast, inMode: .default, dequeue: true) {
                NSApp.sendEvent(event)
            }
        }
        return condition()
    }

    private static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
#endif
