// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "VoiceBar",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "VoiceBarCore", targets: ["VoiceBarCore"]),
        .executable(name: "VoiceBar", targets: ["VoiceBar"]),
        .executable(name: "VoiceBarTests", targets: ["VoiceBarTests"])
    ],
    targets: [
        .target(
            name: "VoiceBarCore",
            path: "Sources/VoiceBarCore"
        ),
        .executableTarget(
            name: "VoiceBar",
            dependencies: ["VoiceBarCore"],
            path: "Sources/VoiceBar",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Speech"),
                .linkedFramework("Security"),
                .linkedFramework("Carbon"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("ServiceManagement")
            ]
        ),
        .executableTarget(
            name: "VoiceBarTests",
            dependencies: ["VoiceBarCore"],
            path: "Sources/VoiceBarTests"
        )
    ]
)
