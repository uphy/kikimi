import Foundation
import OSLog

// MARK: - DictationHeardWords

/// Replaces words the STT is known to mishear (names, mostly) in a dictated utterance, without the
/// LLM (`docs/design/56-dictation-heard-words.md`). The glossary cannot do this: it only ever reaches
/// the text through an LLM prompt, and its readings include short and ordinary words that need the
/// context to be judged. This list is a separate file, written for blind replacement.
struct DictationHeardWords {
    private let words: [String: String]
    private let regex: NSRegularExpression

    /// `nil` when the file lists nothing.
    /// - Parameter text: one "what is heard, tab, what is meant" per line; `#` starts a comment line.
    ///   The first line for a word wins.
    init?(text: String) {
        var words: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) where !line.hasPrefix("#") {
            let columns = line.split(separator: "\t").map { $0.trimmingCharacters(in: .whitespaces) }
            guard columns.count >= 2, !columns[0].isEmpty, !columns[1].isEmpty, words[columns[0]] == nil else { continue }
            words[columns[0]] = columns[1]
        }
        // Longest first: the alternation takes the first branch that matches.
        let pattern = words.keys.sorted { ($0.count, $0) > ($1.count, $1) }.map(Self.standalone).joined(separator: "|")
        guard !words.isEmpty, let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        self.words = words
        self.regex = regex
    }

    private static let logger = Logger(subsystem: "io.github.uphy.Kikimi", category: "DictationHeardWords")

    /// Reads the file for every utterance, so that an added word takes effect at the next one (HW4).
    /// `nil` when `path` is empty or the file cannot be read; the utterance is then inserted as is.
    static func load(path: String) -> DictationHeardWords? {
        guard !path.isEmpty else { return nil }
        do {
            return DictationHeardWords(text: try String(contentsOf: FileManager.expandingTildePath(path), encoding: .utf8))
        } catch {
            logger.warning("dictation.heard_words_file could not be read: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    func apply(to text: String) -> String {
        let source = text as NSString
        var result = ""
        var end = 0
        for match in regex.matches(in: text, range: NSRange(location: 0, length: source.length)) {
            let heard = source.substring(with: match.range)
            result += source.substring(with: NSRange(location: end, length: match.range.location - end)) + (words[heard] ?? heard)
            end = match.range.location + match.range.length
        }
        return result + source.substring(from: end)
    }

    // MARK: - Word boundaries (HW3)

    /// Japanese has no spaces, so a word counts as part of a longer one when a letter of the same kind
    /// touches it. Hiragana is not a kind here: particles touch every word.
    private static let kinds = ["[ァ-ヺー]", "[一-龯々]", latin]
    private static let latin = #"[A-Za-z0-9_@./\\-]"#
    /// A full stop after a word ends the sentence unless a letter follows it.
    private static let afterLatin = #"[A-Za-z0-9_@/\\-]|\.[A-Za-z0-9]"#

    private static func kind(of character: Character?) -> String? {
        guard let character else { return nil }
        return kinds.first { String(character).range(of: $0, options: .regularExpression) != nil }
    }

    private static func standalone(_ word: String) -> String {
        let before = kind(of: word.first).map { "(?<!\($0))" } ?? ""
        let after = kind(of: word.last).map { "(?!\($0 == latin ? afterLatin : $0))" } ?? ""
        return before + NSRegularExpression.escapedPattern(for: word) + after
    }
}
