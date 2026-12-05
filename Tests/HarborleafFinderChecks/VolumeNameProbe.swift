import Darwin
import Foundation

/// Explicit, read-only diagnostic for a caller-supplied isolated mount point.
/// Does not enumerate mounts or access remote directory contents.
@main
enum VolumeNameProbe {
    static func main() throws {
        guard CommandLine.arguments.count == 2, CommandLine.arguments[1].hasPrefix("/") else {
            fputs("Usage: volume-name-probe /absolute/isolated/mount\n", stderr)
            exit(2)
        }
        let url = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let values = try url.resourceValues(forKeys: [.volumeNameKey, .volumeLocalizedNameKey,
            .volumeSupportsRenamingKey, .volumeIsLocalKey, .volumeURLKey])
        var fs = statfs()
        guard statfs(url.path, &fs) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        func text<T>(_ field: inout T) -> String {
            withUnsafePointer(to: &field) { $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout<T>.size) { String(cString: $0) } }
        }
        let report: [String: Any] = ["path": url.path, "mountSource": text(&fs.f_mntfromname),
            "mountPoint": text(&fs.f_mntonname), "filesystem": text(&fs.f_fstypename),
            "volumeName": values.volumeName ?? NSNull() as Any,
            "volumeLocalizedName": values.volumeLocalizedName ?? NSNull() as Any,
            "volumeSupportsRenaming": values.volumeSupportsRenaming ?? NSNull() as Any,
            "volumeIsLocal": values.volumeIsLocal ?? NSNull() as Any,
            "volumeURL": values.volume?.path ?? NSNull() as Any]
        let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        print(String(decoding: data, as: UTF8.self))
    }
}
