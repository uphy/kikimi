# 話者分離の評価セット（正解データで測る）

Kikimi の話者分離を、Google Meet の書き起こし（Gemini）から作った正解データで測る道具。
結論と結果の表は `docs/design/53-nemotron3-diarization-backend.md` の 7 章にある。
2026-12-21 の時点では、既定のエンジンを Nemotron 3 にし、声紋照合の閾値を 0.40 にした。

正解の作り方は、同じ会議の 2 つの書き起こしの突き合わせ。Meet は行ごとに発言者を付ける。
発言者は参加者のマイクから決まるので、Kikimi の分離と独立した正解になる。ただし Meet の時刻は
45 秒おきにしか無い。Kikimi のセグメントには正確な時刻がある。文字列を文字単位で対応づけて、
Kikimi の各文字に Meet の発言者を貼る。

## 置き場

| 何 | どこ | git |
|---|---|---|
| スクリプト・ランナー | `tools/diar-eval/` | 管理下 |
| 組・正解・仮説・声紋・スコア | `~/.local/state/kikimi/diar-eval/` | **管理外**（実会議の発話と声紋のため） |
| Meet の書き起こし | `~/dev/notes/_workspace/meetings/transcripts/` | notes の vault |

正解データは会議の中身そのもので、顧客の会議を含みうる。repo に入れず、外のサービスや LXIC の
モデルに渡さない。

## 手順

```bash
# 1. 同じ会議のセッションと Meet の書き起こしを組にする（日付と題で自動。pairs.json を手で直してよい）
python3 tools/diar-eval/build_reference.py pair

# 2. 正解を作る（ref/<session>.json）。名前の対応は names.json の handles で直す
python3 tools/diar-eval/build_reference.py build

# 3. エンジンごとに system 音声をオフラインで流す（hyp/<session>/<name>.json）
tools/diar-eval/run_offline.sh lseend
tools/diar-eval/run_offline.sh nemotron3-fast32
tools/diar-eval/run_offline.sh nemotron3-fast32 n3f32.th0.40 -- --match-threshold 0.40

# 4. 採点。live は会議中に保存された結果
python3 tools/diar-eval/score.py live lseend nemotron3-fast32

# 5. 声紋を正解データから取り直して測る（採点する会議は材料から外す）
python3 tools/diar-eval/enroll.py embed
python3 tools/diar-eval/enroll.py eval nemotron3-fast32 --policy add
python3 tools/diar-eval/enroll.py export --policy add --out /tmp/voiceprints.json
```

## 繰り返し回す

会議が溜まるたびに上の手順を 1 本で流すのが `loop.py`。手順と報告の読み方は kikimi skill の
`.claude/skills/kikimi/references/voiceprint.md` にある。

```bash
python3 tools/diar-eval/loop.py run                              # 組・正解・声紋の取り直し・閾値の比較・報告
tools/diar-eval/apply_voiceprints.sh <run-id> --threshold 0.40   # 了承した候補を手元に入れる
python3 tools/diar-eval/loop.py history                          # 誤名の推移
```

- `run` は手元の声紋 DB と config を書き換えない。候補は各会議をその会議の音声を使わずに作った声紋で測る
- `apply_voiceprints.sh` は Kikimi に終了を頼んでから入れ替え、開き直す。録音中なら何もせず exit 10
- 台帳は `~/.local/state/kikimi/diar-eval/loop/`。ループが書いた声紋の元の値を `origin.json` に持つので、
  候補を作る土台はいつでもアプリが登録した値に戻せる

ランナー（`runner/`）は FluidAudio をアプリと同じ版に固定した SwiftPM。`run_offline.sh` が
`DEVELOPER_DIR` を解決してから release で組む。22〜46 分の会議 1 本が、fast32 なら 10〜25 秒で流れる。

## 指標

採点するのは system のセグメントのうち、正解の発言者が 1 人の人に決まるものだけ。
会議室の端末・画面共有・uphy 自身の行は外す。どの指標も文字数で重み付けする。

| 列 | 中身 |
|---|---|
| 区間正解 | Kikimi の帰属規則（`SegmentAttribution`）で決まる slot と正解の話者を、1 対 1 に対応づけたときの一致率 |
| 純度 | slot ごとに一番多い話者を正解としたときの一致率。別の人を 1 つの slot にまとめると下がる |
| 被覆 | 話者ごとに一番多い slot を正解としたときの一致率。1 人を複数の slot に割ると下がる |
| 未帰属 | どの slot にも帰属しなかった割合 |
| slot/人 | 正解の話者 1 人の発言の 10% 以上を持つ slot の数の平均 |
| 実名 | slot に付いた声紋の名前が正解の話者と合う割合。未登録の人も分母に入る |
| 登録者 | 声紋 DB に登録済みの人だけでの実名の正解率 |
| 誤名 | 正解と違う名前が表示された割合。未登録の人に誰かの名前が付いた分を含む |
| 文字正解 | セグメントを介さず、各文字の時刻に重なる turn の slot で測った一致率 |

## 限界

- オフラインの再実行は、会議中の一時停止による作り直し、参加者の名簿による候補の絞り込み、anchor、
  手での上書きを再現しない。会議中の結果は `live` で別に測る
- 正解は Meet のマイク単位。1 人が 2 台で入ると 2 人、会議室の端末は複数人がまとめて 1 人になる。
  会議室の端末は採点から外している
- 突き合わせは文字列の一致に頼る。どちらかの書き起こしが大きく欠けた所は正解が無い。会議ごとの対応率は
  `build` の出力に出る
