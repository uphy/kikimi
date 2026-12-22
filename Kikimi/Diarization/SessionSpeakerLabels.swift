import Foundation

// MARK: - SessionSpeakerLabels

/// Immutable snapshot of one session's diarization files, resolving who spoke a given stretch of the
/// recording. Shared by `TranscriptMarkdownSource` (export / copy / chat) and `SummaryUpdater`
/// (`docs/design/55-summary-speaker-names.md` §3), so a summary names people exactly the way the
/// transcript next to it does.
///
/// Pure once loaded: `label(...)` does segment-count x turn-count work over a long meeting, so callers
/// must stay off the main actor (same constraint `TranscriptMarkdownSource`'s doc comment explains).
struct SessionSpeakerLabels: Sendable {
    /// The session has no usable attribution: every `system` segment resolves to `.systemFallback`.
    static let empty = SessionSpeakerLabels(turns: [], assignments: SpeakerAssignments(), speakerNames: [:], enabled: false)

    let turns: [DiarizationTurn]
    let assignments: SpeakerAssignments
    /// `globalSpeakerId -> current registered name`; wins over the snapshot name frozen in
    /// `speaker_assignments.json` (`docs/design/23-speaker-settings-rename.md` §2.2).
    let speakerNames: [String: String]
    /// Opts every segment into attribution only when there is at least one turn to attribute against
    /// *and* diarization is enabled. Without the `turns.isEmpty` guard, a session diarization never ran
    /// for would resolve to "Speaker ?" on every line instead of `.systemFallback` (design 37 TC15).
    private let activeRanges: [DiarizationActiveRange]

    init(turns: [DiarizationTurn], assignments: SpeakerAssignments, speakerNames: [String: String], enabled: Bool) {
        self.turns = turns
        self.assignments = assignments
        self.speakerNames = speakerNames
        activeRanges = (enabled && !turns.isEmpty) ? [DiarizationActiveRange(startMs: 0, endMs: nil)] : []
    }

    static func load(
        sessionHandle: SessionHandle, voiceprintStore: VoiceprintStore, enabled: Bool
    ) async throws -> SessionSpeakerLabels {
        let turns = try await sessionHandle.readDiarizationTurns()
        let assignments = try await sessionHandle.readSpeakerAssignments()
        let speakers = await voiceprintStore.listSpeakers()
        return SessionSpeakerLabels(
            turns: turns,
            assignments: assignments,
            speakerNames: Dictionary(speakers.map { ($0.id, $0.name) }, uniquingKeysWith: { _, last in last }),
            enabled: enabled
        )
    }

    /// The label for one `system` segment. `confirmedAt: .distantPast`: a segment read back from disk is
    /// never "(認識中…)".
    func label(startMs: Int, endMs: Int, sourceSegIds: [String]) -> SpeakerDisplayLabel {
        SpeakerLabelResolver.resolve(
            startMs: startMs,
            endMs: endMs,
            turns: turns,
            activeRanges: activeRanges,
            assignments: assignments,
            override: firstOverride(sourceSegIds: sourceSegIds),
            confirmedAt: .distantPast,
            now: Date(),
            speakerNames: speakerNames
        ).label
    }

    /// Current name of the slot rendered as "Speaker `slotNumber`", or `nil` while it is anonymous.
    func name(forSlotNumber slotNumber: Int) -> String? {
        guard case .named(let name) = SpeakerLabelResolver.resolvedLabel(
            forSlot: "spk_\(slotNumber)", assignments: assignments, speakerNames: speakerNames
        ) else { return nil }
        return name
    }

    /// `segmentOverrides` is keyed by raw `TranscriptSegment.id`, but a merged `RefinedSegment` only
    /// carries `id == sourceSegIds.first`, so an override pinned to a non-leading covered seg id would
    /// never be found by a plain lookup. Takes the first hit in order (design 37 §3.2(b)).
    private func firstOverride(sourceSegIds: [String]) -> SegmentSpeakerOverride? {
        sourceSegIds.lazy.compactMap { assignments.segmentOverrides[$0] }.first
    }
}
