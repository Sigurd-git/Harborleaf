import Foundation
import Darwin

// This command deliberately refuses arbitrary volumes and pre-existing files.
let fm = FileManager.default
func emit(_ value: [String: Any]) {
    let data = try! JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    print(String(data: data, encoding: .utf8)!)
}
func describe(_ error: Error) -> [String: Any] {
    let value = error as NSError
    var result: [String: Any] = ["domain": value.domain, "code": value.code, "description": value.localizedDescription]
    result["userInfo"] = value.userInfo.mapValues { String(describing: $0) }
    if let underlying = value.userInfo[NSUnderlyingErrorKey] as? Error { result["underlying"] = describe(underlying) }
    return result
}
do {
    guard (3...4).contains(CommandLine.arguments.count) else { throw NSError(domain: "probe", code: 1) }
    let root = URL(fileURLWithPath: CommandLine.arguments[1]).standardizedFileURL
    let action = CommandLine.arguments[2]
    guard (root.path.hasPrefix("/private/tmp/cloudmount-trash-probe-") || root.path.hasPrefix("/tmp/cloudmount-trash-probe-")), root.lastPathComponent == "mount",
          try String(contentsOf: root.appendingPathComponent(".trash-probe-marker"), encoding: .utf8) == "isolated-trash-probe\n"
    else { throw NSError(domain: "probe-boundary", code: 1) }
    var filesystem = statfs()
    guard statfs(root.path, &filesystem) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    let type = withUnsafePointer(to: &filesystem.f_fstypename) { pointer in
        pointer.withMemoryRebound(to: CChar.self, capacity: 16) { String(cString: $0) }
    }
    guard type == "nfs" || type == "apfs" else { throw NSError(domain: "probe-boundary", code: 2) }
    var report: [String: Any] = ["action": action, "root": root.path, "filesystem": type,
        "mountFlags": filesystem.f_flags, "mountLocal": (filesystem.f_flags & UInt32(MNT_LOCAL)) != 0]
    let keys: [URLResourceKey] = [.volumeIsLocalKey, .volumeIsReadOnlyKey, .volumeSupportsRenamingKey,
        .volumeSupportsPersistentIDsKey, .volumeSupportsExtendedSecurityKey, .volumeSupportsSymbolicLinksKey,
        .volumeSupportsHardLinksKey, .volumeNameKey, .volumeURLKey]
    for key in keys {
        do { report[key.rawValue] = String(describing: try (root as NSURL).resourceValues(forKeys: [key])[key]) }
        catch { report[key.rawValue] = describe(error) }
    }
    for create in [false, true] {
        do { report["trashURL.create=\(create)"] = try fm.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: root, create: create).path }
        catch { report["trashURL.create=\(create)"] = describe(error) }
    }
    for relative in [".Trashes", ".Trashes/\(getuid())"] {
        var info = stat()
        if lstat(root.appendingPathComponent(relative).path, &info) == 0 {
            report[relative] = ["mode": String(info.st_mode & 0o7777, radix: 8), "uid": info.st_uid, "gid": info.st_gid]
        } else { report[relative] = ["errno": errno] }
    }
    if action == "restore-collision" {
        guard CommandLine.arguments.count == 4 else { throw NSError(domain: "probe", code: 1) }
        let relative = CommandLine.arguments[3]
        guard relative.hasPrefix(".Trashes/\(getuid())/"), !relative.split(separator: "/").contains("..") else { throw NSError(domain: "probe-boundary", code: 3) }
        let target = root.appendingPathComponent(relative)
        let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: target.deletingLastPathComponent().appendingPathComponent("manifest.json"))) as! [String: Any]
        guard let original = manifest["original"] as? String, original == "alpha/same.txt" else { throw NSError(domain: "probe-boundary", code: 4) }
        do {
            try fm.moveItem(at: target, to: root.appendingPathComponent(original))
            report["collisionUnexpectedSuccess"] = true
        } catch { report["collisionError"] = describe(error) }
    }
    if action == "trash" {
        let source = root.appendingPathComponent("probe-\(UUID().uuidString).txt")
        let content = Data("recoverable-trash-probe-\(UUID().uuidString)\n".utf8)
        let fd = open(source.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let count = content.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard count == content.count, fsync(fd) == 0 else { close(fd); throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        close(fd)
        report["source"] = source.path
        do {
            var destination: NSURL?
            try fm.trashItem(at: source, resultingItemURL: &destination)
            report["trashSucceeded"] = true
            guard let target = destination as URL? else { throw NSError(domain: "probe-missing-result", code: 1) }
            report["destination"] = target.path
            report["sourceAbsent"] = !fm.fileExists(atPath: source.path)
            let bytes = try Data(contentsOf: target)
            report["trashBytesMatch"] = bytes == content
            guard bytes == content else { throw NSError(domain: "probe-corrupt", code: 1) }
            try fm.moveItem(at: target, to: source)
            report["restoredBytesMatch"] = try Data(contentsOf: source) == content
            report["trashAbsentAfterRestore"] = !fm.fileExists(atPath: target.path)
        } catch {
            report["trashError"] = describe(error)
            report["sourceStillPresent"] = fm.fileExists(atPath: source.path)
            report["sourceBytesMatch"] = (try? Data(contentsOf: source)) == content
        }
    }
    emit(report)
} catch { emit(["fatal": describe(error)]); exit(1) }
