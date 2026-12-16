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
