# 53. 直前の音声入力を貼り直すショートカット 詳細設計

音声入力の確定文が、フォーカスの移動で狙った入力欄に入らなかったときに、ショートカット 1 回で入れ直せるようにする。

## 1. 背景

- `FrontmostGuard` がフォーカスの移動を検知できたときは、挿入を取りやめてクリップボードに残す（design 25 R5）。整形が有効ならパネルも出す
- 検知できない取りこぼしがある。同じアプリの中で入力欄でない所にフォーカスがある、別アプリの `.nonactivatingPanel` がキー入力を取った、などで、⌘V は送られたが文字はどこにも入らない
- 貼り付けに使ったクリップボードは元に戻し、クリップボード履歴にも残さない印を付けている。取りこぼすと、残っているのは音声入力の履歴ウィンドウだけで、開いてコピーして貼るまで 3 手かかる

## 2. 決定事項

| ID | 内容 |
|---|---|
| RL1 | 2 つ目のホットキー `dictationReinsertLast` を足す。既定のキーは持たない（design 25 R7 と同じ理由で、ランチャーとの衝突を避ける）。設定の「入力」タブで録る |
| RL2 | キーを離した時に、直前の確定文を今のフォーカスへ `performInsert` で入れる。`FrontmostGuard` は挟まない。押した瞬間のフォーカスを利用者の意図とみなす（design 25 §8 のパネルの `[挿入]` と同じ扱い） |
| RL3 | 入れる文は、このプロセスで最後に確定した `finalText`（整形後、整形しないときはフィラー除去後の文）。挿入に成功したか、取りやめたかは問わない。起動後まだ確定が無ければ、音声入力の履歴の最新の `finalText` を使う。どちらも無ければ何もしない |
| RL4 | 挿入の前に、修飾キーが離れるのを最大 1 秒待つ。ショートカットの ⌃⌥ を押したまま合成の ⌘V を送ると、別のキーの組み合わせとして届くため。1 秒たっても離れなければ、そのまま入れる |
| RL5 | 録音中・認識中・整形中・挿入中は何もしない。状態が `.idle` のときだけ動く |
| RL6 | 音声入力が無効のときは、ほかのホットキーと同じく登録しない |

## 3. 構成

- `Kikimi/Dictation/DictationController.swift`
  - `KeyboardShortcuts.Name.dictationReinsertLast` を足し、`wireHotkeyIfNeeded()` で `onKeyUp` に `handleReinsertLastHotkey()` をつなぐ
  - `lastConfirmedText: String?` を持つ
- `Kikimi/Dictation/DictationController+Gesture.swift`: 確定文が決まった時点で `lastConfirmedText` に入れる
- `Kikimi/Dictation/DictationController+Reinsert.swift`（新設）
  - `handleReinsertLastHotkey()`: RL5 を確かめ、`reinsertLastText()` を走らせる
  - `reinsertLastText() async -> Bool`: RL3 で文を選び、RL4 で待ってから `inserter.performInsert` を呼ぶ。入れたら `true`
  - 修飾キーの状態は `modifierFlagsProvider` から読む。既定は `CGEventSource.flagsState(.combinedSessionState)`。テストで差し替える
- `Kikimi/Views/DictationSettingsTab.swift`: 「直前の入力を貼り直す:」の `KeyboardShortcuts.Recorder` を足す

```mermaid
sequenceDiagram
  participant U as 利用者
  participant C as 音声入力の制御
  participant H as 履歴
  participant I as 挿入
  U->>C: 貼り直しのキーを離す
  alt 待機中でない
    C-->>U: 何もしない
  else 待機中
    alt 起動後に確定した文がある
      C->>C: 直前の確定文を使う
    else まだ無い
      C->>H: 最新の履歴を読む
      H-->>C: 最新の確定文
    end
    C->>C: 修飾キーが離れるのを最大 1 秒待つ
    C->>I: 今のフォーカスへ挿入
  end
```

## 4. やらないこと

- 2 件以上前の入力を選んで入れる UI。必要になったら、メニューバーに直近の数件を並べる案を別に設計する
- 挿入が届いたかの判定。Electron のアプリでは入力欄の値を読めず、確実に判定できない

## 5. テスト

- `DictationControllerReinsertTests`
  - 直前の確定文があれば、それを `performInsert` に渡す
  - 確定文が無ければ履歴の最新を使い、履歴も空なら何もしない
  - 待機中でなければ何もしない
  - 修飾キーが押されたままでも、待ちの上限の後に入れる
