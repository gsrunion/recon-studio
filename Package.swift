// swift-tools-version:6.0
import PackageDescription

let v5: [SwiftSetting] = [.swiftLanguageMode(.v5)]

let package = Package(
    name: "recon-studio",
    platforms: [.macOS(.v15)],
    targets: [
        .target(name: "ReconKit", swiftSettings: v5),
        .executableTarget(name: "recon", dependencies: ["ReconKit"], swiftSettings: v5),
        .executableTarget(name: "ReconStudio", dependencies: ["ReconKit"], swiftSettings: v5),
    ]
)
