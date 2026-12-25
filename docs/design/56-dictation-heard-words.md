# 56. ディクテーションの聞き違いを対応表で直す

ディクテーションの確定テキストに出る固有名詞の聞き違いを、LLM を使わず対応表で置き換える設計。

参照元: `docs/design/28-glossary.md`（用語集）, `docs/design/49-dictation-filler-strip.md`（同じ場所で働く
機械的な処理）, `docs/design/29-dictation-history.md`（`entry.json` の `raw_text` / `final_text`）。

## 1. 現状と課題

用語集は LLM のプロンプトに載せる形でしか効かない。LLM 整形（`dictation.refine`）を切っていると、用語を
登録しても人名や製品名は聞き違えたまま挿入される。

用語集の `reading` をそのまま機械で置き換えることはしない。文脈を見る LLM に渡す前提の一覧なので、
1〜2 文字の語や普通の言葉と同じ綴りが混じる。

## 2. 決定事項

| # | 決定 |
|---|---|
| HW1 | `dictation.heard_words_file` に対応表のパスを書いたときだけ働く。既定は空で、何も変わらない |
| HW2 | フィラーの除去の直後に当てる。HUD・LLM 整形・挿入・`final_text` は直した文、`raw_text` は話したまま |
| HW3 | 綴りが完全に一致し、長い語の一部でないところだけを置き換える。前後に同じ字種（カタカナ、漢字、英数字と記号 `_@./\-`）が続けば語の一部と見る。ひらがなは助詞が付くので見ない |
| HW4 | 発話ごとに読み直す。表に足した語は次の発話から効く。読めなければ warning を出し、置き換えずに挿入する |
| HW5 | 会議の書き起こしには当てない。別人の同じ名字まで書き換えると、記録として残る原文が分からなくなる |

## 3. 対応表の形

1 行に「聞き違い、タブ、正しい表記」。`#` で始まる行は読まない。同じ語が 2 行あれば先の行が勝つ。

## 4. 実装とテスト

- `Kikimi/Dictation/DictationHeardWords.swift`、呼び出しは `DictationController+Gesture.swift`
- `DictationHeardWordsTests`: 置き換え、語の一部を残すこと、ファイルが無いとき
- `DictationControllerHistoryTests`: `final_text` だけが変わること
- `DictationConfigTests`: 既定が空であること
