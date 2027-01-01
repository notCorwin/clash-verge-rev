// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "ClashVerge",
    defaultLocalization: "en",
    platforms: [
        .macOS(.v13),
    ],
    products: [
        .library(name: "ClashVergeCore", targets: ["ClashVergeCore"]),
        .library(name: "ClashVergeTunnelShared", targets: ["ClashVergeTunnelShared"]),
        .executable(name: "ClashVerge", targets: ["ClashVerge"]),
        .executable(name: "ClashVergeNetworkExtension", targets: ["ClashVergeNetworkExtension"]),
        .executable(name: "ClashVergeScriptRunner", targets: ["ClashVergeScriptRunner"]),
    ],
    targets: [
        .target(
            name: "ClashVergeTunnelShared",
            path: "Sources/ClashVergeTunnelShared"
        ),
        .target(
            name: "ClashVergeNetworkExtensionShim",
            path: "Sources/ClashVergeNetworkExtensionShim",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedLibrary("bsm"),
            ]
        ),
        .target(
            name: "ClashVergeCore",
            dependencies: ["ClashVergeTunnelShared"],
            path: "Sources/ClashVergeCore"
        ),
        .executableTarget(
            name: "ClashVerge",
            dependencies: ["ClashVergeCore", "ClashVergeTunnelShared"],
            path: "Sources/ClashVerge",
            resources: [
                .copy("Resources/locales"),
                .copy("Resources/icon.png"),
                .copy("Resources/PrivacyInfo.xcprivacy"),
            ]
        ),
        .executableTarget(
            name: "ClashVergeNetworkExtension",
            dependencies: ["ClashVergeTunnelShared", "ClashVergeNetworkExtensionShim"],
            path: "Sources/ClashVergeNetworkExtension",
            linkerSettings: [
                .linkedFramework("NetworkExtension"),
                .linkedFramework("Network"),
            ]
        ),
        .executableTarget(
            name: "ClashVergeScriptRunner",
            path: "Sources/ClashVergeScriptRunner",
            linkerSettings: [
                .linkedFramework("JavaScriptCore"),
            ]
        ),
        .testTarget(
            name: "ClashVergeCoreTests",
            dependencies: ["ClashVergeCore", "ClashVergeTunnelShared"],
            path: "Tests/ClashVergeCoreTests"
        ),
    ],
    swiftLanguageVersions: [.v5]
)
