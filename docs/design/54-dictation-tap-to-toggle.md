# 54. 音声入力のホットキーを短く押したら録音を続ける 詳細設計

音声入力のホットキーは、押している間だけ録音する（design 25 §4）。長く話すときは押し続ける必要がある。押し方で自動で切り替え、短く押したらもう一度押すまで録音を続け、長く押したら今までどおり離した時に終える。

## 1. 決定事項

| ID | 内容 |
|---|---|
| TT1 | `dictation.tap_to_toggle`（既定 `true`）を足す。設定の「入力」タブのトグルで切り替える。`false` なら今までの押している間だけの動きに戻る |
| TT2 | キーを離した時、押していた時間が 350 ms 未満なら録音を止めずに続ける（ラッチ）。350 ms 以上なら今までどおり離した時に終える |
| TT3 | ラッチ中にもう一度押したら、押した瞬間（key-down）に録音を終えて認識に進む。その押下の key-up は捨てる。key-up まで待たないので、終わりの反応が速い |
| TT4 | 録音の開始は今までどおり key-down。短く押したか長く押したかは key-up まで分からないので、開始を遅らせない |
| TT5 | 終えた後の処理（末尾の取り込みの猶予、第2パス、整形、挿入）は、押している間だけの動きと同じ処理を通る |

350 ms は、意図した短押しが収まり、話しながらの長押しとまず重ならない長さとして選んだ。短すぎる発話を長押しで話すと 350 ms を下回ることがあるが、その場合はラッチになり、もう一度押せば終わる。

## 2. 状態遷移

```mermaid
stateDiagram-v2
    idle --> capturing : key-down
    capturing --> transcribing : key-up（350 ms 以上押した）
    capturing --> latched : key-up（350 ms 未満、tap_to_toggle 有効）
    latched --> transcribing : 次の key-down（その key-up は捨てる）
    transcribing --> idle : 整形・挿入の後
```

`latched` は `DictationState` の値を増やさず、`capturing` のまま `isCaptureLatched` で表す。録音中として扱う場所、例えば制御ソケットの「今終了してよいか」や HUD の表示は、そのまま録音中として振る舞う。

## 3. 構成

- `Kikimi/Config/DictationConfig.swift`: `tapToToggle`（`tap_to_toggle`）
- `Kikimi/Dictation/DictationController.swift`: `hotkeyDownAt`、`isCaptureLatched`、`swallowNextHotkeyUp`、`tapToToggleThreshold`
- `Kikimi/Dictation/DictationController+Gesture.swift`
  - `handleHotkeyDown()`: ラッチ中なら `finishCapture()` を呼び、次の key-up を捨てる印を立てる。開始時は押した時刻を残す
  - `handleHotkeyUp()`: 捨てる印があれば何もしない。短い押下ならラッチにする。それ以外は `finishCapture()`
  - `finishCapture()`: 今までの `handleHotkeyUp()` の本体
- `Kikimi/Views/DictationSettingsTab.swift`: トグル

## 4. やらないこと

- ラッチ中の録音の時間の上限。押し忘れると録音が続くが、HUD が出続けるので気づける。困ったら別に足す
- Esc での取り消し

## 5. テスト

- `DictationControllerTapToggleTests`
  - 短い押下で録音が続き、次の押下の key-down で終わる。その key-up は捨てる
  - 長い押下は key-up で終わる
  - `tap_to_toggle: false` なら短い押下でも key-up で終わる
  - 押した時刻が無い開始（テストの `simulateCapturing`）は key-up で終わる
- `DictationConfigTests`: `tap_to_toggle` が無ければ `true`、`false` はそのまま読む
