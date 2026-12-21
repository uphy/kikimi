import FluidAudio
import Foundation
import OSLog
import Testing

@testable import Kikimi

/// Layer-1 coverage for `docs/design/53-nemotron3-diarization-backend.md`: config parsing and the
/// pure probability → segment seam of `Nemotron3DiarizationBackend`. Loading the real model needs
/// CoreML and a HuggingFace download, which layer-1 tests never do.
@Suite("Nemotron3DiarizationBackend")
struct Nemotron3DiarizationBackendTests {
    private let logger = Logger(subsystem: "io.github.uphy.Kikimi", category: "Nemotron3DiarizationBackendTests")

    // MARK: - Config parsing

    @Test("backend names map case-insensitively; unknown values fall back to lseend")
    func backendKindParsing() {
        #expect(DiarizationBackendKind.fromDiarizationConfig(name: "lseend", logger: logger) == .lseend)
        #expect(DiarizationBackendKind.fromDiarizationConfig(name: "Nemotron3", logger: logger) == .nemotron3)
        #expect(DiarizationBackendKind.fromDiarizationConfig(name: "sortformer", logger: logger) == .lseend)
        #expect(DiarizationBackendKind.fromDiarizationConfig(name: "", logger: logger) == .lseend)
    }

    @Test("supported presets resolve to themselves; offline and unknown names fall back to fast32")
    func presetParsing() {
        for name in ["low", "fast", "fast32", "fast128"] {
            #expect(Nemotron3DiarizationBackend.preset(named: name, logger: logger).name == name)
        }
        #expect(Nemotron3DiarizationBackend.preset(named: "LOW", logger: logger).name == "low")
        #expect(Nemotron3DiarizationBackend.preset(named: "offline", logger: logger).name == "fast32")
        #expect(Nemotron3DiarizationBackend.preset(named: "bogus", logger: logger).name == "fast32")
    }

    @Test("a partial diarization section defaults backend to nemotron3 and the preset to fast32")
    func configDefaults() throws {
        let decoded = try JSONDecoder().decode(DiarizationConfig.self, from: Data(#"{"enabled": true}"#.utf8))
        #expect(decoded.backend == "nemotron3")
        #expect(decoded.nemotron3Preset == "fast32")

        let explicit = try JSONDecoder().decode(
            DiarizationConfig.self,
            from: Data(#"{"backend": "lseend", "nemotron3_preset": "low"}"#.utf8)
        )
        #expect(explicit.backend == "lseend")
        #expect(explicit.nemotron3Preset == "low")
    }

    // MARK: - Timeline

    @Test("min-duration gates are converted against the 10 ms frame")
    func timelineConfigUsesTenMsFrames() {
        let config = Nemotron3DiarizationBackend.makeTimelineConfig(
            onsetThreshold: 0.5, offsetThreshold: 0.5, minDurationOnMs: 250, minDurationOffMs: 250
        )
        #expect(config.numSpeakers == 8)
        #expect(config.minFramesOn == 25)
        #expect(config.minFramesOff == 25)
        #expect(config.maxStoredFrames == 0)
    }

    /// `[frames * 8]` probabilities with `speaker` active (1.0) over `activeFrames`, others silent.
    private func probabilities(frames: Int, speaker: Int, activeFrames: Range<Int>) -> [Float] {
        var probs = [Float](repeating: 0, count: frames * Nemotron3DiarizationBackend.numSpeakers)
        for frame in activeFrames {
            probs[frame * Nemotron3DiarizationBackend.numSpeakers + speaker] = 1
        }
        return probs
    }

    @Test("chunks become finalized segments on the generation's own timeline, across chunk boundaries")
    func chunksBecomeSegments() throws {
        let config = Nemotron3DiarizationBackend.makeTimelineConfig(
            onsetThreshold: 0.5, offsetThreshold: 0.5, minDurationOnMs: 0, minDurationOffMs: 0
        )
        let timeline = DiarizerTimeline(config: config)
        // Speaker 2 talks from 0.5 s to 1.5 s, straddling two 1-second chunks, then goes silent.
        let first = probabilities(frames: 100, speaker: 2, activeFrames: 50..<100)
        let second = probabilities(frames: 100, speaker: 2, activeFrames: 0..<50)
        let update = try #require(try Nemotron3DiarizationBackend.appendChunks([first, second], to: timeline))
        let segment = try #require(update.finalizedSegments.first)
        #expect(update.finalizedSegments.count == 1)
        #expect(segment.speakerIndex == 2)
        #expect(abs(segment.startTime - 0.5) < 0.011)
        #expect(abs(segment.endTime - 1.5) < 0.011)
    }

    @Test("all-silent chunks yield nil rather than an empty update")
    func silenceYieldsNil() throws {
        let config = Nemotron3DiarizationBackend.makeTimelineConfig(
            onsetThreshold: 0.5, offsetThreshold: 0.5, minDurationOnMs: 250, minDurationOffMs: 250
        )
        let timeline = DiarizerTimeline(config: config)
        let silent = [Float](repeating: 0, count: 100 * Nemotron3DiarizationBackend.numSpeakers)
        #expect(try Nemotron3DiarizationBackend.appendChunks([silent, []], to: timeline) == nil)
    }

    @Test("the closing silence emits a run that was still open when the stream ended")
    func closingSilenceFlushesOpenRun() throws {
        let config = Nemotron3DiarizationBackend.makeTimelineConfig(
            onsetThreshold: 0.5, offsetThreshold: 0.5, minDurationOnMs: 250, minDurationOffMs: 250
        )
        let timeline = DiarizerTimeline(config: config)
        // Speaker 0 is still talking at the last frame.
        let open = probabilities(frames: 100, speaker: 0, activeFrames: 20..<100)
        let beforeClose = try Nemotron3DiarizationBackend.appendChunks([open], to: timeline)
        #expect(beforeClose?.finalizedSegments.isEmpty ?? true)

        let silenceFrames = Nemotron3DiarizationBackend.closingSilenceFrameCount(for: config)
        let silence = [Float](repeating: 0, count: silenceFrames * Nemotron3DiarizationBackend.numSpeakers)
        let update = try #require(try Nemotron3DiarizationBackend.appendChunks([silence], to: timeline))
        let segment = try #require(update.finalizedSegments.first)
        #expect(segment.speakerIndex == 0)
        #expect(abs(segment.startTime - 0.2) < 0.011)
        #expect(abs(segment.endTime - 1.0) < 0.011)
    }
}
