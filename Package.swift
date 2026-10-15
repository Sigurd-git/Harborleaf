// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CloudMount",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "CloudMountCore", targets: ["CloudMountCore"]),
        .executable(name: "CloudMount", targets: ["CloudMount"]),
        .executable(name: "cloudmountctl", targets: ["CloudMountCLI"]),
        .executable(name: "cloudmount-check", targets: ["CloudMountCheck"]),
        .executable(name: "cloudmount-ssh-check", targets: ["CloudMountSSHCheck"]),
        .executable(name: "cloudmount-offline-check", targets: ["CloudMountOfflineCheck"])
    ],
    targets: [
        .target(name: "CloudMountCore"),
        .executableTarget(name: "CloudMount", dependencies: ["CloudMountCore"]),
        .executableTarget(name: "CloudMountCLI", dependencies: ["CloudMountCore"]),
        .executableTarget(name: "CloudMountCheck", dependencies: ["CloudMountCore"]),
        .executableTarget(name: "CloudMountSSHCheck", dependencies: ["CloudMountCore"]),
        .executableTarget(name: "CloudMountOfflineCheck", dependencies: ["CloudMountCore"]),
        .testTarget(name: "CloudMountCoreTests", dependencies: ["CloudMountCore"])
    ],
    swiftLanguageModes: [.v5]
)
