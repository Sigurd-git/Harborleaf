import Foundation

/// Only these volume-wide actions are available in the storage sheet. In
/// particular, clearing ordinary cache cannot send an unpin or a path.
package enum StorageAction: String, Sendable {
    case report = "storageReport"
    case reclaim = "reclaimStorage"
    case releaseCache
}

package struct StorageReport: Decodable, Equatable, Sendable {
    package enum Deferral: String, Decodable, Sendable { case busy, space }

    package let bytesUsed: Int64
    package let offlineBytes: Int64
    package let cacheBytes: Int64
    package let protectedBytes: Int64
    package let deletedBytes: Int64
    package let databaseFreeBytes: Int64
    package let databaseBytes: Int64
    package let snapshotBytes: Int64
    package let snapshotCount: Int
    package let rootPinned: Bool
    package let pinRules: Int
    package let exclusions: Int
    package let identityBlocked: Bool
    package let databaseDeferred: Deferral?
    package let releasedBytes: Int64

    package var reclaimable: Int64 {
        deletedBytes + (databaseDeferred == nil ? databaseFreeBytes : 0)
    }

    func validate() throws {
        var remaining = bytesUsed
        for amount in [offlineBytes, cacheBytes, protectedBytes, deletedBytes, databaseFreeBytes, databaseBytes, snapshotBytes] {
            guard amount >= 0, amount <= remaining else { throw FileIntegrationError.invalidResponse }
            remaining -= amount
        }
        guard remaining == 0, snapshotCount >= 0, pinRules >= 0, exclusions >= 0,
              !rootPinned || pinRules > 0, releasedBytes >= 0 else { throw FileIntegrationError.invalidResponse }
    }
}
