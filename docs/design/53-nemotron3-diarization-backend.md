# 53. Nemotron 3 Diarization backend

対象読者: Kikimi 実装者。参照元: `docs/design/13-speaker-diarization.md`（基本設計）、
`docs/design/21-diarization-accuracy-roadmap.md`（9 章のオフライン実験）。

## 1. 要点

- リアルタイム分離のエンジンに **NVIDIA Nemotron 3 Diarization** を選べるようにし、既定にする。
  `config.yaml` の `diarization.backend: lseend` で元のエンジンに戻せる
- FluidAudio 0.17.7 が `Nemotron3Diarizer` を同梱しているため、依存の追加も版上げも要らない
- 変わるのは `DiarizationBackend` の実装 1 つだけ。slot 採番・声紋照合・帰属・`diarization.jsonl` は共通
- 既定は、Gemini の話者つき書き起こしから作った正解データで実会議 6 本を測ってから切り替えた（7 章）。
  区間の帰属の正解率は LS-EEND の 49.5% に対し 97.8%。同じ評価で声紋照合の閾値も 0.45 から 0.40 に下げた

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
  backend: nemotron3       # nemotron3 | lseend。未知の値は warning を出して lseend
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
- 日本語の公式評価は無い。根拠は 7 章の実会議 6 本で、どれも社内の会議。話者は 1 本あたり 2〜7 人
- 9 人以上の会議は正解データにまだ無い
- ASR（Nemotron streaming）と ANE を分け合う。重ければ `fast` を選ぶ

## 6. テスト

- 層 1: `KikimiTests/Diarization/Nemotron3DiarizationBackendTests.swift`。config の解釈、10ms 換算、
  合成した確率からの segment 化（チャンク境界をまたぐ発話、全無音、終了時の閉じ）
- 実モデル: `/tmp` の使い捨て SwiftPM で、実会議 WAV を 320ms ずつ流す経路と一括処理を比べ、
  主話者の発話量が 1% 以内で一致することを確かめた（`processComplete` との突き合わせ）

## 7. 正解データでの評価と既定の切り替え（2026-12-21）

評価の道具と手順は `tools/diar-eval/README.md`。正解データと結果は会議の中身を含むので repo の外
（`~/.local/state/kikimi/diar-eval/`）に置く。

### 7.1 正解の作り方

- Google Meet の書き起こし（Gemini）は、行ごとに発言者が付く。発言者は Meet の参加者のマイクから決まるので、
  Kikimi の分離とは独立した正解になる。ただし時刻は 45 秒おきにしか無い
- Kikimi の書き起こしのセグメントには正確な時刻がある。2 つの文字列を突き合わせ、Kikimi の各文字に
  Meet の発言者を貼る。Gemini の文字の 80〜93% が対応し、uphy の発言はほぼ全部 mic 側、他の人の
  発言はほぼ全部 system 側に落ちた
- 会議室の端末（1 本のマイクに複数人）・画面共有の音声・uphy 自身の行は採点から外す

### 7.2 結果

実会議 6 本（社内、各 8〜46 分）の system 音声を、各エンジンでオフラインに流し直して比べた。
「会議中」は会議の最中に保存された `diarization.jsonl` と自動の名前付け。

| | 区間の帰属 | 純度 | 被覆 | 正解の話者あたりの slot | 登録済みの人の実名 | 誤った名前 |
|---|---|---|---|---|---|---|
| LS-EEND（会議中） | 49.5% | 52.8% | 82.5% | 1.69 | 34.6% | 45.0% |
| LS-EEND（オフライン） | 53.2% | 58.2% | 86.5% | 1.30 | 48.9% | 36.2% |
| Nemotron 3 fast32 | **97.8%** | 97.9% | 97.8% | 1.03 | 74.0% | 9.1% |
| Nemotron 3 low | 95.3% | 95.8% | 95.8% | 1.09 | 73.3% | 9.4% |
| VBx（参考、オフライン専用） | 94.5% | 94.8% | 96.9% | 1.06 | 71.2% | 15.2% |
| fast32 + 声紋の取り直し | 97.8% | 97.9% | 97.8% | 1.03 | 83.6% | 8.6% |
| fast32 + 声紋の取り直し + 閾値 0.40 | 97.8% | 97.9% | 97.8% | 1.03 | 83.6% | **1.0%** |

- 区間の帰属は、system のセグメントごとに Kikimi の帰属規則（`SegmentAttribution`）で決まる slot と、
  正解の話者を 1 対 1 に対応づけたときの一致率。文字数で重み付けした
- 純度は 1 つの slot に別の人が混ざらない割合、被覆は 1 人の発言が 1 つの slot に収まる割合。
  LS-EEND は被覆に比べて純度が低く、別の人を 1 つの slot にまとめる誤りが主だった。§2 の見立てと合う
- Nemotron 3 は 6 本すべてで 96〜99% だった。遅延プリセットは fast32 が low より良く、既定は fast32 のまま

### 7.3 声紋照合で分かったこと

- 声紋 DB の 37 人のうち 13 人は、埋め込みがすべて 0 だった（design 20 §3.2 のリセットの後、登録し直されていない）。
  この人たちにはどんな声でも名前が付かない
- 正解データの system 音声から人ごとに声紋を取り直すと、同じ人なら別の会議どうしで距離 0.07〜0.19、
  別の人どうしで 0.30 以上にはっきり分かれた。表の「声紋の取り直し」は、採点する会議を材料から外して作った
  声紋で測っている。残る取りこぼしは 6 本のうち 1 本にしか出ない 3 人で、材料が無いため
- Nemotron 3 の slot から取った声紋は、正しい相手との距離が 0.19〜0.37 に収まった。誤名の主因は、
  未登録の人が登録済みの別人と 0.445 で一致したこと。閾値を 0.40 にすると、正しい名前を 1 つも失わずに
  誤った名前が 8.6% から 1.0% に減った。LS-EEND でも 0.40 で正しい名前は減らなかった

### 7.4 決めたこと

- `diarization.backend` の既定を `nemotron3` にする
- `diarization.speaker_match_threshold` の既定を 0.40 にする
- 既存の `config.yaml` は全項目を書き出しているので、既定の変更は新しい環境にしか効かない。
  手元の設定と声紋 DB は、`tools/diar-eval/enroll.py export` で作った DB と合わせて手で入れ替える
