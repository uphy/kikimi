// swift-tools-version:6.0
import PackageDescription

// Vendored library-only manifest derived from:
//   https://github.com/third-intelligence/Haas-ASR
//   path: ondevice/coreml/swift/Package.swift
//   commit: b4c7a4febb51c91ca8ec9d11e1851ae61022866c (2026-12-18)
// CLI, dictation example app, and test targets are omitted here.
let package = Package(
    name: "HaasCoreML",
    // Multifunction Core ML models (one encoder function per input window) need
    // macOS 15 / iOS 18.
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [
        .library(name: "HaasCoreML", targets: ["HaasCoreML"]),
    ],
    targets: [
        // The privacy manifest declares the file-date read (the compiled-model cache key)
        // and the free-storage read (load errors), as App Store apps must.
        .target(
            name: "HaasCoreML",
            resources: [.copy("PrivacyInfo.xcprivacy")]
        ),
    ],
    swiftLanguageModes: [.v5]
)
