import Foundation
@testable import Kikimi
import Testing

@Suite("Haas-ja-v1.5 batch decode helpers (design 51)")
struct HaasBatchDecodeTests {
    @Test("variants expose expected identifiers, folder names, and compute units")
    func variantMetadata() {
        #expect(HaasVariant.fp16.rawValue == "haas-ja-fp16")
        #expect(HaasVariant.fp16.folderName == "Haas-ja-v1.5-fp16")
        #expect(HaasVariant.fp16.computeUnitsName == "cpuAndGPU")

        #expect(HaasVariant.int8.rawValue == "haas-ja-int8")
        #expect(HaasVariant.int8.folderName == "Haas-ja-v1.5-int8")
        #expect(HaasVariant.int8.computeUnitsName == "cpuAndNeuralEngine")

        #expect(HaasVariant.fp16.cacheDirectory?.lastPathComponent == "Haas-ja-v1.5-fp16")
        #expect(HaasVariant.int8.cacheDirectory?.lastPathComponent == "Haas-ja-v1.5-int8")
    }

    @Test("filterModelFiles keeps only entries under the requested variant folder")
    func filterModelFiles() {
        let siblings = [
            ".gitattributes",
            "README.md",
            "Haas-ja-v1.5-fp16/",
            "Haas-ja-v1.5-fp16/config.json",
            "Haas-ja-v1.5-fp16/encoder.mlpackage/Data/com.apple.CoreML/weights/weight.bin",
            "Haas-ja-v1.5-int8/config.json",
            "Haas-ja-v1.5-fp16-extra/config.json"
        ]
        let filtered = HaasVariant.filterModelFiles(from: siblings, folderName: HaasVariant.fp16.folderName)
        #expect(filtered == [
            "Haas-ja-v1.5-fp16/config.json",
            "Haas-ja-v1.5-fp16/encoder.mlpackage/Data/com.apple.CoreML/weights/weight.bin"
        ])
    }

    @Test("downloadURL points to the official Hugging Face resolve/main path")
    func downloadURL() {
        let path = "Haas-ja-v1.5-fp16/encoder.mlpackage/Data/com.apple.CoreML/weights/weight.bin"
        let url = HaasVariant.downloadURL(for: path)
        #expect(
            url?.absoluteString
                == "https://huggingface.co/third-intelligence/Haas-ja-v1.5-CoreML/resolve/main/\(path)"
        )
    }

    @Test("isNonJapaneseLanguage flags explicit non-ja locales while allowing ja and auto")
    func nonJapaneseLanguageCheck() {
        #expect(!HaasVariant.isNonJapaneseLanguage("ja"))
        #expect(!HaasVariant.isNonJapaneseLanguage("ja-JP"))
        #expect(!HaasVariant.isNonJapaneseLanguage("JA_JP"))
        #expect(!HaasVariant.isNonJapaneseLanguage("auto"))
        #expect(!HaasVariant.isNonJapaneseLanguage(""))
        #expect(HaasVariant.isNonJapaneseLanguage("en"))
        #expect(HaasVariant.isNonJapaneseLanguage("en-US"))
        #expect(HaasVariant.isNonJapaneseLanguage("zh_CN"))
    }

    @Test("isDownloaded validates required files and encoder weight size")
    func isDownloadedValidation() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("HaasBatchDecodeTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        #expect(!HaasVariant.isDownloaded(at: dir))

        let fm = FileManager.default
        for relPath in HaasVariant.requiredRelativePaths {
            let fileURL = dir.appendingPathComponent(relPath)
            try fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("ok".utf8).write(to: fileURL)
        }
        // Small weight.bin must not count as ready (truncated/interrupted download).
        #expect(!HaasVariant.isDownloaded(at: dir))

        // Sparse-extend past the 100 MB floor without allocating real blocks.
        let weightsURL = dir.appendingPathComponent(HaasVariant.encoderWeightRelativePath)
        let handle = try FileHandle(forWritingTo: weightsURL)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(HaasVariant.minimumEncoderWeightBytes + 1))

        #expect(HaasVariant.isDownloaded(at: dir))

        // Removing a companion file invalidates readiness.
        try fm.removeItem(at: dir.appendingPathComponent("tokenizer.json"))
        #expect(!HaasVariant.isDownloaded(at: dir))
    }

    @Test("BatchModelDownload handles Haas cleanly on the current build path")
    func batchModelDownloadPath() {
        let target = BatchModelDownload.target(batchModel: HaasVariant.fp16.rawValue, language: "ja-JP")
        #if canImport(HaasCoreML)
        if case .haas(let variant) = target {
            #expect(variant == .fp16)
        } else {
            Issue.record("expected .haas(.fp16) target")
        }
        #expect(BatchModelDownload.allTargets(language: "ja-JP").contains { $0.label == HaasVariant.fp16.displayName })
        #else
        if case .parakeet = target {
            // Expected on Package.swift (macOS 14) builds without HaasCoreML.
        } else {
            Issue.record("expected .parakeet fallback target when HaasCoreML is unavailable")
        }
        #endif
    }
}
