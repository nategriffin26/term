// swift-tools-version: 6.2
import PackageDescription

// Hex's on-device dictation (anomalyco/hex, MIT; see NOTICE.md), shared by Term and by other apps
// that add it by path (SwiftPM) or through HexPipeline.podspec and HexDictation.podspec (CocoaPods).
// HexPipeline: Hex's steps from a speech model's text to the text it inserts, the cleanup tagger
// included. HexDictation: Hex's speech engines, and one call from samples to that text; it
// re-exports HexPipeline, so apps import HexDictation alone.
let package = Package(
    name: "HexDictation",
    platforms: [.iOS("26.0"), .macOS("26.0")],
    products: [
        .library(name: "HexDictation", targets: ["HexDictation"]),
        // Mac only: transcribes files through the same engines and pipeline (measurement and checks).
        .executable(name: "hexdict", targets: ["hexdict"]),
    ],
    dependencies: [
        // As Hex pins it, ASR only: `traits: []` leaves out TTS (and its G2P bundle), the diarizer
        // and NeMo text processing.
        .package(url: "https://github.com/FluidInference/FluidAudio.git", exact: "0.18.5", traits: []),
    ],
    targets: [
        .target(name: "HexPipeline"),
        .target(
            name: "HexDictation",
            dependencies: ["HexPipeline", .product(name: "FluidAudio", package: "FluidAudio")]
        ),
        .executableTarget(name: "hexdict", dependencies: ["HexDictation"]),
        .testTarget(name: "HexPipelineTests", dependencies: ["HexPipeline"], resources: [.copy("Fixtures")]),
        .testTarget(name: "HexDictationTests", dependencies: ["HexDictation"]),
    ],
    swiftLanguageModes: [.v6]
)
