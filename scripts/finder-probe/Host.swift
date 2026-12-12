import AppKit
import Darwin
import Foundation

@main
enum FinderProbeHost {
    static func main() {
        do { try run() }
        catch {
            fputs("Harborleaf Finder probe: \(error.localizedDescription)\n", stderr)
            exit(2)
        }
    }

    static func run() throws {
        var arguments = Array(CommandLine.arguments.dropFirst())
        var testContainer: URL?
        if arguments.first == "--test-container" {
            guard arguments.count >= 3, let path = FinderSnapshot.normalizedPath(arguments[1]), path != "/" else {
                throw failure("--test-container requires an absolute fixture directory and a CLI operation")
            }
            testContainer = URL(fileURLWithPath: path, isDirectory: true)
            arguments.removeFirst(2)
        }
        switch arguments.first {
        case "--prepare":
            guard arguments.count == 2, let path = FinderSnapshot.normalizedPath(arguments[1]) else {
                throw failure("--prepare requires an absolute test directory")
            }
            let container = try testContainer ?? resolveContainer()
            let root = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            var badges: [String: String] = [:]
            for badge in FinderBadge.allCases {
                let file = root.appendingPathComponent("\(badge.rawValue).txt")
                if !FileManager.default.fileExists(atPath: file.path) {
                    try Data("Harborleaf Finder probe: \(badge.rawValue)\n".utf8).write(to: file, options: .withoutOverwriting)
                }
                badges[file.path] = badge.rawValue
            }
            try publish(FinderSnapshot(roots: [path], badges: badges), in: container)
            print("Prepared six local fixtures and published finderSnapshot.json: \(path)")
        case "--snapshot":
            guard arguments.count == 2 else { throw failure("--snapshot requires a JSON file") }
            let snapshot = try JSONDecoder().decode(FinderSnapshot.self,
                                                    from: Data(contentsOf: URL(fileURLWithPath: arguments[1])))
            try publish(snapshot, in: testContainer ?? resolveContainer())
            print("Published finderSnapshot.json")
        case "--state":
            guard arguments.count == 3, let path = FinderSnapshot.normalizedPath(arguments[1]),
                  let badge = FinderBadge(rawValue: arguments[2]) else {
                throw failure("--state ABSOLUTE_FILE ready|downloading|online|pending|conflict|error")
            }
            let container = try testContainer ?? resolveContainer()
            var snapshot = try readSnapshot(in: container)
            guard snapshot.contains(path) else { throw failure("Path is outside snapshot roots") }
            snapshot.badges[path] = badge.rawValue
            try publish(snapshot, in: container)
            print("Published state \(badge.rawValue): \(path)")
        case "--clear":
            try publish(.empty, in: testContainer ?? resolveContainer())
            print("Published empty roots and badges; no commands or events deleted")
        case "--report":
            try report(testContainer: testContainer)
        case "--watch":
            guard arguments.count == 2, let ticks = Int(arguments[1]), (1...10).contains(ticks) else {
                throw failure("--watch requires 1...10 samples, two seconds apart")
            }
            let container = try testContainer ?? resolveContainer()
            for tick in 1...ticks {
                let data = try JSONEncoder().encode(readSnapshot(in: container))
                print(String(decoding: data, as: UTF8.self))
                fflush(stdout)
                if tick < ticks { RunLoop.current.run(until: Date().addingTimeInterval(2)) }
            }
        case "--window", nil:
            guard testContainer == nil else { throw failure("--test-container is only supported for CLI operations") }
            showWindow()
        default:
            throw failure("Use --prepare DIR, --snapshot JSON, --state FILE BADGE, --clear, --report, --watch 1...10, or --window")
        }
    }

    static func publish(_ snapshot: FinderSnapshot, in container: URL) throws {
        let url = container.appendingPathComponent(FinderEnvironment.snapshotFileName)
        try JSONEncoder().encode(snapshot.normalized()).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func readSnapshot(in container: URL? = nil) throws -> FinderSnapshot {
        let directory = try container ?? resolveContainer()
        let url = directory.appendingPathComponent(FinderEnvironment.snapshotFileName)
        do {
            return try JSONDecoder().decode(FinderSnapshot.self, from: Data(contentsOf: url)).normalized()
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return .empty
        }
    }

    static func resolveContainer() throws -> URL {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: FinderEnvironment.appGroup) else {
            throw failure("App group container unavailable")
        }
        return container
    }

    static func report(testContainer: URL?) throws {
        let container = try testContainer ?? resolveContainer()
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let events = try files(in: container.appendingPathComponent("FinderProbeEvents"))
            .map { try decoder.decode(FinderProbeEvents.Event.self, from: Data(contentsOf: $0)) }
            .sorted { $0.timestamp < $1.timestamp }
        let commands = try files(in: container.appendingPathComponent("Commands"))
            .map { try decoder.decode(FinderCommand.self, from: Data(contentsOf: $0)) }
        struct Report: Encodable {
            let appGroup: String
            let container: String
            let usesTestContainer: Bool
            let snapshot: FinderSnapshot
            let eventCounts: [String: Int]
            let events: [FinderProbeEvents.Event]
            let commands: [FinderCommand]
            let visualValidation: String
        }
        let report = Report(appGroup: FinderEnvironment.appGroup, container: container.path,
                            usesTestContainer: testContainer != nil,
                            snapshot: try readSnapshot(in: container),
                            eventCounts: Dictionary(grouping: events, by: \.event).mapValues(\.count),
                            events: events, commands: commands,
                            visualValidation: "pending: requires actual Finder UI evidence")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        print(String(decoding: try encoder.encode(report), as: UTF8.self))
    }

    static func files(in directory: URL) throws -> [URL] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }.sorted { $0.path < $1.path }
    }

    static func showWindow() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 640, height: 240),
                              styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
        window.title = "Harborleaf Finder 0.2 Probe"
        let label = NSTextField(wrappingLabelWithString: "")
        label.frame = NSRect(x: 20, y: 70, width: 600, height: 150)
        window.contentView?.addSubview(label)
        let panelController = ProbePanelController()
        let button = NSButton(title: "打开面板（回调对照）", target: panelController,
                              action: #selector(ProbePanelController.showPanel(_:)))
        button.frame = NSRect(x: 20, y: 20, width: 240, height: 32)
        window.contentView?.addSubview(button)
        func update() {
            let roots = (try? readSnapshot().roots.joined(separator: "\n")) ?? "snapshot error"
            label.stringValue = "\(FinderEnvironment.appGroup)\n\(roots)\n请在真实 Finder 中验证徽标和文件操作菜单；--report 只汇总真实事件。"
        }
        update()
        Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in update() }
        window.makeKeyAndOrderFront(nil)
        withExtendedLifetime(panelController) { app.run() }
    }

    static func failure(_ message: String) -> NSError {
        NSError(domain: "HarborleafFinderProbe", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

private final class ProbePanelController: NSObject {
    @objc func showPanel(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        if let root = try? FinderProbeHost.readSnapshot().roots.first {
            panel.directoryURL = URL(fileURLWithPath: root, isDirectory: true)
        }
        panel.runModal()
    }
}
