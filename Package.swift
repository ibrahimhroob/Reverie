// swift-tools-version: 6.0
import Foundation
import PackageDescription

// With only the Command Line Tools installed, SwiftPM doesn't always find the Testing macro plugin.
let testingPlugins = "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing"
let testSettings: [SwiftSetting] = FileManager.default.fileExists(atPath: testingPlugins) ? [.unsafeFlags(["-plugin-path", testingPlugins])] : []

let package = Package(
    name: "Reverie",
    platforms: [.macOS("26.0")],
    products: [
        .executable(name: "Reverie", targets: ["Reverie"]),
        .executable(name: "reverie-cli", targets: ["ReverieCLI"]),
    ],
    targets: [
        .target(name: "ReverieCore"),
        .executableTarget(name: "Reverie", dependencies: ["ReverieCore"]),
        .executableTarget(name: "ReverieCLI", dependencies: ["ReverieCore"]),
        .testTarget(name: "ReverieCoreTests", dependencies: ["ReverieCore"], swiftSettings: testSettings),
        .testTarget(name: "ReverieAppTests", dependencies: ["Reverie", "ReverieCore"], swiftSettings: testSettings),
    ],
    swiftLanguageModes: [.v5]
)
