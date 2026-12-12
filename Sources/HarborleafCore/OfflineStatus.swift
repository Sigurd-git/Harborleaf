import Foundation

/// The wire response is an object, not an RC envelope. Nil Go slices/maps are
/// accepted as empty; identity fields must always be present.
struct OfflineStatus: Codable, Sendable {
    struct TransferPresentation: Codable, Sendable {
        var queued: Int
        var uploading: Int
        var errors: Int
        var retrying: Int
        var verifying: Int
        var needsAttention: Int
        var nextAttemptAt: Int64?
        var transfers: [OfflineTransfer]?
        var badgeOverrides: [String: String]? = nil
    }

    var version: Int
    var pid: Int32
    var volumeID: UUID
    var online: Bool
    var paused: Bool
    var initialized: Bool
    var identityBlocked: Bool
    var bytesUsed: Int64
    var queued: Int
    var uploading: Int
    var errors: Int
    var outOfSpace: Bool
    var speed: Double
    var bytesTransferred: Int64
    var pinTotal: Int
    var pinReady: Int
    var conflicts: Int
    var conditionalWrites: Bool
    var lastError: String
    var transfers: [OfflineTransfer]?
    var badges: [String: String]?
    var cached: [String: Bool]?
    var cachedFileCount: Int? = nil
    var retrying: Int? = nil
    var verifying: Int? = nil
    var needsAttention: Int? = nil
    var nextAttemptAt: Int64? = nil
    var missingPins: [String]? = nil
    var freeBytes: Int64? = nil
    var minimumFreeBytes: Int64? = nil
    var spaceShortfallBytes: Int64? = nil
    var lastSaveFailedAt: Int64? = nil
    var lastSaveFailureCode: String? = nil
    var lastSaveFailurePath: String? = nil
    var transferPresentation: TransferPresentation? = nil

    func snapshot(mountPath: String, phase: MountPhase, migrationMessage: String = "") -> MountSnapshot {
        let presentation = transferPresentation
        let displayedBadges = (badges ?? [:]).merging(presentation?.badgeOverrides ?? [:]) { _, visible in visible }
        var snapshot = MountSnapshot(phase: phase, message: "",
            mountPath: mountPath, bytesUsed: bytesUsed,
            queued: presentation?.queued ?? queued, uploading: presentation?.uploading ?? uploading, errors: presentation?.errors ?? errors,
            outOfSpace: outOfSpace, speed: speed, bytesTransferred: bytesTransferred, lastError: lastError,
            online: online, paused: paused, initialized: initialized, identityBlocked: identityBlocked,
            pinTotal: pinTotal, pinReady: pinReady, conflicts: conflicts, conditionalWrites: conditionalWrites,
            transferItems: (presentation == nil ? transfers : presentation?.transfers) ?? [], badges: displayedBadges, engineVersion: 2, migrationMessage: migrationMessage)
        if let presentation {
            snapshot.retrying = presentation.retrying
            snapshot.verifying = presentation.verifying
            snapshot.needsAttention = presentation.needsAttention
            snapshot.nextAttemptAt = presentation.nextAttemptAt
            snapshot.unfilteredLocalChanges = queued > 0 || uploading > 0 || errors > 0 || conflicts > 0
        } else {
            snapshot.retrying = retrying
            snapshot.verifying = verifying
            snapshot.needsAttention = needsAttention
            snapshot.nextAttemptAt = nextAttemptAt
        }
        snapshot.missingPins = missingPins
        snapshot.freeBytes = freeBytes; snapshot.minimumFreeBytes = minimumFreeBytes; snapshot.spaceShortfallBytes = spaceShortfallBytes
        snapshot.cached = cached
        snapshot.cachedFileCount = cachedFileCount
        snapshot.lastSaveFailedAt = lastSaveFailedAt
        snapshot.lastSaveFailureCode = lastSaveFailureCode
        snapshot.lastSaveFailurePath = lastSaveFailurePath
        return snapshot
    }
}
