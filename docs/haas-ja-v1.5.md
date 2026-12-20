# Haas-ja-v1.5 対応検討

作成日: 2026-12-20
対象タスク: T083（検討のみ・本体実装なし）
対象リポジトリ: `uphy/kikimi`（調査時点 commit: `552a6f7`）

## 要旨・結論

- **Haas-ja-v1.5** は Third Intelligence, Inc. が 2026-12-18 に公開した Apache 2.0 の日本語 ASR モデル（629.0M パラメータ）。公式に **Apple Silicon 向けの `HaasCoreML` Swift パッケージ（外部依存ゼロ・macOS 15+）** と **Core ML モデル（FP16 1.3 GB / INT8 684 MB）** が配布されている。
- 公式ベンチマーク（Apple M5 Max、`asr-ja-bench v2.0`）では Core ML FP16 が **CER strict 5.12% / RTFx 331.5**（約 RTF 0.0030）、INT8 が **CER strict 5.12% / RTFx 318.7** と、現行の Qwen3-ASR 1.7B/8bit（M4 Pro 実測 RTF 0.0461 ≈ RTFx 21.7）より桁違いに高速な可能性がある。また `verbatim` / `intended` モード、ストリーミング、フォーカスモード、カスタム語彙を 1 モデルに統合している。
- **推奨方針**: 本体の既定変更や一段目ストリーミング置換にいきなり進まず、**(1) `tools/asr-eval/` で `haas-coreml` CLI を使って実会議音声 23 本を比較評価** → **(2) 有望なら二段目バッチデコーダ（`SttBatchDecoding`）の追加選択肢として組み込む（案 A）** → **(3) 一段目置換（案 B）やカスタム語彙・フォーカスモード（案 D）は実運用結果を見て別設計で判断**。
- 組み込み時の最大の技術的論点は、**`third-intelligence/Haas-ASR` の `Package.swift` がリポジトリルートではなく `ondevice/coreml/swift/` にあり、GitHub release/tag も未作成**であること、および **`HaasCoreML` がモデルダウンロード機能を持たない**ことである。

---

## 1. kikimi における現在のモデル利用

### 1.1 全体構成（二段デコード）

kikimi は「一段目（ストリーミング）でリアルタイム表示・セグメント確定し、二段目（バッチ）で確定窓を再デコードして精度を補う」構成をとっている。

| 層 | モデル / 実行基盤 | 主な役割 | コード上の境界 |
|---|---|---|---|
| 一段目（ストリーミング） | NVIDIA Nemotron 3.5 ASR Streaming Multilingual 0.6B（`FluidAudio` 0.17.7、CoreML / ANE） | 会議（mic / system 各 1 本）およびディクテーションのライブ認識・窓切り出し | `SttStreamingBackend`（`Kikimi/Stt/SttStreamingBackend.swift`） |
| 二段目（バッチ・既定） | Qwen3-ASR 1.7B/8bit（`aufklarer/Qwen3-ASR-1.7B-MLX-8bit`、`soniqo/speech-swift` / MLX） | 会議の確定窓を再デコード（`stt.batch_model` 既定） | `SttBatchDecoding`（`Kikimi/Stt/BatchAsrDecoder.swift`） |
| 二段目（バッチ・軽量） | Qwen3-ASR 0.6B/4bit（`aufklarer/Qwen3-ASR-0.6B-MLX-4bit`、MLX） | 省メモリ選択肢 | 同上 |
| 二段目（バッチ・旧既定 / ディクテーション既定） | Parakeet TDT Japanese（`parakeet-0.6b-ja` / 多言語 `.v3`、`FluidAudio`、CoreML / ANE） | 退路およびディクテーションの既定（`dictation.batch_model` 既定） | 同上 |
| 話者分離（関連） | LS-EEND（`FluidAudio`、既定 `.callhome`・500 ms step） | system 音声のリアルタイム話者分離 | `DiarizationBackend`（`Kikimi/Diarization/DiarizationBackend.swift`） |
| 声紋抽出（関連） | WeSpeaker（`FluidAudio`、**256 次元** L2 正規化ベクトル） | 話者照合・登録 | `VoiceprintExtractor`（`Kikimi/Diarization/VoiceprintExtractor.swift`） |

### 1.2 読み込み・ライフサイクル

- **一段目（`SttSharedModelCoordinator`）**:
  - `StreamingNemotronMultilingualAsrManager.downloadAndPreloadShared(languageCode:chunkMs:progressHandler:)` を `(language, chunkMs)` キーで single-flight 共有する（`Kikimi/Stt/SttStreamingBackend.swift`）。
  - mic / system の 2 つの `SttEngine` およびディクテーションの `DictationTranscriber` が `loadFromShared(_:)` で同一モデルバンドルを共有する。
- **二段目（`BatchAsrDecoderPool` / `Qwen3BatchDecoderPool`）**:
  - いずれも refcount + single-flight 管理の `actor` プール。最後のリースが解放（refcount 0）されるとメモリを解放する。
  - `Qwen3BatchDecoderPool` は `(variant, language)` キー、`BatchAsrDecoderPool` は `AsrModelVersion` キー（`Kikimi/Stt/Qwen3BatchDecoder.swift`、`Kikimi/Stt/BatchAsrDecoder.swift`）。
  - 会議側は `TranscriptPipeline.prepare()` で並行 `Task` として取得し、未完了・失敗時はストリーミング確定へフォールバックして録音を止めない（`Kikimi/Stt/TranscriptPipeline.swift`、`docs/design/33-meeting-two-pass-decode.md`）。
  - 会議とディクテーションが同じ `batch_model`（かつ同じ `language`）を指す場合は 1 インスタンスを共有する。
- **事前ダウンロードと削除（`BatchModelDownload`）**:
  - Settings 一般タブの `BatchModelSection` / `BatchModelDownloadViewModel` から事前取得・進捗表示・サイズ確認・削除が可能（`Kikimi/Stt/BatchModelDownload.swift`、`Kikimi/Views/BatchModelSection.swift`）。
  - Qwen3 は `~/Library/Caches/qwen3-speech/models/<modelId>`（`model.safetensors` > 100 MB で取得済み判定）、Parakeet は `AsrModels.defaultCacheDirectory(for:)`（FluidAudio 管理下、`AsrModels.modelsExist` で判定）。
  - Qwen3 の `progressHandler` は非 `Sendable` な非 main-actor コールバックのため、`BatchModelDownload` を意図的に非隔離 `enum` にしている（SIGTRAP 回避）。
  - 削除時は会議・ディクテーションの双方で使用中判定を行う。

### 1.3 推論と前後の処理

- **音声入力**: `AudioCapture` から **16 kHz / mono / Float32 / non-interleaved** の `AVAudioPCMBuffer` が届き、`TranscriptPipeline.didCapture` が `eventQueue` 上で `[Float]` へコピーしてからソース別 FIFO `AsyncStream` へ流す。
- **一段目の前処理・確定**:
  - `SttEngine` が `SttChunkAccumulator` で `chunkSampleCount` 単位（`chunk_ms` 既定 `2240` ms、有効値 `560 / 1120 / 2240 / 4480`）に切り出し、`SttDecodeWorker` 経由で `SttStreamingBackend.processChunk(_:)` を呼ぶ。
  - 契約上、`processChunk` はセッション開始（最後の `reset()`）からの**累積テキスト**を返す。
  - 確定経路は 4 つ（`Kikimi/Stt/SttEngine+PureHelpers.swift`、`SttEngine.swift`）: (1) 句読点（`。？！?!`）、(2) 無変化タイムアウト `segment_idle_timeout`（既定 `2.0` s）、(3) `max_segment_characters`（既定 `120`、soft boundary `、，・」』）】 　` へ退避）、(4) `stop()` 時の強制確定。
  - `two_pass_decode` が ON のとき、`SttWindowRetention`（保持上限 120 s、pending 空時の無音先頭トリム 20 s）で重複なし・隙間なしの窓を切り出し、`SttConfirmedWindow` として下流へ渡す。
- **二段目の前後処理**:
  - 窓長が上限を超える場合、`BatchAsrDecoder.splitForSingleWindowDecode` が低 RMS エネルギー点で分割する（Parakeet: 上限 15 s / 探索 `[10, 14.5]` s、Qwen3: 上限 30 s / 探索 `[20, 29]` s）。分割結果の結合は CJK 境界に空白を入れない `BatchAsrDecoder.joinPieceTexts`。
  - `TranscriptPipeline.isEligibleForBatchRedecode` で「デコーダ取得済み・0.3 s 以上・`truncated == false`」を検査し、不適格・例外・空文字時はストリーミング確定へフォールバック（`stt_source: nil`、成功時 `"batch"`）。
  - 成功時は `SttWindowRedecode.resplit` がストリーミングと同じ句読点・soft boundary 規則で再分割し、文字数比例で `startMs` / `endMs` を配分する。
- **ディクテーションの後処理**:
  - `DictationTranscriber`（一段目）→ 必要なら `DictationBatchTranscriber`（二段目）→ `DictationRawSelection` → `DictationFillerStripper`（`strip_fillers` 既定 `true`、LLM なしで「えっと」系と節頭の「え、」等を除去。`entry.json` の `raw_text` は除去前を維持）→ 任意の `DictationRefiner`（LLM）。
- **用語集（`GlossaryEntry`）**:
  - `config.yaml` のトップレベル `glossary[]` に `term` とカンマ区切り `reading`（誤変換表記や正規化元表記、空も可）を持つ（`Kikimi/Config/GlossaryConfig.swift`）。現状は LLM 整形プロンプトにのみ使用。

### 1.4 設定とビルド構成

- **設定（`config.yaml`）**:
  - `stt`: `engine`（固定 `"nemotron-streaming"`）、`language`（既定 `"ja-JP"`）、`chunk_ms`（既定 `2240`）、`segment_idle_timeout`（既定 `2.0`）、`max_segment_characters`（既定 `120`）、`two_pass_decode`（既定 `true`）、`batch_model`（`"qwen3-1.7b"` | `"qwen3-0.6b"` | `"parakeet-ja"`、既定 `"qwen3-1.7b"`）。いずれも録音開始時スナップショットで固定。
  - `dictation`: `two_pass_decode`（既定 `true`）、`batch_model`（同上 3 値、既定 `"parakeet-ja"`）、`strip_fillers`（既定 `true`）。
  - `Kikimi/Config/AppConfig.swift` と `DictationConfig.swift` が既知値を検証し、未知値は `.warning` ログの上で既定へフォールバックする。
- **ビルド構成の二重化（`docs/design/45-qwen3-batch-decode.md` §4）**:
  - `project.yml`（`xcodebuild` / `mise run build`）: `macOS: "15.0"`、`SpeechSwift`（`Qwen3ASR` / MLX）をリンク。Metal シェーダコンパイルのため実ビルドはこちらが正。
  - `Package.swift`（`swift test` / `mise run test`）: `.macOS(.v14)`、`Qwen3ASR` を含まない。`#if canImport(Qwen3ASR)` ガードでテスト側を切り離している（`tools-version 6.0` + `.macOS(.v15)` の組み合わせで Optional `Encodable` 合成が変わり既存テストが落ちるため）。

### 1.5 現行モデルの実測ベースライン（`tools/asr-eval/README.md`）

M4 Pro / 48 GB、実会議音声 23 本・550 秒（mic 6・system 17）での測定値（2026-08-03）:

| モデル | RTF | 25 秒窓処理 | 総文字数 | 備考 |
|---|---:|---:|---:|---|
| `tdtja`（Parakeet 0.6B ja） | 0.0081 | 0.20 秒 | 2711 | ポーズ明け欠落・技術用語崩れ（`AWS` → `マルダル` 等） |
| `qwen3_swift_mlx`（0.6B/4bit） | 0.0185 | 0.46 秒 | 3261 | `AWS` 消失や固有名詞劣化あり |
| **`qwen3_swift`（1.7B/8bit、現既定）** | **0.0461** | **1.15 秒** | **3270** | 欠落少・`AWS` / `Airflow` 等を原語維持 |

---

## 2. Haas-ja-v1.5 の公式仕様

### 2.1 モデル概要

- **開発元**: Third Intelligence, Inc.
- **公開**: 2026-12-18（`Haas-ja-v1.0` の後継。*Hear Anything At Speed* の略）
- **対象言語**: 日本語特化（多言語モデルではない）
- **ライセンス**: **Apache 2.0**（重み・推論コードとも。サードパーティ要素は各ライセンスを保持。GGUF は MIT の `ggml` を静的リンクするため配布時は `LICENSE` 通知同梱が必要）
- **アーキテクチャ**（総パラメータ **629.0M**）:
  - Encoder: FastConformer（24 層、hidden 1,024、8 attention heads、8× subsampling = 80 ms/frame、608.9M）。full context と buffered streaming（left context 70 frame = 5.6 s）を同一重みで両対応
  - Prediction network: **Kimi Delta Attention (KDA)**（2 層、hidden 640、5 heads × 64、3.9M）。`intended` モード用の学習済みベクトルを各ステップで加算（`verbatim` はゼロ）
  - Joint network: hidden 640（3.0M）、TDT durations `0–4` frames、`max_symbols = 10`
  - Speaker conditioning: **ReDimNet2-B6**（12.7M）→ **192 次元**単位ベクトル → 第 1 encoder block 入力への FiLM（0.4M）
  - Tokenizer: 日本語データ学習 SentencePiece BPE、3,072 トークン + byte fallback

### 2.2 公式配布物・形式・サイズ

| リポジトリ | 形式 / バリアント | サイズ | 用途 |
|---|---|---:|---|
| [`third-intelligence/Haas-ja-v1.5`](https://huggingface.co/third-intelligence/Haas-ja-v1.5) | `.nemo`（`Haas-ja-v1.5.nemo`） | 約 1.29 GB（リポジトリ全体） | Python / NeMo / `haas-asr` |
| [`third-intelligence/Haas-ja-v1.5-CoreML`](https://huggingface.co/third-intelligence/Haas-ja-v1.5-CoreML) | `Haas-ja-v1.5-fp16/` | 1.3 GB（encoder 1.2 GB） | macOS 15+ / `cpuAndGPU` 推奨 |
| 同上 | `Haas-ja-v1.5-int8/` | 684 MB（encoder 600 MB） | iOS 18+ / `cpuAndNeuralEngine` 推奨（Mac でも動作可） |
| [`third-intelligence/Haas-ja-v1.5-GGUF`](https://huggingface.co/third-intelligence/Haas-ja-v1.5-GGUF) | `q8_0` / `q4_k` / `f16` | 634 MB / 344 MB / 1.18 GB | `haas-gguf`（C++17 / ggml、Metal・CPU・Vulkan・CUDA） |
| [`third-intelligence/Haas-ja-v1.5-ONNX`](https://huggingface.co/third-intelligence/Haas-ja-v1.5-ONNX) | `int8` / `fp16` | 733 MB / 1.29 GB | ONNX Runtime（CPU 主体） |

Core ML 版の各フォルダには `config.json`、`decoder.bin`（25 MB, FP32）、`encoder.mlpackage/`、`speaker.mlpackage/`（FP32）、`mel_filterbank.f32`、`mel_window.f32`、`tokenizer.json`、`vocab.json` が含まれる。

> 補足: Hugging Face 上にはコミュニティ変換の MLX 版（`basyauma-tech/Haas-ja-v1.5-mlx` 等）や sherpa-onnx 版（`sakurasui/Haas-ja-v1.5-sherpa-onnx-int8` 等）も存在するが、いずれも非公式で公開直後のため、本検討は公式配布の `HaasCoreML` を主軸とする。

### 2.3 入出力と主要機能

- **入力**: **16 kHz / mono / Float32** 音声（内部で 128-bin log-mel、`n_fft=512`、window 25 ms、hop 10 ms、`preemph=0.97` に変換）。kikimi の内部フォーマットとそのまま一致する。
- **オフライン窓長**: Core ML 版の `windows` は `[512, 1008, 2000, 3008]` mel frames（最長約 30 s）。30 s 超は `HaasTranscriber.transcribe` が内部で静穏点分割する（chunk margin 2.5 s、探索窓 2.0 s、静穏窓 0.1 s）。
- **出力**: 日本語テキスト（句読点 `。、？！` を自動付与。公式ベンチの句読点 F1 は v1.0 の 44.8 → v1.5 の **81.2**）。疑問符は句点・読点より不安定とモデルカードに明記あり。
- **出力スタイル（`mode`）**:
  - `verbatim`（既定）: フィラー・言い直しを含む逐語表記
  - `intended`: フィラー・言い直しを省いた意図表記
- **ストリーミング**:
  - 同一重みで buffered streaming に対応（`StreamSession`）。
  - `chunk` ∈ `{1, 2}`（80 ms/frame）、`right` 推奨範囲 `6–7`（`chunk=1`）または `7–12`（`chunk=2`）。既定 `chunk=2, right=8` でアルゴリズム遅延 **0.8 s**（0.56–1.12 s 推奨、0.56 s 未満は精度が急落）。
  - `LiveSession` は `.stream`（確定しながら逐次表示）と `.draft`（フレーズ内をオフライン再読して下書き更新し無音で確定）の 2 方式を持つ。
- **フォーカスモード（`speakerEmbedding`）**:
  - 単一話者の 0.5–60 s 音声を `speaker.mlpackage`（ReDimNet2-B6）で **192 次元**単位ベクトル化し、FiLM 条件付けで該当話者を追う。
  - 重なり音声（2 話者、SIR 5 dB）で CER strict 21.54% → 5.84%、重なりなしでは 4.14% → 4.25%（公式評価）。似た声では困難。
  - **kikimi の WeSpeaker 声紋（256 次元）とは非互換**。
- **カスタム語彙（`Vocabulary`）**:
  - `Vocabulary([("Haas", ["ハース", "ハウス"])])` のように表記と読み（主にかな）を渡す。plain と boosted の両方をデコードし、登録語全体を含みかつ発話がある区間でのみ boosted 結果を採用するガード付き。

### 2.4 必要な実行環境と公式性能

| ランタイム | 動作要件・依存 | 精度（CER strict） | 速度（Apple M5 Max、batch=1） | 備考 |
|---|---|---:|---:|---|
| Python `haas-asr` | Python 3.11+、`nemo-toolkit[asr]>=2.7.3,<2.8`、`flash-linear-attention==0.5.2`（CUDA / MPS / CPU） | **5.11%**（H200 FP8, batch 512） | 23,217 RTFx（H200） | 依存が重く macOS 単体アプリ同梱に不向き |
| **`HaasCoreML` FP16** | **macOS 15+ / iOS 18+**、Swift 6.0 tools-version（`swiftLanguageModes: [.v5]`）、**外部依存ゼロ** | **5.12%** | オフライン **331.5 RTFx** / ストリーミング（0.8 s）**16.2 RTFx** | `cpuAndGPU` 推奨。初回コンパイル数秒 |
| **`HaasCoreML` INT8** | 同上 | **5.12%** | オフライン **318.7 RTFx** / ストリーミング（0.8 s）**14.1 RTFx** | `cpuAndNeuralEngine` 推奨、RAM 約 0.2 GB。初回 ANE コンパイル 30〜80 s |
| `haas-gguf` Q8_0 | CMake 3.18+、C++17、ggml（MIT） | 5.12% | Metal **219.4 RTFx** / CPU 16t **68.3 RTFx** / ストリーミング **10.0 RTFx** | `speaker.mlpackage` 非同梱 |
| ONNX Runtime INT8 | `onnxruntime`, `numpy`, `soundfile` | 5.13% | CPU **76 RTFx** | Python ランナー前提 |

公式ベンチ（`asr-ja-bench v2.0`: JSUT / JVNV / TEDxJP-10K / FLEURS / SpeechBSD / JVS、計 19,817 発話・25.58 時間）での比較であり、**朗読・講演・ビジネス対話中心**である点に注意。実会議でのノイズ・圧縮音声・英語技術用語（`AWS`, `Airflow` 等）は未検証。

### 2.5 `HaasCoreML` の実装上の確認事項（公式ソースより）

1. **SwiftPM パッケージ配置とリリース状態**:
   - `Package.swift` は `third-intelligence/Haas-ASR` のルートではなく **`ondevice/coreml/swift/Package.swift`** にある。SwiftPM / Xcode はリモート URL のルートに `Package.swift` を要求するため、そのままでは `project.yml` に URL 指定で追加できない。
   - 2026-12-20 時点で GitHub releases / tags は空（最新 `main`: `b4c7a4febb51c91ca8ec9d11e1851ae61022866c`）。
2. **モデル取得 API 非提供**:
   - `HaasTranscriber.load(directory:computeUnits:)` はローカルディレクトリのみを受け取る。Hugging Face からのダウンロード・展開・サイズ検査・削除はホストアプリ側の責務。
3. **非スレッドセーフ**:
   - `HaasTranscriber` / `StreamSession` のドキュメントに "Not thread-safe: use one instance per task" と明記。kikimi 既存と同じ `actor` 隔離で包む必要がある。
4. **コンパイルキャッシュ**:
   - 未コンパイルの `.mlpackage` を渡すと初回ロード時に `MLModel.compileModel(at:)` が走り、`~/Library/Caches/HaasCoreML/<sha256>/` にキャッシュされる（以後 1〜3 s）。`convert.py --compile` で事前コンパイル済み `.mlmodelc` を置くことも可能。
5. **メモリ特性**:
   - `prepare(windows:)` / `prepare(streaming:)` でロードした encoder function は `releaseEncoder(...)` を呼ぶまで常駐する。オフライン窓とストリーミング関数を両方使う場合はメモリ管理に注意。
6. **公開 API**:
   - オフライン: `transcribe(_ audio: [Float], mode: String? = nil, speakerEmbedding: [Float]? = nil, vocabulary: Vocabulary? = nil) async throws -> String`
   - ストリーミング: `makeStreamSession(chunk:right:mode:speakerEmbedding:vocabulary:) throws -> StreamSession`（`push` / `ready` / `step` / `flush` / `text`）
   - 話者登録: `voiceprint(enrollment audio: [Float]) async throws -> [Float]`

---

## 3. kikimi への組み込み案の比較

### 案 A: 二段目バッチデコーダに `HaasCoreML` を追加（推奨）

`SttBatchDecoding`（`transcribe(samples: [Float]) async throws -> String`）の裏に `HaasBatchDecoder`（`actor`）を追加し、`stt.batch_model` / `dictation.batch_model` の選択肢として `haas-ja-fp16`（必要に応じて `haas-ja-int8`）を加える。

- **`HaasCoreML` の取り込み方法（サブ案）**:
  - **A1（現実的・最小）**: `third-intelligence/Haas-ASR/ondevice/coreml/swift` のスナップショットを commit SHA（`b4c7a4f...`）を明記してリポジトリ内のローカル SwiftPM パッケージ（例: `Vendor/HaasCoreML/`）として取り込み、`project.yml` からローカル参照する。外部依存ゼロ・Apache 2.0 なのでライセンス表記（`LICENSE`）を残せば問題ない。
  - **A2**: ルートに `Package.swift` を持つミラー / フォーク repo を作って参照する（保守対象が増える）。
  - **A3**: 上流にルート `Package.swift` と tag 作成を依頼・待機する（時期が読めない）。
- **既存設計との整合性**:
  - `TranscriptPipeline`・`SttEngine`・`SttWindowRetention`・`SttWindowRedecode` は変更不要（design 45 Q2 と同じ差し替え境界）。
  - `Package.swift`（macOS 14 / `swift test`）を壊さないよう、Qwen3 と同じく **`#if canImport(HaasCoreML)`** でガードし、`project.yml`（macOS 15 / `mise run build`）にのみリンクする（将来 Swift 6 移行して `Package.swift` を macOS 15 に上げれば共通化できる）。
- **主な変更範囲**:
  - `project.yml`: ローカルパッケージ `HaasCoreML` の追加（`Kikimi` ターゲットにリンク）
  - `Kikimi/Stt/HaasBatchDecoder.swift`（新設）: `HaasVariant`（`haas-ja-fp16` / `haas-ja-int8`、ガード外）、`HaasBatchDecoder`（`actor`、`SttBatchDecoding` 適合、ガード内）、`HaasBatchDecoderLease` / `HaasBatchDecoderPool`（refcount + single-flight）
    - 窓分割は `BatchAsrDecoder.splitForSingleWindowDecode`（30 s 上限）を流用するか、`HaasTranscriber` 内蔵の静穏点分割に任せるか評価時に決定（既存流用の方が境界挙動を統一できる）
  - `Kikimi/Stt/TranscriptPipeline+Redecode.swift`、`Kikimi/Dictation/DictationBatchTranscriber.swift`: 分岐追加（日本語以外 `language` 時の挙動整理を含む）
  - `Kikimi/Stt/BatchModelDownload.swift`: `Target.haas(HaasVariant)` 追加。**Hugging Face API / raw URL からフォルダ内ファイル一式を `~/Library/Caches/haas-coreml/<variant>/` へダウンロード・整合性チェック（`encoder.mlpackage` 等の必須ファイル確認）・削除**する実装を追加
  - `Kikimi/Config/AppConfig.swift`、`DictationConfig.swift`: `knownBatchModels` に追加
  - `Kikimi/Views/BatchModelSection.swift`、`DictationSettingsTab.swift`: Picker 選択肢追加（必要なら `mode` 設定や注意書きも追加）
  - `KikimiTests/Stt/`: `HaasVariant`・config 検証・`BatchModelDownload` の単体テスト（モデル実体を要さない範囲）
  - `tools/asr-eval/`: `haas-coreml` 評価 runner 追加
- **作業見積もり**:
  - 評価 runner（CLI 利用・本体無変更）: **0.5 日**
  - 本体組み込み（A1、ダウンロード・プール・設定・UI・単体テスト、`verbatim` 固定）: **2〜3 日**
  - 事前コンパイル・キャンセル/中断復帰・エッジケース磨き込み: **0.5〜1 日**
  - （ディクテーションで `mode: intended` や `DictationFillerStripper` との整合も入れる場合は +0.5 日）

### 案 B: 一段目ストリーミングも `HaasCoreML` に置換・追加

`SttStreamingBackend` に `HaasStreamingBackend` を実装し、Nemotron 3.5 Streaming の代わりに（または選択式で）使う。

- **追加で必要になる設計**:
  - `SttStreamingBackend` は「固定 `chunkSampleCount` で投入し、`reset()` からの**累積テキスト**を返す」契約。`HaasCoreML` の `StreamSession` は 1 発話につき**投入した全音声を配列に保持し続ける**実装（`private var audio: [Float] = []`）のため、長時間の会議で直接使い続けるとメモリが増大する。フレーズ境界でセッションを切り替える `LiveSession` 相当の管理と累積テキスト化、または `SttEngine` との境界見直しが必要。
  - `config.chunk_ms`（560/1120/2240/4480 ms）と Haas の `chunk`/`right`（80 ms 単位）の対応付け。
  - mic + system の 2 ストリーム並列実行時の計算資源競合の確認（M5 Max 単一ストリームで 14〜16 RTFx なので理論上は十分だが、M4 Pro / 下位 M 系での実測と `cpuAndGPU` vs `cpuAndNeuralEngine` 切り分けが必須）。
  - 英語・多言語会議（`stt.language != ja-*`）では Nemotron へフォールバックする必要がある。
  - **会議の二段デコードが不要になる可能性**: `HaasCoreML` のストリーミング精度（CER 5.55% @ 0.8 s）が現行の「Nemotron + 二段目」を上回れば、二段目の遅延・メモリ・コード複雑性を大きく減らせる。
- **見積もり**: **1〜2 週間**（`SttEngine` との契約整理、長時間メモリ管理、2 ストリーム並列検証、実会議評価を含む）。

### 案 C: GGUF / ONNX / Python ランタイム経由

| 方式 | 評価 | 判断 |
|---|---|---|
| GGUF（`haas-gguf`） | macOS では `HaasCoreML` より遅い（Metal 219 vs 332 RTFx）。CMake / C++17 ビルド・FFI またはサブプロセス管理が必要で、`speaker.mlpackage` も非同梱 | **見送り**（将来非 Apple プラットフォーム対応が必要になった場合のみ再検討） |
| ONNX Runtime（`Haas-ja-v1.5-ONNX`） | CPU 76 RTFx と遅く、Python または ORT C++ 組み込みが必要 | **見送り** |
| Python（`haas-asr` / NeMo） | Python 3.11+ / NeMo 2.7 / PyTorch 依存が重く、macOS ネイティブ単体アプリの kikimi 方針に反する | **見送り**（比較ベンチマーク用ツールとしては利用可） |

### 案 D: 既存機能との連携（拡張候補・別フェーズ）

- **カスタム語彙（`glossary[]` → `Vocabulary`）**:
  - kikimi の `GlossaryEntry` には既に `term` とカンマ区切り `reading` がある。ただし design 28 では `reading` が「誤変換文字列・正規化元表記・空」を兼ねるため、そのまま `Vocabulary` に流すと適切でない項目が混ざる（Haas 側は主にかな読みを想定）。また `Vocabulary` は plain/boosted の二重デコードを行うため推論コストが増える。まずは **評価セットで用語集あり/なしを測ってから**設計すべき。
- **フォーカスモード（`speakerEmbedding`）**:
  - ディクテーション（話者が自分 1 人・マイク混入/周囲雑音耐性）には相性が非常に良い。ただし kikimi 既存の WeSpeaker 256 次元声紋とは非互換なので、ReDimNet2-B6 192 次元での別途登録・保存 UI が必要。
- **`intended` モード**:
  - ディクテーションの `strip_fillers`（design 49）や `refine: false` 運用と相性が良い。一方、`entry.json` の `raw_text` を発話通りに保つ規約（design 29/49）や、会議側 LLM 整形への入力品質（`docs/design/33-meeting-two-pass-decode.md` MT12）との兼ね合いがあるため、**既定は `verbatim`** とし、`intended` は明示オプトインで比較評価する。

---

## 4. 懸念とリスク

| 懸念 | 内容 | 緩和策 |
|---|---|---|
| **実会議での精度未検証** | 公式 `asr-ja-bench v2.0` は朗読・TED・ビジネス対話が中心。design 45 で決め手になった「英語技術用語（`AWS` / `Airflow` 等）の原語維持」「無音明けの語欠落」は Haas の公表値だけでは判断できない | 実装前に `tools/asr-eval/` の実会議 23 本で直接比較する |
| **日本語専用モデル** | `stt.language` が英語や `auto` の会議では使えない | 案 A では非日本語設定時に Parakeet `.v3` / Qwen3 へフォールバックする規則と UI 上の説明を入れる |
| **上流 repo の安定性・配布形態** | 公開直後（2026-12-18）で tag/release なし。`Package.swift` もサブディレクトリ配置 | 案 A1 で commit SHA を明記して取り込み、追従は手動更新。上流でルート `Package.swift` / tag が出たら切り替える |
| **モデルダウンロード自前実装** | `HaasCoreML` に取得 API がなく、`encoder.mlpackage/` 配下まで複数ファイルある | `BatchModelDownload` にファイル一覧・サイズ検証・一時ディレクトリ＋アトミック配置・失敗時クリーンアップを実装する |
| **初回コンパイル待ち** | `.mlpackage` の初回コンパイルに GPU 数秒、ANE 30〜80 秒かかる | 事前ダウンロード完了時（Settings 画面）にコンパイルまで済ませられるよう検討する。Mac 既定は `fp16` + `cpuAndGPU` とすれば数秒で収まる |
| **メモリ・計算資源競合** | 一段目 Nemotron（ANE）+ 話者分離 LS-EEND（ANE）+ 二段目 Haas（GPU または ANE）が同居する。Qwen3 と Haas を両方使うと保持モデルが増える | Mac 推奨の `fp16` + `cpuAndGPU` で ANE 競合を避ける。refcount 0 で即解放する既存プール設計を踏襲 |
| **ビルドの二重性** | `Package.swift` が macOS 14 のままなので `swift test` では `HaasCoreML` がリンクできない | Qwen3 と同じ `#if canImport(HaasCoreML)` パターンを踏襲。Swift 6 / macOS 15 統一は別タスク |
| **ライセンス通知** | Apache 2.0 だがサードパーティ要素（ReDimNet2 等）が各ライセンスを保持 | `HaasCoreML` を同梱する場合は `LICENSE` および `PrivacyInfo.xcprivacy` を保持する |

---

## 5. 推奨アクション

1. **Step 1: 実会議音声での事前評価（本体変更なし・0.5 日）**
   - `third-intelligence/Haas-ASR` の `ondevice/coreml/swift` で `haas-coreml` CLI をビルドし、`third-intelligence/Haas-ja-v1.5-CoreML`（`Haas-ja-v1.5-fp16`）をローカル取得する。
   - `tools/asr-eval/runners/` に `haas_coreml.sh` を追加し、既存 23 本（550 秒）で以下を計測・比較する:
     - 総文字数（無音明け欠落の有無）
     - 英語技術用語・固有名詞（`AWS`, `Airflow`, 人名等）の表記
     - M4 Pro での実測 RTF（`fp16` + `cpuAndGPU`、`int8` + `cpuAndNeuralEngine`）
     - `verbatim` vs `intended` の出力差（特に句読点とフィラー）
     - 参考: `glossary` 相当の `--word` を与えたときの変化
   - 合格基準（案）: Qwen3 1.7B/8bit と同等以上の文字数・技術用語維持が確認でき、RTF が明確に高速であること。
2. **Step 2: 合格なら案 A（二段目バッチデコーダ追加・2〜3 日）を設計・実装**
   - `docs/design/NN-haas-batch-decode.md` を起草し、`stt.batch_model` / `dictation.batch_model` に `haas-ja-fp16`（必要なら `haas-ja-int8`）を追加する。
   - **既定値は当面維持**（会議: `qwen3-1.7b`、ディクテーション: `parakeet-ja`）し、実戦会議・日常ディクテーションで検証した後に既定切替を判断する。
   - 特にディクテーションは、RTFx 300+ なら Parakeet 並の低遅延で高精度が期待できる最有力候補。
3. **Step 3: 案 B（一段目置換）・案 D（カスタム語彙・フォーカスモード）は別設計で判断**
   - 案 A で実会議精度が十分に確認できたら、Nemotron 置換による二段構成の単純化や、ディクテーションでの自分専用声紋（ReDimNet2）＋ `intended` モードの採用を検討する。

---

## 6. 出典

- モデルカード（`third-intelligence/Haas-ja-v1.5`）: https://huggingface.co/third-intelligence/Haas-ja-v1.5
- Core ML 公式モデル（`third-intelligence/Haas-ja-v1.5-CoreML`）: https://huggingface.co/third-intelligence/Haas-ja-v1.5-CoreML
- GGUF 公式モデル（`third-intelligence/Haas-ja-v1.5-GGUF`）: https://huggingface.co/third-intelligence/Haas-ja-v1.5-GGUF
- ONNX 公式モデル（`third-intelligence/Haas-ja-v1.5-ONNX`）: https://huggingface.co/third-intelligence/Haas-ja-v1.5-ONNX
- 公式リポジトリ（`third-intelligence/Haas-ASR`）: https://github.com/third-intelligence/Haas-ASR
- `HaasCoreML` README / Swift パッケージ: https://github.com/third-intelligence/Haas-ASR/tree/main/ondevice/coreml
- `HaasCoreML` `Package.swift`: https://github.com/third-intelligence/Haas-ASR/blob/main/ondevice/coreml/swift/Package.swift
- `HaasCoreML` `HaasTranscriber.swift`: https://github.com/third-intelligence/Haas-ASR/blob/main/ondevice/coreml/swift/Sources/HaasCoreML/HaasTranscriber.swift
- `HaasCoreML` `StreamSession.swift`: https://github.com/third-intelligence/Haas-ASR/blob/main/ondevice/coreml/swift/Sources/HaasCoreML/StreamSession.swift
- `HaasCoreML` `LiveSession.swift`: https://github.com/third-intelligence/Haas-ASR/blob/main/ondevice/coreml/swift/Sources/HaasCoreML/LiveSession.swift
- `HaasCoreML` `ModelStore.swift`: https://github.com/third-intelligence/Haas-ASR/blob/main/ondevice/coreml/swift/Sources/HaasCoreML/ModelStore.swift
- `haas-gguf` README: https://github.com/third-intelligence/Haas-ASR/tree/main/ondevice/gguf
- `Haas-ASR` `pyproject.toml`: https://github.com/third-intelligence/Haas-ASR/blob/main/pyproject.toml
- リリースノート（日本語）: https://third-intelligence.com/ja/posts/haas-ja-v1-5-release
- ベンチマーク `asr-ja-bench`: https://huggingface.co/datasets/third-intelligence/asr-ja-bench
- ベンチマーク `asr-ja-noise-bench`: https://huggingface.co/datasets/third-intelligence/asr-ja-noise-bench
- 評価指標 `jacer`: https://github.com/third-intelligence/jacer
- 参考（コミュニティ MLX 版）: https://huggingface.co/basyauma-tech/Haas-ja-v1.5-mlx
- 参考（コミュニティ sherpa-onnx 版）: https://huggingface.co/sakurasui/Haas-ja-v1.5-sherpa-onnx-int8
- kikimi 既存設計: `docs/design/11-streaming-stt.md`, `docs/design/33-meeting-two-pass-decode.md`, `docs/design/45-qwen3-batch-decode.md`, `docs/design/49-dictation-filler-strip.md`, `tools/asr-eval/README.md`
