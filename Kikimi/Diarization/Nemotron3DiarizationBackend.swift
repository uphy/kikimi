import FluidAudio
import Foundation
import OSLog

// MARK: - DiarizationBackendKind

/// `config.yaml`'s `diarization.backend` (`docs/design/53-nemotron3-diarization-backend.md` section 3).
/// Selects which `DiarizationBackend` `MeetingWorkspaceViewModel.defaultDiarizationCoordinatorFactory`
/// builds. Everything downstream of the backend (slot numbering, voiceprints, attribution, storage) is
/// shared, so this is the only switch point.
enum DiarizationBackendKind: String, Sendable, Equatable {
    case lseend
    case nemotron3

    /// Unknown values are misconfiguration: logged as `.warning` and folded back to `.lseend` (the
    /// default), matching `LSEENDVariant.fromDiarizationConfig(name:logger:)`'s shape.
    static func fromDiarizationConfig(name: String, logger: Logger) -> DiarizationBackendKind {
        if let kind = DiarizationBackendKind(rawValue: name.lowercased()) {
            return kind
        }
        logger.warning(
            "diarization.backend=\(name, privacy: .public) is not a supported value (lseend/nemotron3); falling back to lseend"
        )
        return .lseend
    }
}

// MARK: - Nemotron3DiarizationBackend

/// `DiarizationBackend` backed by FluidAudio's `Nemotron3Diarizer` — NVIDIA's Nemotron 3 Diarization
/// (streaming Sortformer successor, up to 8 speakers, 10 ms frames), design 53.
///
/// `Nemotron3Diarizer` emits raw per-chunk speaker probabilities rather than segments, so this backend
/// runs them through its own FluidAudio `DiarizerTimeline` (the same post-processing LS-EEND uses
/// internally) to produce the `DiarizerTimelineUpdate`s `RealtimeDiarizationCoordinator` consumes.
/// Every chunk Nemotron 3 returns is already final (its streaming path is frame-exact with
/// `processComplete`), so all predictions go in as finalized and nothing is ever tentative.
///
/// An `actor` for the same reason as `LSEENDDiarizationBackend`: `Nemotron3Diarizer` is a plain,
/// non-thread-safe class ("own it from one actor or task", FluidAudio's own docs).
actor Nemotron3DiarizationBackend: DiarizationBackend {
    /// Nemotron 3's fixed output resolution and speaker capacity (FluidAudio
    /// `Documentation/Diarization/Nemotron3.md`).
    static let frameDurationSeconds: Float = 0.01
    static let numSpeakers = 8

    /// Presets exposed through `config.yaml`. `offline` (30 s latency, GPU-only) and the split/W8A8
    /// variants are deliberately excluded: the former is not a realtime profile, and the latter need a
    /// side-loaded `.bin` asset this backend does not manage.
    static let supportedPresetNames = ["low", "fast", "fast32", "fast128"]
    static let defaultPresetName = "fast32"

    private let presetName: String
    private let config: Nemotron3Config
    private let timelineConfig: DiarizerTimelineConfig
    private var diarizer: Nemotron3Diarizer?
    private var timeline: DiarizerTimeline

    init(
        presetName: String = Nemotron3DiarizationBackend.defaultPresetName,
        onsetThreshold: Double = DiarizationConfig.default.onsetThreshold,
        offsetThreshold: Double = DiarizationConfig.default.offsetThreshold,
        minDurationOnMs: Int = DiarizationConfig.default.minDurationOnMs,
        minDurationOffMs: Int = DiarizationConfig.default.minDurationOffMs,
        logger: Logger = Logger(subsystem: "io.github.uphy.Kikimi", category: "Nemotron3DiarizationBackend")
    ) {
        let resolved = Self.preset(named: presetName, logger: logger)
        self.presetName = resolved.name
        self.config = resolved.config
        let timelineConfig = Self.makeTimelineConfig(
            onsetThreshold: onsetThreshold,
            offsetThreshold: offsetThreshold,
            minDurationOnMs: minDurationOnMs,
            minDurationOffMs: minDurationOffMs
        )
        self.timelineConfig = timelineConfig
        self.timeline = DiarizerTimeline(config: timelineConfig)
    }

    /// Resolves `diarization.nemotron3_preset`. Unknown names log a `.warning` and fall back to
    /// `fast32`.
    static func preset(named name: String, logger: Logger) -> (name: String, config: Nemotron3Config) {
        let lowered = name.lowercased()
        if supportedPresetNames.contains(lowered), let config = Nemotron3Config.preset(named: lowered) {
            return (lowered, config)
        }
        logger.warning(
            """
            diarization.nemotron3_preset=\(name, privacy: .public) is not a supported value \
            (\(supportedPresetNames.joined(separator: "/"), privacy: .public)); falling back to \(defaultPresetName, privacy: .public)
            """
        )
        return (defaultPresetName, .fast32)
    }

    /// The timeline post-processing, sharing `config.yaml`'s onset/offset/min-duration gates with
    /// LS-EEND but converted against Nemotron 3's 10 ms frame. `maxStoredFrames: 0` and
    /// `storeSegments: false` keep a multi-hour recording from accumulating every frame/segment in
    /// memory: the coordinator only ever reads the per-update `finalizedSegments`.
    static func makeTimelineConfig(
        onsetThreshold: Double,
        offsetThreshold: Double,
        minDurationOnMs: Int,
        minDurationOffMs: Int
    ) -> DiarizerTimelineConfig {
        DiarizerTimelineConfig(
            numSpeakers: numSpeakers,
            frameDurationSeconds: frameDurationSeconds,
            onsetThreshold: Float(onsetThreshold),
            offsetThreshold: Float(offsetThreshold),
            minFramesOn: LSEENDDiarizationBackend.timelineFrames(ms: minDurationOnMs, frameDurationSeconds: frameDurationSeconds),
            minFramesOff: LSEENDDiarizationBackend.timelineFrames(ms: minDurationOffMs, frameDurationSeconds: frameDurationSeconds),
            maxStoredFrames: 0,
            storeSegments: false
        )
    }

    /// Feeds each chunk's probabilities into `timeline` as finalized frames and merges the resulting
    /// updates into one, or returns `nil` when no chunk produced a finalized segment. Pure apart from
    /// mutating `timeline`, so it is unit-testable with synthetic probabilities (no CoreML).
    static func appendChunks(_ chunks: [[Float]], to timeline: DiarizerTimeline) throws -> DiarizerTimelineUpdate? {
        var segments: [DiarizerSegment] = []
        var last: DiarizerTimelineUpdate?
        for probabilities in chunks where !probabilities.isEmpty {
            let update = try timeline.addPredictions(finalizedPredictions: probabilities, tentativePredictions: [])
            segments.append(contentsOf: update.finalizedSegments)
            last = update
        }
        guard let last, !segments.isEmpty else {
            return nil
        }
        return DiarizerTimelineUpdate(finalizedSegments: segments, chunkResult: last.chunkResult)
    }

    /// Frames of silence appended at the end of a stream so every speaker's still-open run closes and
    /// is emitted as a finalized segment. Must exceed the min-off gap (otherwise the silence would be
    /// bridged) plus any offset padding.
    static func closingSilenceFrameCount(for config: DiarizerTimelineConfig) -> Int {
        config.minFramesOff + config.offsetPadFrames + 2
    }

    /// Downloads/loads the preset's CoreML bundle into FluidAudio's own model cache on first use.
    func initialize() async throws {
        let models = try await Nemotron3Models.loadFromHuggingFace(config: config)
        diarizer = Nemotron3Diarizer(config: config, models: models)
        timeline = DiarizerTimeline(config: timelineConfig)
    }

    func addAudio(_ samples: [Float]) async throws {
        guard let diarizer else {
            throw DiarizationBackendError.notInitialized
        }
        diarizer.appendAudio(samples)
    }

    func process() async throws -> DiarizerTimelineUpdate? {
        guard let diarizer else {
            throw DiarizationBackendError.notInitialized
        }
        let chunks = try diarizer.processBufferedAudio()
        return try Self.appendChunks(chunks.map(\.probabilities), to: timeline)
    }

    /// Flushes the trailing partial chunk, then closes every open run with a short block of silence.
    /// Terminal, like `LSEENDDiarizationBackend.finalizeSession()`: the coordinator always follows it
    /// with `reset()`.
    func finalizeSession() async throws -> DiarizerTimelineUpdate? {
        guard let diarizer else {
            throw DiarizationBackendError.notInitialized
        }
        var chunks = try diarizer.finishStream().map(\.probabilities)
        let silence = Self.closingSilenceFrameCount(for: timelineConfig)
        chunks.append([Float](repeating: 0, count: silence * Self.numSpeakers))
        let update = try Self.appendChunks(chunks, to: timeline)
        timeline.finalize()
        return update
    }

    func reset() async {
        diarizer?.reset()
        timeline = DiarizerTimeline(config: timelineConfig)
    }
}
