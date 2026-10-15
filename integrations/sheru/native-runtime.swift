import Foundation
import CryptoKit
import Darwin

/// Written only after the verified host's hook and watcher have started. A
/// marker is evidence of that process instance, never a persistent enabled bit.
enum NativeLoadedMarker {
    private struct Marker: Encodable {
        let version = 1
        let bridgeVersion = "0.2.11"
        let executablePath: String
        let executableSHA256: String
        let bridgeSHA256: String
        let pid: Int32
        let startSeconds: UInt64
        let startMicroseconds: UInt64
    }

    static func publish() {
        guard let executable = Bundle.main.executableURL else { return }
        let library = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/CloudMountSheruBridge.dylib")
        // Confirm the loaded code really came from the expected bundled file.
        var loaded = Dl_info()
        guard let function = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CloudMountSheruInstall"),
              dladdr(function, &loaded) != 0,
              let name = loaded.dli_fname, URL(fileURLWithPath: String(cString: name)).standardizedFileURL == library.standardizedFileURL else { return }
        DispatchQueue.global(qos: .utility).async {
            var info = proc_bsdinfo()
            let pid = getpid()
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, Int32(MemoryLayout<proc_bsdinfo>.size)) == MemoryLayout<proc_bsdinfo>.size,
                  info.pbi_uid == getuid(), let executableHash = digest(executable), let libraryHash = digest(library),
                  Bundle.main.object(forInfoDictionaryKey: "CloudMountNativeBridgeSHA256") as? String == libraryHash else { return }
            let marker = Marker(executablePath: executable.path, executableSHA256: executableHash, bridgeSHA256: libraryHash,
                pid: pid, startSeconds: info.pbi_start_tvsec, startMicroseconds: info.pbi_start_tvusec)
            guard let data = try? JSONEncoder().encode(marker) else { return }
            let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/CloudMount")
            let directory = root.appendingPathComponent("Sheru-runtime")
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let descriptor = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard descriptor >= 0 else { return }
                defer { close(descriptor) }
                var attributes = stat()
                guard fstat(descriptor, &attributes) == 0, attributes.st_uid == getuid(), attributes.st_mode & 0o077 == 0 else { return }
                let temporary = "." + UUID().uuidString
                let file = openat(descriptor, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
                guard file >= 0 else { return }
                defer { close(file); unlinkat(descriptor, temporary, 0) }
                let count = data.withUnsafeBytes { Darwin.write(file, $0.baseAddress, $0.count) }
                guard count == data.count, fsync(file) == 0 else { return }
                _ = renameat(descriptor, temporary, descriptor, "\(pid).json")
            } catch { /* A failed private marker never claims loaded. */ }
        }
    }

    private static func digest(_ url: URL) -> String? {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var attributes = stat()
        guard fstat(descriptor, &attributes) == 0, attributes.st_mode & S_IFMT == S_IFREG, attributes.st_size <= 268_435_456 else { return nil }
        var hash = SHA256()
        do {
            while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty { hash.update(data: chunk) }
            return hash.finalize().map { String(format: "%02x", $0) }.joined()
        } catch { return nil }
    }
}
