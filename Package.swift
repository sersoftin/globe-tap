// swift-tools-version: 6.4
// For `swift test` only; the app itself is built by make-dmg.sh.
import PackageDescription

let package = Package(
    name: "GlobeTap",
    platforms: [.macOS(.v27)],
    targets: [
        .executableTarget(name: "GlobeTap", path: "Sources", swiftSettings: [.defaultIsolation(MainActor.self)]),
        .testTarget(name: "GlobeTapTests", dependencies: ["GlobeTap"], path: "Tests"),
    ]
)
