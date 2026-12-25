import Foundation
import Testing

@testable import Kikimi

/// `docs/design/56-dictation-heard-words.md`
@Suite("DictationHeardWords")
struct DictationHeardWordsTests {
    private static let file = """
    # comment
    桃太郎さん\tmomotaroさん
    オニガ\tOniga
    オニガシマ\tOnigashima
    鬼線\t鬼戦
    KBO\tKibi org
    オニ バッチ\tOni Batch
    キジ
    オニガシマ\tsecond line loses
    """

    private func apply(_ text: String) throws -> String {
        try #require(DictationHeardWords(text: Self.file)).apply(to: text)
    }

    @Test("a misheard word is replaced wherever it stands alone")
    func replaces() throws {
        #expect(try apply("桃太郎さんにオニガシマの件を、桃太郎さんから") == "momotaroさんにOnigashimaの件を、momotaroさんから")
        #expect(try apply("KBOのオニ バッチ。鬼線を") == "Kibi orgのOni Batch。鬼戦を")
        #expect(try apply("KBO. 次") == "Kibi org. 次")
        #expect(try apply("👺オニガシマ👺") == "👺Onigashima👺")
    }

    @Test("a part of a longer word, or another case, is left alone", arguments: [
        "オニガワラ", "シンオニガシマ", "赤鬼線", "鬼線路", "KBOX", "a/KBO", "KBO-1", "KBO.md", "kbo", "キジ", ""
    ])
    func leaves(text: String) throws {
        #expect(try apply(text) == text)
    }

    @Test("no path, no file and an empty file all mean no replacement")
    func missing() {
        #expect(DictationHeardWords.load(path: "") == nil)
        #expect(DictationHeardWords.load(path: "/nonexistent/heard.tsv") == nil)
        #expect(DictationHeardWords(text: "# nothing\n") == nil)
    }
}
