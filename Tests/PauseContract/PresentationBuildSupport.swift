// Models.swift also defines connection profile validation. The portable
// presentation probe passes a fixed friendly name and never calls those
// app/mount methods. Trap if the probe ever depends on either substitute.
enum NFSExportName {
    static func make(_ value: String) -> String { fatalError("Profile naming is outside the presentation probe") }
    static func isValid(_ value: String) -> Bool { fatalError("Profile validation is outside the presentation probe") }
}
enum MountPathSafety {
    static func validateSyntax(_ value: String) throws { fatalError("Mount validation is outside the presentation probe") }
}
