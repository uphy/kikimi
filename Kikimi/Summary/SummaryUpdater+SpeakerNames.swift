import Foundation

// MARK: - SummaryUpdater + speaker names (docs/design/55-summary-speaker-names.md)

extension SummaryUpdater {
    /// Best-effort: unreadable diarization files degrade to the bare channel labels rather than blocking
    /// the summary (kikimi.md 8.5 章).
    func loadSpeakerLabels() async -> SessionSpeakerLabels {
        do {
            return try await SessionSpeakerLabels.load(
                sessionHandle: sessionHandle, voiceprintStore: voiceprintStore, enabled: diarization.enabled
            )
        } catch {
            logger.warning("Failed to load speaker labels for the summary, using channel labels: \(String(describing: error), privacy: .public)")
            return .empty
        }
    }

    /// The `.summary` system prompt, shared by the incremental update and full regeneration.
    func incrementalSystemPrompt() -> String {
        SummaryPromptBuilder.systemPrompt(
            policyBody: promptBodyProvider(.summary),
            selfName: diarization.selfName,
            glossaryBlock: glossaryBlock()
        )
    }

    /// The whole transcript as summary input, `startMs` ascending with no cursor filtering: refined text
    /// preferred, raw as the fallback (kikimi.md 8.5 章), each line tagged with its speaker. Every summary
    /// path reads the transcript through here.
    func loadAllSegmentsSorted() async throws -> [SummarySegmentInput] {
        let transcriptSegments = try await sessionHandle.readTranscriptSegments()
        // Last-wins on a duplicate id, and a merged unit's non-leading raw ids resolve to the same unit
        // (03-refinement-batch.md §3.2 "防御の二重化" / §15.2.5).
        let refinedById = try await sessionHandle.readRefinedSegments().indexedBySourceSegId()
        let labels = await loadSpeakerLabels()

        return transcriptSegments.compactMap { transcript in
            let refined = refinedById[transcript.id]
            // Empty refined text means refinement dropped the segment as meaningless (filler-only,
            // kikimi.md 7 章の整形ルール) -- exclude it instead of falling back to raw.
            if let refinedText = refined?.refinedText, refinedText.isEmpty { return nil }
            return SummarySegmentInput(
                id: transcript.id,
                startMs: transcript.startMs,
                speaker: transcript.speaker,
                text: refined?.refinedText ?? transcript.text,
                speakerName: Self.speakerName(for: transcript, refined: refined, labels: labels)
            )
        }.sorted { $0.startMs < $1.startMs }
    }

    /// Attributes over the refined unit's span when there is one, so a line carries the same name the
    /// transcript shows for it. `nil` for `mic`: diarization never runs on that stream, and on speakers it
    /// also picks up everyone else, so naming its lines after the recorder would credit them with other
    /// people's words.
    private static func speakerName(
        for transcript: TranscriptSegment, refined: RefinedSegment?, labels: SessionSpeakerLabels
    ) -> String? {
        guard transcript.speaker == .system else { return nil }
        let label = labels.label(
            startMs: refined?.startMs ?? transcript.startMs,
            endMs: refined?.endMs ?? transcript.endMs,
            sourceSegIds: refined?.sourceSegIds ?? [transcript.id]
        )
        switch label {
        case .named(let name):
            return name
        case .mixed(let primary, let secondary):
            return "\(primary) + \(secondary)"
        case .anonymous(let slotNumber):
            return "Speaker \(slotNumber)"
        case .recognizing, .unknown, .systemFallback:
            return nil
        }
    }
}

// MARK: - Speaker placeholders

/// Replaces "Speaker N" written into the summary before that slot had a name (a voiceprint match needs
/// several seconds of speech, a rename can come at any time) with the slot's current name. Pure apart from
/// `state`. The final pass never rewrites `topics`, so without this an early topic would keep the number.
func resolveSpeakerPlaceholders(in state: inout SummaryState, labels: SessionSpeakerLabels) {
    func resolve(_ text: String) -> String {
        guard text.contains("Speaker ") else { return text }
        return text.replacing(#/Speaker (\d+)/#) { match in
            Int(match.output.1).flatMap(labels.name(forSlotNumber:)) ?? String(match.output.0)
        }
    }
    state.title = state.title.map(resolve)
    state.overview = resolve(state.overview)
    for index in state.decisions.indices {
        state.decisions[index].text = resolve(state.decisions[index].text)
    }
    for index in state.actionItems.indices {
        state.actionItems[index].task = resolve(state.actionItems[index].task)
        state.actionItems[index].assignee = resolve(state.actionItems[index].assignee)
    }
    for index in state.topics.indices {
        state.topics[index].heading = resolve(state.topics[index].heading)
        state.topics[index].body = resolve(state.topics[index].body)
    }
}
