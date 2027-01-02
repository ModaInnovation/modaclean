// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "modaClean",
    defaultLocalization: "en",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/ModaInnovation/ModaKit.git", exact: "0.10.0"),
    ],
    targets: [
        .target(name: "CleanCore"),
        .executableTarget(
            name: "modaClean",
            dependencies: [
                "CleanCore",
                .product(name: "ModaDesign", package: "ModaKit"),
                .product(name: "ModaAppCore", package: "ModaKit"),
                .product(name: "ModaDiagnostics", package: "ModaKit"),
                .product(name: "ModaUpdate", package: "ModaKit"),
                .product(name: "ModaPermissions", package: "ModaKit"),
            ]
        ),
        .testTarget(name: "CleanCoreTests", dependencies: ["CleanCore"]),
        .testTarget(name: "modaCleanTests", dependencies: ["modaClean"]),
    ],
    swiftLanguageModes: [.v5]
)
