import Darwin
import Foundation

public enum ArchivePresence: Sendable {
    case original, restored, missing, changed, inaccessible
}

package struct ArchiveReleaseReport: Sendable {
    package fileprivate(set) var released: [UUID] = []
    package fileprivate(set) var skipped = 0
    package fileprivate(set) var failed = 0
    package fileprivate(set) var openSources: Set<ArchiveSource> = []
    package fileprivate(set) var issues: [String] = []
    package fileprivate(set) var cancelled = false

    fileprivate mutating func recordFailure(_ row: ArchiveRecord, _ error: Error) {
        failed += 1
        if issues.count < 5 { issues.append(row.filename + " · " + error.localizedDescription) }
    }
}

public actor ArchiveLibrary {
    private let root: URL, home: URL, archiveService: URL?
    private let manager = FileManager.default
    private var running = false
    private var checkedContents: [UUID: (stamps: [ArchiveStamp], matches: Bool)] = [:]
    private var checkedPreviews: [UUID: ArchiveStamp] = [:]
    private let encoder: JSONEncoder = {
        let value = JSONEncoder()
        value.outputFormatting = [.sortedKeys]
        return value
    }()
    private var objects: URL { root.appendingPathComponent("records", isDirectory: true) }
    private var cache: URL { root.appendingPathComponent("preview", isDirectory: true) }
    private var thumbnails: URL { root.appendingPathComponent("thumbnails", isDirectory: true) }
    private var policyURL: URL { root.appendingPathComponent("policy.json") }
    private var attemptURL: URL { root.appendingPathComponent("last-attempt.json") }
    private var operations: URL { root.appendingPathComponent("releases", isDirectory: true) }
    private var observed: URL { root.appendingPathComponent("observed", isDirectory: true) }
    private var restoredRecords: URL { root.appendingPathComponent("restored", isDirectory: true) }
    private struct Observation: Codable {
        let stamp: ArchiveStamp
        let recordID: UUID
    }
    private struct PendingRelease: Codable {
        let entry: ArchiveRecord
        let original: ArchiveStamp
    }

    public init(paths: AppPaths, connectionID: UUID, home: URL = FileManager.default.homeDirectoryForCurrentUser,
                archiveService: URL? = nil) {
        self.init(root: paths.root.appendingPathComponent("AttachmentArchive/\(connectionID.uuidString)", isDirectory: true),
                  home: home, archiveService: archiveService)
    }
    init(root: URL, home: URL, archiveService: URL? = nil) {
        self.root = root; self.home = home; self.archiveService = archiveService
    }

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
    public func scan(_ policy: ArchivePolicy, now: Date = Date(),
                     progress: (@Sendable (ArchiveProgress) -> Void)? = nil) throws -> ArchiveListing {
        try ArchiveFiles.scan(home, policy, now: now, progress: progress)
    }
    public func records() throws -> [ArchiveRecord] {
        try ArchiveRecord.galleryEntries(readRecords())
    }
    private func readRecords() throws -> [ArchiveRecord] {
        guard manager.fileExists(atPath: objects.path) else { return [] }
        _ = try ArchiveFiles.directory(objects)
        let rows = try manager.contentsOfDirectory(at: objects, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)
            .filter { ArchiveManifestFile.extensions.contains($0.pathExtension) }
            .map {
                guard try ArchiveFiles.file($0) != nil else { throw ArchiveError.invalid }
                let row = try JSONDecoder().decode(ArchiveRecord.self, from: Data(contentsOf: $0))
                guard $0.lastPathComponent == row.manifest.filename else { throw ArchiveError.invalid }
                try row.validate(row.target)
                return row
            }
        guard Set(rows.map(\.id)).count == rows.count else { throw ArchiveError.invalid }
        return rows.sorted { ($0.archived, $0.id.uuidString) > ($1.archived, $1.id.uuidString) }
    }
    public func presence(_ record: ArchiveRecord) -> ArchivePresence {
        do {
            let urls = try destinations(record)
            let entries = try urls.compactMap { url -> (URL, ArchiveStamp)? in
                guard try destinationParent(of: url), let stamp = try ArchiveFiles.file(url) else { return nil }
                return (url, stamp)
            }
            let stamps = entries.map { $0.1 }
            guard stamps.allSatisfy({ $0.size == record.bytes }) else { return .changed }
            if checkedContents[record.id]?.stamps != stamps {
                var checkedInodes = Set<String>()
                let matches = try entries.allSatisfy { url, stamp in
                    if stamp == record.stamp || !checkedInodes.insert(stamp.key).inserted { return true }
                    return try ArchiveFiles.digest(url, expected: stamp) == (record.sha256, record.bytes)
                }
                checkedContents[record.id] = (stamps, matches)
            }
            guard checkedContents[record.id]?.matches == true else { return .changed }
            guard entries.count == urls.count else { return .missing }
            let marker = restoredRecords.appendingPathComponent(record.id.uuidString + ".json")
            if (try? ArchiveFiles.file(marker)) != nil { return .restored }
            return .original
        } catch { return .inaccessible }
    }
    public func records(policy: ArchivePolicy, profile: ConnectionProfile) async throws -> [ArchiveRecord] {
        let identity = try await location(policy, profile).identity
        return try records().filter { $0.target == identity }
    }

    public func backup(_ policy: ArchivePolicy, profile: ConnectionProfile, secret: ConnectionSecret,
                       progress: (@Sendable (ArchiveProgress) -> Void)? = nil) async throws -> ArchiveRunReport {
        let location = try await location(policy, profile)
        return try await backup(policy, identity: location.identity,
                                remote: location.transport(profile: profile, secret: secret, service: archiveService), progress: progress)
    }

    func backup(_ policy: ArchivePolicy, identity: String, remote: any ArchiveRemote, now: Date = Date(),
                progress: (@Sendable (ArchiveProgress) -> Void)? = nil) async throws -> ArchiveRunReport {
        let lock = try begin()
        defer { end(lock) }
        try protectedAtomicWrite(encoder.encode(now), to: attemptURL)
        let listing = try scan(policy, now: now, progress: progress)
        var report = ArchiveRunReport()
        report.issues = listing.issues
        // Nothing is sent if the rule did not match any attachments.
        guard !listing.candidates.isEmpty else { return report }
        progress?(.indexing(total: listing.candidates.count))
        let versions = try records().filter { $0.target == identity }
        var previous: [String: [ArchiveRecord]] = [:]
        for entry in versions {
            previous[entry.source.rawValue + "/" + entry.paths[0], default: []].append(entry)
        }
        var prepared = false
        let total = listing.candidates.count
        for (offset, candidate) in listing.candidates.enumerated() {
            try Task.checkCancellation()
            let prior = previous[candidate.id, default: []].filter { $0.paths == candidate.paths && $0.session == candidate.session }
            if try prior.contains(where: { $0.stamp == candidate.stamp }) || observation(candidate, identity: identity, existing: Set(prior.map(\.id))) {
                report.unchanged += 1
                continue
            }
            if !prepared {
                progress?(.preparing)
                try await remote.prepare()
                prepared = true
            }
            do {
                let index = offset + 1
                progress?(.copying(index: index, total: total, name: candidate.filename, bytes: candidate.bytes))
                if let row = try await archive(candidate, target: identity, prior: prior, remote: remote, now: now, bytes: { phase, done in
                    progress?(.fileBytes(index: index, total: total, name: candidate.filename, phase: phase,
                                         done: min(max(0, done), candidate.bytes), size: candidate.bytes))
                }, sending: {
                    progress?(.sending(index: index, total: total, name: candidate.filename, bytes: candidate.bytes))
                }) {
                    report.uploaded += 1
                    progress?(.saved(row))
                } else { report.unchanged += 1 }
            } catch is CancellationError { throw CancellationError() }
            catch {
                report.issues.append(candidate.filename + ": " + error.localizedDescription)
                // Transport/auth/server failures usually affect every remaining row.
                // Stop this pass; completed rows were already persisted.
                if error is URLError { break }
                if case ArchiveError.response = error { break }
                if case ArchiveError.transfer = error { break }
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
    private func archive(_ item: ArchiveCandidate, target: String, prior: [ArchiveRecord], remote: any ArchiveRemote,
                         now: Date, bytes: @escaping ArchiveByteSink, sending: () -> Void) async throws -> ArchiveRecord? {
        let stage = try workingDirectory()
        defer { try? manager.removeItem(at: stage) }
        let payload = stage.appendingPathComponent("payload")
        let root = item.source.root(home)
        let locations = item.paths.map { root.appendingPathComponent($0) }
        try checkOriginals(locations, stamp: item.stamp)
        let source = locations[0]
        let (sha, size) = try ArchiveFiles.digest(source, expected: item.stamp, copy: payload)
        try Task.checkCancellation()
        sending()
        let tracked = remote.tracking(bytes)
        if let match = prior.first(where: { $0.sha256 == sha && $0.bytes == size }) {
            do {
                _ = try await verifiedObject(sha, sha: sha, size: size, remote: tracked, in: stage)
                let manifest = try await remote.fetch(match.manifest.remotePath, into: stage)
                guard try sameVersion(readManifest(manifest), match) else { throw ArchiveError.checksum }
                try checkOriginals(locations, stamp: item.stamp)
                let entry = Observation(stamp: item.stamp, recordID: match.id)
                try protectedAtomicWrite(encoder.encode(entry), to: observationURL(item, identity: target))
                return nil
            } catch ArchiveError.response(_, 404) { /* Re-create a missing remote copy from the unchanged original. */ }
            catch ArchiveError.missing { /* Same recovery for FTP and SFTP. */ }
        }
        try await tracked.put(payload, at: objectPath(sha), sha: sha, size: size)
        try Task.checkCancellation()
        try checkOriginals(locations, stamp: item.stamp)
        let stamp = item.stamp
        var version = [target, item.source.rawValue, sha, stamp.key, String(stamp.mtime), String(stamp.mnanos),
                       String(stamp.ctime), String(stamp.cnanos), String(stamp.links)] + item.paths
        if let session = item.session { version.append(ArchiveFiles.key(try encoder.encode(session))) }
        let id = try recordID(version)
        let row = ArchiveRecord(id: id, source: item.source, paths: item.paths, bytes: size, sha256: sha,
                                archived: now, stamp: stamp, target: target, session: item.session)
        let data = try encoder.encode(row), manifest = stage.appendingPathComponent("record")
        try protectedAtomicWrite(data, to: manifest)
        do {
            try await remote.put(manifest, at: row.manifest.remotePath, sha: ArchiveFiles.key(data), size: Int64(data.count))
            try insert(row)
        } catch ArchiveError.checksum {
            // A previous attempt may have committed this version before losing its response.
            let url = try await remote.fetch(row.manifest.remotePath, into: stage)
            let committed = try readManifest(url)
            guard sameVersion(committed, row) else { throw ArchiveError.checksum }
            try insert(committed)
            return committed
        }
        return row
    }

    public func rebuild(_ policy: ArchivePolicy, profile: ConnectionProfile, secret: ConnectionSecret) async throws -> Int {
        let location = try await location(policy, profile)
        return try await rebuild(identity: location.identity, remote: location.transport(profile: profile, secret: secret, service: archiveService))
    }
    func rebuild(identity: String, remote: any ArchiveRemote) async throws -> Int {
        let lock = try begin()
        defer { end(lock) }
        let stage = try workingDirectory()
        defer { try? manager.removeItem(at: stage) }
        var rows = try readRecords().filter { $0.target == identity }
        var existing = Set(rows.map(\.id))
        let previous = ArchiveRecord.galleryEntries(rows).count
        let manifests: [ArchiveManifestFile]
        do { manifests = try await remote.manifests() }
        catch ArchiveError.missing { return 0 }
        catch ArchiveError.response(_, 404) { return 0 }
        for manifest in manifests where !existing.contains(manifest.id) {
            let url = try await remote.fetch(manifest.remotePath, into: stage)
            defer { try? manager.removeItem(at: url) }
            let row = try readManifest(url)
            try row.validate(identity)
            guard row.manifest == manifest else { throw ArchiveError.invalid }
            try insert(row)
            existing.insert(manifest.id)
            rows.append(row)
        }
        return max(0, ArchiveRecord.galleryEntries(rows).count - previous)
    }

    public func openTemporary(_ row: ArchiveRecord, policy: ArchivePolicy, profile: ConnectionProfile, secret: ConnectionSecret) async throws -> URL {
        let location = try await location(policy, profile)
        try row.validate(location.identity)
        return try await openTemporary(row, remote: location.transport(profile: profile, secret: secret, service: archiveService))
    }
    func openTemporary(_ row: ArchiveRecord, remote: any ArchiveRemote, now: Date = Date()) async throws -> URL {
        // Backups publish an immutable record only after verifying its object.
        // Preview shares the cache lock with cleanup, so it can read that object while a backup runs.
        let lock = try lockFile(".preview-lock")
        defer { _ = close(lock) }
        let manifest = objects.appendingPathComponent(row.manifest.filename)
        guard try ArchiveFiles.file(manifest) != nil, try sameVersion(readManifest(manifest), row) else { throw ArchiveError.missing }
        let folder = cache.appendingPathComponent(row.id.uuidString, isDirectory: true)
        let target = folder.appendingPathComponent(row.filename)
        _ = try destinationParent(of: target, create: true)
        if try ArchiveFiles.file(target) == nil {
            let stage = try workingDirectory()
            defer { try? manager.removeItem(at: stage) }
            let downloaded = try await verifiedObject(row.sha256, sha: row.sha256, size: row.bytes, remote: remote, in: stage)
            try Task.checkCancellation()
            guard try destinationParent(of: target),
                  renameatx_np(AT_FDCWD, downloaded.path, AT_FDCWD, target.path, UInt32(RENAME_EXCL)) == 0 else { throw ArchiveError.conflict }
        }
        guard try validPreview(target, row: row) else { throw ArchiveError.checksum }
        try manager.setAttributes([.modificationDate: now], ofItemAtPath: folder.path)
        return target
    }
    public func cachedPreview(_ row: ArchiveRecord, policy: ArchivePolicy, profile: ConnectionProfile) throws -> URL? {
        guard policy.connectionID == profile.id else { throw ArchiveError.invalid }
        try row.validate(row.target)
        let manifest = objects.appendingPathComponent(row.manifest.filename)
        guard try ArchiveFiles.file(manifest) != nil, try readManifest(manifest) == row else { return nil }
        let folder = cache.appendingPathComponent(row.id.uuidString, isDirectory: true)
        guard try destinationParent(of: folder.appendingPathComponent(row.filename)) else { return nil }
        let target = folder.appendingPathComponent(row.filename)
        return try validPreview(target, row: row) ? target : nil
    }
    private func validPreview(_ url: URL, row: ArchiveRecord) throws -> Bool {
        guard let stamp = try ArchiveFiles.file(url), stamp.size == row.bytes else { return false }
        if checkedPreviews[row.id] == stamp { return true }
        guard try ArchiveFiles.digest(url, expected: stamp) == (row.sha256, row.bytes) else { return false }
        checkedPreviews[row.id] = stamp
        return true
    }
    public func thumbnail(_ row: ArchiveRecord, policy: ArchivePolicy, profile: ConnectionProfile, secret: ConnectionSecret?,
                          render: @Sendable (URL) async throws -> Data?) async throws -> Data? {
        guard policy.connectionID == profile.id else { throw ArchiveError.invalid }
        try row.validate(row.target)
        let manifest = objects.appendingPathComponent(row.manifest.filename)
        guard try ArchiveFiles.file(manifest) != nil, try sameVersion(readManifest(manifest), row) else { return nil }
        let target = thumbnails.appendingPathComponent(row.id.uuidString + ".png")
        if try destinationParent(of: target), let stamp = try ArchiveFiles.file(target), stamp.size <= 2 * 1_048_576 {
            let saved = try Data(contentsOf: target)
            if isThumbnailPNG(saved) { return saved }
        }
        try Task.checkCancellation()
        let image: Data?
        if let cached = try? cachedPreview(row, policy: policy, profile: profile), let stamp = try ArchiveFiles.file(cached) {
            image = try await render(cached)
            guard try ArchiveFiles.file(cached) == stamp else { throw ArchiveError.changed }
        } else if let (original, stamp) = try thumbnailOriginal(row) {
            image = try await render(original)
            guard try destinationParent(of: original), try ArchiveFiles.file(original) == stamp else { throw ArchiveError.changed }
        } else {
            // Keep browsing responsive and leave large remote originals for an explicit preview.
            guard row.bytes <= 64 * 1_048_576, let secret else { return nil }
            let location = try await location(policy, profile)
            try row.validate(location.identity)
            let remote = try location.transport(profile: profile, secret: secret, service: archiveService)
            let stage = try workingDirectory()
            defer { try? manager.removeItem(at: stage) }
            let downloaded = try await verifiedObject(row.sha256, sha: row.sha256, size: row.bytes, remote: remote, in: stage)
            let named = stage.appendingPathComponent(row.filename)
            try manager.moveItem(at: downloaded, to: named)
            image = try await render(named)
        }
        try Task.checkCancellation()
        guard let image, isThumbnailPNG(image) else { return nil }
        _ = try destinationParent(of: target, create: true)
        try protectedAtomicWrite(image, to: target)
        return image
    }
    private func thumbnailOriginal(_ row: ArchiveRecord) throws -> (URL, ArchiveStamp)? {
        for url in try destinations(row) {
            guard (try? destinationParent(of: url)) == true, let stamp = try? ArchiveFiles.file(url), stamp.size == row.bytes else { continue }
            if stamp == row.stamp { return (url, stamp) }
            if stamp.size <= 64 * 1_048_576, let digest = try? ArchiveFiles.digest(url, expected: stamp),
               digest == (row.sha256, row.bytes) {
                return (url, stamp)
            }
        }
        return nil
    }
    private func isThumbnailPNG(_ data: Data) -> Bool {
        data.count <= 2 * 1_048_576 && data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10])
    }
    public func trimCache(hours: Int, now: Date = Date()) throws {
        guard !running, (1...720).contains(hours),
              manager.fileExists(atPath: cache.path) || manager.fileExists(atPath: thumbnails.path) else { return }
        guard let previewLock = try? lockFile(".preview-lock") else { return }
        defer { _ = close(previewLock) }
        let lock = try begin()
        defer { end(lock) }
        if manager.fileExists(atPath: thumbnails.path) {
            _ = try ArchiveFiles.directory(thumbnails)
            for file in try manager.contentsOfDirectory(at: thumbnails, includingPropertiesForKeys: nil, options: .skipsHiddenFiles) {
                guard file.pathExtension == "png", UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil,
                      let stamp = try? ArchiveFiles.file(file), now.timeIntervalSince(stamp.date) >= Double(hours) * 3600 else { continue }
                try manager.removeItem(at: file)
            }
        }
        guard manager.fileExists(atPath: cache.path) else { return }
        _ = try ArchiveFiles.directory(cache)
        for folder in try manager.contentsOfDirectory(at: cache, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey], options: [.skipsHiddenFiles]) {
            let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey])
            guard UUID(uuidString: folder.lastPathComponent) != nil, values.isDirectory == true, values.isSymbolicLink != true,
                  let date = values.contentModificationDate, now.timeIntervalSince(date) >= Double(hours) * 3600,
                  let id = UUID(uuidString: folder.lastPathComponent) else { continue }
            let names = ArchiveManifestFile.extensions.map { objects.appendingPathComponent(id.uuidString + "." + $0) }
            guard let manifest = try names.first(where: { try ArchiveFiles.file($0) != nil }) else { continue }
            let row = try readManifest(manifest)
            try row.validate(row.target)
            let files = try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            // If a viewer or the user edited or added anything, leave it alone.
            guard files.count == 1, files[0].lastPathComponent == row.filename,
                  (try? ArchiveFiles.file(files[0])) != nil else { continue }
            if let digest = try? ArchiveFiles.digest(files[0]), digest == (row.sha256, row.bytes) {
                try manager.removeItem(at: folder)
                checkedPreviews[id] = nil
            }
        }
    }

    public func restore(_ row: ArchiveRecord, policy: ArchivePolicy, profile: ConnectionProfile, secret: ConnectionSecret) async throws {
        let location = try await location(policy, profile)
        try row.validate(location.identity)
        try await restore(row, remote: location.transport(profile: profile, secret: secret, service: archiveService))
    }
    func restore(_ row: ArchiveRecord, remote: any ArchiveRemote) async throws {
        let lock = try begin()
        defer { end(lock) }
        try await restoreContents(row, remote: remote)
    }
    private func restoreContents(_ row: ArchiveRecord, remote: any ArchiveRemote) async throws {
        let paths = try destinations(row)
        var existing: [(URL, ArchiveStamp)] = [], missing: [URL] = []
        var checkedInodes = Set<String>()
        for path in paths {
            if try destinationParent(of: path), let stamp = try ArchiveFiles.file(path) {
                if checkedInodes.insert(stamp.key).inserted {
                    guard try ArchiveFiles.digest(path, expected: stamp) == (row.sha256, row.bytes) else { throw ArchiveError.conflict }
                }
                existing.append((path, stamp))
            } else { missing.append(path) }
        }
        guard checkedInodes.count <= 1 else { throw ArchiveError.conflict }
        guard let first = missing.first else { return }
        // No use of rename-overwrite: link acts as atomic create-if-absent on APFS.
        var created: [(URL, ArchiveStamp)] = []
        let scratchDirectory = first.deletingLastPathComponent().appendingPathComponent(".harborleaf-restore-" + UUID().uuidString)
        var hasScratch = false
        defer { if hasScratch { try? manager.removeItem(at: scratchDirectory) } }
        do {
            let basis: URL
            if let (already, stamp) = existing.first {
                guard try ArchiveFiles.file(already) == stamp else { throw ArchiveError.changed }
                basis = already
            } else {
                let stage = try workingDirectory()
                defer { try? manager.removeItem(at: stage) }
                let download = try await verifiedObject(row.sha256, sha: row.sha256, size: row.bytes, remote: remote, in: stage)
                _ = try destinationParent(of: first, create: true)
                guard mkdir(scratchDirectory.path, 0o700) == 0 else { throw ArchiveError.conflict }
                hasScratch = true
                let scratch = scratchDirectory.appendingPathComponent("attachment")
                _ = try ArchiveFiles.digest(download, copy: scratch)
                try manager.setAttributes([.modificationDate: row.modified], ofItemAtPath: scratch.path)
                basis = scratch
            }
            guard let stamp = try ArchiveFiles.file(basis), try ArchiveFiles.digest(basis, expected: stamp) == (row.sha256, row.bytes) else { throw ArchiveError.changed }
            for path in missing {
                try Task.checkCancellation()
                _ = try destinationParent(of: path, create: true)
                guard link(basis.path, path.path) == 0 else { throw ArchiveError.conflict }
                created.append((path, stamp))
            }
            for path in paths {
                guard let current = try ArchiveFiles.file(path), sameContentStamp(current, stamp) else { throw ArchiveError.changed }
            }
            markRestored(row)
        } catch {
            for (url, stamp) in created {
                if let current = try? ArchiveFiles.file(url), sameContentStamp(current, stamp) { _ = unlink(url.path) }
            }
            throw error
        }
    }

    public func release(_ row: ArchiveRecord, policy: ArchivePolicy, profile: ConnectionProfile, secret: ConnectionSecret, external: URL,
                        canRelease: @Sendable () async -> Bool) async throws -> Int64 {
        let location = try await location(policy, profile)
        try row.validate(location.identity)
        return try await release(row, remote: location.transport(profile: profile, secret: secret, service: archiveService),
                                 external: external, canRelease: canRelease)
    }
    public func releaseKeepingServerOnly(_ row: ArchiveRecord, policy: ArchivePolicy, profile: ConnectionProfile,
                                         secret: ConnectionSecret, canRelease: @Sendable () async -> Bool) async throws -> Int64 {
        let location = try await location(policy, profile)
        try row.validate(location.identity)
        let result = try await release(row, remote: location.transport(profile: profile, secret: secret, service: archiveService),
                                       external: nil, canRelease: canRelease)
        // Remove only an unmodified temporary preview of this same archived version.
        _ = try? removeCachedPreview(row, policy: policy, profile: profile)
        return result
    }

    package func releaseOriginals(_ rows: [ArchiveRecord], policy: ArchivePolicy, profile: ConnectionProfile,
                                  secret: ConnectionSecret, canRelease: @Sendable (ArchiveSource) async -> Bool,
                                  progress: @Sendable (Int, ArchiveRecord) async -> Void) async throws -> ArchiveReleaseReport {
        guard !profile.readOnly, try self.policy() == policy else { throw ArchiveError.invalid }
        let location = try await location(policy, profile)
        return try await releaseOriginals(rows, identity: location.identity,
                                          remote: location.transport(profile: profile, secret: secret, service: archiveService),
                                          canRelease: canRelease, progress: progress)
    }

    func releaseOriginals(_ rows: [ArchiveRecord], identity: String, remote: any ArchiveRemote,
                          canRelease: @Sendable (ArchiveSource) async -> Bool,
                          progress: @Sendable (Int, ArchiveRecord) async -> Void = { _, _ in }) async throws -> ArchiveReleaseReport {
        let lock = try begin()
        defer { end(lock) }
        var report = ArchiveReleaseReport()
        for (index, row) in rows.enumerated() {
            do {
                try Task.checkCancellation()
                try row.validate(identity)
                guard !row.source.isSessionSource else { report.skipped += 1; continue }
                let state = presence(row)
                if state == .inaccessible { throw ArchiveError.unavailable }
                guard state == .original || state == .restored else { report.skipped += 1; continue }
                guard await canRelease(row.source) else {
                    report.openSources.insert(row.source)
                    report.skipped += 1
                    continue
                }
                await progress(index + 1, row)
                _ = try await releaseOriginal(row, remote: remote, external: nil,
                                              canRelease: { await canRelease(row.source) }, checkExternal: true)
                report.released.append(row.id)
            } catch {
                if Task.isCancelled || error is CancellationError { report.cancelled = true; break }
                report.recordFailure(row, error)
            }
        }
        return report
    }

    package func planWeChatMigration(policy: ArchivePolicy, profile: ConnectionProfile) async throws -> WeChatMigrationPlan {
        guard !profile.readOnly, try self.policy() == policy else { throw ArchiveError.invalid }
        let location = try await location(policy, profile)
        return try planWeChatMigration(identity: location.identity)
    }

    func planWeChatMigration(identity: String) throws -> WeChatMigrationPlan {
        let rows = try readRecords().filter { $0.target == identity && $0.source == .wechat }
        let root = ArchiveSource.wechat.root(home)
        var linked: [(row: ArchiveRecord, source: URL, stamp: ArchiveStamp)] = []
        for row in rows {
            try Task.checkCancellation()
            let urls = row.paths.map { root.appendingPathComponent($0) }
            guard let source = urls.first, (try? ArchiveFiles.directory(source.deletingLastPathComponent())) != nil,
                  let stamp = try? ArchiveFiles.file(source), stamp.links > urls.count, stamp.size == row.bytes,
                  (try? checkOriginals(urls, stamp: stamp)) != nil else { continue }
            linked.append((row, source, stamp))
        }
        let inodes = Set(linked.map { $0.stamp.key })
        let aliases = try WeChatMessageTemp.aliases(in: home, matching: inodes)
        var groups: [WeChatMigrationPlan.Group] = [], selected = Set<String>(), hashes: [String: String] = [:]
        for (row, source, stamp) in linked {
            try Task.checkCancellation()
            guard !selected.contains(stamp.key), let paths = aliases[stamp.key], !paths.isEmpty,
                  row.paths.count + paths.count == stamp.links,
                  row.wechatMigration == nil || row.wechatMigration?.paths == paths else { continue }
            if row.stamp != stamp {
                if hashes[stamp.key] == nil { hashes[stamp.key] = try? ArchiveFiles.digest(source, expected: stamp).0 }
                guard hashes[stamp.key] == row.sha256 else { continue }
            }
            let complete: ArchiveRecord
            if row.wechatMigration != nil {
                complete = row
            } else {
                let id = try recordID(["wechat-message-temp", row.id.uuidString] + paths)
                complete = ArchiveRecord(id: id, source: row.source, paths: row.paths, bytes: row.bytes,
                                         sha256: row.sha256, archived: row.archived, stamp: row.stamp, target: row.target,
                                         wechatMigration: WeChatArchiveMigration(originalID: row.id, paths: paths))
            }
            guard let urls = try? destinations(complete), (try? checkOriginals(urls, stamp: stamp)) != nil else { continue }
            selected.insert(stamp.key)
            groups.append(.init(original: row, complete: complete, stamp: stamp))
        }
        return WeChatMigrationPlan(groups: groups, skipped: inodes.count - selected.count)
    }

    package func releaseWeChatMigration(_ plan: WeChatMigrationPlan, policy: ArchivePolicy, profile: ConnectionProfile,
                                        secret: ConnectionSecret, canRelease: @Sendable () async -> Bool,
                                        progress: @Sendable (Int, ArchiveRecord) async -> Void) async throws -> ArchiveReleaseReport {
        guard !profile.readOnly, try self.policy() == policy else { throw ArchiveError.invalid }
        let location = try await location(policy, profile)
        return try await releaseWeChatMigration(plan, identity: location.identity,
                                                remote: location.transport(profile: profile, secret: secret, service: archiveService),
                                                canRelease: canRelease, progress: progress)
    }

    func releaseWeChatMigration(_ plan: WeChatMigrationPlan, identity: String, remote: any ArchiveRemote,
                                canRelease: @Sendable () async -> Bool,
                                progress: @Sendable (Int, ArchiveRecord) async -> Void = { _, _ in }) async throws -> ArchiveReleaseReport {
        let lock = try begin()
        defer { end(lock) }
        var report = ArchiveReleaseReport()
        report.skipped = plan.skipped
        guard await canRelease() else {
            report.openSources.insert(.wechat)
            report.skipped += plan.count
            return report
        }
        if plan.groups.contains(where: { $0.original.id != $0.complete.id }) {
            try Task.checkCancellation()
            try await remote.prepare()
        }
        for (index, group) in plan.groups.enumerated() {
            do {
                try Task.checkCancellation()
                try group.original.validate(identity)
                try group.complete.validate(identity)
                await progress(index + 1, group.complete)
                _ = try await releaseOriginal(group.original, remote: remote, external: nil, canRelease: canRelease,
                                              checkExternal: true, migration: group)
                report.released.append(group.complete.id)
            } catch {
                if Task.isCancelled || error is CancellationError { report.cancelled = true; break }
                report.recordFailure(group.original, error)
            }
        }
        return report
    }

    @discardableResult public func removeCachedPreview(_ row: ArchiveRecord, policy: ArchivePolicy, profile: ConnectionProfile) throws -> Bool {
        let lock = try begin()
        defer { end(lock) }
        let previewLock = try lockFile(".preview-lock")
        defer { _ = close(previewLock) }
        guard let url = try cachedPreview(row, policy: policy, profile: profile) else { return false }
        // Refuse edited or replaced files; never recursively remove files introduced by a viewer.
        guard let stamp = try ArchiveFiles.file(url), try ArchiveFiles.digest(url, expected: stamp) == (row.sha256, row.bytes),
              try ArchiveFiles.file(url) == stamp else { throw ArchiveError.changed }
        try manager.removeItem(at: url)
        checkedPreviews[row.id] = nil
        _ = rmdir(url.deletingLastPathComponent().path)
        return true
    }

    func release(_ row: ArchiveRecord, remote: any ArchiveRemote, external: URL?,
                 canRelease: @Sendable () async -> Bool, checkExternal: Bool = true) async throws -> Int64 {
        guard !row.source.isSessionSource else { throw ArchiveError.invalid }
        let lock = try begin()
        defer { end(lock) }
        return try await releaseOriginal(row, remote: remote, external: external, canRelease: canRelease, checkExternal: checkExternal)
    }

    private func releaseOriginal(_ original: ArchiveRecord, remote: any ArchiveRemote, external: URL?,
                                 canRelease: @Sendable () async -> Bool, checkExternal: Bool,
                                 migration: WeChatMigrationPlan.Group? = nil) async throws -> Int64 {
        try Task.checkCancellation()
        guard await canRelease() else { throw ArchiveError.changed }
        let row = migration?.complete ?? original
        let locations = try destinations(row)
        let parent = locations[0].deletingLastPathComponent()
        for url in locations { _ = try ArchiveFiles.directory(url.deletingLastPathComponent()) }
        guard let stamp = try ArchiveFiles.file(locations[0]), stamp.links == locations.count,
              migration == nil || stamp == migration?.stamp,
              try locations.allSatisfy({ try ArchiveFiles.file($0) == stamp }),
              try ArchiveFiles.digest(locations[0], expected: stamp) == (row.sha256, row.bytes)
        else { throw ArchiveError.changed }

        let stage = try workingDirectory()
        defer { try? manager.removeItem(at: stage) }
        let download = try await verifiedObject(row.sha256, sha: row.sha256, size: row.bytes, remote: remote, in: stage)
        let remoteManifest = try await remote.fetch(original.manifest.remotePath, into: stage)
        guard try sameVersion(readManifest(remoteManifest), original)
        else { throw ArchiveError.checksum }
        if row.id != original.id {
            try checkOriginals(locations, stamp: stamp)
            try await saveMigrationRecord(row, remote: remote, stage: stage)
        }
        // Only an explicit server-only confirmation may omit the second disk.
        // In either mode both the remote manifest and the full remote payload
        // have already been checked against the original.
        var recheckDisk: ((URL) throws -> Void)?
        if let external {
            let outside = try ArchiveFiles.directory(external).st_dev
            if checkExternal { try checkExternalDisk(external, device: outside, original: locations[0], stamp: stamp) }
            let copyRoot = external.appendingPathComponent("Harborleaf-Archive", isDirectory: true)
            try manager.createDirectory(at: copyRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            _ = try ArchiveFiles.directory(copyRoot)
            let copyFolder = copyRoot.appendingPathComponent(row.id.uuidString, isDirectory: true)
            try manager.createDirectory(at: copyFolder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            _ = try ArchiveFiles.directory(copyFolder)
            let copyFile = copyFolder.appendingPathComponent("attachment")
            let copyManifest = copyFolder.appendingPathComponent("record.json")
            try externalCopy(download, to: copyFile)
            try externalCopy(remoteManifest, to: copyManifest)
            guard let copyStamp = try ArchiveFiles.file(copyFile), copyStamp.device == outside,
                  let manifestStamp = try ArchiveFiles.file(copyManifest), manifestStamp.device == outside,
                  try ArchiveFiles.digest(copyFile, expected: copyStamp) == (row.sha256, row.bytes),
                  try sameVersion(readManifest(copyManifest), row)
            else { throw ArchiveError.changed }
            recheckDisk = { [self] original in
                try checkOriginals([copyFile], stamp: copyStamp)
                try checkOriginals([copyManifest], stamp: manifestStamp)
                if checkExternal { try checkExternalDisk(external, device: outside, original: original, stamp: stamp) }
            }
        }
        guard await canRelease() else { throw ArchiveError.changed }
        try Task.checkCancellation()
        try recheckDisk?(locations[0])
        try checkOriginals(locations, stamp: stamp)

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
                guard let current = try ArchiveFiles.file(url), sameContentStamp(current, stamp), current.links == stamp.links + 1,
                      renameatx_np(AT_FDCWD, url.path, AT_FDCWD, held.path + "-" + String(removed.count), UInt32(RENAME_EXCL)) == 0
                else { throw ArchiveError.changed }
                removed.append(url)
            }
            guard await canRelease(), let staged = try ArchiveFiles.file(held), sameContentStamp(staged, stamp),
                  staged.links == stamp.links + 1,
                  try ArchiveFiles.digest(held, expected: staged) == (row.sha256, row.bytes) else { throw ArchiveError.changed }
            try Task.checkCancellation()
            try recheckDisk?(held)
            for (index, original) in removed.enumerated() {
                let temp = URL(fileURLWithPath: held.path + "-" + String(index))
                guard try ArchiveFiles.file(temp) == staged, try ArchiveFiles.file(original) == nil else { throw ArchiveError.changed }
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
            let temp = URL(fileURLWithPath: held.path + "-" + String(index))
            guard let remaining = try ArchiveFiles.file(held), sameContentStamp(remaining, stamp),
                  remaining.links == stamp.links + 1 - index, try ArchiveFiles.file(temp) == remaining,
                  unlink(temp.path) == 0 else { throw ArchiveError.changed }
        }
        guard let last = try ArchiveFiles.file(held), sameContentStamp(last, stamp), last.links == 1,
              unlink(held.path) == 0 else { throw ArchiveError.changed }
        try manager.removeItem(at: journal)
        try? manager.removeItem(at: restoredRecords.appendingPathComponent(row.id.uuidString + ".json"))
        return stamp.blocks * 512
    }

    public func interruptedReleases(policy: ArchivePolicy, profile: ConnectionProfile) async throws -> [ArchiveRecord] {
        let key = try await location(policy, profile).identity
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
        let config = try await location(policy, profile)
        try row.validate(config.identity)
        try await recoverRelease(row, remote: config.transport(profile: profile, secret: secret, service: archiveService))
    }
    func recoverRelease(_ row: ArchiveRecord, remote: any ArchiveRemote) async throws {
        let lock = try begin()
        defer { end(lock) }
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
            guard let stamp = try ArchiveFiles.file(basis),
                  try ArchiveFiles.digest(basis, expected: stamp) == (row.sha256, row.bytes) else { throw ArchiveError.checksum }
            for path in paths {
                _ = try destinationParent(of: path, create: true)
                if let original = try ArchiveFiles.file(path), !sameContentStamp(original, stamp) { throw ArchiveError.conflict }
            }
            for path in paths where try ArchiveFiles.file(path) == nil {
                guard link(basis.path, path.path) == 0 else { throw ArchiveError.conflict }
            }
            for extra in kept {
                for path in paths {
                    guard let original = try ArchiveFiles.file(path), sameContentStamp(original, stamp) else { throw ArchiveError.changed }
                }
                guard let current = try ArchiveFiles.file(extra), sameContentStamp(current, stamp),
                      current.links > paths.count, unlink(extra.path) == 0 else { throw ArchiveError.changed }
            }
        } else {
            try await restoreContents(row, remote: remote)
        }
        try manager.removeItem(at: journal)
        markRestored(row)
    }

    private func externalCopy(_ from: URL, to destination: URL) throws {
        if try ArchiveFiles.file(destination) != nil { return }
        let stage = destination.deletingLastPathComponent().appendingPathComponent(".staging-" + UUID().uuidString)
        defer { try? manager.removeItem(at: stage) }
        _ = try ArchiveFiles.digest(from, copy: stage)
        guard renameatx_np(AT_FDCWD, stage.path, AT_FDCWD, destination.path, UInt32(RENAME_EXCL)) == 0 else { throw ArchiveError.conflict }
    }
    private func checkExternalDisk(_ folder: URL, device: Int32, original: URL, stamp: ArchiveStamp) throws {
        var volume = statfs()
        let resolved = folder.standardizedFileURL.path
        guard resolved.hasPrefix("/Volumes/"), statfs(resolved, &volume) == 0, volume.f_flags & UInt32(MNT_LOCAL) != 0,
              device != stamp.device, try ArchiveFiles.directory(folder).st_dev == device else { throw ArchiveError.independentCopy }
        let fields: Set<URLResourceKey> = [.volumeIsInternalKey, .volumeIdentifierKey]
        let sourceDisk = try original.resourceValues(forKeys: fields)
        let copyDisk = try folder.resourceValues(forKeys: fields)
        guard sourceDisk.volumeIsInternal == true, copyDisk.volumeIsInternal == false,
              let copyID = copyDisk.volumeIdentifier,
              let sourceID = sourceDisk.volumeIdentifier, !sourceID.isEqual(copyID) else { throw ArchiveError.independentCopy }
    }
    private func location(_ policy: ArchivePolicy, _ profile: ConnectionProfile) async throws -> ArchiveRemoteLocation {
        guard policy.connectionID == profile.id else { throw ArchiveError.invalid }
        return try await ArchiveRemoteLocation(profile: profile, directory: policy.directory).resolved(profile: profile)
    }
    private func begin() throws -> Int32 {
        guard !running else { throw ArchiveError.unavailable }
        let fd = try lockFile(".operation-lock")
        running = true
        return fd
    }
    private func lockFile(_ name: String) throws -> Int32 {
        try manager.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        _ = try ArchiveFiles.directory(root)
        let lock = root.appendingPathComponent(name)
        let fd = open(lock.path, O_RDWR | O_CREAT | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw ArchiveError.unavailable }
        var stamp = stat()
        guard fstat(fd, &stamp) == 0, stamp.st_mode & S_IFMT == S_IFREG, flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            _ = close(fd)
            throw ArchiveError.unavailable
        }
        return fd
    }
    private func end(_ lock: Int32) {
        _ = close(lock)
        running = false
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
        let file = objects.appendingPathComponent(row.manifest.filename)
        if try ArchiveFiles.file(file) != nil {
            guard try JSONDecoder().decode(ArchiveRecord.self, from: Data(contentsOf: file)) == row else { throw ArchiveError.conflict }
        } else { try protectedAtomicWrite(encoder.encode(row), to: file) }
    }
    private func destinations(_ row: ArchiveRecord) throws -> [URL] {
        try row.validate(row.target)
        let base = row.source.root(home)
        let modern = row.paths.map { base.appendingPathComponent($0) }
        guard let migration = row.wechatMigration else { return modern }
        let legacy = WeChatMessageTemp.root(home)
        return modern + migration.paths.map { legacy.appendingPathComponent($0) }
    }
    private func destinationParent(of url: URL, create: Bool = false) throws -> Bool {
        var current = ""
        var attributes = stat()
        let parent = ArchiveFiles.canonicalPath(url.deletingLastPathComponent())
        for component in parent.split(separator: "/") {
            current += "/" + component
            if lstat(current, &attributes) != 0 {
                guard errno == ENOENT else { throw ArchiveError.unavailable }
                if !create { return false }
                guard mkdir(current, 0o700) == 0 || errno == EEXIST,
                      lstat(current, &attributes) == 0 else { throw ArchiveError.unavailable }
            }
            guard attributes.st_mode & S_IFMT == S_IFDIR else { throw ArchiveError.unavailable }
        }
        return true
    }
    private func checkOriginals(_ urls: [URL], stamp: ArchiveStamp) throws {
        for url in urls {
            _ = try ArchiveFiles.directory(url.deletingLastPathComponent())
            guard try ArchiveFiles.file(url) == stamp else { throw ArchiveError.changed }
        }
    }
    private func sameContentStamp(_ current: ArchiveStamp, _ baseline: ArchiveStamp) -> Bool {
        current.key == baseline.key && current.size == baseline.size && current.mtime == baseline.mtime && current.mnanos == baseline.mnanos
    }
    private func markRestored(_ row: ArchiveRecord) {
        let url = restoredRecords.appendingPathComponent(row.id.uuidString + ".json")
        try? protectedAtomicWrite(Data(), to: url)
    }
    private func readManifest(_ url: URL) throws -> ArchiveRecord {
        guard let stamp = try ArchiveFiles.file(url), stamp.size < 1_048_576 else { throw ArchiveError.invalid }
        return try JSONDecoder().decode(ArchiveRecord.self, from: Data(contentsOf: url))
    }
    private func sameVersion(_ lhs: ArchiveRecord, _ rhs: ArchiveRecord) -> Bool {
        lhs.id == rhs.id && lhs.source == rhs.source && lhs.paths == rhs.paths && lhs.bytes == rhs.bytes &&
            lhs.sha256 == rhs.sha256 && lhs.stamp == rhs.stamp && lhs.target == rhs.target && lhs.session == rhs.session &&
            lhs.wechatMigration == rhs.wechatMigration
    }
    private func recordID(_ version: [String]) throws -> UUID {
        let bytes = Array(ArchiveFiles.key(try encoder.encode(version)))
        let key = String(bytes.prefix(8)) + "-" + String(bytes[8..<12]) + "-" + String(bytes[12..<16]) +
            "-" + String(bytes[16..<20]) + "-" + String(bytes[20..<32])
        guard let id = UUID(uuidString: key) else { throw ArchiveError.invalid }
        return id
    }
    private func saveMigrationRecord(_ row: ArchiveRecord, remote: any ArchiveRemote, stage: URL) async throws {
        let data = try encoder.encode(row)
        guard data.count < 1_048_576 else { throw ArchiveError.invalid }
        let file = stage.appendingPathComponent("migration-record")
        try protectedAtomicWrite(data, to: file)
        let path = row.manifest.remotePath
        var writeError: Error?
        do { try await remote.put(file, at: path, sha: ArchiveFiles.key(data), size: Int64(data.count)) }
        catch { writeError = error }
        try Task.checkCancellation()
        let committed: ArchiveRecord
        do {
            let downloaded = try await remote.fetch(path, into: stage)
            committed = try readManifest(downloaded)
        }
        catch { throw writeError ?? error }
        guard sameVersion(committed, row) else { throw ArchiveError.checksum }
        try insert(committed)
    }
    private func objectPath(_ sha: String) -> String { "objects/" + sha + ".bin" }
    private func verifiedObject(_ id: String, sha: String, size: Int64, remote: any ArchiveRemote, in stage: URL) async throws -> URL {
        let url = try await remote.fetch(objectPath(id), into: stage)
        guard try ArchiveFiles.digest(url) == (sha, size) else { throw ArchiveError.checksum }
        return url
    }
}
