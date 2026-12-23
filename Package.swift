// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "modaClean",
    defaultLocalization: "en",
    platforms: [.macOS(.v15)],
    targets: [
        .target(name: "CleanCore"),
        .executableTarget(name: "modaClean", dependencies: ["CleanCore"]),
        .testTarget(name: "CleanCoreTests", dependencies: ["CleanCore"]),
    ],
    swiftLanguageModes: [.v5]
)
