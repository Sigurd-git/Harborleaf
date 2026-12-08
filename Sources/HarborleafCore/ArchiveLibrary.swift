import Darwin
import Foundation

public enum ArchivePresence: Sendable {
    case original, missing, changed, inaccessible
}

public actor ArchiveLibrary {
    private let root: URL, home: URL
    private let manager = FileManager.default
    private var running = false
    private let encoder: JSONEncoder = {
        let value = JSONEncoder()
        value.outputFormatting = [.sortedKeys]
        return value
    }()
    private var objects: URL { root.appendingPathComponent("records", isDirectory: true) }
    private var cache: URL { root.appendingPathComponent("preview", isDirectory: true) }
    private var policyURL: URL { root.appendingPathComponent("policy.json") }
    private var attemptURL: URL { root.appendingPathComponent("last-attempt.json") }
    private var operations: URL { root.appendingPathComponent("releases", isDirectory: true) }
    private var observed: URL { root.appendingPathComponent("observed", isDirectory: true) }
    private struct Observation: Codable {
        let stamp: ArchiveStamp
        let recordID: UUID
    }
    private struct PendingRelease: Codable {
        let entry: ArchiveRecord
        let original: ArchiveStamp
    }

    public init(paths: AppPaths, connectionID: UUID, home: URL = FileManager.default.homeDirectoryForCurrentUser) {
        self.init(root: paths.root.appendingPathComponent("AttachmentArchive/\(connectionID.uuidString)", isDirectory: true), home: home)
    }
    init(root: URL, home: URL) { self.root = root; self.home = home }

    public func policy() throws -> ArchivePolicy? {
        try ArchiveFiles.file(policyURL).map { _ in try JSONDecoder().decode(ArchivePolicy.self, from: Data(contentsOf: policyURL)) }
    }
    public func save(_ policy: ArchivePolicy) throws {
        try policy.validate()
        try protectedAtomicWrite(encoder.encode(policy), to: policyURL)
    }
    public func lastAttempt() throws -> Date? {
        try ArchiveFiles.file(attemptURL).map { _ in try JSONDecoder().decode(Date.self, from: Data(contentsOf: attemptURL)) }
    }
    public func scan(_ policy: ArchivePolicy, now: Date = Date()) throws -> ArchiveListing {
        try ArchiveFiles.scan(home, policy, now: now)
    }
    public func records() throws -> [ArchiveRecord] {
        guard manager.fileExists(atPath: objects.path) else { return [] }
        _ = try ArchiveFiles.directory(objects)
        return try manager.contentsOfDirectory(at: objects, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
            .filter { $0.pathExtension == "json" }
            .map {
                guard try ArchiveFiles.file($0) != nil else { throw ArchiveError.invalid }
                let row = try JSONDecoder().decode(ArchiveRecord.self, from: Data(contentsOf: $0))
                guard $0.deletingPathExtension().lastPathComponent == row.id.uuidString else { throw ArchiveError.invalid }
                try row.validate(row.target)
                return row
            }.sorted { ($0.archived, $0.id.uuidString) > ($1.archived, $1.id.uuidString) }
    }
    public func presence(_ record: ArchiveRecord) -> ArchivePresence {
        do {
            let urls = try destinations(record)
            let stamps = try urls.map(ArchiveFiles.file)
            guard stamps.allSatisfy({ $0 != nil }) else { return .missing }
            guard stamps.allSatisfy({ $0?.size == record.bytes }) else { return .changed }
            // For display only. Restore/release verify bytes independently.
            return .original
        } catch { return .inaccessible }
    }
    public func records(policy: ArchivePolicy, profile: ConnectionProfile) throws -> [ArchiveRecord] {
        let identity = try location(policy, profile).identity
        return try records().filter { $0.target == identity }
    }

    public func backup(_ policy: ArchivePolicy, profile: ConnectionProfile, secret: ConnectionSecret) async throws -> ArchiveRunReport {
        let location = try location(policy, profile)
        return try await backup(policy, identity: location.identity, remote: ArchiveWebDAV(location, profile: profile, secret: secret))
    }

    func backup(_ policy: ArchivePolicy, identity: String, remote: any ArchiveRemote, now: Date = Date()) async throws -> ArchiveRunReport {
        try begin()
        defer { running = false }
        try protectedAtomicWrite(encoder.encode(now), to: attemptURL)
        let listing = try scan(policy, now: now)
        var report = ArchiveRunReport()
        report.issues = listing.issues
        // Nothing is sent if the rule did not match any attachments.
        guard !listing.candidates.isEmpty else { return report }
        let versions = try records().filter { $0.target == identity }
        var previous: [String: [ArchiveRecord]] = [:]
        for entry in versions {
            previous[entry.source.rawValue + "/" + entry.paths[0], default: []].append(entry)
        }
        var prepared = false
        for candidate in listing.candidates {
            try Task.checkCancellation()
            let prior = previous[candidate.id, default: []].filter { $0.paths == candidate.paths }
            if try prior.contains(where: { $0.stamp == candidate.stamp }) || observation(candidate, identity: identity, existing: Set(prior.map(\.id))) {
                report.unchanged += 1
                continue
            }
            if !prepared { try await remote.prepare(); prepared = true }
            do {
                if try await archive(candidate, target: identity, prior: prior, remote: remote) { report.uploaded += 1 }
                else { report.unchanged += 1 }
            } catch is CancellationError { throw CancellationError() }
            catch {
                report.issues.append(candidate.filename + ": " + error.localizedDescription)
                // Transport/auth/server failures usually affect every remaining row.
                // Stop this pass; completed rows were already persisted.
                if error is URLError { break }
                if case ArchiveError.response = error { break }
            }
        }
        return report
    }

    private func observationURL(_ item: ArchiveCandidate, identity: String) -> URL {
        observed.appendingPathComponent(ArchiveFiles.key(Data((identity + "\u{0}" + item.id).utf8)) + ".json")
    }
    private func observation(_ item: ArchiveCandidate, identity: String, existing: Set<UUID>) throws -> Bool {
        let file = observationURL(item, identity: identity)
        guard try ArchiveFiles.file(file) != nil else { return false }
        let value = try JSONDecoder().decode(Observation.self, from: Data(contentsOf: file))
        return value.stamp == item.stamp && existing.contains(value.recordID)
    }
    private func archive(_ item: ArchiveCandidate, target: String, prior: [ArchiveRecord], remote: any ArchiveRemote) async throws -> Bool {
        let stage = try workingDirectory()
        defer { try? manager.removeItem(at: stage) }
        let payload = stage.appendingPathComponent("payload")
        let root = item.source.root(home)
        for path in item.paths {
            let file = root.appendingPathComponent(path)
            _ = try ArchiveFiles.directory(file.deletingLastPathComponent())
            guard try ArchiveFiles.file(file) == item.stamp else { throw ArchiveError.changed }
        }
        let source = root.appendingPathComponent(item.paths[0])
        let (sha, size) = try ArchiveFiles.digest(source, expected: item.stamp, copy: payload)
        if let match = prior.first(where: { $0.sha256 == sha && $0.bytes == size }) {
            do {
                _ = try await verifiedObject(sha, sha: sha, size: size, remote: remote, in: stage)
                let entry = Observation(stamp: item.stamp, recordID: match.id)
                try protectedAtomicWrite(encoder.encode(entry), to: observationURL(item, identity: target))
                return false
            } catch ArchiveError.response(_, 404) { /* Re-create a missing remote copy from the unchanged original. */ }
        }
        try await remote.put(payload, at: objectPath(sha), sha: sha, size: size)
        let stamp = item.stamp
        let seed = try encoder.encode([target, item.source.rawValue, sha, stamp.key,
                                       String(stamp.mtime), String(stamp.mnanos), String(stamp.ctime), String(stamp.cnanos), String(stamp.links)] + item.paths)
        let bytes = Array(ArchiveFiles.key(seed))
        let key = String(bytes.prefix(8)) + "-" + String(bytes[8..<12]) + "-" + String(bytes[12..<16]) +
            "-" + String(bytes[16..<20]) + "-" + String(bytes[20..<32])
        guard let id = UUID(uuidString: key) else { throw ArchiveError.invalid }
        let row = ArchiveRecord(id: id, source: item.source, paths: item.paths, bytes: size, sha256: sha,
                                archived: stamp.date, stamp: stamp, target: target)
        let data = try encoder.encode(row), manifest = stage.appendingPathComponent("record")
        try protectedAtomicWrite(data, to: manifest)
        try await remote.put(manifest, at: manifestPath(row.id), sha: ArchiveFiles.key(data), size: Int64(data.count))
        try insert(row)
        return true
    }

    public func rebuild(_ policy: ArchivePolicy, profile: ConnectionProfile, secret: ConnectionSecret) async throws -> Int {
        let location = try location(policy, profile)
        return try await rebuild(identity: location.identity, remote: ArchiveWebDAV(location, profile: profile, secret: secret))
    }
    func rebuild(identity: String, remote: any ArchiveRemote) async throws -> Int {
        try begin()
        defer { running = false }
        let stage = try workingDirectory()
        defer { try? manager.removeItem(at: stage) }
        let existing = Set(try records().filter { $0.target == identity }.map(\.id))
        var restored = 0
        for id in try await remote.manifestIDs() where !existing.contains(id) {
            let url = try await remote.fetch(manifestPath(id), into: stage)
            defer { try? manager.removeItem(at: url) }
            guard let stamp = try ArchiveFiles.file(url), stamp.size < 1_048_576 else { throw ArchiveError.invalid }
            let row = try JSONDecoder().decode(ArchiveRecord.self, from: Data(contentsOf: url))
            try row.validate(identity)
            guard row.id == id else { throw ArchiveError.invalid }
            try insert(row)
            restored += 1
        }
        return restored
    }

    public func openTemporary(_ row: ArchiveRecord, policy: ArchivePolicy, profile: ConnectionProfile, secret: ConnectionSecret) async throws -> URL {
        let location = try location(policy, profile)
        try row.validate(location.identity)
        return try await openTemporary(row, remote: ArchiveWebDAV(location, profile: profile, secret: secret))
    }
    func openTemporary(_ row: ArchiveRecord, remote: any ArchiveRemote, now: Date = Date()) async throws -> URL {
        try begin()
        defer { running = false }
        let folder = cache.appendingPathComponent(row.id.uuidString, isDirectory: true)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = try ArchiveFiles.directory(folder)
        let target = folder.appendingPathComponent(row.filename)
        if try ArchiveFiles.file(target) == nil {
            let stage = try workingDirectory()
            defer { try? manager.removeItem(at: stage) }
            let downloaded = try await verifiedObject(row.sha256, sha: row.sha256, size: row.bytes, remote: remote, in: stage)
            try manager.moveItem(at: downloaded, to: target)
        }
        guard try ArchiveFiles.digest(target) == (row.sha256, row.bytes) else { throw ArchiveError.checksum }
        try manager.setAttributes([.modificationDate: now], ofItemAtPath: folder.path)
        return target
    }
    public func trimCache(hours: Int, now: Date = Date()) throws {
        guard !running, (1...720).contains(hours), manager.fileExists(atPath: cache.path) else { return }
        _ = try ArchiveFiles.directory(cache)
        for folder in try manager.contentsOfDirectory(at: cache, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey], options: [.skipsHiddenFiles]) {
            let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey])
            guard UUID(uuidString: folder.lastPathComponent) != nil, values.isDirectory == true, values.isSymbolicLink != true,
                  let date = values.contentModificationDate, now.timeIntervalSince(date) >= Double(hours) * 3600,
                  let id = UUID(uuidString: folder.lastPathComponent) else { continue }
            let manifest = objects.appendingPathComponent(id.uuidString + ".json")
            guard try ArchiveFiles.file(manifest) != nil else { continue }
            let row = try JSONDecoder().decode(ArchiveRecord.self, from: Data(contentsOf: manifest))
            try row.validate(row.target)
            let files = try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            // If a viewer or the user edited or added anything, leave it alone.
            guard files.count == 1, files[0].lastPathComponent == row.filename,
                  (try? ArchiveFiles.file(files[0])) != nil else { continue }
            if let digest = try? ArchiveFiles.digest(files[0]), digest == (row.sha256, row.bytes) {
                try manager.removeItem(at: folder)
            }
        }
    }

    public func restore(_ row: ArchiveRecord, policy: ArchivePolicy, profile: ConnectionProfile, secret: ConnectionSecret) async throws {
        let location = try location(policy, profile)
        try row.validate(location.identity)
        try await restore(row, remote: ArchiveWebDAV(location, profile: profile, secret: secret))
    }
    func restore(_ row: ArchiveRecord, remote: any ArchiveRemote) async throws {
        try begin()
        defer { running = false }
        let stage = try workingDirectory()
        defer { try? manager.removeItem(at: stage) }
        let download = try await verifiedObject(row.sha256, sha: row.sha256, size: row.bytes, remote: remote, in: stage)
        let paths = try destinations(row)
        var existing: [URL] = [], missing: [URL] = []
        for path in paths {
            _ = try ArchiveFiles.directory(path.deletingLastPathComponent())
            if try ArchiveFiles.file(path) != nil {
                guard try ArchiveFiles.digest(path) == (row.sha256, row.bytes) else { throw ArchiveError.conflict }
                existing.append(path)
            } else { missing.append(path) }
        }
        guard let first = missing.first else { return }
        // No use of rename-overwrite: link acts as atomic create-if-absent on APFS.
        var created: [(URL, String)] = []
        let scratch = first.deletingLastPathComponent().appendingPathComponent(".harborleaf-restore-" + UUID().uuidString)
        defer { try? manager.removeItem(at: scratch) }
        do {
            let basis: URL
            if let already = existing.first {
                basis = already
            } else {
                _ = try ArchiveFiles.digest(download, copy: scratch)
                try manager.setAttributes([.modificationDate: row.modified], ofItemAtPath: scratch.path)
                basis = scratch
            }
            guard let stamp = try ArchiveFiles.file(basis), try ArchiveFiles.digest(basis, expected: stamp) == (row.sha256, row.bytes) else { throw ArchiveError.changed }
            for path in missing {
                _ = try ArchiveFiles.directory(path.deletingLastPathComponent())
                guard link(basis.path, path.path) == 0 else { throw ArchiveError.conflict }
                created.append((path, stamp.key))
            }
            for path in paths {
                guard try ArchiveFiles.file(path)?.key == stamp.key else { throw ArchiveError.changed }
            }
        } catch {
            for (url, key) in created where (try? ArchiveFiles.file(url)?.key) == key { _ = unlink(url.path) }
            throw error
        }
    }

    public func release(_ row: ArchiveRecord, policy: ArchivePolicy, profile: ConnectionProfile, secret: ConnectionSecret, external: URL,
                        canRelease: @Sendable () async -> Bool) async throws -> Int64 {
        let location = try location(policy, profile)
        try row.validate(location.identity)
        return try await release(row, remote: ArchiveWebDAV(location, profile: profile, secret: secret), external: external, canRelease: canRelease)
    }
    func release(_ row: ArchiveRecord, remote: any ArchiveRemote, external: URL,
                 canRelease: @Sendable () async -> Bool, checkExternal: Bool = true) async throws -> Int64 {
        try begin()
        defer { running = false }
        guard await canRelease() else { throw ArchiveError.changed }
        let locations = try destinations(row)
        let parent = locations[0].deletingLastPathComponent()
        for url in locations { _ = try ArchiveFiles.directory(url.deletingLastPathComponent()) }
        guard let stamp = try ArchiveFiles.file(locations[0]), stamp.links == locations.count,
              try locations.allSatisfy({ try ArchiveFiles.file($0) == stamp }),
              try ArchiveFiles.digest(locations[0], expected: stamp) == (row.sha256, row.bytes)
        else { throw ArchiveError.changed }

        let outside = try ArchiveFiles.directory(external)
        if checkExternal {
            var volume = statfs()
            let resolved = external.standardizedFileURL.path
            guard resolved.hasPrefix("/Volumes/"), statfs(resolved, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0,
                  outside.st_dev != stamp.device
            else { throw ArchiveError.independentCopy }
            let sourceDisk = try locations[0].resourceValues(forKeys: [.volumeIdentifierKey]).volumeIdentifier
            let copyDisk = try external.resourceValues(forKeys: [.volumeIsInternalKey, .volumeIsRemovableKey, .volumeIsEjectableKey, .volumeIdentifierKey])
            guard copyDisk.volumeIsInternal == false,
                  let copyID = copyDisk.volumeIdentifier,
                  let sourceID = sourceDisk, !sourceID.isEqual(copyID)
            else { throw ArchiveError.independentCopy }
        }
        let stage = try workingDirectory()
        defer { try? manager.removeItem(at: stage) }
        let download = try await verifiedObject(row.sha256, sha: row.sha256, size: row.bytes, remote: remote, in: stage)
        let remoteManifest = try await remote.fetch(manifestPath(row.id), into: stage)
        guard let manifestSize = try ArchiveFiles.file(remoteManifest)?.size, manifestSize < 1_048_576,
              try JSONDecoder().decode(ArchiveRecord.self, from: Data(contentsOf: remoteManifest)) == row
        else { throw ArchiveError.checksum }
        let copyRoot = external.appendingPathComponent("Harborleaf-Archive", isDirectory: true)
        try manager.createDirectory(at: copyRoot, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        _ = try ArchiveFiles.directory(copyRoot)
        let copyFolder = copyRoot.appendingPathComponent(row.id.uuidString, isDirectory: true)
        try manager.createDirectory(at: copyFolder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        _ = try ArchiveFiles.directory(copyFolder)
        let copyFile = copyFolder.appendingPathComponent("attachment")
        let copyManifest = copyFolder.appendingPathComponent("record.json")
        try externalCopy(download, to: copyFile)
        try externalCopy(remoteManifest, to: copyManifest)
        guard try ArchiveFiles.digest(copyFile) == (row.sha256, row.bytes),
              try JSONDecoder().decode(ArchiveRecord.self, from: Data(contentsOf: copyManifest)) == row,
              await canRelease(), try locations.allSatisfy({ try ArchiveFiles.file($0) == stamp })
        else { throw ArchiveError.changed }

        // Keep a hard link until every source pathname has been removed. When
        // interrupted, the recovery link remains a full, local copy.
        let held = parent.appendingPathComponent(".harborleaf-held-" + row.id.uuidString)
        let journal = operations.appendingPathComponent(row.id.uuidString + ".json")
        guard try ArchiveFiles.file(journal) == nil, try ArchiveFiles.file(held) == nil else { throw ArchiveError.conflict }
        try protectedAtomicWrite(encoder.encode(PendingRelease(entry: row, original: stamp)), to: journal)
        guard link(locations[0].path, held.path) == 0 else {
            try? manager.removeItem(at: journal)
            throw ArchiveError.conflict
        }
        var removed: [URL] = []
        do {
            for url in locations {
                _ = try ArchiveFiles.directory(url.deletingLastPathComponent())
                guard let current = try ArchiveFiles.file(url), current.key == stamp.key,
                      current.mtime == stamp.mtime, current.mnanos == stamp.mnanos, current.size == stamp.size,
                      renameatx_np(AT_FDCWD, url.path, AT_FDCWD, held.path + "-" + String(removed.count), UInt32(RENAME_EXCL)) == 0
                else { throw ArchiveError.changed }
                removed.append(url)
            }
            for index in removed.indices {
                let temp = URL(fileURLWithPath: held.path + "-" + String(index))
                guard try ArchiveFiles.file(temp)?.key == stamp.key else { throw ArchiveError.changed }
            }
        } catch {
            var returned = true
            for (index, url) in removed.enumerated() {
                if renameatx_np(AT_FDCWD, held.path + "-" + String(index), AT_FDCWD, url.path, UInt32(RENAME_EXCL)) != 0 { returned = false }
            }
            if returned, unlink(held.path) == 0 { try? manager.removeItem(at: journal) }
            throw error
        }
        for index in removed.indices {
            guard unlink(held.path + "-" + String(index)) == 0 else { throw ArchiveError.changed }
        }
        guard unlink(held.path) == 0 else { throw ArchiveError.changed }
        try manager.removeItem(at: journal)
        return stamp.blocks * 512
    }

    public func interruptedReleases(policy: ArchivePolicy, profile: ConnectionProfile) throws -> [ArchiveRecord] {
        let key = try location(policy, profile).identity
        if !manager.fileExists(atPath: operations.path) { return [] }
        _ = try ArchiveFiles.directory(operations)
        return try manager.contentsOfDirectory(at: operations, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
            .filter { $0.pathExtension == "json" }
            .compactMap { file in
                guard try ArchiveFiles.file(file) != nil else { throw ArchiveError.invalid }
                let operation = try JSONDecoder().decode(PendingRelease.self, from: Data(contentsOf: file))
                return operation.entry.target == key ? operation.entry : nil
            }
    }

    /// A release interrupted before final cleanup is rolled back to the original
    /// paths, using the kept inode when available or the verified archive otherwise.
    public func recoverRelease(_ row: ArchiveRecord, policy: ArchivePolicy, profile: ConnectionProfile, secret: ConnectionSecret) async throws {
        let config = try location(policy, profile)
        try row.validate(config.identity)
        try await recoverRelease(row, remote: ArchiveWebDAV(config, profile: profile, secret: secret))
    }
    func recoverRelease(_ row: ArchiveRecord, remote: any ArchiveRemote) async throws {
        let journal = operations.appendingPathComponent(row.id.uuidString + ".json")
        guard try ArchiveFiles.file(journal) != nil else { return }
        let operation = try JSONDecoder().decode(PendingRelease.self, from: Data(contentsOf: journal))
        guard operation.entry == row else { throw ArchiveError.invalid }
        let paths = try destinations(row)
        let held = paths[0].deletingLastPathComponent().appendingPathComponent(".harborleaf-held-" + row.id.uuidString)
        let extras = [held] + paths.indices.map { URL(fileURLWithPath: held.path + "-" + String($0)) }
        let kept = try extras.filter { extra in
            guard let metadata = try ArchiveFiles.file(extra) else { return false }
            guard metadata.key == operation.original.key else { throw ArchiveError.conflict }
            return true
        }
        if let basis = kept.first {
            try begin()
            defer { running = false }
            guard try ArchiveFiles.digest(basis) == (row.sha256, row.bytes) else { throw ArchiveError.checksum }
            for path in paths {
                _ = try ArchiveFiles.directory(path.deletingLastPathComponent())
                if let stamp = try ArchiveFiles.file(path), stamp.key != operation.original.key { throw ArchiveError.conflict }
            }
            for path in paths where try ArchiveFiles.file(path) == nil {
                guard link(basis.path, path.path) == 0 else { throw ArchiveError.conflict }
            }
            for extra in kept {
                guard try ArchiveFiles.file(extra)?.key == operation.original.key, unlink(extra.path) == 0 else { throw ArchiveError.changed }
            }
        } else {
            try await restore(row, remote: remote)
        }
        try manager.removeItem(at: journal)
    }

    private func externalCopy(_ from: URL, to destination: URL) throws {
        if try ArchiveFiles.file(destination) != nil { return }
        let stage = destination.deletingLastPathComponent().appendingPathComponent(".staging-" + UUID().uuidString)
        defer { try? manager.removeItem(at: stage) }
        _ = try ArchiveFiles.digest(from, copy: stage)
        guard renameatx_np(AT_FDCWD, stage.path, AT_FDCWD, destination.path, UInt32(RENAME_EXCL)) == 0 else { throw ArchiveError.conflict }
    }
    private func location(_ policy: ArchivePolicy, _ profile: ConnectionProfile) throws -> ArchiveRemoteLocation {
        guard policy.connectionID == profile.id else { throw ArchiveError.invalid }
        return try ArchiveRemoteLocation(profile: profile, directory: policy.directory)
    }
    private func begin() throws {
        guard !running else { throw ArchiveError.unavailable }
        running = true
    }
    private func workingDirectory() throws -> URL {
        try manager.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = try ArchiveFiles.directory(root)
        let directory = root.appendingPathComponent("stage-" + UUID().uuidString)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return directory
    }
    private func insert(_ row: ArchiveRecord) throws {
        try row.validate(row.target)
        let file = objects.appendingPathComponent(row.id.uuidString + ".json")
        if try ArchiveFiles.file(file) != nil {
            guard try JSONDecoder().decode(ArchiveRecord.self, from: Data(contentsOf: file)) == row else { throw ArchiveError.conflict }
        } else { try protectedAtomicWrite(encoder.encode(row), to: file) }
    }
    private func destinations(_ row: ArchiveRecord) throws -> [URL] {
        try row.validate(row.target)
        let base = row.source.root(home)
        _ = try ArchiveFiles.directory(base)
        return row.paths.map { base.appendingPathComponent($0) }
    }
    private func objectPath(_ sha: String) -> String { "objects/" + sha + ".bin" }
    private func manifestPath(_ id: UUID) -> String { "records/" + id.uuidString + ".json" }
    private func verifiedObject(_ id: String, sha: String, size: Int64, remote: any ArchiveRemote, in stage: URL) async throws -> URL {
        let url = try await remote.fetch(objectPath(id), into: stage)
        guard try ArchiveFiles.digest(url) == (sha, size) else { throw ArchiveError.checksum }
        return url
    }
}
