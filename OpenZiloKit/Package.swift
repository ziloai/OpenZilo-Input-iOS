// swift-tools-version:5.9
import PackageDescription

// Native dependencies are produced by scripts/bootstrap.sh:
//   Vendor/libopenziloFFI.xcframework + Sources/LibOpenZilo/libopenzilo.swift (scripts/build-libopenzilo.sh)
//   Vendor/SherpaOnnxC.xcframework (scripts/fetch-sherpa-onnx.sh)
let package = Package(
    name: "OpenZiloKit",
    defaultLocalization: "en",
    platforms: [.iOS(.v17)],
    products: [
        // Lightweight code shared by the app and the keyboard extension. No native dependencies.
        .library(name: "OpenZiloShared", targets: ["OpenZiloShared"]),
        // Bluetooth transport, ring session/controller and firmware updates (port of Connect's ring-core).
        .library(name: "OpenZiloCore", targets: ["OpenZiloCore"]),
        // On-device speech recognition backed by sherpa-onnx (port of Input's LocalSpeech).
        .library(name: "OpenZiloSpeech", targets: ["OpenZiloSpeech"]),
        // Live ring audio capture for dictation: Opus decoding and live/final recognition.
        .library(name: "OpenZiloDictation", targets: ["OpenZiloDictation"]),
        // Locating a lost ring from Bluetooth signal strength and the phone's motion. Pure Swift.
        .library(name: "OpenZiloFind", targets: ["OpenZiloFind"]),
        // Ring motion gestures: preprocessing and template matching (DTW). Pure Swift.
        .library(name: "OpenZiloGesture", targets: ["OpenZiloGesture"]),
    ],
    targets: [
        .binaryTarget(name: "libopenziloFFI", path: "Vendor/libopenziloFFI.xcframework"),
        .binaryTarget(name: "SherpaOnnxC", path: "Vendor/SherpaOnnxC.xcframework"),
        .target(
            name: "LibOpenZilo",
            dependencies: ["libopenziloFFI"],
            exclude: ["README.md"]
        ),
        .target(name: "OpenZiloShared"),
        .target(name: "OpenZiloCore", dependencies: ["LibOpenZilo", "OpenZiloShared"]),
        .target(name: "OpenZiloSpeech", dependencies: ["SherpaOnnxC", "OpenZiloShared"]),
        .target(name: "OpenZiloDictation", dependencies: ["OpenZiloCore", "OpenZiloSpeech"]),
        .target(name: "OpenZiloFind"),
        .target(name: "OpenZiloGesture"),
        .testTarget(name: "OpenZiloSharedTests", dependencies: ["OpenZiloShared"]),
        .testTarget(name: "OpenZiloCoreTests", dependencies: ["OpenZiloCore"]),
        .testTarget(name: "OpenZiloSpeechTests", dependencies: ["OpenZiloSpeech"]),
        .testTarget(name: "OpenZiloDictationTests", dependencies: ["OpenZiloDictation"]),
        .testTarget(name: "OpenZiloFindTests", dependencies: ["OpenZiloFind"]),
        .testTarget(name: "OpenZiloGestureTests", dependencies: ["OpenZiloGesture"]),
    ]
)
