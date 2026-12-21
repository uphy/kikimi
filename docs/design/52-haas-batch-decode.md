# 52. 二段目バッチデコードの Haas-ja-v1.5 (Core ML) 対応 詳細設計

`docs/haas-ja-v1.5.md` の案 A に基づき、二段目（確定セグメント / ディクテーションのバッチ再デコード）の
モデル選択肢に **Haas-ja-v1.5 (Core ML)** を追加する。design 33 / design 45 の構造 — 窓のタイル化、
`SttBatchDecoding` 越しの差し替え、失敗時のストリーミングへのフォールバック — は一切変えない。

**既定値は当面変更しない**（会議: `qwen3-1.7b`、ディクテーション: `parakeet-ja`）。個人ツールで既存モデルを
退路として残せるため、事前の CLI 比較ゲートは設けず、実運用で切り替えて比較できるようにする。

## 1. 決定事項

| # | 決定 |
|---|------|
| H1 | `stt.batch_model` と `dictation.batch_model` に `haas-ja-fp16`（Mac 推奨、`cpuAndGPU`、約 1.3 GB）と `haas-ja-int8`（軽量、`cpuAndNeuralEngine`、約 684 MB）を追加する。既定値は維持する |
| H2 | 接続点は `SttBatchDecoding`（`transcribe(samples:) -> String`）のまま。`TranscriptPipeline`・`SttEngine`・`SttWindowRetention`・`SttWindowRedecode` は無変更 |
| H3 | 窓長上限は **30 秒**（Core ML 版の最長窓 3008 mel frames ≈ 30 s）。`BatchAsrDecoder.splitForSingleWindowDecode`（探索窓 `[20s, 29s]`）と `joinPieceTexts` を再利用する |
| H4 | 出力モードは **`verbatim`（既定）固定**。`entry.json` の `raw_text` を発話通りに保つ規約（design 29/49）および会議側 LLM 整形への入力品質（design 33 MT12）と整合させる |
| H5 | **`#if canImport(HaasCoreML)` で実装部をガードする**。`project.yml`（macOS 15 / `mise run build`）のみに `Vendor/HaasCoreML` をリンクし、`Package.swift`（macOS 14 / `swift test`）には入れない（design 45 §4 と同じ理由） |
| H6 | `third-intelligence/Haas-ASR` の `ondevice/coreml/swift`（commit `b4c7a4febb51c91ca8ec9d11e1851ae61022866c`）はルートに `Package.swift` が無く GitHub tag/release も未作成のため、外部依存ゼロのローカル SwiftPM パッケージ `Vendor/HaasCoreML/` として取り込む（`LICENSE` と `PrivacyInfo.xcprivacy` を保持、ライブラリターゲットのみ） |
| H7 | モデル重みは Hugging Face（`third-intelligence/Haas-ja-v1.5-CoreML`）から `~/Library/Caches/haas-coreml/models/<folderName>/` に取得する。`HaasCoreML` 自体にダウンロード機能がないため、`BatchModelDownload`（`HaasModelDownload` ヘルパ）でフォルダ内全ファイルを取得・検証・置換配置する |
| H8 | `HaasBatchDecoderPool` のキーは `variant` のみ（言語に依存しない）。非日本語（BCP-47 主サブタグが `"ja"` 以外かつ `"auto"` 以外）が指定された場合は `.warning` ログのみ出し、明示選択された `Haas` モデルで実行する |
| H9 | 削除ガード（`BatchModelDownload.usageBlockingDeletion`）は `Target.haas(HaasVariant)` を自動包含し、会議・ディクテーション双方で使用中モデルを削除不可にする |
| H10 | Core ML モデルの初回コンパイルは `HaasCoreML` 標準のキャッシュ機構（`~/Library/Caches/HaasCoreML/`）に委ねる。事前ダウンロード直後の先行コンパイルは別課題とする |

## 2. コンポーネント構成

```mermaid
flowchart TB
    TP[TranscriptPipeline] -->|prepare| ACQ[defaultBatchDecoderAcquire]
    DT[DictationBatchTranscriber] -->|make| RES
    ACQ --> RES{batch_model}
    RES -->|haas-ja-*| HP[HaasBatchDecoderPool]
    RES -->|qwen3-*| QP[Qwen3BatchDecoderPool]
    RES -->|parakeet-ja| BP[BatchAsrDecoderPool]
    HP --> HD[HaasBatchDecoder<br/>actor / HaasCoreML]
    QP --> QD[Qwen3BatchDecoder<br/>actor / MLX]
    BP --> BD[BatchAsrDecoder<br/>actor / FluidAudio]
    HD -.SttBatchDecoding.-> TP
    QD -.SttBatchDecoding.-> TP
    BD -.SttBatchDecoding.-> TP
```

### 2.1 `Vendor/HaasCoreML`

`third-intelligence/Haas-ASR/ondevice/coreml/swift/Sources/HaasCoreML/` とルート `LICENSE` をコピーする。
`Package.swift` は `HaasCoreML` ライブラリターゲットのみ（CLI・サンプル・テストターゲットは除外）に整理する。
`.swiftlint.yml` の `excluded` に `Vendor` を追加する。

### 2.2 `Kikimi/Stt/HaasBatchDecoder.swift`

- `HaasVariant`（`#if canImport` 外）:
  - `.fp16 = "haas-ja-fp16"` → `folderName: "Haas-ja-v1.5-fp16"`, `displayName: "Haas-ja-v1.5 FP16"`, `computeUnitsName: "cpuAndGPU"`
  - `.int8 = "haas-ja-int8"` → `folderName: "Haas-ja-v1.5-int8"`, `displayName: "Haas-ja-v1.5 INT8"`, `computeUnitsName: "cpuAndNeuralEngine"`
  - `hfRepoId = "third-intelligence/Haas-ja-v1.5-CoreML"`
  - `cacheDirectory`（`~/Library/Caches/haas-coreml/models/<folderName>`）、`requiredRelativePaths`、`isDownloaded(at:)`（必須ファイル存在 + `encoder.mlpackage/.../weight.bin` > 100 MB）もここに置き、`BatchModelDownload` と単体テストの双方から利用する。
- `HaasBatchDecoder`（`#if canImport(HaasCoreML)` 内、`actor: SttBatchDecoding`）:
  - `HaasTranscriber` は非スレッドセーフなので、`actor` 隔離で mic / system / dictation の並列呼び出しを直列化する。
  - `make(variant:)` は未ダウンロードなら `HaasModelDownload.download(variant:onProgress:)` を呼んでから `HaasTranscriber.load(directory:computeUnits:)` を呼ぶ。
  - `transcribe(samples:)` は 30 s 超を `BatchAsrDecoder.splitForSingleWindowDecode` で分割し、`model.transcribe(piece, mode: "verbatim")` の結果を `joinPieceTexts` で連結する。
- `HaasBatchDecoderLease` / `HaasBatchDecoderPool`:
  - `Qwen3BatchDecoderPool` と同一の refcount + single-flight セマンティクス。キーは `HaasVariant`。

### 2.3 `Kikimi/Stt/HaasModelDownload.swift`

非隔離 `enum`（`BatchModelDownload` と同方針）。

1. `https://huggingface.co/api/models/third-intelligence/Haas-ja-v1.5-CoreML` から JSON を取得し、`siblings[].rfilename` のうち `<folderName>/` プレフィックスに一致するファイルを列挙する。
2. 一時ディレクトリ `~/Library/Caches/haas-coreml/models/.tmp-<folderName>-<UUID>/` を作成し、各ファイルを `https://huggingface.co/third-intelligence/Haas-ja-v1.5-CoreML/resolve/main/<rfilename>` から `URLSession.download(from:)` で取得する（ファイル数ベース + 個別ファイルの進捗を合成して `0...1` を報告。`URLSession` の一時ファイルは即座に移動する）。
3. 各ファイルごとにキャンセル確認（`try Task.checkCancellation()`）を行い、失敗・キャンセル時は一時ディレクトリを `defer` で削除する。
4. `HaasVariant.isDownloaded(at:)` で必須ファイルと `weight.bin` サイズ（> 100 MB）を検証した後、既存ディレクトリがあれば差し替えて（`removeItem` → `moveItem`）配置を完了する。

### 2.4 既存ファイルへの最小変更

- `project.yml`: `packages` に `HaasCoreML: { path: Vendor/HaasCoreML }`、`Kikimi.dependencies` に `HaasCoreML` を追加。
- `.swiftlint.yml`: `excluded` に `Vendor` を追加。
- `Kikimi/Config/AppConfig.swift`: `knownBatchModels` に `HaasVariant.allCases.map(\.rawValue)` を追加。
- `Kikimi/Config/DictationConfig.swift`: `knownBatchModels` に `HaasVariant.allCases.map(\.rawValue)` を追加。
- `Kikimi/Stt/TranscriptPipeline+Redecode.swift`: `defaultBatchDecoderAcquire` に `HaasVariant` 分岐を追加（`#else` では Parakeet へフォールバックして `.warning` ログ）。
- `Kikimi/Dictation/DictationBatchTranscriber.swift`: `make(language:batchModel:)` に `HaasVariant` 分岐を追加。
- `Kikimi/Stt/BatchModelDownload.swift`: `Target.haas(HaasVariant)` を追加し、`target` / `cacheDirectory` / `isDownloaded` / `allTargets` / `isSameKind` / `download` を対応させる。
- `Kikimi/Views/BatchModelSection.swift`、`Kikimi/Views/DictationSettingsTab.swift`: Picker に `Haas-ja-v1.5 FP16（高速・Mac 推奨）` と `Haas-ja-v1.5 INT8（軽量）` を追加。
- `Kikimi/Dictation/DictationController.swift`: 設定の購読に `dictation.batch_model` と解決後の言語を加え、常駐しているバッチデコーダと違えば解放して新しいモデルを温める。読み込み中に変わったときは、読み込みの完了時に設定と照らして温め直す。
  - 従来は起動時に温めたモデルを再起動まで使い続け、設定画面で選び直しても反映されなかった。Haas を試す流れでは設定を切り替えるので、この PR で直す。
  - 会議の側は録音の開始ごとに `stt.batch_model` を読んでデコーダを取得するので、変更は次の録音から効く。

## 3. やらないこと

- 既定値（`stt.batch_model` / `dictation.batch_model`）の変更
- 一段目ストリーミング（Nemotron）の置換（案 B）
- `mode: intended` の UI 露出・ディクテーション連携
- カスタム語彙（`glossary[]`）のブースティング連携
- フォーカスモード（ReDimNet2 192 次元声紋の登録・管理）
- 事前ダウンロード完了時の先行 Core ML コンパイル

## 4. テスト・検証

- **単体テスト（`mise run test`、`Package.swift` 経由）**:
  - `AppConfigTests`: `stt.batch_model` と `dictation.batch_model` で `haas-ja-fp16` / `haas-ja-int8` がそのままデコードされること。
  - `HaasBatchDecodeTests`: `HaasVariant` の `folderName` / `computeUnitsName` / HF URL 構築、`isDownloaded(at:)`（空ディレクトリ・小さい `weight.bin`・正常一式）、`siblings` JSON フィルタリング、`BatchModelDownload.target` / `allTargets` / `usageBlockingDeletion`。
- **Lint（`mise run lint`）**: SwiftLint strict + `web/` tsc。
- **実ビルド（`mise run build`）**: `xcodegen` → `xcodebuild` Release（`HaasCoreML` のコンパイル・リソースバンドル・署名まで確認）。
