import Foundation

public enum RemoteConfiguration {
    /// Config-file values do not change rclone's filesystem name when obscure salts change.
    /// Feed a seekable, already-unlinked descriptor as stdin; never persist credentials.
    public static func configurationInput(profile: ConnectionProfile, obscuredPassword: String, obscuredKeyPassphrase: String) throws -> Data {
        let values = try environment(profile: profile, obscuredPassword: obscuredPassword, obscuredKeyPassphrase: obscuredKeyPassphrase)
        let prefix = "RCLONE_CONFIG_" + profile.remoteName.uppercased() + "_"
        var lines = ["[\(profile.remoteName)]"]
        for key in values.keys.sorted() {
            let value = values[key]!
            guard !value.contains("\n"), !value.contains("\r"), !value.contains("\0") else {
                throw HarborleafError.invalid(L("连接配置不能包含换行或空字符。"))
            }
            // goconfig supports raw backtick values and locates their final closing backtick.
            lines.append(String(key.dropFirst(prefix.count)).lowercased() + " = `" + value + "`")
        }
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }
    public static func environment(profile: ConnectionProfile, obscuredPassword: String, obscuredKeyPassphrase: String) throws -> [String: String] {
        try profile.validate()
        let prefix = "RCLONE_CONFIG_" + profile.remoteName.uppercased() + "_"
        if profile.usesOpenSSH, let ssh = profile.openSSH {
            let values = ["TYPE": "sftp", "SSH": ssh.rcloneCommand,
                          "DISABLE_HASHCHECK": "true", "SHELL_TYPE": "none",
                          "CONCURRENCY": "64", "CHUNK_SIZE": "32Ki", "CONNECTIONS": "0"]
            return Dictionary(uniqueKeysWithValues: values.map { (prefix + $0.key, $0.value) })
        }
        guard let url = profile.serverURL, let host = url.host else { throw HarborleafError.invalid(L("服务器地址无效。")) }
        var values: [String: String] = ["TYPE": profile.kind.rawValue, "USER": profile.username]
        if !obscuredPassword.isEmpty { values["PASS"] = obscuredPassword }
        switch profile.kind {
        case .webdav:
            values["URL"] = url.absoluteString
            values["VENDOR"] = "other"
            // The stock 10 ms shared pacer caps small-file metadata traffic near 100 requests/s.
            // Keep the backend's exponential error backoff while reducing healthy-server delay.
            switch profile.performance {
            case .balanced: values["PACER_MIN_SLEEP"] = "2ms"
            case .throughput: values["PACER_MIN_SLEEP"] = "1ms"
            case .lowMemory: values["PACER_MIN_SLEEP"] = "10ms"
            }
        case .ftp:
            values["HOST"] = host; values["PORT"] = String(url.port ?? 21)
            values["EXPLICIT_TLS"] = String(profile.ftpTLS)
            // Leave the backend's pool unlimited: a cap shared by metadata and transfers can deadlock.
            values["CONCURRENCY"] = "0"
        case .sftp:
            values["HOST"] = host; values["PORT"] = String(url.port ?? 22)
            if !profile.privateKeyPath.isEmpty { values["KEY_FILE"] = expandedPath(profile.privateKeyPath) }
            if !obscuredKeyPassphrase.isEmpty { values["KEY_FILE_PASS"] = obscuredKeyPassphrase }
            if !profile.knownHostsPath.isEmpty { values["KNOWN_HOSTS_FILE"] = expandedPath(profile.knownHostsPath) }
            else { values["HOST_KEYS"] = profile.hostKeys }
            values["DISABLE_HASHCHECK"] = "true" // Avoid spawning a remote shell to hash entire files during browsing.
            values["CONCURRENCY"] = "64"
            values["CHUNK_SIZE"] = "32Ki"
            values["CONNECTIONS"] = "0"
        }
        return Dictionary(uniqueKeysWithValues: values.map { (prefix + $0.key, $0.value) })
    }

    public static func serveArguments(profile: ConnectionProfile, paths: AppPaths, nfsPort: UInt16, rcPort: UInt16) -> [String] {
        let mode = profile.performance
        var arguments = [
            "serve", "nfs", profile.remote, "--config", "/dev/stdin",
            "--addr", "127.0.0.1:\(nfsPort)", "--rc", "--rc-addr", "127.0.0.1:\(rcPort)",
            "--cache-dir", paths.cache(profile.id).path,
            "--vfs-cache-mode", "full", "--vfs-write-back", "2s", "--vfs-handle-caching", "1s",
            "--vfs-cache-max-size", "\(profile.cacheGiB)G", "--vfs-cache-min-free-space", "2G",
            "--vfs-cache-max-age", "168h", "--vfs-cache-poll-interval", "30s",
            "--dir-cache-time", "\(profile.directoryCacheSeconds)s", "--poll-interval", "0",
            "--buffer-size", "\(mode.bufferMiB)M", "--vfs-read-ahead", "\(mode.readAheadMiB)M",
            "--vfs-read-chunk-size", "16M", "--vfs-read-chunk-size-limit", "128M",
            "--vfs-read-chunk-streams", "\(mode.readStreams)",
            "--transfers", "\(mode.transfers)", "--checkers", "\(mode.transfers * 2)",
            "--contimeout", "15s", "--timeout", "1m", "--low-level-retries", "10",
            "--nfs-cache-type", "disk", "--nfs-cache-dir", paths.cache(profile.id).appendingPathComponent("nfs-handles").path,
            "--log-level", "INFO", "--stats", "0"
        ]
        if profile.readOnly { arguments.append("--read-only") }
        return arguments
    }
}

public enum CacheInspector {
    /// Dirty metadata, missing metadata, or unreadable metadata must block destructive actions.
    public static func hasPendingWrites(in cache: URL) throws -> Bool {
        let meta = cache.appendingPathComponent("vfsMeta", isDirectory: true)
        guard FileManager.default.fileExists(atPath: meta.path) else {
            let data = cache.appendingPathComponent("vfs", isDirectory: true)
            if let enumerator = FileManager.default.enumerator(at: data, includingPropertiesForKeys: [.isRegularFileKey]) {
                for case let url as URL in enumerator {
                    if try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true { return true }
                }
            }
            return false
        }
        var readError: Error?
        guard let enumerator = FileManager.default.enumerator(at: meta, includingPropertiesForKeys: [.isRegularFileKey],
            errorHandler: { _, error in readError = error; return false }) else {
            throw HarborleafError.pending(L("无法读取写回缓存，请保留连接并查看日志。"))
        }
        for case let url as URL in enumerator {
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            do {
                let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
                guard let dirty = dirtyState(object) else {
                    throw HarborleafError.pending(L("缓存元数据缺少可识别的写回状态。"))
                }
                if dirty { return true }
            } catch { throw HarborleafError.pending(L("缓存元数据无法读取：\(url.lastPathComponent)。请保留缓存以便恢复。")) }
        }
        if let readError { throw readError }
        let dataRoot = cache.appendingPathComponent("vfs", isDirectory: true)
        if FileManager.default.fileExists(atPath: dataRoot.path), let dataFiles = FileManager.default.enumerator(at: dataRoot, includingPropertiesForKeys: [.isRegularFileKey],
            errorHandler: { _, error in readError = error; return false }) {
            for case let url as URL in dataFiles {
                guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
                let relative = String(url.path.dropFirst(dataRoot.path.count + 1))
                if !FileManager.default.fileExists(atPath: meta.appendingPathComponent(relative).path) { return true }
            }
        }
        if let readError { throw readError }
        return false
    }
    private static func dirtyState(_ object: Any) -> Bool? {
        var states: [Bool] = []
        if let dictionary = object as? [String: Any] {
            for (key, value) in dictionary {
                if key.lowercased() == "dirty", let flag = value as? Bool { states.append(flag) }
                else if let flag = dirtyState(value) { states.append(flag) }
            }
        }
        if let array = object as? [Any] { states += array.compactMap { dirtyState($0) } }
        return states.isEmpty ? nil : states.contains(true)
    }
}
