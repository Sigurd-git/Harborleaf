import Darwin
import Foundation

enum FinderAction: String, Codable, CaseIterable {
    case pin, unpin, evict, sync, delete

    func title(english: Bool) -> String {
        switch self {
        case .pin: return english ? "Download to This Mac for Offline Use" : "下载到这台 Mac，断网也能用"
        case .unpin: return english ? "Stop Keeping on This Mac" : "不再保留在这台 Mac"
        case .evict: return english ? "Free Up Space on This Mac" : "腾出这台 Mac 的空间"
        case .sync: return english ? "Sync Now" : "立即同步"
        case .delete: return english ? "Delete Permanently…" : "永久删除…"
        }
    }
}

struct FinderCommand: Codable {
    let version: Int
    let id: UUID
    let action: FinderAction
    let paths: [String]
    let createdAt: Date

    init(action: FinderAction, paths: [String]) {
        version = 1
        id = UUID()
        self.action = action
        self.paths = paths
        createdAt = Date()
    }
}

enum FinderCommandQueue {
    static let maximumPaths = 256
    /// Write a private temporary file in Commands, then publish with renameat.
    /// Readers only consume *.json; a failed write never publishes partial JSON.
    @discardableResult
    static func enqueue(_ command: FinderCommand, container: URL, english: Bool = false) throws -> URL {
        guard !command.paths.isEmpty, command.paths.count <= maximumPaths,
              command.paths.allSatisfy({ FinderSnapshot.normalizedPath($0) == $0 }) else {
            throw NSError(domain: "HarborleafFinder", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: english ? "Select up to 256 items in Harborleaf folders." : "请选择 Harborleaf 文件夹里的项目，一次最多 256 个"])
        }
        let directory = container.appendingPathComponent("Commands", isDirectory: true)
        if mkdir(directory.path, 0o700) != 0 && errno != EEXIST { throw posixError() }
        let directoryFD = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directoryFD >= 0 else { throw posixError() }
        defer { close(directoryFD) }
        let temporaryName = ".\(command.id.uuidString).tmp"
        let finalName = "\(command.id.uuidString).json"
        let fileFD = openat(directoryFD, temporaryName,
                            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fileFD >= 0 else { throw posixError() }
        defer {
            close(fileFD)
            unlinkat(directoryFD, temporaryName, 0)
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(command)
        try data.withUnsafeBytes { buffer in
            var written = 0
            while written < buffer.count {
                let count = Darwin.write(fileFD, buffer.baseAddress!.advanced(by: written), buffer.count - written)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw posixError() }
                written += count
            }
        }
        guard fsync(fileFD) == 0 else { throw posixError() }
        guard renameat(directoryFD, temporaryName, directoryFD, finalName) == 0 else { throw posixError() }
        return directory.appendingPathComponent(finalName)
    }

    private static func posixError() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
}
