// swift-tools-version: 6.0
import PackageDescription

// Replays a recorded session's system audio through a diarization engine offline and writes the
// turns in Kikimi's diarization.jsonl shape. Standalone (not a KikimiTests target) because the
// evaluation runs for minutes per meeting and needs the real models. See tools/diar-eval/README.md.
//
// FluidAudio is pinned to the same version as the app (Package.swift) so the engines behave the
// same way they do in Kikimi.
let package = Package(
    name: "DiarRunner",
    platforms: [.macOS(.v15)],
    dependencies: [.package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.17.7")],
    targets: [
        .executableTarget(
            name: "DiarRunner",
            dependencies: [.product(name: "FluidAudio", package: "FluidAudio")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
