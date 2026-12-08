// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Harborleaf",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "HarborleafCore", targets: ["HarborleafCore"]),
        .executable(name: "Harborleaf", targets: ["Harborleaf"]),
        .executable(name: "harborleafctl", targets: ["HarborleafCLI"]),
        .executable(name: "harborleaf-check", targets: ["HarborleafCheck"]),
        .executable(name: "harborleaf-ssh-check", targets: ["HarborleafSSHCheck"]),
        .executable(name: "harborleaf-offline-check", targets: ["HarborleafOfflineCheck"])
    ],
    targets: [
        .target(name: "CodexZstd", path: "Vendor/zstd", exclude: ["LICENSE", "README.md", "zstddeclib.inc"]),
        .target(name: "HarborleafCore", dependencies: ["CodexZstd"]),
        .executableTarget(name: "Harborleaf", dependencies: ["HarborleafCore"]),
        .executableTarget(name: "HarborleafCLI", dependencies: ["HarborleafCore"]),
        .executableTarget(name: "HarborleafCheck", dependencies: ["HarborleafCore"]),
        .executableTarget(name: "HarborleafSSHCheck", dependencies: ["HarborleafCore"]),
        .executableTarget(name: "HarborleafOfflineCheck", dependencies: ["HarborleafCore"]),
        .testTarget(name: "HarborleafCoreTests", dependencies: ["HarborleafCore"])
    ],
    swiftLanguageModes: [.v5]
)
