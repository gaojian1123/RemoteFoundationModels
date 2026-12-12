// swift-tools-version: 6.2
import PackageDescription

let sharedSwiftSettings: [SwiftSetting] = [
    .enableUpcomingFeature("ExistentialAny"),
    .enableUpcomingFeature("InternalImportsByDefault"),
    .enableUpcomingFeature("MemberImportVisibility"),
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
]

let package = Package(
    name: "RemoteFoundationModels",
    platforms: [
        .iOS("27.0"),
        .macOS("27.0"),
        .visionOS("27.0"),
        .watchOS("27.0"),
    ],
    products: [
        .library(
            name: "RemoteFoundationModels",
            targets: ["RemoteFoundationModels"]
        ),
    ],
    targets: [
        .target(
            name: "RemoteFoundationModelsWire",
            swiftSettings: sharedSwiftSettings
        ),
        .target(
            name: "RemoteFoundationModels",
            dependencies: [
                "RemoteFoundationModelsWire",
            ],
            swiftSettings: sharedSwiftSettings
        ),
        .target(
            name: "RemoteFoundationModelsTestSupport",
            dependencies: [
                "RemoteFoundationModelsWire",
                "RemoteFoundationModels",
            ],
            resources: [
                .copy("Fixtures"),
            ],
            swiftSettings: sharedSwiftSettings
        ),
        .testTarget(
            name: "RemoteFoundationModelsWireTests",
            dependencies: [
                "RemoteFoundationModelsWire",
                "RemoteFoundationModelsTestSupport",
            ],
            swiftSettings: sharedSwiftSettings
        ),
        .testTarget(
            name: "RemoteFoundationModelsTests",
            dependencies: [
                "RemoteFoundationModels",
                "RemoteFoundationModelsWire",
                "RemoteFoundationModelsTestSupport",
            ],
            swiftSettings: sharedSwiftSettings
        ),
    ],
    swiftLanguageModes: [.v6]
)
