import Foundation

/// Included only in the probe build. Events are generated at actual call sites,
/// never by the host and never by invoking Finder callbacks from a test harness.
enum FinderProbeEvents {
    private static let session = UUID()

    struct Event: Codable {
        let id: UUID
        let session: UUID
        let pid: Int32
        let timestamp: Date
        let event: String
        let paths: [String]
        let detail: String
    }

    static func record(_ event: String, paths: [String], detail: String) {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: FinderEnvironment.appGroup) else { return }
        do {
            let directory = container.appendingPathComponent("FinderProbeEvents", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let entry = Event(id: UUID(), session: session, pid: ProcessInfo.processInfo.processIdentifier,
                              timestamp: Date(), event: event, paths: paths, detail: detail)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys]
            let temporary = directory.appendingPathComponent(".\(entry.id).tmp")
            defer { try? FileManager.default.removeItem(at: temporary) }
            guard FileManager.default.createFile(atPath: temporary.path,
                                                contents: try encoder.encode(entry),
                                                attributes: [.posixPermissions: 0o600]) else { return }
            try FileManager.default.moveItem(at: temporary, to: directory.appendingPathComponent("\(entry.id).json"))
        } catch {
            NSLog("CloudMount Finder probe event write failed: %@", error.localizedDescription)
        }
    }
}
