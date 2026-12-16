# record-to-text 架構瘦身重構正式驗收報告

- **日期**：2026-12-16
- **施工工作樹**：`/Users/mike/Projects/AI工作區域/record-to-text-optimization-v11`
- **重構分支**：`refactor/architecture-slim-v1`
- **凍結基準**：Tag `archive/0.2.2-build37`（Commit `eb289b55ed6a5da2b96e17341d91c558a4700e3f`，App 版本 `0.2.2 (37)`）
- **權威規格依據**：`/Users/mike/Projects/AI工作區域/record-to-text/docs/code-review-2026-12-16.md`、`/Users/mike/Projects/AI工作區域/record-to-text/docs/refactoring-spec-2026-12-16.md`、`SECURITY.md`

---

## 一、四批次提交紀錄（Commits）

| 批次 | 主題 | Commit Hash | 獨立唯讀稽核 |
| --- | --- | --- | --- |
| 基準 | 凍結基準 `archive/0.2.2-build37`（`0.2.2 (37)`） | `eb289b55ed6a5da2b96e17341d91c558a4700e3f` | — |
| Batch 1 | 雲端傳輸整併、OpenAI 效能止血與崩潰點清理（規格 04 / 2.3） | `266789d9409456940e2f4d60db8ba2b441df228e` | PASS |
| Batch 2 | 以私有結構化話輪索引取代純文字 Regex 反向解析（規格 02 / 2.1） | `01982bb071d6f50a78243f6d4983319e62b492c2` | PASS（複驗通過） |
| Batch 3 | 抽離 `EngineConfiguration` 與拆解雙上帝物件（規格 03 / 2.2） | `cf6b8098a7830aca064739aef2d0e18e7e01892f` | PASS |
| Batch 4 | 收斂持久化層級與退役雙軌歷史包袱（規格 05 / 2.4） | `a19204b6934f5348b0846d44bdfa97d155830c55` | PASS（複驗通過） |

---

## 二、專案規模與關鍵檔案行數實測對照

### 2.1 五大目錄前後對照（同口徑：`.swift`、`.py`、`.sh`、`.zsh`）

> 統計口徑完全對齊 `code-review-2026-12-16.md`；以下皆為實測檔案與行數。

| 目錄 | 基準檔案數 | 基準行數 | 最終檔案數 | 最終行數 | 淨變化（檔／行） |
| --- | ---: | ---: | ---: | ---: | ---: |
| `Sources/RecordToTextApp` | 49 | 21,729 | 53 | 20,499 | +4 檔 ／ -1,230 行 |
| `Sources/RecordToTextCore` | 84 | 29,793 | 90 | 32,635 | +6 檔 ／ +2,842 行 |
| `Tests` | 103 | 38,321 | 103 | 39,766 | ±0 檔 ／ +1,445 行 |
| `Tools` | 3 | 2,775 | 2 | 591 | -1 檔 ／ -2,184 行 |
| `scripts` | 18 | 2,029 | 18 | 2,047 | ±0 檔 ／ +18 行 |
| **五大目錄合計** | **257** | **94,647** | **266** | **95,538** | **+9 檔 ／ +891 行** |
| 附：`Package.swift` | 1 | 74 | 1 | 64 | ±0 檔 ／ -10 行 |
| **含 `Package.swift` 總計** | **258** | **94,721** | **267** | **95,602** | **+9 檔 ／ +881 行** |

> **行數變化說明（已確認事實）**：專案實質刪除的舊碼與重複實作超過 4,200 行（Gemini 後端淨減 1,149 行、`qwen_asr_transformers_runner.py` 刪除 562 行、`Tools/SelfTest/main.swift` 刪除 2,184 行、`qwen_asr_mlx_runner.py` 刪除 V1 分支淨減 334 行，另有舊 Regex 解析與四檔持久化邏輯移除）；總行數略增 +891 行主要來自三項規格書要求的新增與展開：（1）Batch 1 將 6.3 Astra 多檔單行壓縮語法恢復為標準多行可讀排版；（2）Batch 2 新增私有結構化索引 `AstraTurnIndex.swift`（521 行）與分段結構化落盤；（3）`Tests/` 承接了 `Tools/SelfTest` 的 18 項獨有斷言、2 組子程序崩潰矩陣與各批新增回歸測試（+1,445 行，XCTest 自 866 擴增至 898 項）。

### 2.2 關鍵檔案與所有新拆分檔案行數（硬門檻核對）

| 類別／檔案 | 重構前行數 | 最終實測行數 | 規格硬門檻 | 判定 |
| --- | ---: | ---: | --- | --- |
| `Sources/RecordToTextApp/AppViewModel.swift` | 5,141 | **868** | `< 900` | ✅ PASS |
| `Sources/RecordToTextCore/TranscriptionEngine.swift` | 4,319 | **680** | `< 700` | ✅ PASS |
| `Sources/RecordToTextCore/GeminiCoreClient.swift`（新） | — | **412** | 三檔合計 `< 1,650` | ✅ PASS |
| `Sources/RecordToTextCore/GoogleAIStudioBackend.swift` | 1,212 | **507** | 三檔合計 `< 1,650` | ✅ PASS |
| `Sources/RecordToTextCore/VertexAIGeminiBackend.swift` | 1,437 | **581** | 三檔合計 `< 1,650` | ✅ PASS |
| **Gemini 後端三檔合計** | **2,649** | **1,500** | **`< 1,650`** | ✅ PASS（淨減 1,149 行） |
| `Sources/RecordToTextCore/AstraTurnIndex.swift`（新） | — | **521** | `< 600` | ✅ PASS |
| `Sources/RecordToTextCore/EngineConfiguration.swift`（新） | — | **279** | `< 600` | ✅ PASS |
| `Sources/RecordToTextCore/LocalQwenPipeline.swift`（新） | — | **458** | `< 600` | ✅ PASS |
| `Sources/RecordToTextCore/CloudSegmentCoordinator.swift`（新） | — | **594** | `< 600` | ✅ PASS |
| `Sources/RecordToTextCore/VertexFailoverCoordinator.swift`（新） | — | **523** | `< 600` | ✅ PASS |
| `Sources/RecordToTextApp/QueueSchedulerController.swift`（新） | — | **587** | `< 600` | ✅ PASS |
| `Sources/RecordToTextApp/CredentialProbeController.swift`（新） | — | **427** | `< 600` | ✅ PASS |
| `Sources/RecordToTextApp/OpenAIBatchController.swift`（新） | — | **368** | `< 600` | ✅ PASS |
| `Sources/RecordToTextApp/RecoveryCleanupController.swift`（新） | — | **563** | `< 600` | ✅ PASS |
| `Sources/RecordToTextApp/LocalModelController.swift`（新） | — | **521** | `< 600` | ✅ PASS |
| `Sources/RecordToTextCore/JobPersistenceCoordinator.swift` | — | **420** | 單函式 `< 100` | ✅ PASS |
| `Sources/RecordToTextCore/UpgradeGuard.swift` | — | **283** | 單函式 `< 100` | ✅ PASS |
| `Sources/RecordToTextCore/CleanupIntent.swift` | — | **444** | 單函式 `< 100` | ✅ PASS |
| `Sources/RecordToTextCore/LocalChunkCheckpoint.swift` | — | **189** | 單函式 `< 100` | ✅ PASS |
| `Sources/RecordToTextApp/Resources/qwen_asr_mlx_runner.py` | 1,455 | **1,121** | 重構函式 `< 100` | ✅ PASS（`transcribe` 67 行） |
| `Sources/` 動態 `try!`／`as!` 掃描 | 多處 | **0** | **0** | ✅ PASS |

---

## 三、已徹底刪除的舊碼與包袱清單

### 3.1 已刪除檔案（4 檔）
1. `Sources/RecordToTextApp/Resources/qwen_asr_transformers_runner.py`（562 行；已同步移出 `Package.swift`、`scripts/verify-release.sh` 與 Release App bundle）
2. `Tools/SelfTest/main.swift`（2,184 行，整個 `Tools/SelfTest/` 目錄；已自 `Package.swift`、`scripts/run-checks.sh` 移除 `RecordToTextSelfTest`／`record-to-text-self-test`）
3. `runtime/intel/README.md`
4. `runtime/intel/requirements.lock.txt`（整個 `runtime/intel/` 目錄）

### 3.2 已刪除的重複實作、型別、欄位與函式
- **Batch 1**：
  - 移除 `GoogleAIStudioBackend.swift` 與 `VertexAIGeminiBackend.swift` 內重複的請求組裝、SSE／Unary 回應解析、POSIX 40 暫存檔重試、退避決策與摘要清理，統一收斂至 `GeminiCoreClient.swift`。
  - 移除 `OpenAIService.swift` 每次請求新建臨時 `URLSession` 與 `OpenAIService`／`AstraResponseStream` 中的 `for try await byte` 逐 byte 迴圈（0 殘留）。
  - 移除 `OpenAIClient.respond` 原音 `Data` + Base64 `String` + `JSONSerialization` 三重記憶體峰值組裝。
  - 移除 `OpenAIAudio.validated` 編碼成功後多跑一趟 `ffmpeg -f null -` 的重複全解碼子程序；`prepareClip` 在原音 `attributeSignature` 一致時免除重複全檔 SHA-256。
  - 清除 `Sources/` 全目錄所有 `try!`／`as!`（0 命中）；移除 `TranscriptReader.updateNSView` 每次重繪重編兩個 `NSRegularExpression`（改為頂層 `static let`）。
- **Batch 2**：
  - 徹底刪除 `AstraReadingEdition.swift` 的 `prefix` Regex 與 `parse(_:segments:)` 反向解析狀態機。
  - 徹底刪除 `ReadingDocument.swift` 的 `turnStarts` Regex 與 `estimatedTurnStart(at:)`（含 `ReaderSession.swift` 呼叫點）。
  - 徹底刪除 `TranscriptTimestampReview`（`TranscriptTimestampValidator.swift`）上的 `astraIntervals` 與 `astraCandidates`（僅留 `discardedCandidateCount: Int?`）。
  - 移除 `AstraReferences.swift` 從渲染後 TXT 切割 `約 `／`片段 ` 前綴的文字反拆邏輯。
- **Batch 3**：
  - 移除 `AppSettings` 與 `JobSnapshot` 之間 5 處手動逐欄抄寫，收斂至 `EngineConfiguration`。
  - 自 `AppViewModel.swift` 拆離佇列排程、憑證探測、OpenAI 批次與複聽、復原與清理、本機模型環境等 5 大責任區塊。
  - 自 `TranscriptionEngine.swift` 拆離本機 Qwen 管線、雲端分段協調（原 811 行 `runCloudPipeline`）與 Vertex 備援路由（原 L1502–2230）。
- **Batch 4**：
  - `JobPersistenceStore`：刪除 `previousURL`（`job-journal.previous.json`）、`ledgerURL`、`recentURL`、`materialize(_:)` 日常四檔連寫；日常僅原子寫入單一權威 `job-journal.json`（`0600`），保留一次性舊雙檔合併升遷與 `OutputPublicationStore` 發布收據（`persistence_fixture jobs=1000` 落盤耗時由 ~158ms 降至 ~75–83ms）。
  - `UpgradeGuard`：刪除 `enum Backup`（`Before-Reader-v1`、`Before-Astra-v2`）與 `prepare(_:backupFor:)` 多世代全樹複製，改為單一按需 `Schema-Backup/`（不刪除使用者既有舊備份）。
  - `CleanupDirectory`：刪除遞迴 10 層讀取所有檔案全文計算 `FileIntegrity.sha256(of:)` 的重型 I/O，改以 `Darwin.lstat` 計算目錄與單層 `segments/` 輕量屬性指紋（讀檔 0 bytes）。
  - Intel 失效分支：刪除 `ASRModelDescriptor.intelDefault`、`AppSettings` `x86_64` 預設模型與 `RuntimeEnvironment`／`LocalModelController` x86_64 transformers 分支（保留 Universal App 與 `ffmpeg` 工具鏈）。
  - Qwen V1 推論／續跑：刪除 `qwen_asr_mlx_runner.py` 的 `chunk_checkpoint_path`、`chunk_checkpoint_fingerprint`、`render_timed_transcript`、`write_chunk_checkpoint`、`load_chunk_checkpoint` 與 V1 推論／續跑迴圈；刪除 Swift 端 `ASRRequest.chunkCheckpointDirectory`、`LocalQwenPipeline.RunContext.localChunkCheckpointDirectory`、`LocalChunkCheckpoint.createSecureDirectory`、`LocalChunkCheckpoint.containsUsableCheckpoint` 與 `LocalSourceVerification.prepareLocalCheckpointV2` 的 V1 降級回傳（保留 `LocalChunkCheckpoint` 唯讀 `recoveredParts`／`containsUsableV1Checkpoint` 供 R19 取回文字，並於 R08 拒絕 V1 續跑）。

---

## 四、測試與建置實測結果

### 4.1 完整離線沙盒回歸驗證（`./scripts/test-isolated.sh`，四批完成後實測）
- **整體結果**：`exit 0`（`✅ 全部驗證通過！`，耗時 5m42s；內建 `sandbox-exec` 硬性封鎖外網、真實 `HOME`、Keychain 與 `gcloud`）
- **靜態與衛生檢查**：
  - `./scripts/check-version.sh`：`Version contract OK: 0.2.2 (37)`（exit 0）
  - `./scripts/repo-hygiene.sh`：`Repository hygiene OK: 6596392 tracked bytes`（exit 0）
  - `git --no-pager diff --check`：exit 0（零空白錯誤）
- **Python 自動化測試（4 檔全通過）**：
  - `Tests/dmg_checksum_test.py`：**6 / 6 情境通過**（R26 intact／modified／missing × 2）
  - `Tests/qwen_asr_chunking_test.py`：**45 tests OK**
  - `Tests/qwen_asr_local_checkpoint_test.py`：**86 tests OK**
  - `Tests/qwen_asr_mlx_runner_test.py`：**13 tests OK**（含強制拒絕缺少 `checkpointV2`）
- **`RecordToTextPipelineSelfTest`（10 / 10 情境 PASS）**：
  1. `default`（ffprobe → ffmpeg → mock ASR → OpenCC → atomic TXT）
  2. `failure`（mock ASR failure → transcribing-stage recovery → temp cleanup）
  3. `slow`（slow mock ASR → cancellation → temp cleanup）
  4. `segmented`（coordinator split → ordered ASR merge → tail phrase）
  5. `sliced`（source time slice → first half transcript with ordered output name）
  6. `segmented-failure`（final segment failure → recovery draft, no partial final TXT）
  7. `segmented-middle-failure`（middle segment failure → recovery draft, no partial final TXT）
  8. `segmented-blank`（blank final segment → recovery draft, no partial final TXT）
  9. `segmented-token-limit`（irreducible 30-second token limit → explicit gap, continued output）
  10. `segmented-no-completed`（final segment without completed → recovery draft, no partial final TXT）
- **XCTest（`RecordToTextCoreTests`）**：
  - **總計執行**：**898 tests**
  - **通過**：**895 passed**
  - **略過**：**3 skipped**（皆為既有 opt-in 測試：`LocalLiveModelSmokeTests`、`MainWindowPolishTests.testWriteVisualSnapshots`、`WorkspacePerformanceTests.testMeasureWorkspacePresentation`）
  - **失敗**：**0 failures**
  - 備註：全程以無前景搶焦點離線模式跑完（UI 測試視窗配置於螢幕外透明背向），並含 `AstraReviewTests` 原音覆聽零重複雜湊／竄改 1 byte 零 POST 驗證、`AstraTurnIndex` 結構化索引驗證、以及自 `Tools/SelfTest` 移植的 2 組子程序崩潰矩陣與 18 項獨有斷言。

### 4.2 隔離 Release `.app` 建置、簽章與資源完整性驗證
- **建置指令**：`CONFIGURATION=release ADHOC_SIGN=1 UNIVERSAL=0 ./scripts/build-app.sh`（僅輸出至施工目錄 `dist/record-to-text.app`，未碰觸 `/Applications`）
- **建置結果**：成功建置 `dist/record-to-text.app`（版本 `0.2.2 (37)`，APFS 壓實後 `68,012 KiB` / `66M`）
- **簽章驗證**：`codesign --verify --strict --deep --verbose=2 dist/record-to-text.app` → **exit 0**：
  - `dist/record-to-text.app: valid on disk`
  - `dist/record-to-text.app: satisfies its Designated Requirement`
  - 內嵌 `Contents/Helpers/ffmpeg` 與 `Contents/Helpers/ffprobe` 皆通過 `--validated`
- **資源完整性驗證**：
  - `find dist/record-to-text.app -name 'qwen_asr_transformers_runner.py'`：**0 筆**（已確認不存在；備註：首次增量 Release 建置曾發現 `.build` 舊快取殘留該檔，已清除舊 `.build/*/release/*RecordToTextApp*.bundle` 後重建驗證歸零）
  - 資源束僅含 3 個授權 Python 檔：`qwen_asr_mlx_runner.py`、`qwen_asr_chunking.py`、`qwen_asr_local_checkpoint.py`
- **日用 App 隔離核驗（唯讀雜湊比對）**：
  - `/Applications/record-to-text.app/Contents/MacOS/record-to-text` SHA-256 仍為 `a46c08b6822dabfb8990ebb75b6369df723df542c783123375eab5f03ff3f7fe`，**分毫未動**。

### 4.3 五條產品紅線核驗結果
1. **付費請求「結果未知（Result Unknown）」不自動重送**：✅ 維持通過（`AppNetworkRecoveryTests`、`DevelopmentAcceptanceTests`、`CloudReliabilityTests` 全過）。
2. **分段落盤與正式稿完整性門檻**：✅ 維持通過（`PipelineSelfTest` 10/10、`OutputPublicationTests` 六階段崩潰矩陣、`LocalV2IntegrationTests` 全過）。
3. **台灣繁體字形保護與提示回吐攔截**：✅ 維持通過（`OpenCCOrthographyGuard` R13 與 `OutputContractValidator` R10／R12 全過）。
4. **佇列授權與跨服務同意邊界**：✅ 維持通過（R01 單筆重送隔離、R14 連線測試與實作身分一致、R15 跨服務同意邊界，並額外修補 `QueueSchedulerController` 暫停續跑競態）。
5. **金鑰隔離與診斷白名單去識別化**：✅ 維持通過（Keychain 保護、舊明文 `job-ledger.json` 遷移失敗不動／成功落盤後刪除、`JobDebugClipboard` 去識別化全過）。

### 4.4 未驗限制（留待使用者實機自測）
- **真實付費雲端 API 實測**：Google AI Studio、Vertex AI（含真實 `gcloud`／GCS 上傳）與 OpenAI Audio／Astra 實線請求未呼叫（依離線隔離鐵律以假傳輸與合成音訊驗證）。
- **本機大型 MLX 模型實機推論**：`LocalLiveModelSmokeTests` 未下載實機權重執行（opt-in 略過）。
- **前景互動與輔助使用實機驗收**：VoiceOver 實機朗讀、Finder 多檔拖放、實體鍵盤焦點流轉、系統高對比／降低動態效果等實機體驗留待使用者自行測試（可直接使用施工目錄的 `dist/record-to-text.app` 試跑，確認滿意後再自行決定是否取代 `/Applications/record-to-text.app`）。

---

## 五、回退方式（隨時切回 `0.2.2 (37)` 凍結基準）

目前所有重構皆隔離在施工目錄的 `refactor/architecture-slim-v1` 分支，未推送遠端，且 `/Applications/record-to-text.app` 與基準 Tag `archive/0.2.2-build37` 均完整保留：

1. **僅切回原基準程式碼檢視或重新建置**：
   ```sh
   cd "/Users/mike/Projects/AI工作區域/record-to-text-optimization-v11"
   git checkout archive/0.2.2-build37
   # 或切回凍結分支：
   git checkout codex/optimization-v11-r01-r19
   ```
2. **若要整條丟棄本次重構分支**（保留 `archive/0.2.2-build37` 基準不變）：
   ```sh
   cd "/Users/mike/Projects/AI工作區域/record-to-text-optimization-v11"
   git checkout codex/optimization-v11-r01-r19
   git branch -D refactor/architecture-slim-v1
   ```
3. **日用 App 無須回退**：`/Applications/record-to-text.app`（`0.2.2 (37)`）與 `~/Library/Application Support/record-to-text/` 全程未遭修改。
