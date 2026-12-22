import Foundation

/// Decides, without an LLM, whether a mic segment is just the speakers' sound picked up by the
/// microphone (`docs/design/24-system-audio-leak-mitigation.md` §13).
///
/// Compares character bigrams, not whole strings: the echo is transcribed separately from the
/// original, so segment boundaries and some of the wording differ. Every threshold leans towards
/// keeping the segment, because a wrong "leak" hides something the user actually said.
enum LeakDetector {
    /// Shorter utterances ("はい", "そうですね") match by coincidence too often to judge.
    static let minimumCharacters = 8
    static let timeToleranceMs = 1_500
    static let minimumMatchRatio = 0.6
    /// A longer unmatched stretch means the user spoke over the echo.
    static let maximumUnmatchedRun = 6

    /// - Parameter system: System segments in any order; only those near `mic` in time are used.
    static func isLeak(_ mic: TranscriptSegment, system: [TranscriptSegment]) -> Bool {
        let text = normalized(mic.text)
        guard mic.speaker == .mic, text.count >= minimumCharacters else { return false }

        var nearby: Set<String> = []
        for segment in system
        where segment.speaker == .system
            && segment.startMs < mic.endMs + timeToleranceMs
            && segment.endMs > mic.startMs - timeToleranceMs {
            nearby.formUnion(bigrams(normalized(segment.text)))
        }
        guard !nearby.isEmpty else { return false }

        let micBigrams = bigrams(text)
        var matched = 0
        var unmatchedRun = 0
        for bigram in micBigrams {
            if nearby.contains(bigram) {
                matched += 1
                unmatchedRun = 0
            } else {
                unmatchedRun += 1
                guard unmatchedRun <= maximumUnmatchedRun else { return false }
            }
        }
        return Double(matched) >= Double(micBigrams.count) * minimumMatchRatio
    }

    private static func normalized(_ text: String) -> [Character] {
        text.lowercased().filter { $0.isLetter || $0.isNumber }.map { $0 }
    }

    private static func bigrams(_ characters: [Character]) -> [String] {
        zip(characters, characters.dropFirst()).map { String([$0, $1]) }
    }
}
