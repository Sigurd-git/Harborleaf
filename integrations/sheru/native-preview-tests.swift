import AppKit
import QuickLookUI
import ObjectiveC
import Darwin

private final class PreviewMockResolver: NativeOpenResolving {
    var snapshot: NativeOpenStatus
    var identity: String? = "g1"
    var statusCalls = 0, fileCalls = 0, applicationCalls = 0
    var background = true
    var statusError: Error?
    var fileError: Error?
    var afterStatus: (() -> Void)?
    var afterFile: (() -> Void)?
    init(_ status: NativeOpenStatus) { snapshot = status }
    func generation(_ root: String) -> String? { background = background && !Thread.isMainThread; return identity }
    func status(_ item: NativeOpenItem) throws -> NativeOpenStatus {
        background = background && !Thread.isMainThread; statusCalls += 1
        if let statusError { throw statusError }
        afterStatus?(); return snapshot
    }
    func validateFile(_ item: NativeOpenItem) throws {
        background = background && !Thread.isMainThread; fileCalls += 1
        if let fileError { throw fileError }
        afterFile?()
    }
    func application(for url: URL) throws -> URL {
        applicationCalls += 1; throw bridgeError("Preview must never query or open an application")
    }
}
private struct PreviewLocalNode {
    let localURL: URL
    let isDirectory: Bool
}

private class PreviewHookHost: NSViewController {
    var accepted = 0, began = 0, ended = 0
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { accepted += 1; return false }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) { began += 1 }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) { ended += 1 }
}
private final class PreviewHookChild: PreviewHookHost {}
private class PreviewHookOverride: PreviewHookHost {
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { accepted += 10; return false }
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) { began += 10 }
    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) { ended += 10 }
}
private class PreviewHookView: NSView {
    var accepted = 0
    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { accepted += 1; return false }
}
private final class PreviewHookTarget: NativePreviewControlTarget {
    var accepted = 0, began = 0, ended = 0
    weak var lastOwner: NSObject?
    func acceptsControl() -> Bool { accepted += 1; return true }
    func beginControl(_ panel: QLPreviewPanel?, owner: NSObject) { began += 1; lastOwner = owner }
    func endControl(_ panel: QLPreviewPanel?, owner: NSObject) { ended += 1; lastOwner = owner }
}

@main
struct NativePreviewTests {
    static func main() throws {
        var checks = 0
        func check(_ condition: @autoclosure () -> Bool, _ description: String) throws {
            guard condition() else { throw bridgeError("FAIL: " + description) }; checks += 1
        }
        func wait(_ done: () -> Bool) throws {
            let deadline = ProcessInfo.processInfo.systemUptime + 3
            while !done(), ProcessInfo.processInfo.systemUptime < deadline { RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.005)) }
            try check(done(), "background validation completes")
        }
        func key(_ code: UInt16 = 49, modifiers: NSEvent.ModifierFlags = [], repeatKey: Bool = false, type: NSEvent.EventType = .keyDown) -> NSEvent {
            NSEvent.keyEvent(with: type, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0,
                            context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: repeatKey, keyCode: code)!
        }
        try check(NativePreviewShortcut.matches(key()), "plain space is preview shortcut")
        try check(NativePreviewShortcut.matches(key(modifiers: .capsLock)), "caps lock does not block plain space")
        for modifiers: NSEvent.ModifierFlags in [.command, .control, .option, .shift, [.command, .shift]] {
            try check(!NativePreviewShortcut.matches(key(modifiers: modifiers)), "modified space is native")
        }
        try check(!NativePreviewShortcut.matches(key(53)), "Escape is native")
        try check(!NativePreviewShortcut.matches(key(type: .keyUp)), "key up is native")
        // Cover every combination of shortcut modifiers, including Shift plus
        // a forbidden modifier. Arrow events commonly also carry numericPad
        // and function flags; those must not block source-list navigation.
        let shortcutModifiers: [NSEvent.ModifierFlags] = [.command, .control, .option, .shift]
        let arrowFlags: NSEvent.ModifierFlags = [.capsLock, .numericPad, .function]
        for mask in 0..<16 {
            var modifiers: NSEvent.ModifierFlags = []
            for (bit, modifier) in shortcutModifiers.enumerated() where mask & (1 << bit) != 0 {
                modifiers.insert(modifier)
            }
            for incidentalFlags: NSEvent.ModifierFlags in [[], arrowFlags] {
                let flags = modifiers.union(incidentalFlags)
                let context = "modifier mask \(mask), flags \(flags.rawValue)"
                try check(NativePreviewShortcut.matches(key(modifiers: flags)) == (mask == 0),
                          "space accepts only plain shortcut modifiers: \(context)")
                try check(NativePreviewShortcut.escape(key(53, modifiers: flags)) == (mask == 0),
                          "Escape accepts only plain shortcut modifiers: \(context)")
                for code: UInt16 in [123, 124, 125, 126] {
                    try check(NativePreviewShortcut.navigation(key(code, modifiers: flags)) == (mask & 7 == 0),
                              "arrow \(code) allows Shift but rejects command/control/option: \(context)")
                }
            }
        }
        for code: UInt16 in [123, 124, 125, 126] {
            try check(!NativePreviewShortcut.navigation(key(code, type: .keyUp)), "arrow \(code) key up passes through")
            try check(NativePreviewShortcut.navigation(key(code, modifiers: [.shift, .numericPad], repeatKey: true)),
                      "repeated Shift-arrow \(code) remains navigable")
        }
        for code: UInt16 in [0, 36, 48, 49, 53, 115, 119, 116, 121] {
            try check(!NativePreviewShortcut.navigation(key(code)), "non-arrow \(code) is never list navigation")
        }
        for code: UInt16 in [0, 36, 49, 123, 124, 125, 126] {
            try check(!NativePreviewShortcut.escape(key(code)), "non-Escape \(code) cannot close preview")
        }
        try check(!NativePreviewShortcut.escape(key(53, type: .keyUp)), "Escape key up cannot close preview")
        let preview = NativePreview()
        try check(!preview.handle(event: key(53)) && !preview.handle(event: key(modifiers: .command)), "top-level unrelated-event guard does not create panel")
        for (current, delta, count, expected) in [(0, -1, 3, 0), (0, 1, 3, 1), (1, 1, 3, 2), (2, 1, 3, 2), (2, -1, 3, 1)] {
            try check(NativePreviewShortcut.nextIndex(current, delta: delta, count: count) == expected, "left/right navigate bounded multi-file index")
        }
        try check(NativePreviewShortcut.nextIndex(0, delta: 1, count: 0) == nil, "no navigation for empty datasource")
        try check(NativePreviewShortcut.nextIndex(Int.max, delta: 1, count: 3) == nil, "invalid index cannot overflow")
        for (current, delta, count) in [(-1, 1, 3), (3, -1, 3), (0, 1, -1), (0, 0, 3), (0, Int.min, 3), (0, Int.max, 3)] {
            try check(NativePreviewShortcut.nextIndex(current, delta: delta, count: count) == nil,
                      "invalid navigation rejected: index \(current), delta \(delta), count \(count)")
        }
        for delta in [-1, 1] {
            try check(NativePreviewShortcut.nextIndex(0, delta: delta, count: 1) == 0, "single-item navigation stays at zero")
        }
        try check(NativePreviewShortcut.nextIndex(Int.max - 1, delta: 1, count: Int.max) == Int.max - 1,
                  "last valid index clamps without overflow")

        let mount = NativeMount(mountID: UUID(), root: "/tmp/CloudMount Preview", readOnly: true, state: "mounted")
        let first = NativeOpenItem(mount: mount, path: "目录 空格/Figure 1.ai", generation: "g1")
        let second = NativeOpenItem(mount: mount, path: "linked.txt", generation: "g1")
        func status(online: Bool = false, badge: String = "pending", cached: [String: Bool]? = nil,
                    id: UUID? = nil, root: String? = nil, blocked: Bool = false, initialized: Bool = true) -> NativeOpenStatus {
            NativeOpenStatus(mountID: id ?? mount.mountID, root: root ?? mount.root, online: online,
                             initialized: initialized, identityBlocked: blocked, badges: [first.path: badge, second.path: badge], cached: cached)
        }
        try check(NativePreviewShortcut.valid([first, second]), "read-only and multiple extensions are previewable")
        for items in [[], [first, first], Array(repeating: first, count: 257), [NativeOpenItem(mount: mount, path: "../escape", generation: "g1")],
                      [NativeOpenItem(mount: mount, path: "", generation: "g1")], [NativeOpenItem(mount: mount, path: "x", generation: "")]] {
            try check(!NativePreviewShortcut.valid(items), "reject unsafe or excessive selection")
        }
        let fileNode = PreviewLocalNode(localURL: first.url, isDirectory: false)
        let folderNode = PreviewLocalNode(localURL: URL(fileURLWithPath: mount.root + "/folder"), isDirectory: true)
        func captured(_ nodes: [Any]) -> NativeOpenCapture.Result {
            NativeOpenCapture.capture(nodes, mounts: [mount], generation: { _ in "g1" })
        }
        if case .files(let items) = captured([fileNode]) { try check(items == [first], "reuse capture produces exact original namespace") }
        else { throw bridgeError("file capture failed") }
        if case .native = captured([folderNode]) { try check(true, "ordinary Open directory navigation remains native") } else { throw bridgeError("folder intercepted") }
        if case .native = captured([PreviewLocalNode(localURL: URL(fileURLWithPath: "/tmp/unrelated.txt"), isDirectory: false)]) {
            try check(true, "non-CloudMount remains native")
        } else { throw bridgeError("unrelated intercepted") }
        if case .rejected = captured([fileNode, folderNode]) { try check(true, "mixed file/folder never falls back to connector export") }
        else { throw bridgeError("mixed selection accepted") }

        // Capture reads only the supplied node fields. No directory listing,
        // filesystem fixture, application, or Quick Look panel is needed here.
        func previewCaptured(_ nodes: [Any], mounts: [NativeMount]? = nil, roots: [String]? = nil,
                             generation: String? = "g1") -> NativeOpenCapture.Result {
            NativePreviewCapture.capture(nodes, mounts: mounts ?? [mount], roots: roots ?? [mount.root], generation: { _ in generation })
        }
        func checkPreviewFiles(_ nodes: [Any], expected: [NativeOpenItem], description: String) throws {
            guard case .files(let items) = previewCaptured(nodes) else { throw bridgeError("FAIL: " + description) }
            try check(items == expected && NativePreviewShortcut.valid(items), description)
        }
        let folderItem = NativeOpenItem(mount: mount, path: "folder", generation: "g1", isDirectory: true)
        let nestedFolderItem = NativeOpenItem(mount: mount, path: "目录 空格/子目录 #1", generation: "g1", isDirectory: true)
        let nestedFolderNode = PreviewLocalNode(localURL: nestedFolderItem.url, isDirectory: true)
        try checkPreviewFiles([folderNode], expected: [folderItem], description: "preview captures local folder with directory flag and original URL")
        try checkPreviewFiles([nestedFolderNode, folderNode], expected: [nestedFolderItem, folderItem],
                              description: "preview preserves multiple local directories and selection order")
        try checkPreviewFiles([folderNode, fileNode], expected: [folderItem, first], description: "preview accepts folder then file in original order")
        try checkPreviewFiles([fileNode, folderNode], expected: [first, folderItem], description: "preview accepts file then folder in original order")
        try checkPreviewFiles([folderNode, fileNode, folderNode], expected: [folderItem, first],
                              description: "preview deduplicates repeated directories without changing order")
        if case .native = captured([folderNode, nestedFolderNode]) {
            try check(true, "ordinary Open still leaves multiple local directories to native navigation")
        } else { throw bridgeError("FAIL: ordinary Open intercepted directory navigation") }
        try check(!first.isDirectory && folderItem.isDirectory, "NativeOpenItem defaults to file and preserves explicit directory classification")
        if case .native = previewCaptured([]) { try check(true, "empty preview selection remains native") }
        else { throw bridgeError("FAIL: empty preview selection intercepted") }
        let unrelatedFolder = PreviewLocalNode(localURL: URL(fileURLWithPath: mount.root + "-other/folder"), isDirectory: true)
        if case .native = previewCaptured([unrelatedFolder]) { try check(true, "preview root ownership respects path component boundaries") }
        else { throw bridgeError("FAIL: neighboring root claimed") }

        // Collect security failures so a known implementation regression does
        // not hide the remaining capture and lifecycle checks. These assertions
        // still fail the executable; never bless normalization as safe behavior.
        var captureRegressions: [String] = []
        func checkPreviewRejected(_ result: NativeOpenCapture.Result, _ description: String) throws {
            if case .rejected = result { try check(true, description) }
            else { captureRegressions.append(description) }
        }
        for directory in [false, true] {
            let kind = directory ? "directory" : "file"
            let rootNode = PreviewLocalNode(localURL: URL(fileURLWithPath: mount.root), isDirectory: directory)
            try checkPreviewRejected(previewCaptured([rootNode]), "preview rejects mount root classified as \(kind)")
            for path in [".cloudmount-status.json", ".cloudmount-trash", ".cloudmount-trash/receipt", ".cloudmount-internal/child"] {
                let node = PreviewLocalNode(localURL: URL(fileURLWithPath: mount.root + "/" + path), isDirectory: directory)
                try checkPreviewRejected(previewCaptured([node]), "preview rejects synthetic \(kind): \(path)")
            }
            for path in ["folder/../folder", "./folder", "folder//child", ".cloudmount-trash/../folder", "../outside"] {
                let url = URL(fileURLWithPath: mount.root + "/" + path)
                try check(url.path != url.standardizedFileURL.path, "noncanonical \(kind) fixture preserves raw components: \(path)")
                let node = PreviewLocalNode(localURL: url, isDirectory: directory)
                try checkPreviewRejected(previewCaptured([node]), "preview rejects noncanonical \(kind): \(path)")
                if !directory {
                    if case .rejected = captured([node]) { try check(true, "ordinary Open rejects same noncanonical path: \(path)") }
                    else { throw bridgeError("FAIL: ordinary Open accepted noncanonical path") }
                }
            }
        }
        try checkPreviewRejected(previewCaptured([folderNode, unrelatedFolder]), "preview rejects mixed owned and unrelated directories")
        try checkPreviewRejected(previewCaptured([fileNode, unrelatedFolder]), "preview rejects owned file mixed with unrelated directory")
        struct UnclassifiedPreviewNode { let localURL: URL }
        try checkPreviewRejected(previewCaptured([UnclassifiedPreviewNode(localURL: folderItem.url)]), "preview rejects owned node without directory classification")
        try checkPreviewRejected(previewCaptured([folderNode], generation: nil), "preview rejects directory with unavailable mount generation")
        try checkPreviewRejected(previewCaptured([folderNode], mounts: []), "preview rejects historical root with no current mount")
        let unavailableMount = NativeMount(mountID: mount.mountID, root: mount.root, readOnly: true, state: "unmounted")
        try checkPreviewRejected(previewCaptured([folderNode], mounts: [unavailableMount]), "preview rejects unmounted directory")
        try checkPreviewRejected(previewCaptured([folderNode], mounts: [mount, mount]), "preview rejects ambiguous duplicate mounts")
        let overlappingMount = NativeMount(mountID: UUID(), root: mount.root + "/folder", readOnly: true, state: "mounted")
        try checkPreviewRejected(previewCaptured([PreviewLocalNode(localURL: URL(fileURLWithPath: overlappingMount.root + "/child"), isDirectory: true)],
                                                 mounts: [mount, overlappingMount]), "preview rejects directory under overlapping roots")
        try checkPreviewFiles(Array(repeating: folderNode, count: 256), expected: [folderItem], description: "preview accepts 256 nodes before stable deduplication")
        try checkPreviewRejected(previewCaptured(Array(repeating: folderNode, count: 257)), "preview bounds node count before deduplication")

        // Exercise the real descriptor-relative validator against local-only
        // fixtures, including S_IFDIR and symlink rejection. No mount or CLI.
        let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("cloudmount-preview-\(UUID().uuidString)").standardizedFileURL
        try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: fixture) }
        try FileManager.default.createDirectory(at: fixture.appendingPathComponent("folder/child"), withIntermediateDirectories: true)
        try Data("preview fixture".utf8).write(to: fixture.appendingPathComponent("file.txt"))
        try FileManager.default.createSymbolicLink(atPath: fixture.appendingPathComponent("directory-link").path,
                                                  withDestinationPath: fixture.appendingPathComponent("folder").path)
        var filesystem = statfs()
        guard statfs(fixture.path, &filesystem) == 0 else { throw bridgeError("FAIL: preview fixture statfs") }
        let localGeneration = "\(filesystem.f_fsid.val.0):\(filesystem.f_fsid.val.1)"
        let fixtureMount = NativeMount(mountID: UUID(), root: fixture.path, readOnly: true, state: "mounted")
        let actualResolver = NativeOpenResolver()
        for path in ["folder", "folder/child"] {
            try actualResolver.validateFile(NativeOpenItem(mount: fixtureMount, path: path, generation: localGeneration, isDirectory: true))
            try check(true, "real validator accepts explicit directory: \(path)")
        }
        try actualResolver.validateFile(NativeOpenItem(mount: fixtureMount, path: "file.txt", generation: localGeneration))
        try check(true, "real validator retains regular-file default")
        for (path, directory) in [("folder", false), ("file.txt", true), ("directory-link", true), ("directory-link/child", true),
                                  ("folder/../folder", true), (".cloudmount-trash", true), ("", true)] {
            var rejected = false
            do { try actualResolver.validateFile(NativeOpenItem(mount: fixtureMount, path: path, generation: localGeneration, isDirectory: directory)) }
            catch { rejected = true }
            try check(rejected, "real validator rejects type mismatch, symlink or unsafe path: \(path), directory=\(directory)")
        }

        var kernel: String? = "g1"
        let document = NativePreviewItem(first, generation: { _ in kernel })
        try check(document.previewItemURL == first.url && document.previewItemTitle == "Figure 1.ai", "QL item exposes persistent URL and title")
        kernel = "g2"
        try check(document.previewItemURL == nil, "QL item withholds stale URL on remount")
        kernel = "g1"; document.available = false
        try check(document.previewItemURL == nil, "ended session cannot vend URL")
        let session = NativePreviewSession(items: [first, second], window: nil)
        try check(session.numberOfPreviewItems(in: nil) == 2, "multi-file datasource count")
        try check((session.previewPanel(nil, previewItemAt: 1) as? NativePreviewItem)?.item == second, "multi-file datasource preserves order")
        try check(session.previewPanel(nil, previewItemAt: -1) == nil && session.previewPanel(nil, previewItemAt: 2) == nil, "datasource bounds")
        try check(!session.present() && !session.isVisible, "absent source window cannot display panel")
        var endings = 0; session.onEnd = { endings += 1 }; session.close(); session.close()
        try check(endings == 1 && session.items.allSatisfy({ !$0.available }), "session end releases callbacks once and invalidates all items")

        // Retain the actual QL items a renderer could still hold. A replacement
        // must revoke these objects even when their paths remain selected.
        // Nil source windows keep all lifecycle tests independent of QL panels.
        let third = NativeOpenItem(mount: mount, path: "new selection.pdf", generation: "g1")
        let replacingSession = NativePreviewSession(items: [first, second], window: nil)
        let originalItems = replacingSession.items
        var replacementEndings = 0
        replacingSession.onEnd = {
            replacementEndings += 1
            replacingSession.replace([third, first])
        }
        replacingSession.replace([second, third, first])
        try check(originalItems.allSatisfy { !$0.available && $0.previewItemURL == nil },
                  "replacement revokes all retained old QL items, including still-selected paths")
        try check(replacingSession.numberOfPreviewItems(in: nil) == 3, "replacement grows datasource count")
        for (index, expected) in [second, third, first].enumerated() {
            let actual = replacingSession.previewPanel(nil, previewItemAt: index) as? NativePreviewItem
            try check(actual?.item == expected && actual?.available == true, "replacement preserves new order at index \(index)")
            try check(actual.map { item in !originalItems.contains { $0 === item } } == true,
                      "replacement vends a fresh QL item at index \(index)")
        }
        try check(replacingSession.previewPanel(nil, previewItemAt: -1) == nil &&
                  replacingSession.previewPanel(nil, previewItemAt: 3) == nil,
                  "grown datasource rejects both out-of-range indexes")
        let reorderedItems = replacingSession.items
        replacingSession.replace([first, second, third])
        try check(replacingSession.items.map(\.item) == [first, second, third] &&
                  reorderedItems.allSatisfy { !$0.available && $0.previewItemURL == nil },
                  "same-count reorder updates order and revokes previous objects")
        let beforeShrink = replacingSession.items
        replacingSession.replace([second])
        try check(replacingSession.numberOfPreviewItems(in: nil) == 1 &&
                  (replacingSession.previewPanel(nil, previewItemAt: 0) as? NativePreviewItem)?.item == second,
                  "replacement shrinks datasource to the new selection")
        try check(beforeShrink.allSatisfy { !$0.available && $0.previewItemURL == nil } &&
                  replacingSession.previewPanel(nil, previewItemAt: 1) == nil &&
                  replacingSession.previewPanel(nil, previewItemAt: 2) == nil,
                  "shrink revokes previous items and removes formerly valid indexes")
        let currentItems = replacingSession.items
        let excessiveSelection = (0..<257).map { NativeOpenItem(mount: mount, path: "file-\($0).txt", generation: "g1") }
        let invalidReplacements: [[NativeOpenItem]] = [[], [second, second], excessiveSelection,
            [NativeOpenItem(mount: mount, path: "../escape", generation: "g1")],
            [NativeOpenItem(mount: mount, path: "", generation: "g1")],
            [NativeOpenItem(mount: mount, path: "new.txt", generation: "")]]
        for (index, invalid) in invalidReplacements.enumerated() {
            replacingSession.replace(invalid)
            try check(replacingSession.items.count == 1 && replacingSession.items.first === currentItems.first &&
                      currentItems.allSatisfy(\.available),
                      "invalid replacement \(index) preserves existing QL objects and availability")
        }
        try check(replacementEndings == 0, "valid and rejected replacements do not end session")
        replacingSession.close()
        try check(replacementEndings == 1 && replacingSession.items.count == 1 &&
                  replacingSession.items.first === currentItems.first,
                  "replacement from onEnd cannot resurrect closing session")
        replacingSession.replace([third])
        replacingSession.close()
        try check(replacementEndings == 1 && replacingSession.items.count == 1 &&
                  replacingSession.items.first === currentItems.first &&
                  currentItems.allSatisfy { !$0.available && $0.previewItemURL == nil },
                  "late replacement after close cannot change datasource or restore URLs")

        let maximumSession = NativePreviewSession(items: [first], window: nil)
        let beforeMaximum = maximumSession.items
        maximumSession.replace(Array(excessiveSelection.prefix(256)))
        try check(maximumSession.numberOfPreviewItems(in: nil) == 256 && maximumSession.items.allSatisfy(\.available) &&
                  beforeMaximum.allSatisfy { !$0.available && $0.previewItemURL == nil },
                  "maximum 256 distinct replacement items accepted and old items revoked")
        try check((maximumSession.previewPanel(nil, previewItemAt: 255) as? NativePreviewItem)?.item == excessiveSelection[255] &&
                  maximumSession.previewPanel(nil, previewItemAt: 256) == nil,
                  "maximum replacement retains last valid item and rejects next index")
        let maximumItems = maximumSession.items
        maximumSession.replace(excessiveSelection)
        try check(maximumSession.items.count == 256 && zip(maximumSession.items, maximumItems).allSatisfy { $0 === $1 && $0.available },
                  "257 distinct items rejected without invalidating the maximum valid selection")
        maximumSession.close()
        try check(maximumItems.allSatisfy { !$0.available && $0.previewItemURL == nil }, "close revokes every item in maximum selection")

        let anchor = NSResponder(), original = NSResponder(), tail = NSResponder(), relay = NSResponder(), wrapper = NSResponder()
        anchor.nextResponder = original; original.nextResponder = tail
        let link = NativePreviewResponderLink()
        try check(link.attach(relay, after: anchor), "attach responder ahead of original controller")
        try check(anchor.nextResponder === relay && relay.nextResponder === original && original.nextResponder === tail, "original responder chain preserved")
        link.detach()
        try check(anchor.nextResponder === original && relay.nextResponder == nil, "detach restores exactly original successor")
        try check(link.attach(relay, after: anchor), "link can be reused")
        wrapper.nextResponder = relay; anchor.nextResponder = wrapper
        link.detach()
        try check(anchor.nextResponder === wrapper && wrapper.nextResponder === original, "detach preserves another component's inserted responder")
        try check(!link.attach(anchor, after: anchor), "self insertion rejected")
        original.nextResponder = anchor
        try check(!link.attach(relay, after: anchor), "existing responder cycle rejected")
        original.nextResponder = tail
        wrapper.nextResponder = original; anchor.nextResponder = original
        try check(!link.attach(original, after: anchor), "inserting existing successor cannot create cycle")
        weak var retainedSuccessor: NSResponder?
        do {
            let localAnchor = NSResponder(), localRelay = NSResponder()
            let localLink = NativePreviewResponderLink()
            do {
                let saved = NSResponder(); retainedSuccessor = saved; localAnchor.nextResponder = saved
                try check(localLink.attach(localRelay, after: localAnchor), "retain unsafe AppKit successor during splice")
            }
            try check(retainedSuccessor != nil, "saved successor retained until detach")
            // Keep the host's original owning reference alive across restoration.
            let owner = retainedSuccessor
            localLink.detach()
            try check(localAnchor.nextResponder === owner, "retained saved successor restored")
            localAnchor.nextResponder = nil
        }
        try check(retainedSuccessor == nil, "responder splice creates no retention cycle")

        // Exercise genuine ObjC callback dispatch with nil panel: no system
        // preview panel/window is created or any real UI interaction performed.
        NativePreviewControlHooks.install(on: PreviewHookChild.self)
        NativePreviewControlHooks.install(on: PreviewHookChild.self)
        let routed = PreviewHookChild(), unrelated = PreviewHookChild(), superclass = PreviewHookHost()
        let receiver = PreviewHookTarget()
        NativePreviewControlHooks.bind(routed, to: receiver)
        try check(routed.acceptsPreviewPanelControl(nil), "registered host accepts via its real ObjC selector")
        routed.beginPreviewPanelControl(nil); routed.endPreviewPanelControl(nil)
        try check(receiver.accepted == 1 && receiver.began == 1 && receiver.ended == 1 && receiver.lastOwner === routed,
                  "system-facing host callbacks route to session target exactly once")
        try check(routed.accepted == 0 && routed.began == 0 && routed.ended == 0, "registered CloudMount session bypasses host implementation")
        try check(!unrelated.acceptsPreviewPanelControl(nil), "unregistered same-class controller retains native acceptance")
        unrelated.beginPreviewPanelControl(nil); unrelated.endPreviewPanelControl(nil)
        try check(unrelated.accepted == 1 && unrelated.began == 1 && unrelated.ended == 1, "unregistered native callbacks preserved")
        try check(!superclass.acceptsPreviewPanelControl(nil), "inherited method hook does not mutate superclass")
        superclass.beginPreviewPanelControl(nil); superclass.endPreviewPanelControl(nil)
        try check(superclass.began == 1 && superclass.ended == 1, "superclass native control lifecycle preserved")
        NativePreviewControlHooks.unbind(routed, from: receiver)
        try check(!routed.acceptsPreviewPanelControl(nil) && routed.accepted == 1, "unbinding immediately restores original host behavior")
        weak var weakTarget: PreviewHookTarget?
        do {
            let temporary = PreviewHookTarget(); weakTarget = temporary
            NativePreviewControlHooks.bind(routed, to: temporary)
            try check(NativePreviewControlHooks.target(for: routed) === temporary, "bound control target visible")
        }
        try check(weakTarget == nil && NativePreviewControlHooks.target(for: routed) == nil, "associated control route cannot retain session or leak")
        let firstTarget = PreviewHookTarget(), replacementTarget = PreviewHookTarget()
        NativePreviewControlHooks.bind(routed, to: firstTarget)
        NativePreviewControlHooks.bind(routed, to: replacementTarget)
        NativePreviewControlHooks.unbind(routed, from: firstTarget)
        try check(NativePreviewControlHooks.target(for: routed) === replacementTarget, "old session cannot clear a replacement session's route")
        NativePreviewControlHooks.unbind(routed, from: replacementTarget)

        let sourceView = PreviewHookView(), concreteController = PreviewHookOverride()
        let routeTarget = PreviewHookTarget()
        let route = NativePreviewControlHooks.bindRoute([sourceView, concreteController, sourceView], to: routeTarget)
        try check(route.count == 2, "control route deduplicates actual responder and concrete controller")
        try check(sourceView.acceptsPreviewPanelControl(nil), "actual first responder claims before host controller")
        try check(concreteController.acceptsPreviewPanelControl(nil), "concrete subclass override cannot bypass route")
        concreteController.beginPreviewPanelControl(nil); concreteController.endPreviewPanelControl(nil)
        try check(routeTarget.began == 1 && routeTarget.ended == 1 && routeTarget.lastOwner === concreteController,
                  "concrete subclass routes genuine begin/end selector callbacks")
        try check(sourceView.accepted == 0 && concreteController.accepted == 0 && concreteController.began == 0,
                  "registered view and concrete controller never fall through to host callbacks")
        for owner in route { NativePreviewControlHooks.unbind(owner, from: routeTarget) }
        try check(!sourceView.acceptsPreviewPanelControl(nil) && sourceView.accepted == 1,
                  "source view native acceptance restored after end")
        try check(!concreteController.acceptsPreviewPanelControl(nil) && concreteController.accepted == 10,
                  "concrete override restored after end")
        concreteController.beginPreviewPanelControl(nil); concreteController.endPreviewPanelControl(nil)
        try check(concreteController.began == 10 && concreteController.ended == 10,
                  "concrete subclass native lifecycle retained")

        func validate(_ snapshot: NativeOpenStatus, items: [NativeOpenItem]? = nil,
                      setup: ((PreviewMockResolver) -> Void)? = nil, expected: String? = nil, cancel: Bool = false) throws {
            let resolver = PreviewMockResolver(snapshot); setup?(resolver)
            let validator = NativePreviewValidation(resolver: resolver)
            var finished = false, result: Error?, callbackMain = false
            let ticket = validator.check(items ?? [first]) { error in result = error; callbackMain = Thread.isMainThread; finished = true }
            if cancel { ticket.cancel() }
            try wait { finished }
            try check(resolver.background && callbackMain, "all status and file validation background; completion main")
            try check(resolver.applicationCalls == 0, "preview never resolves/launches an external app")
            if let expected { try check(result?.localizedDescription.contains(expected) == true, "specific failure \(expected)") }
            else { try check(result == nil && resolver.fileCalls == (items ?? [first]).count, "safe files all validated before panel") }
        }
        for badge in ["pending", "conflict", "error", "online", "ready", "downloading"] {
            try validate(status(badge: badge, cached: [first.path: true]))
        }
        try validate(status(badge: "ready"))
        try validate(status(online: true, cached: [first.path: false]))
        try validate(status(online: true), items: [first, second])
        try validate(status(badge: "ready", cached: [:]), expected: "完整下载到这台 Mac")
        try validate(status(cached: [first.path: false]), expected: "完整下载到这台 Mac")
        try validate(status(), expected: "完整下载到这台 Mac")
        try validate(status(online: true, id: UUID()), expected: "所在的连接")
        try validate(status(online: true, root: "/wrong"), expected: "所在的连接")
        // Identity-blocked mounts preview complete cached files only.
        try validate(status(badge: "ready", blocked: true))
        try validate(status(badge: "downloading", cached: [first.path: true], blocked: true))
        try validate(status(online: true, cached: [first.path: false], blocked: true), expected: "同步暂停了")
        try validate(status(online: true, blocked: true), expected: "同步暂停了")
        try validate(status(online: true, initialized: false), expected: "所在的连接")
        try validate(status(online: true), setup: { $0.identity = nil }, expected: "重新连接")
        try validate(status(online: true), setup: { r in r.afterStatus = { r.identity = "g2" } }, expected: "重新连接")
        try validate(status(online: true), setup: { r in r.afterFile = { r.identity = "g2" } }, expected: "重新连接")
        try validate(status(online: true), setup: { $0.fileError = bridgeError("文件不存在") }, expected: "文件不存在")
        try validate(status(online: true), setup: { $0.statusError = bridgeError("服务不可用") }, expected: "服务不可用")
        try validate(status(online: true), items: [], expected: "选择无效")
        try validate(status(online: true), expected: "已取消", cancel: true)
        let identityResolver = PreviewMockResolver(status(online: true))
        let identityCheck = NativePreviewValidation(resolver: identityResolver)
        identityResolver.identity = "g2"
        var verified = false, identityError: Error?
        identityCheck.identity([first]) { identityError = $0; verified = true }
        try wait { verified }
        try check(identityError?.localizedDescription.contains("重新连接") == true && identityResolver.statusCalls == 0,
                  "preview completion rechecks identity without content or application access")
        if !captureRegressions.isEmpty {
            print("Native preview: \(checks) checks passed; \(captureRegressions.count) capture regressions failed; no Quick Look panel, GUI or application opened")
            for failure in captureRegressions { print("FAIL: " + failure) }
            throw bridgeError("Preview capture must reject unsafe paths: \(captureRegressions.count) regression failures")
        }
        print("Native preview: \(checks) checks passed; no Quick Look panel, GUI or application opened")
    }
}
