// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Caron",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "CaronApp", targets: ["CaronApp"]),
        .executable(name: "caron", targets: ["CaronCLI"]),
        .executable(name: "caron-bench", targets: ["CaronBench"]),
        .library(name: "IPC", targets: ["IPC"]),
        .library(name: "Parser", targets: ["Parser"]),
        .library(name: "SpecEngine", targets: ["SpecEngine"]),
        .library(name: "Themes", targets: ["Themes"]),
        .library(name: "Overlay", targets: ["Overlay"]),
        .library(name: "ShellIntegration", targets: ["ShellIntegration"]),
        .library(name: "Preferences", targets: ["Preferences"]),
    ],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.6.4"),
    ],
    targets: [
        // MARK: - Core Modules
        .target(
            name: "IPC",
            dependencies: []
        ),
        .target(
            name: "Parser",
            dependencies: []
        ),
        .target(
            name: "SpecEngine",
            dependencies: ["Parser"],
            resources: [
                .copy("Resources/Specs")
            ]
        ),
        .target(
            name: "Themes",
            dependencies: [],
            resources: [
                .process("Resources")
            ]
        ),
        .target(
            name: "Overlay",
            dependencies: ["SpecEngine", "Themes"]
        ),
        .target(
            name: "ShellIntegration",
            dependencies: ["IPC", "Parser"],
            resources: [
                .copy("Resources/Shell")
            ]
        ),
        .target(
            name: "Preferences",
            dependencies: ["Themes", "ShellIntegration", "Overlay", "SpecEngine"]
        ),

        // MARK: - Executables
        .executableTarget(
            name: "CaronApp",
            dependencies: [
                "IPC",
                "Parser",
                "SpecEngine",
                "Themes",
                "Overlay",
                "ShellIntegration",
                "Preferences",
                .product(name: "Sparkle", package: "Sparkle"),
            ]
        ),
        .executableTarget(
            name: "CaronCLI",
            dependencies: [
                "IPC",
                "Parser",
                "ShellIntegration",
            ]
        ),
        .executableTarget(
            name: "CaronBench",
            dependencies: [
                "Parser",
                "SpecEngine",
            ]
        ),

        // MARK: - Tests
        .testTarget(
            name: "ParserTests",
            dependencies: ["Parser"]
        ),
        .testTarget(
            name: "SpecEngineTests",
            dependencies: ["SpecEngine", "Parser"]
        ),
        .testTarget(
            name: "IPCIntegrationTests",
            dependencies: ["IPC", "ShellIntegration", "Parser", "SpecEngine"]
        ),
        .testTarget(
            name: "PreferencesAndThemesTests",
            dependencies: ["Themes", "Preferences", "Overlay", "ShellIntegration"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
