import FluidAudio
import Foundation

// Usage:
//   DiarRunner <engine> <session-dir> <out.json> [--voiceprints <voiceprints.json>]
//              [--onset 0.5] [--offset 0.5] [--min-on-ms 250] [--min-off-ms 250]
//
// Engines:
//   lseend[-<variant>]        LS-EEND streaming, step 500ms (Kikimi's default backend; variant callhome)
//   nemotron3-<preset>        Nemotron 3 streaming through DiarizerTimeline, as
//                             Nemotron3DiarizationBackend does (preset low/fast/fast32/fast128)
//   vbx                       FluidAudio's offline pyannote-style pipeline (reference only)
//
// Writes the turns as a JSON array of {slot, start_ms, end_ms} in the session's clock, and, with
// --voiceprints, <out>.names.json mapping slot -> voiceprint name (see `nameSlots`).

struct Options {
    var engine = ""
    var sessionDir = URL(fileURLWithPath: ".")
    var out = URL(fileURLWithPath: "out.json")
    var voiceprints: URL?
    var onset: Float = 0.5
    var offset: Float = 0.5
    var minOnMs = 250
    var minOffMs = 250
    // Kikimi's config.yaml defaults (diarization.min_enroll_speech_ms / speaker_match_*).
    var minEnrollMs = 10_000
    var matchThreshold: Float = 0.45
    var matchMargin: Float = 0.05
}

func parseOptions() -> Options {
    var o = Options()
    var args = Array(CommandLine.arguments.dropFirst())
    guard args.count >= 3 else {
        FileHandle.standardError.write(Data("usage: DiarRunner <engine> <session-dir> <out.json> [options]\n".utf8))
        exit(2)
    }
    o.engine = args.removeFirst()
    o.sessionDir = URL(fileURLWithPath: args.removeFirst())
    o.out = URL(fileURLWithPath: args.removeFirst())
    while !args.isEmpty {
        let key = args.removeFirst()
        guard !args.isEmpty else { break }
        let value = args.removeFirst()
        switch key {
        case "--voiceprints": o.voiceprints = URL(fileURLWithPath: value)
        case "--onset": o.onset = Float(value)!
        case "--offset": o.offset = Float(value)!
        case "--min-on-ms": o.minOnMs = Int(value)!
        case "--min-off-ms": o.minOffMs = Int(value)!
        case "--match-threshold": o.matchThreshold = Float(value)!
        case "--match-margin": o.matchMargin = Float(value)!
        default: fatalError("unknown option \(key)")
        }
    }
    return o
}

struct Turn {
    var slot: String
    var startMs: Int
    var endMs: Int
}

func frames(ms: Int, frameSeconds: Float) -> Int {
    ms > 0 ? Int((Float(ms) / 1000 / frameSeconds).rounded()) : 0
}

// MARK: - Engines

func runLSEEND(variantName: String, audio: [Float], o: Options) async throws -> [Turn] {
    let variant: LSEENDVariant = ["dihard3": .dihard3, "dihard2": .dihard2, "ami": .ami][variantName] ?? .callhome
    let model = try await LSEENDModel.loadFromHuggingFace(variant: variant, stepSize: .step500ms)
    let fs = model.metadata.frameDurationSeconds
    let tl = DiarizerTimelineConfig(
        frameDurationSeconds: fs, onsetThreshold: o.onset, offsetThreshold: o.offset,
        minFramesOn: frames(ms: o.minOnMs, frameSeconds: fs), minFramesOff: frames(ms: o.minOffMs, frameSeconds: fs))
    let d = try LSEENDDiarizer(model: model, timelineConfig: tl)
    var segs: [DiarizerSegment] = []
    var i = 0
    let chunk = 8_000
    while i < audio.count {
        try d.addAudio(audio[i..<min(i + chunk, audio.count)], sourceSampleRate: 16_000)
        if let u = try d.process() { segs += u.finalizedSegments }
        i += chunk
    }
    if let u = try d.finalizeSession() { segs += u.finalizedSegments }
    return segs.map { Turn(slot: "spk_\($0.speakerIndex + 1)", startMs: Int($0.startTime * 1000), endMs: Int($0.endTime * 1000)) }
}

func runNemotron3(preset: String, audio: [Float], o: Options) async throws -> [Turn] {
    guard let cfg = Nemotron3Config.preset(named: preset) else { fatalError("unknown Nemotron 3 preset \(preset)") }
    let models = try await Nemotron3Models.loadFromHuggingFace(config: cfg)
    let d = Nemotron3Diarizer(config: cfg, models: models)
    let fs: Float = 0.01
    let tlc = DiarizerTimelineConfig(
        numSpeakers: 8, frameDurationSeconds: fs, onsetThreshold: o.onset, offsetThreshold: o.offset,
        minFramesOn: frames(ms: o.minOnMs, frameSeconds: fs), minFramesOff: frames(ms: o.minOffMs, frameSeconds: fs),
        maxStoredFrames: 0, storeSegments: false)
    let tl = DiarizerTimeline(config: tlc)
    var segs: [DiarizerSegment] = []
    var i = 0
    let chunk = 5_120
    while i < audio.count {
        d.appendAudio(Array(audio[i..<min(i + chunk, audio.count)]))
        for c in try d.processBufferedAudio() where !c.probabilities.isEmpty {
            segs += try tl.addPredictions(finalizedPredictions: c.probabilities, tentativePredictions: []).finalizedSegments
        }
        i += chunk
    }
    var tail = try d.finishStream().map(\.probabilities)
    tail.append([Float](repeating: 0, count: (tlc.minFramesOff + tlc.offsetPadFrames + 2) * 8))
    for p in tail where !p.isEmpty {
        segs += try tl.addPredictions(finalizedPredictions: p, tentativePredictions: []).finalizedSegments
    }
    tl.finalize()
    return segs.map { Turn(slot: "spk_\($0.speakerIndex + 1)", startMs: Int($0.startTime * 1000), endMs: Int($0.endTime * 1000)) }
}

func runVBx(audio: [Float]) async throws -> [Turn] {
    let m = OfflineDiarizerManager()
    try await m.prepareModels()
    let r = try await m.process(audio: audio)
    return r.segments.map { Turn(slot: "v\($0.speakerId)", startMs: Int($0.startTimeSeconds * 1000), endMs: Int($0.endTimeSeconds * 1000)) }
}

// MARK: - Voiceprint naming

/// Approximates Kikimi's live naming (RealtimeDiarizationCoordinator+Voiceprint.swift): each slot's
/// speech, minus time another slot is also talking, accumulates in turn order; at 1x, 3x and 6x
/// min_enroll_speech_ms the latest 10 s are embedded and matched against the voiceprint DB with the
/// same threshold and margin. Re-extractions only name a slot that is still anonymous. Not modelled:
/// the participant roster (open set here), anchors, and manual overrides.
func nameSlots(turns: [Turn], audio: [Float], o: Options) async throws -> [String: String] {
    guard let vpURL = o.voiceprints else { return [:] }
    struct DB: Decodable {
        struct Speaker: Decodable { let name: String; let embedding: [Float]? }
        let speakers: [Speaker]
    }
    let db = try JSONDecoder().decode(DB.self, from: Data(contentsOf: vpURL))
    let speakers = db.speakers.compactMap { s in s.embedding.map { (s.name, $0) } }
    let models = try await DiarizerModels.downloadIfNeeded()
    let manager = DiarizerManager(config: .default)
    manager.initialize(models: models)

    func cosine(_ a: [Float], _ b: [Float]) -> Float {
        var dot: Float = 0, na: Float = 0, nb: Float = 0
        for k in 0..<min(a.count, b.count) { dot += a[k] * b[k]; na += a[k] * a[k]; nb += b[k] * b[k] }
        return 1 - dot / (na.squareRoot() * nb.squareRoot())
    }

    let sr = 16
    let sorted = turns.sorted { $0.endMs < $1.endMs }
    var pending: [String: [Float]] = [:]
    var counts: [String: Int] = [:]
    var attempts: [String: Int] = [:]
    var names: [String: String] = [:]
    let milestones = [1, 3, 6]
    for t in sorted {
        let a = attempts[t.slot] ?? 0
        guard a < milestones.count else { continue }
        // Exclusive ranges: subtract every other slot's overlapping turn.
        var ranges = [(t.startMs, t.endMs)]
        for other in turns where other.slot != t.slot && other.endMs > t.startMs && other.startMs < t.endMs {
            ranges = ranges.flatMap { r -> [(Int, Int)] in
                var out: [(Int, Int)] = []
                if other.startMs > r.0 { out.append((r.0, min(other.startMs, r.1))) }
                if other.endMs < r.1 { out.append((max(other.endMs, r.0), r.1)) }
                return out.filter { $0.1 > $0.0 }
            }
        }
        var buf = pending[t.slot] ?? []
        for r in ranges {
            let s = max(0, r.0 * sr), e = min(audio.count, r.1 * sr)
            if e > s { buf += audio[s..<e]; counts[t.slot, default: 0] += e - s }
        }
        if buf.count > 160_000 { buf = Array(buf.suffix(160_000)) }
        pending[t.slot] = buf
        guard (counts[t.slot] ?? 0) >= o.minEnrollMs * milestones[a] * sr else { continue }
        attempts[t.slot] = a + 1
        if a > 0 && names[t.slot] != nil { continue }
        var emb = try manager.extractSpeakerEmbedding(from: buf)
        let norm = emb.reduce(0) { $0 + $1 * $1 }.squareRoot()
        if norm > 0 { emb = emb.map { $0 / norm } }
        let ranked = speakers.map { ($0.0, cosine(emb, $0.1)) }.filter { $0.1.isFinite }.sorted { $0.1 < $1.1 }
        if ProcessInfo.processInfo.environment["DIAR_DEBUG"] != nil {
            let top = ranked.prefix(3).map { "\($0.0)=\(String(format: "%.3f", $0.1))" }.joined(separator: " ")
            FileHandle.standardError.write(Data("  \(t.slot) attempt=\(a + 1) \(top)\n".utf8))
        }
        guard let best = ranked.first, best.1 < o.matchThreshold else { continue }
        if let runner = ranked.first(where: { $0.0.lowercased() != best.0.lowercased() }), runner.1 - best.1 < o.matchMargin { continue }
        names[t.slot] = best.0
    }
    return names
}

// MARK: - Embedding (enrollment from ground truth)

/// `DiarRunner embed <spec.json> <out.json>`: spec is `[{"key", "wav", "ranges": [[start_ms, end_ms], ...]}]`
/// with ranges in the WAV's own clock. Each key's ranges are concatenated, cut into 10 s windows (the
/// window Kikimi's VoiceprintExtractor embeds) and the L2-normalised window embeddings averaged.
func runEmbed(specURL: URL, outURL: URL) async throws {
    struct Item: Decodable { let key: String; let wav: String; let ranges: [[Int]] }
    let items = try JSONDecoder().decode([Item].self, from: Data(contentsOf: specURL))
    let models = try await DiarizerModels.downloadIfNeeded()
    let manager = DiarizerManager(config: .default)
    manager.initialize(models: models)
    var cache: [String: [Float]] = [:]
    var out: [String: [String: Any]] = [:]
    for item in items {
        let audio: [Float]
        if let cached = cache[item.wav] {
            audio = cached
        } else {
            audio = try AudioConverter().resampleAudioFile(URL(fileURLWithPath: item.wav))
            cache = [item.wav: audio]
        }
        var buf: [Float] = []
        for r in item.ranges where r.count == 2 {
            let s = max(0, r[0] * 16), e = min(audio.count, r[1] * 16)
            if e > s { buf += audio[s..<e] }
        }
        var sum = [Float](repeating: 0, count: 0)
        var windows = 0
        var i = 0
        while i + 80_000 <= buf.count {  // at least 5 s per window
            let w = Array(buf[i..<min(i + 160_000, buf.count)])
            var emb = try manager.extractSpeakerEmbedding(from: w)
            let n = emb.reduce(0) { $0 + $1 * $1 }.squareRoot()
            if n > 0 { emb = emb.map { $0 / n } }
            if sum.isEmpty { sum = [Float](repeating: 0, count: emb.count) }
            for k in 0..<emb.count { sum[k] += emb[k] }
            windows += 1
            i += 160_000
        }
        guard windows > 0 else { continue }
        let n = sum.reduce(0) { $0 + $1 * $1 }.squareRoot()
        out[item.key] = ["embedding": sum.map { $0 / n }, "windows": windows, "seconds": buf.count / 16_000]
    }
    try JSONSerialization.data(withJSONObject: out).write(to: outURL)
}

// MARK: - Main

if CommandLine.arguments.count >= 4 && CommandLine.arguments[1] == "embed" {
    try await runEmbed(specURL: URL(fileURLWithPath: CommandLine.arguments[2]), outURL: URL(fileURLWithPath: CommandLine.arguments[3]))
    exit(0)
}
let o = parseOptions()
let meta = try JSONSerialization.jsonObject(with: Data(contentsOf: o.sessionDir.appendingPathComponent("meta.json"))) as? [String: Any] ?? [:]
let recordings = (meta["recordings"] as? [[String: Any]]) ?? [["index": 0, "start_ms_offset": 0]]
var allTurns: [Turn] = []
var allNames: [String: String] = [:]
let t0 = Date()
var audioSeconds = 0.0
for rec in recordings {
    let index = rec["index"] as? Int ?? 0
    let offsetMs = rec["start_ms_offset"] as? Int ?? 0
    let wav = o.sessionDir.appendingPathComponent(String(format: "audio/system_%03d.wav", index))
    guard FileManager.default.fileExists(atPath: wav.path) else { continue }
    let audio = try AudioConverter().resampleAudioFile(wav)
    guard audio.count >= 16_000 else { continue }
    audioSeconds += Double(audio.count) / 16_000
    let turns: [Turn]
    if o.engine.hasPrefix("lseend") {
        turns = try await runLSEEND(variantName: String(o.engine.dropFirst("lseend".count).drop(while: { $0 == "-" })), audio: audio, o: o)
    } else if o.engine.hasPrefix("nemotron3-") {
        turns = try await runNemotron3(preset: String(o.engine.dropFirst("nemotron3-".count)), audio: audio, o: o)
    } else if o.engine == "vbx" {
        turns = try await runVBx(audio: audio)
    } else {
        fatalError("unknown engine \(o.engine)")
    }
    // Each recording is a fresh diarizer generation, as in Kikimi; keep their slots apart.
    let prefix = recordings.count > 1 ? "r\(index)_" : ""
    let names = try await nameSlots(turns: turns, audio: audio, o: o)
    for (slot, name) in names { allNames[prefix + slot] = name }
    allTurns += turns.map { Turn(slot: prefix + $0.slot, startMs: $0.startMs + offsetMs, endMs: $0.endMs + offsetMs) }
}
let rows = allTurns.sorted { $0.startMs < $1.startMs }.map { ["slot": $0.slot, "start_ms": $0.startMs, "end_ms": $0.endMs] as [String: Any] }
try FileManager.default.createDirectory(at: o.out.deletingLastPathComponent(), withIntermediateDirectories: true)
try JSONSerialization.data(withJSONObject: rows, options: [.prettyPrinted]).write(to: o.out)
if o.voiceprints != nil {
    try JSONSerialization.data(withJSONObject: allNames, options: [.prettyPrinted, .sortedKeys])
        .write(to: o.out.deletingPathExtension().appendingPathExtension("names.json"))
}
FileHandle.standardError.write(Data(
    "\(o.engine) \(o.sessionDir.lastPathComponent) audio=\(Int(audioSeconds))s wall=\(Int(Date().timeIntervalSince(t0)))s turns=\(rows.count) named=\(allNames.count)\n".utf8))
