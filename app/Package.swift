// swift-tools-version:6.2
import Foundation
import PackageDescription

// The published source has no tests, so they are only part of the package where they exist.
let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
let tests: [Target] = FileManager.default.fileExists(atPath: folder + "/Tests") ? [
    .testTarget(name: "TadpoleCoreTests", dependencies: ["TadpoleCore"]),
    // Only what works without a screen, and never with the real clipboard or the shortcut.
    .testTarget(name: "TadpoleTests", dependencies: ["Tadpole", "TadpoleCore"]),
] : []

let package = Package(
    name: "Tadpole",
    platforms: [.macOS("26.0")],
    products: [.executable(name: "Tadpole", targets: ["Tadpole"])],
    targets: [
        // Everything that does not need a window: protocol client, recording file, history, dictation logic.
        .target(name: "TadpoleCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        // Menu bar, windows, microphone, hot key and pasting.
        .executableTarget(name: "Tadpole", dependencies: ["TadpoleCore"], linkerSettings: [.linkedFramework("Carbon")]),
    ] + tests,
    swiftLanguageModes: [.v5]
)
