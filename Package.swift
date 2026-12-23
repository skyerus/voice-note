// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "VoiceNote",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "VoiceNoteCore", targets: ["VoiceNoteCore"]),
        .executable(name: "VoiceNote", targets: ["VoiceNote"])
    ],
    targets: [
        .target(
            name: "VoiceNoteCore",
            path: "Sources/VoiceNoteCore"
        ),
        .executableTarget(
            name: "VoiceNote",
            dependencies: ["VoiceNoteCore"],
            path: "Sources/VoiceNote"
        ),
        .testTarget(
            name: "VoiceNoteCoreTests",
            dependencies: ["VoiceNoteCore"],
            path: "Tests/VoiceNoteCoreTests"
        )
    ]
)
