import Foundation

// MARK: - RefinementQueue + Leak dedup (`docs/design/24-system-audio-leak-mitigation.md` §13)

/// Drops mic segments that only repeat what the speakers played, before and independently of the LLM:
/// it keeps working while the queue is `stopped` because no LLM is usable.
extension RefinementQueue {
    /// Written to `refined.jsonl`'s `model`/`batch_id` for rows dropped here. Not a `"batch_"` id, so
    /// `restoreBatchSequence` ignores it.
    static let leakDedupMarker = "leak-dedup"
    static let recentSegmentsLimit = 40

    /// Remembers `segment`, then re-judges whatever it can affect. The echo and the original are
    /// confirmed in either order, so a system segment re-checks the recent mic ones.
    func dropLeaks(arriving segment: TranscriptSegment) async {
        guard config.dedupSystemLeakSegments, !recentSegments.contains(where: { $0.id == segment.id }) else { return }
        recentSegments.append(segment)
        if recentSegments.count > Self.recentSegmentsLimit {
            recentSegments.removeFirst(recentSegments.count - Self.recentSegmentsLimit)
        }
        await dropLeaks(among: segment.speaker == .mic ? [segment] : recentSegments, system: recentSegments)
    }

    /// Marks every leak in `candidates` as removed (`refinedText == ""`). Skips segments an in-flight
    /// batch holds and ones already refined.
    func dropLeaks(among candidates: [TranscriptSegment], system: [TranscriptSegment]) async {
        guard config.dedupSystemLeakSegments, !discarded else { return }
        let pendingIds = Set(pending.map(\.id))
        let leaks = candidates.filter { segment in
            (pendingIds.contains(segment.id) || (stopped && !knownIds.contains(segment.id)))
                && LeakDetector.isLeak(segment, system: system)
        }
        guard !leaks.isEmpty else { return }

        // Claimed before the first suspension point, so neither a batch nor a second call takes them.
        let leakIds = Set(leaks.map(\.id))
        knownIds.formUnion(leakIds)
        pending.removeAll { leakIds.contains($0.id) }

        let refined = leaks.map { segment in
            RefinedSegment(
                id: segment.id,
                startMs: segment.startMs,
                endMs: segment.endMs,
                speaker: segment.speaker,
                rawText: segment.text,
                refinedText: "",
                error: nil,
                refinedAt: now(),
                model: Self.leakDedupMarker,
                batchId: Self.leakDedupMarker
            )
        }
        // Kept out of the context history: they would only push real context out of its short window.
        await appendAndEmit(batch: leaks, segments: refined, warnings: [], updatesContext: false)
        resumeDrainWaitersIfIdle()
    }
}
