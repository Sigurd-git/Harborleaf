import Foundation

public enum FinderMetadataPreference {
    public static let key = "ignoreFinderDSStore"

    // AppStorage's default need not have been written before the first mount.
    static var enabled: Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }
}
