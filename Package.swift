// swift-tools-version: 6.4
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
    .tvOS("27.0"),
    .visionOS("27.0"),
    .watchOS("27.0"),
  ],
  products: [
    .library(
      name: "RemoteFoundationModels",
      targets: ["RemoteFoundationModels"],
    ),
    .library(
      name: "RemoteFoundationModelsOpenAICompatible",
      targets: ["RemoteFoundationModelsOpenAICompatible"],
    ),
  ],
  targets: [
    .target(
      name: "RemoteFoundationModelsCore",
      swiftSettings: sharedSwiftSettings,
    ),
    .target(
      name: "RemoteFoundationModelsOpenAI",
      dependencies: [
        "RemoteFoundationModelsCore"
      ],
      swiftSettings: sharedSwiftSettings,
    ),
    .target(
      name: "RemoteFoundationModelsGemini",
      dependencies: [
        "RemoteFoundationModelsCore"
      ],
      swiftSettings: sharedSwiftSettings,
    ),
    .target(
      name: "RemoteFoundationModels",
      dependencies: [
        "RemoteFoundationModelsCore",
        "RemoteFoundationModelsOpenAI",
        "RemoteFoundationModelsGemini",
      ],
      swiftSettings: sharedSwiftSettings,
    ),
    .target(
      name: "RemoteFoundationModelsOpenAICompatible",
      dependencies: [
        "RemoteFoundationModelsCore",
        "RemoteFoundationModelsOpenAI",
      ],
      swiftSettings: sharedSwiftSettings,
    ),
    .target(
      name: "RemoteFoundationModelsTestSupport",
      dependencies: [
        "RemoteFoundationModelsCore"
      ],
      resources: [
        .copy("Fixtures")
      ],
      swiftSettings: sharedSwiftSettings,
    ),
    .testTarget(
      name: "RemoteFoundationModelsTests",
      dependencies: [
        "RemoteFoundationModels",
        "RemoteFoundationModelsCore",
        "RemoteFoundationModelsOpenAI",
        "RemoteFoundationModelsTestSupport",
      ],
      swiftSettings: sharedSwiftSettings,
    ),
    .testTarget(
      name: "RemoteFoundationModelsOpenAICompatibleTests",
      dependencies: [
        "RemoteFoundationModelsOpenAICompatible",
        "RemoteFoundationModelsTestSupport",
      ],
      swiftSettings: sharedSwiftSettings,
    ),
  ],
  swiftLanguageModes: [.v6],
)
