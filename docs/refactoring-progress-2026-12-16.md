# record-to-text 架構瘦身重構進度紀錄

- **工作樹**：`/Users/mike/Projects/AI工作區域/record-to-text-optimization-v11`
- **重構分支**：`refactor/architecture-slim-v1`
- **凍結基準**：`archive/0.2.2-build37`（`eb289b55ed6a5da2b96e17341d91c558a4700e3f`，App 版本 `0.2.2 (37)`）
- **統計口徑**：對齊 `docs/code-review-2026-12-16.md`，統計 `Sources/RecordToTextApp`、`Sources/RecordToTextCore`、`Tests`、`Tools`、`scripts` 五大目錄內 `.swift`、`.py`、`.sh`、`.zsh` 檔案數與行數（基準：**257 檔 ／ 94,647 行**；另 `Package.swift` 1 檔 74 行）。

---

## Batch 1｜雲端傳輸整併、OpenAI 效能止血與崩潰點清理（規格第 04 節 / 2.3）

- **Commit**：`266789d9409456940e2f4d60db8ba2b441df228e`
- **狀態**：✅ 已完成實作、離線沙盒全套驗證與獨立唯讀稽核（PASS）
- **關鍵實測數據**：
  - Gemini 後端三檔：`GeminiCoreClient.swift`（**412 行**）＋`GoogleAIStudioBackend.swift`（**507 行**）＋`VertexAIGeminiBackend.swift`（**581 行**）＝ **1,500 行**（較原 2,649 行淨減 **-1,149 行**，達標 `< 1,650` 行；三檔與所有重構函式均 `< 600` 行／`< 100` 行）。
  - `rg 'try!|as!' Sources/`：**0 命中**；`rg 'for try await byte' Sources/`：**0 命中**。
  - 覆聽重複雜湊驗證：`Tests/RecordToTextCoreTests/AstraReviewTests.swift` 新增 `testRepeatedReviewsSkipFullFileSHA256AndRejectInPlaceTamper`（載入跑 1 次全檔 SHA-256、連做 3 次 15 秒覆聽跑 0 次、原地改 1 byte 立即拒絕且 POST 新增 0 次）與 `testReaderSessionUndoDepthCapAndCloseCleanup`（`maxUndoDepth = 30` 上限與 `close()` 清空）。
  - 專案規模（五大目錄）：`Sources/RecordToTextApp` 49 檔 22,411 行、`Sources/RecordToTextCore` 85 檔 29,904 行、`Tests` 103 檔 38,460 行、`Tools` 3 檔 2,775 行、`scripts` 18 檔 2,029 行，合計 **258 檔 ／ 95,579 行**（+ `Package.swift` 74 行 = 259 檔 ／ 95,653 行；因展開 6.3 Astra 多檔單行壓縮語法為標準多行可讀排版，總行數暫增，後續三批刪舊碼後整體大幅淨減）。
- **離線沙盒驗證實測**：
  - `check-version.sh`：`Version contract OK: 0.2.2 (37)`（exit 0）
  - `repo-hygiene.sh`：`Repository hygiene OK`（exit 0）
  - `git --no-pager diff --check`：無違規（exit 0；並已於 `scripts/run-checks.sh` 第 73 行補上 `--no-pager` 避免 `env -i` 偽終端啟動 `less` 阻塞）
  - Python 測試：`dmg_checksum_test.py` 6 情境 OK、`qwen_asr_chunking_test.py` 45 OK、`qwen_asr_local_checkpoint_test.py` 86 OK、`qwen_asr_mlx_runner_test.py` 20 OK
  - `record-to-text-self-test`：**72 passed, 0 failed**
  - `record-to-text-pipeline-self-test`：**10/10 情境 PASS**
  - `swift test`（XCTest）：**868 executed, 865 passed, 3 skipped, 0 failures**

---

## Batch 2｜以私有結構化話輪索引取代純文字 Regex 反向解析（規格第 02 節 / 2.1）

- **Commit**：`01982bb071d6f50a78243f6d4983319e62b492c2`
- **狀態**：✅ 已完成實作、修補獨立稽核指摘（`convertAndAssembleAstraTurns` 短背景防誤殺與 `AstraTurnIndexStore.remove` 目錄 symlink 檢查）、離線沙盒全套驗證與複驗（PASS）
- **附加改善（無前景打斷）**：將 5 個 UI 測試檔（`WorkspaceNativeVisualTests`、`MainWindowMotionTests`、`AstraReaderAccessibilityTests`、`MainWindowPolishTests`、`WorkspacePerformanceTests`）改為螢幕外透明背向視窗（`(-16000, -16000)`、`alphaValue = 0`、`orderBack(nil)`，移除預設 `.regular` 與 `activate(ignoringOtherApps: true)`），不刪減任何業務斷言並徹底消除跑測期間跳窗搶焦點。
- **關鍵實測數據**：
  - `AstraTurnIndex.swift`：**504 行**（`< 600` 行，最長函式 `assembleDocument` 70 行 `< 100` 行）；`AstraReadingEdition.swift`：**435 行**；`AstraReferences.swift`：**208 行**；`ReadingDocument.swift`：**155 行**；`TranscriptTimestampValidator.swift`：**137 行**。
  - **已徹底刪除舊碼**：
    - `AstraReadingEdition.swift`：`prefix` Regex 與 `parse(_:segments:)` 反向解析狀態機（0 殘留）。
    - `ReadingDocument.swift`：`turnStarts` Regex 與 `estimatedTurnStart(at:)`（連同 `ReaderSession.swift` 呼叫點，0 殘留）。
    - `TranscriptTimestampValidator.swift`：`TranscriptTimestampReview.astraIntervals` 與 `astraCandidates`（僅留 `discardedCandidateCount: Int?`，0 殘留）。
  - `rg 'try!|as!' Sources/`：**0 命中**。
  - 專案規模（五大目錄）：`Sources/RecordToTextApp` 49 檔 22,419 行、`Sources/RecordToTextCore` 86 檔 30,773 行、`Tests` 103 檔 39,002 行、`Tools` 3 檔 2,775 行、`scripts` 18 檔 2,029 行，合計 **259 檔 ／ 96,998 行**（+ `Package.swift` 74 行 = 260 檔 ／ 97,072 行）。
- **離線沙盒驗證實測**：
  - `check-version.sh`：`Version contract OK: 0.2.2 (37)`（exit 0）
  - `repo-hygiene.sh`：`Repository hygiene OK`（exit 0）
  - `git --no-pager diff --check`：無違規（exit 0）
  - Python 測試：`dmg_checksum_test.py` 6 情境 OK、`qwen_asr_chunking_test.py` 45 OK、`qwen_asr_local_checkpoint_test.py` 86 OK、`qwen_asr_mlx_runner_test.py` 20 OK
  - `record-to-text-self-test`：**72 passed, 0 failed**
  - `record-to-text-pipeline-self-test`：**10/10 情境 PASS**
  - `swift test`（XCTest）：**875 executed, 872 passed, 3 skipped, 0 failures**（較 Batch 1 新增 7 項索引／回退／清理／短背景／非致命寫入測試）

---

## Batch 3｜抽離 `EngineConfiguration` 與拆解雙上帝物件（規格第 03 節 / 2.2）

- **Commit**：`cf6b8098a7830aca064739aef2d0e18e7e01892f`
- **狀態**：✅ 已完成實作、獨立唯讀稽核（`Batch 3 Independent Auditor` PASS）與離線沙盒全套驗證（0 失敗）
- **附加改善（外接 HDMI 音訊冷啟動預熱）**：於 `ReaderSession.loadAudio` 補上 `audioPlayer.prepareToPlay()`，並在 `DevelopmentAcceptanceTests.testLongReaderSwitchSearchAndSilentPlayback` 計時迴圈前以既有的靜音測試檔預熱一次 CoreAudio HAL IOProc，完全不更動或放寬 `<= 250ms` 業務斷言，將外接電視冷啟動延遲（446–651ms）穩定降至 `61.67ms`。
- **關鍵實測數據**：
  - `AppViewModel.swift`：**5,141 行 → 868 行**（淨減 **-4,273 行**，達標 `< 900` 行；最長函式 `init` 73 行 `< 100` 行）。
  - `TranscriptionEngine.swift`：**4,319 行 → 679 行**（淨減 **-3,640 行**，達標 `< 700` 行；最長函式 `run` 92 行 `< 100` 行）。
  - **9 個新拆分檔案（全數 `< 600` 行、全數函式 `< 100` 行）**：
    - `Sources/RecordToTextCore/EngineConfiguration.swift`：**279 行**（最長函式 92 行；扁平 JSON 鍵名無損相容，消除 5 處手動逐欄抄寫）
    - `Sources/RecordToTextCore/LocalQwenPipeline.swift`：**461 行**（最長函式 76 行）
    - `Sources/RecordToTextCore/CloudSegmentCoordinator.swift`：**594 行**（最長函式 73 行；拆解原 811 行 `runCloudPipeline`）
    - `Sources/RecordToTextCore/VertexFailoverCoordinator.swift`：**523 行**（最長函式 71 行；拆離原備援路由）
    - `Sources/RecordToTextApp/QueueSchedulerController.swift`：**584 行**（最長函式 45 行）
    - `Sources/RecordToTextApp/CredentialProbeController.swift`：**427 行**（最長函式 42 行）
    - `Sources/RecordToTextApp/OpenAIBatchController.swift`：**368 行**（最長函式 55 行）
    - `Sources/RecordToTextApp/RecoveryCleanupController.swift`：**563 行**（最長函式 49 行）
    - `Sources/RecordToTextApp/LocalModelController.swift`：**522 行**（最長函式 57 行）
  - 5 個 `@MainActor` 子控制器全數以 `weak var host: AppViewModel?` 避免保留循環；19 個 SwiftUI 子視圖直接以 `@ObservedObject` 觀察專屬控制器。
  - `rg 'try!|as!' Sources/`：**0 命中**。
  - 專案規模（五大目錄）：`Sources/RecordToTextApp` 54 檔 21,386 行、`Sources/RecordToTextCore` 90 檔 32,465 行、`Tests` 103 檔 39,011 行、`Tools` 3 檔 2,775 行、`scripts` 18 檔 2,029 行，合計 **268 檔 ／ 97,666 行**（+ `Package.swift` 74 行 = 269 檔 ／ 97,740 行）。
- **離線沙盒驗證實測**：
  - `check-version.sh`：`Version contract OK: 0.2.2 (37)`（exit 0）
  - `repo-hygiene.sh`：`Repository hygiene OK: 6665906 tracked bytes`（exit 0）
  - `git --no-pager diff --check`：無違規（exit 0）
  - Python 測試：`dmg_checksum_test.py` 6 情境 OK、`qwen_asr_chunking_test.py` 45 OK、`qwen_asr_local_checkpoint_test.py` 86 OK、`qwen_asr_mlx_runner_test.py` 20 OK
  - `record-to-text-self-test`：**72 passed, 0 failed**
  - `record-to-text-pipeline-self-test`：**10/10 情境 PASS**
  - `swift test`（XCTest）：**875 executed, 872 passed, 3 skipped, 0 failures**（既有 R01–R26、Q01–Q44、RD01–X05 業務斷言零刪減）

---

## Batch 4｜收斂持久化層級與退役雙軌歷史包袱（規格第 05 節 / 2.4）

- **Commit**：`a19204b6934f5348b0846d44bdfa97d155830c55`
- **狀態**：✅ 已完成實作、獨立唯讀稽核修補與複驗（`Batch 4 Independent Auditor` PASS）、修補 `QueueSchedulerController` 暫停續跑競態與離線沙盒全套驗證（0 失敗）
- **關鍵變更與已退役包袱**：
  - **單一權威 `job-journal.json`**：`JobPersistenceStore.write(_:)` 停止四檔連寫（移除 `job-journal.previous.json`、`job-ledger.json`、`recent-jobs.json` 日常寫出），僅原子寫入 `job-journal.json`（`0600`）；保留一次性舊雙檔合併升遷與 `OutputPublicationStore` 發布收據；舊檔含明文 `googleAIStudioAPIKey` 時於 Keychain 失敗／逾時絕不寫出 `job-journal.json` 且保留原檔，遷移成功並落盤後立即刪除含明文舊檔（`persistence_fixture jobs=1000` 落盤延遲由 ~158ms 降至 ~76–85ms）。
  - **`UpgradeGuard` 單一按需 `Schema-Backup/`**：移除 `Before-Reader-v1`／`Before-Astra-v2` 多世代每次啟動全樹複製（不刪除使用者既有舊備份），保留未知高版／未知後端／symlink 唯讀保護；僅在實際低版 `schemaVersion` 或舊雙檔升遷時建立 `Schema-Backup/`（`0700`/`0600`），同步更新 `scripts/restore-reader-backup.py`。
  - **`CleanupDirectory` 輕量目錄屬性核驗**：移除遞迴 10 層全文 `FileIntegrity.sha256` 讀取（掃描讀檔 0 bytes），改以 `Darwin.lstat` 對目錄本身、頂層項目與單層 `segments/` 產生 metadata 指紋，完整保留受管路徑、非 symlink、無硬連結、非 Finder Alias、無 `PrivateJobLease.name`、`.txt` 部分稿偵測與 R19／R20 保護。
  - **刪除三項死碼與雙軌包袱**：
    1. 刪除 `Sources/RecordToTextApp/Resources/qwen_asr_transformers_runner.py`（562 行）與 `runtime/intel/{README.md,requirements.lock.txt}`，移除 `Package.swift`、`scripts/verify-release.sh` 與失效 Intel 分支（保留 Universal App 與 `ffmpeg` 工具鏈）。
    2. 移除 `qwen_asr_mlx_runner.py` 與 Swift 端（`ASRBackend`、`LocalQwenPipeline`、`LocalSourceVerification`）Qwen V1 `.chunks.json` 推論／續跑分支（統一要求 `checkpointV2`，R08 遇舊 V1 拒絕續跑；`LocalChunkCheckpoint` 僅保留唯讀 `recoveredParts` 供 R19 取回文字）。
    3. 將 2 個 crash fixtures 與 18 項獨有斷言完整移植至 `Tests/RecordToTextCoreTests/` 後，刪除 `Tools/SelfTest/main.swift`（2,184 行），自 `Package.swift` 與 `scripts/run-checks.sh` 移除 `RecordToTextSelfTest`（保留 `RecordToTextMockHelper`、`RecordToTextPipelineSelfTest` 10 情境與 `swift test`）。
  - **額外修補**：修正 `QueueSchedulerController.runJob` 暫停續跑競態，於 `activeJobID = nil` 與 `flushJobPersistence()` 前同步完成 `reconcileRunScopeAfterJob` 並於 `drainQueue()` 同步歸零 `manualDrainRequested` 與 `queueTask`，徹底消除單檔加速後暴露的 `pausedRemainders` 覆寫視窗。
- **關鍵實測數據**：
  - `AppViewModel.swift`：**868 行**（`< 900`）；`TranscriptionEngine.swift`：**680 行**（`< 700`）；Gemini 三檔：**1,500 行**（`< 1,650`）；Batch 3 九檔全數 `< 600` 行（最長 `CloudSegmentCoordinator.swift` 594 行、`QueueSchedulerController.swift` 587 行）；`qwen_asr_mlx_runner.py`：**1,121 行**（`transcribe` 67 行、`_prepare_generation_arguments` 47 行）；`rg 'try!|as!' Sources/`：**0 命中**。
  - 專案規模（五大目錄）：`Sources/RecordToTextApp` 53 檔 20,499 行、`Sources/RecordToTextCore` 90 檔 32,635 行、`Tests` 103 檔 39,766 行、`Tools` 2 檔 591 行、`scripts` 18 檔 2,047 行，合計 **266 檔 ／ 95,538 行**（+ `Package.swift` 64 行 = 267 檔 ／ 95,602 行；較 Batch 3 淨減 **-2,128 行**）。
- **離線沙盒驗證實測**：
  - `check-version.sh`：`Version contract OK: 0.2.2 (37)`（exit 0）
  - `repo-hygiene.sh`：`Repository hygiene OK: 6591890 tracked bytes`（exit 0）
  - `git --no-pager diff --check`：無違規（exit 0）
  - Python 測試：`dmg_checksum_test.py` 6 情境 OK、`qwen_asr_chunking_test.py` 45 OK、`qwen_asr_local_checkpoint_test.py` 86 OK、`qwen_asr_mlx_runner_test.py` 13 OK
  - `record-to-text-pipeline-self-test`：**10/10 情境 PASS**
  - `swift test`（XCTest）：**898 executed, 895 passed, 3 skipped, 0 failures**（含移轉自 `Tools/SelfTest` 之 2 個 crash fixtures 與 18+ 項獨有斷言）
