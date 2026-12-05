import AppKit
import Foundation

@main
enum FinderChecks {
    static func main() throws {
        let output = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let root = "/example/Harborleaf"
        let snapshot = FinderSnapshot(roots: [root + "/", root, "relative"], badges: [
            root + "/ready.txt": "ready", root + "/bad.txt": "unknown",
            root + "-outside/ready.txt": "ready", root + "/../escaped.txt": "ready"
        ]).normalized()
        try require(snapshot.roots == [root], "absolute roots normalize and deduplicate")
        try require(snapshot.badges == [root + "/ready.txt": "ready"], "unknown and outside badges removed")
        try require(!snapshot.contains(root + "-outside/file"), "root containment uses path boundaries")
        try require(!snapshot.contains(root + "/../file"), "dot-dot escape rejected")
        try require(FinderSnapshot.normalizedPath("relative") == nil, "relative path rejected")
        try require(FinderSnapshot.normalizedPath("/bad\0path") == nil, "NUL path rejected")
        let selected = snapshot.selectedPaths([
            URL(fileURLWithPath: root + "/ready.txt"), URL(fileURLWithPath: root + "/ready.txt"),
            URL(fileURLWithPath: root + "-outside/file"), URL(string: "https://example.com/file")!
        ])
        try require(selected == [root + "/ready.txt"], "selection filters outside, non-file, duplicates")
        try require(snapshot.badgeIdentifier(for: URL(fileURLWithPath: root + "/missing")) == "", "absent badge clears")
        let changed = FinderSnapshot(roots: [], badges: [:])
        try require(changed.selectedPaths(selected.map { URL(fileURLWithPath: $0) }).isEmpty,
                    "removed roots revoke menu authority")
        let legacy = try JSONDecoder().decode(FinderSnapshot.self, from: Data(#"{"roots":["/example/Harborleaf"],"badges":{}}"#.utf8))
        try require(!legacy.english, "legacy snapshots default to Simplified Chinese")
        var english = snapshot
        english.language = "en"
        let decodedEnglish = try JSONDecoder().decode(FinderSnapshot.self, from: JSONEncoder().encode(english)).normalized()
        try require(decodedEnglish.statusLine(for: [root + "/ready.txt"], stale: false) ==
                    "Status: Downloaded and Available Offline", "English Finder status")
        try require(FinderAction.pin.title(english: true) == "Download to This Mac for Offline Use",
                    "English Finder action")

        try require(legacy.publishedAt == nil && !legacy.isStale(), "snapshot from an older host is never treated as stale")
        let now = Date(timeIntervalSince1970: 1_000_000)
        var timed = FinderSnapshot(roots: [root], badges: [root + "/ready.txt": "ready"],
                                   publishedAt: now.timeIntervalSince1970 - FinderSnapshot.staleAfter + 1,
                                   summaries: [root: "已挂载 · 全部已同步", "/elsewhere": "x", root + "/": "ignored\nline"]).normalized()
        try require(!timed.isStale(now: now) && timed.summaries == [root: "已挂载 · 全部已同步"],
                    "fresh snapshot keeps only single-line summaries of its own roots")
        try require(timed.statusLine(for: [root], stale: false) == "已挂载 · 全部已同步" &&
                    timed.statusLine(for: [root + "/ready.txt"], stale: false) == "当前状态：" + FinderBadge.ready.label(english: false) &&
                    timed.statusLine(for: [root + "/missing"], stale: false) == nil &&
                    timed.statusLine(for: [root, root + "/ready.txt"], stale: false) == nil,
                    "menu status line covers one connection or one item")
        timed.publishedAt = now.timeIntervalSince1970 - FinderSnapshot.staleAfter - 1
        try require(timed.isStale(now: now) && timed.statusLine(for: [root + "/ready.txt"], stale: true)?.contains("没有在运行") == true,
                    "a host that stopped publishing is reported instead of an outdated state")
        timed.publishedAt = now.timeIntervalSince1970 + 3600
        try require(!timed.isStale(now: now), "a clock set backwards does not mark a live host stale")
        let data = try JSONEncoder().encode(snapshot)
        try require(try JSONDecoder().decode(FinderSnapshot.self, from: data) == snapshot, "snapshot Codable roundtrip")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let queueContainer = output.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: queueContainer, withIntermediateDirectories: true)
        for action in FinderAction.allCases {
            let command = FinderCommand(action: action, paths: selected)
            let file = try FinderCommandQueue.enqueue(command, container: queueContainer)
            let decoded = try decoder.decode(FinderCommand.self, from: Data(contentsOf: file))
            try require(file.lastPathComponent == command.id.uuidString + ".json" && decoded.version == 1 &&
                        decoded.id == command.id && decoded.action == action && decoded.paths == selected,
                        "\(action.rawValue) publishes a complete version 1 UUID command")
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            try require((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o600,
                        "\(action.rawValue) command is private (0600)")
        }
        let files = try FileManager.default.contentsOfDirectory(
            at: queueContainer.appendingPathComponent("Commands"), includingPropertiesForKeys: nil)
        try require(files.count == FinderAction.allCases.count && files.allSatisfy { $0.pathExtension == "json" }, "no temporary command files remain")
        do {
            try FinderCommandQueue.enqueue(FinderCommand(action: .pin, paths: []), container: queueContainer)
            throw failure("empty command accepted")
        } catch let error as NSError where error.domain == "HarborleafFinder" {
            print("PASS empty command rejected")
        }
        let symlinkContainer = output.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: symlinkContainer, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: symlinkContainer.appendingPathComponent("Commands"),
                                                   withDestinationURL: queueContainer.appendingPathComponent("Commands"))
        do {
            try FinderCommandQueue.enqueue(FinderCommand(action: .pin, paths: selected), container: symlinkContainer)
            throw failure("symlink command directory accepted")
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain {
            print("PASS symlink command directory rejected")
        }
        for badge in FinderBadge.allCases {
            let image = BadgeImages.image(for: badge)
            guard let bitmap = image.representations.first as? NSBitmapImageRep,
                  let png = bitmap.representation(using: .png, properties: [:]) else {
                throw failure("missing bitmap for \(badge.rawValue)")
            }
            try require(bitmap.pixelsWide == 64 && bitmap.pixelsHigh == 64 && png.count > 100,
                        "\(badge.rawValue) has an encoded 64 × 64 RGBA image")
            try png.write(to: output.appendingPathComponent("\(badge.rawValue).png"), options: .atomic)
        }
        print("PASS code checks complete; no Finder callbacks invoked; UI validation pending")
    }

    static func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw failure(message) }
        print("PASS \(message)")
    }

    static func failure(_ message: String) -> NSError {
        NSError(domain: "FinderChecks", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
