import Foundation
import os

#if canImport(HaasCoreML)
import HaasCoreML
#endif

// MARK: - HaasVariant

/// Which Haas-ja-v1.5 Core ML bundle the second-pass decoder runs
/// (`docs/design/52-haas-batch-decode.md` H1).
///
/// Declared outside `#if canImport(HaasCoreML)` so `SttConfig`, `DictationConfig`,
/// `BatchModelDownload`, and unit tests under `Package.swift` share the exact same identifiers and
/// cache layout rules as the Xcode build.
enum HaasVariant: String, Codable, Equatable, Sendable, CaseIterable {
    /// Mac recommended (`cpuAndGPU`, ~1.3 GB folder / 1.2 GB encoder).
    case fp16 = "haas-ja-fp16"
    /// Lightweight / ANE-backed (`cpuAndNeuralEngine`, ~684 MB folder / 600 MB encoder).
    case int8 = "haas-ja-int8"

    static let hfRepoId = "third-intelligence/Haas-ja-v1.5-CoreML"

    /// Encoder weight floor used by `isDownloaded(at:)` so an interrupted transfer leaving JSON
    /// files or a truncated `weight.bin` behind is never reported as ready.
    static let minimumEncoderWeightBytes: Int64 = 100 * 1_024 * 1_024

    static let encoderWeightRelativePath = "encoder.mlpackage/Data/com.apple.CoreML/weights/weight.bin"

    /// Every file required for `HaasTranscriber.load(directory:computeUnits:)` (plus speaker
    /// enrollment and custom-vocabulary metadata bundled in the official HF folder).
    static let requiredRelativePaths: [String] = [
        "config.json",
        "decoder.bin",
        "encoder.mlpackage/Manifest.json",
        "encoder.mlpackage/Data/com.apple.CoreML/model.mlmodel",
        encoderWeightRelativePath,
        "speaker.mlpackage/Manifest.json",
        "mel_filterbank.f32",
        "mel_window.f32",
        "tokenizer.json",
        "vocab.json"
    ]

    var displayName: String {
        switch self {
        case .fp16: return "Haas-ja-v1.5 FP16"
        case .int8: return "Haas-ja-v1.5 INT8"
        }
    }

    var folderName: String {
        switch self {
        case .fp16: return "Haas-ja-v1.5-fp16"
        case .int8: return "Haas-ja-v1.5-int8"
        }
    }

    /// Passed to `HaasTranscriber.computeUnits(named:)`.
    var computeUnitsName: String {
        switch self {
        case .fp16: return "cpuAndGPU"
        case .int8: return "cpuAndNeuralEngine"
        }
    }

    var cacheDirectory: URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        return caches
            .appendingPathComponent("haas-coreml/models", isDirectory: true)
            .appendingPathComponent(folderName, isDirectory: true)
    }

    /// Returns `true` only when every required file exists inside `directory` and the encoder
    /// weight file exceeds `minimumEncoderWeightBytes`.
    static func isDownloaded(at directory: URL) -> Bool {
        let fm = FileManager.default
        for relPath in requiredRelativePaths {
            let fileURL = directory.appendingPathComponent(relPath)
            guard fm.fileExists(atPath: fileURL.path) else {
                return false
            }
        }
        let weightsURL = directory.appendingPathComponent(encoderWeightRelativePath)
        guard let size = try? fm.attributesOfItem(atPath: weightsURL.path)[.size] as? Int64 else {
            return false
        }
        return size > minimumEncoderWeightBytes
    }

    /// Extracts `<rfilename>` entries belonging to `folderName/` from a Hugging Face model API
    /// response, preserving order.
    static func filterModelFiles(from siblings: [String], folderName: String) -> [String] {
        let prefix = folderName.hasSuffix("/") ? folderName : "\(folderName)/"
        return siblings.filter { $0.hasPrefix(prefix) && $0.count > prefix.count }
    }

    static func downloadURL(for rfilename: String) -> URL? {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove("/")
        let encoded = rfilename
            .split(separator: "/", omittingEmptySubsequences: false)
            .map { $0.addingPercentEncoding(withAllowedCharacters: allowed) ?? String($0) }
            .joined(separator: "/")
        return URL(string: "https://huggingface.co/\(hfRepoId)/resolve/main/\(encoded)")
    }

    /// `Haas-ja-v1.5` is Japanese-only. Returns `true` when `language` explicitly names a
    /// non-Japanese locale so callers can log a warning without silently overriding user choice.
    static func isNonJapaneseLanguage(_ language: String) -> Bool {
        let primary = language.lowercased()
            .split(whereSeparator: { $0 == "-" || $0 == "_" })
            .first
            .map(String.init) ?? ""
        return !primary.isEmpty && primary != "ja" && primary != "auto"
    }
}

#if canImport(HaasCoreML)

// MARK: - HaasBatchDecoder

/// One warm Haas-ja-v1.5 (Core ML) batch decoder wrapped in an `actor` so it conforms to
/// `SttBatchDecoding` cleanly (`docs/design/52-haas-batch-decode.md` H2). `HaasTranscriber` is
/// explicitly documented as not thread-safe, and the meeting's two sources and dictation share one
/// instance through `HaasBatchDecoderPool`. Actor isolation does not serialize them:
/// `HaasTranscriber.transcribe` is a `nonisolated async` method that runs off the actor and awaits
/// (encoder window loads), so a second call enters while the first is suspended. `serialLock` holds
/// across those awaits; without it, the mic and system sources resized `Encoder.windows` at once and
/// crashed (EXC_BAD_ACCESS, 2026-12-21).
actor HaasBatchDecoder: SttBatchDecoding {
    /// Core ML bundle's longest encoder window is 3008 mel frames (~30s at 10ms hop). Reusing
    /// `BatchAsrDecoder.splitForSingleWindowDecode` with the same 30s ceiling as `Qwen3BatchDecoder`
    /// keeps cut-point selection and CJK-aware joining consistent across all batch decoders.
    static let maxWindowSamples = 30 * 16_000
    private static let searchStartSeconds = 20.0
    private static let searchEndSeconds = 29.0

    /// Kept on `"verbatim"` to preserve the raw-transcript contract (design 29/49) and avoid
    /// stripping disfluencies before meeting LLM refinement (design 33 MT12).
    private static let outputMode = "verbatim"

    private let transcriber: HaasTranscriber
    private let serialLock = AsyncSerialLock()

    init(transcriber: HaasTranscriber) {
        self.transcriber = transcriber
    }

    /// Ensures the Core ML bundle is downloaded, then loads `HaasTranscriber` with the variant's
    /// recommended compute units.
    static func make(variant: HaasVariant) async throws -> HaasBatchDecoder {
        guard let directory = variant.cacheDirectory else {
            throw HaasModelDownloadError.cacheDirectoryUnavailable
        }
        if !HaasVariant.isDownloaded(at: directory) {
            try await HaasModelDownload.download(variant: variant) { _, _ in }
        }
        let computeUnits = try HaasTranscriber.computeUnits(named: variant.computeUnitsName)
        let transcriber = try await HaasTranscriber.load(directory: directory, computeUnits: computeUnits)
        return HaasBatchDecoder(transcriber: transcriber)
    }

    func transcribe(samples: [Float]) async throws -> String {
        try await serialLock.withLock {
            try await transcribeSerially(samples: samples)
        }
    }

    /// Only ever entered under `serialLock`, one call at a time.
    private func transcribeSerially(samples: [Float]) async throws -> String {
        let ranges = BatchAsrDecoder.splitForSingleWindowDecode(
            samples: samples,
            maxWindowSamples: Self.maxWindowSamples,
            searchStartSeconds: Self.searchStartSeconds,
            searchEndSeconds: Self.searchEndSeconds
        )
        guard ranges.count > 1 else {
            return try await transcriber.transcribe(samples, mode: Self.outputMode)
        }
        var pieceTexts: [String] = []
        pieceTexts.reserveCapacity(ranges.count)
        for range in ranges {
            let trimmed = try await transcriber.transcribe(Array(samples[range]), mode: Self.outputMode)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            pieceTexts.append(trimmed)
        }
        return BatchAsrDecoder.joinPieceTexts(pieceTexts)
    }
}

// MARK: - HaasBatchDecoderLease

/// Idempotent release-bearing handle matching `BatchAsrDecoderLease` / `Qwen3BatchDecoderLease`.
final class HaasBatchDecoderLease: Sendable {
    let decoder: HaasBatchDecoder

    private let hasReleased = OSAllocatedUnfairLock(initialState: false)
    private let onRelease: @Sendable () -> Void

    init(decoder: HaasBatchDecoder, onRelease: @escaping @Sendable () -> Void) {
        self.decoder = decoder
        self.onRelease = onRelease
    }

    func release() {
        let shouldRelease = hasReleased.withLock { alreadyReleased -> Bool in
            guard !alreadyReleased else { return false }
            alreadyReleased = true
            return true
        }
        guard shouldRelease else { return }
        onRelease()
    }
}

// MARK: - HaasBatchDecoderPool

/// Process-wide refcounted registry of warm `HaasBatchDecoder`s, keyed by `HaasVariant` only
/// (`Haas-ja-v1.5` is Japanese-only, so meeting and dictation share a single warm instance whenever
/// they pick the same variant). Mirrors `Qwen3BatchDecoderPool` semantics exactly.
actor HaasBatchDecoderPool {
    static let shared = HaasBatchDecoderPool()

    private struct Entry {
        var decoder: HaasBatchDecoder?
        var loadTask: Task<HaasBatchDecoder, Error>?
        var refcount = 0
    }

    private let load: @Sendable (HaasVariant) async throws -> HaasBatchDecoder
    private var entries: [HaasVariant: Entry] = [:]

    init(
        load: @escaping @Sendable (HaasVariant) async throws -> HaasBatchDecoder = {
            try await HaasBatchDecoder.make(variant: $0)
        }
    ) {
        self.load = load
    }

    func acquire(variant: HaasVariant) async throws -> HaasBatchDecoderLease {
        entries[variant, default: Entry()].refcount += 1

        if let cached = entries[variant]?.decoder {
            return makeLease(variant: variant, decoder: cached)
        }

        let task: Task<HaasBatchDecoder, Error>
        if let inFlight = entries[variant]?.loadTask {
            task = inFlight
        } else {
            let load = self.load
            let newTask = Task { try await load(variant) }
            entries[variant]?.loadTask = newTask
            task = newTask
        }

        do {
            let decoder = try await task.value
            if entries[variant] != nil {
                entries[variant]?.decoder = decoder
                entries[variant]?.loadTask = nil
            }
            if Task.isCancelled {
                decrementRefcount(variant: variant)
                throw CancellationError()
            }
            return makeLease(variant: variant, decoder: decoder)
        } catch {
            entries[variant]?.loadTask = nil
            decrementRefcount(variant: variant)
            throw error
        }
    }

    func refcountForTesting(variant: HaasVariant) -> Int {
        entries[variant]?.refcount ?? 0
    }

    private func decrementRefcount(variant: HaasVariant) {
        guard var entry = entries[variant] else { return }
        entry.refcount -= 1
        if entry.refcount <= 0 {
            entries.removeValue(forKey: variant)
        } else {
            entries[variant] = entry
        }
    }

    private func makeLease(variant: HaasVariant, decoder: HaasBatchDecoder) -> HaasBatchDecoderLease {
        HaasBatchDecoderLease(decoder: decoder) { [weak self] in
            guard let self else { return }
            Task { await self.decrementRefcount(variant: variant) }
        }
    }
}

#endif
