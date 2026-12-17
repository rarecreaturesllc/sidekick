// swift-tools-version: 6.2
import PackageDescription

let package = Package(
  name: "Sidekick", platforms: [.macOS(.v26)],
  dependencies: [
    .package(path: "Freefall/app"),
    .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.7", traits: []),
    .package(url: "https://github.com/sparkle-project/Sparkle.git", exact: "2.11.0"),
  ],
  targets: [
    .target(
      name: "InputBridge", path: "InputBridge", linkerSettings: [.linkedFramework("InputMethodKit")]
    ),
    .executableTarget(
      name: "Sidekick", dependencies: [.product(name: "FreefallClient", package: "app"), .product(name: "FreefallCore", package: "app"), "FluidAudio", "Sparkle", "InputBridge"], path: "Sources",
      linkerSettings: [
        .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])
      ]),
  ],
  swiftLanguageModes: [.v5])
