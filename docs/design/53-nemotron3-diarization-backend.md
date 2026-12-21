# 53. Nemotron 3 Diarization backend（opt-in）

対象読者: Kikimi 実装者。参照元: `docs/design/13-speaker-diarization.md`（基本設計）、
`docs/design/21-diarization-accuracy-roadmap.md`（9 章のオフライン実験）。

## 1. 要点

- リアルタイム分離のエンジンに **NVIDIA Nemotron 3 Diarization** を選べるようにする。
  `config.yaml` の `diarization.backend: nemotron3` で opt-in し、既定は `lseend` のまま
- FluidAudio 0.17.7 が `Nemotron3Diarizer` を同梱しているため、依存の追加も版上げも要らない
- 変わるのは `DiarizationBackend` の実装 1 つだけ。slot 採番・声紋照合・帰属・`diarization.jsonl` は共通
- 既定の切り替えは、Gemini の話者つき書き起こしから作る正解データ（後続タスク）で日本語の会議を
  数本測ってから決める

## 2. 背景: design 21 §9 の結論の見直し

design 21 §9（2026-08-01）は「Sortformer は確定 2 話者（maruno / nishimura）を 1 トラックに併合した」
として、エンジン差し替えでは分離誤り（E1）を越えられないと結論した。2026-12-21 に同じ 0713 の WAV を
Nemotron 3（fast32 / low）と pyannote community-1 相当のオフライン VBx（`OfflineDiarizerManager`）で
流し直すと、次のことが分かった。

| 観点 | 結果 |
|---|---|
| 2 方式の一致 | Nemotron 3 と VBx は、作りが違うのに話者の区切りが 98〜100% 一致した（7〜8 話者） |
| 声紋 DB との距離 | VBx の最大クラスタ（633 秒）は登録済みの nishimura と距離 0.21、別クラスタは nrryuya と 0.10 |
| 手で付けた上書き | 「この発言だけ変更」の nrryuya・ishiguro・ymatsu は、LS-EEND では「maruno」slot に入っていたが、新しい 2 方式では別の話者に分かれた |

正解とした LS-EEND の slot の方が 4 人以上を 1 つにまとめており、§9 が「併合」と見たのは物差しの崩れ
だった可能性が高い。手元 157 セッションの有効話者数が平均 1.8 人と少ないことも、LS-EEND の過少分離と
整合する。

## 3. config

```yaml
diarization:
  backend: lseend          # lseend | nemotron3。未知の値は warning を出して lseend
  nemotron3_preset: fast32 # low | fast | fast32 | fast128。未知の値は warning を出して fast32
```

- `step_ms` / `variant` は lseend 専用。`onset_threshold` / `offset_threshold` / `min_duration_on_ms` /
  `min_duration_off_ms` は両方に効く（Nemotron 3 では 10ms フレームで換算する）
- プリセットの既定は FluidAudio 推奨の `fast32`（遅延 2.88 秒）。`low` は遅延 1.04 秒だが ANE の負荷が
  約 3 倍。会議の帰属は確定後にリアクティブに再計算されるので、数秒の遅れは表示に吸収される
- `offline`（遅延 30 秒・GPU 専用）と split/W8A8 版は realtime 向けでないか、別ファイルの管理が要るので出さない

## 4. 実装

`Nemotron3DiarizationBackend`（actor）。

| `DiarizationBackend` のメソッド | 中身 |
|---|---|
| `initialize()` | `Nemotron3Models.loadFromHuggingFace(config:)` で FluidAudio のキャッシュへ取得し、`Nemotron3Diarizer` を作る |
| `addAudio(_:)` | `appendAudio` |
| `process()` | `processBufferedAudio()` のチャンク確率を、自前の `DiarizerTimeline` に **確定フレームとして** 足し、確定 segment をまとめて返す |
| `finalizeSession()` | `finishStream()` の残りを足し、最後に min-off ゲートを超える長さの無音を足して、開いたままの発話区間を閉じて返す |
| `reset()` | diarizer と timeline を作り直す |

- Nemotron 3 のストリーミング出力は一括処理とフレーム単位で一致する（FluidAudio の文書）ので、
  tentative は使わない
- timeline は `maxStoredFrames: 0`・`storeSegments: false` にして、長い会議でフレームと segment を
  溜めない。coordinator は各 update の `finalizedSegments` しか読まない
- 話者 index は 0〜7 で、coordinator の `allocateSlot(forInternalIndex:)` がそのまま `spk_N` に写す
- 区間境界ごとに作り直す運用（design 13 §5.1）は LS-EEND と同じ

## 5. 限界

- 話者は 8 人まで。9 人目以降は既存の誰かに併合される
- 日本語の公式評価は無い。今回の根拠は実会議 2 本と、手で付けた上書き・声紋 DB との照合だけ
- 7/29 の会議では fast32 は 2 話者、low と VBx は 4 話者に分け、どちらが正しいかは正解が無いと決められない
- ASR（Nemotron streaming）と ANE を分け合う。重ければ `fast` を選ぶ

## 6. テスト

- 層 1: `KikimiTests/Diarization/Nemotron3DiarizationBackendTests.swift`。config の解釈、10ms 換算、
  合成した確率からの segment 化（チャンク境界をまたぐ発話、全無音、終了時の閉じ）
- 実モデル: `/tmp` の使い捨て SwiftPM で、実会議 WAV を 320ms ずつ流す経路と一括処理を比べ、
  主話者の発話量が 1% 以内で一致することを確かめた（`processComplete` との突き合わせ）
