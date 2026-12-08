# record-to-text 核心可靠性、雲端備援與佇列狀態修改技術規格書（項目 01–15）

- **制定日期**：2026-12-08
- **基準版本**：`0.2.1`（`DEFAULT_BUILD_NUMBER=25`，commit `2256b42`）
- **目標版本**：`0.2.1`（`DEFAULT_BUILD_NUMBER=26`）
- **目標平台**：macOS 14.0+（Swift 5.10 / SwiftPM，零外部套件依賴）
- **前序參考規格**：[`OPTIMIZATION_SPEC_20261125.md`](archive/OPTIMIZATION_SPEC_20261125.md)（`OPT-01`～`OPT-11`）

---

## 1. 規格範疇與設計目標

### 1.1 涵蓋項目總覽（對應審查清單 1–15）

| 規格編號 | 優先度 | 模組領域 | 修改主題摘要 | 主要涉及檔案 |
| :---: | :---: | :--- | :--- | :--- |
| **項目 01** | 🔴 高 | 雲端備援／思考強度 | Vertex 429 切換 AI Studio 錯誤過濾白名單，以及跨模型備援對齊目標模型預設 `thinkingLevel` | `TranscriptionEngine.swift`、`Models.swift`、`JobSnapshotEngineSettings.swift` |
| **項目 02** | 🔴 高 | 雲端檢查點續跑 | 排除未完成 `.partial.txt` 截斷草稿誤判為「已有完成片段」，解鎖第 1 段失敗工作重試／續跑 | `CloudJobContinuation.swift` |
| **項目 03** | 🔴 高 | 雲端自適應切段 | `MAX_TOKENS` 對半切段補入中點搜尋視窗與最短靜音門檻，防止偏斜切點連爆 4 層上限 | `AudioSegmentation.swift` |
| **項目 04** | 🔴 高 | 本機 Qwen v2 斷點 | 統一 v1/v2 檢查點可用性判定（防止取消誤刪 v2 進度），並修正跨 Job 續跑 `identity` 比對範圍 | `LocalCheckpointValidator.swift`、`LocalChunkCheckpoint.swift`、`LocalCheckpointPlanner.swift`、`TranscriptionEngine.swift` |
| **項目 05** | 🔴 高 | 本機 Qwen 靜音防呆 | 修正單一「已驗證靜音」片段回吐 Prompt 即觸發全域 `prompt_echo_only` 誤殺整份有效逐字稿 | `qwen_asr_mlx_runner.py` |
| **項目 06** | 🔴 高 | 輸出契約／防回吐 | 詞庫回吐檢查移除講者冒號分隔並保護短詞庫首句自然對話，消除雙人訪談開頭誤判 `promptEcho` | `OutputContractValidator.swift`、`qwen_asr_chunking.py` |
| **項目 07** | 🔴 高 | 歷史紀錄保留政策 | 修正調降 `recentJobLimit` 時誤用 `.prefix(cap)` 導致「刪新留舊」永久遺失最新紀錄 | `AppViewModel.swift` |
| **項目 08** | 🔴 高 | 打包／交付驗證鏈 | 支援雙架構 `ffmpeg`/`ffprobe` 組裝 Universal `.app`、釘選執行檔 SHA-256、損壞下載自癒與 GPL 防護 | `fetch-bundled-ffmpeg.sh`、`build-app.sh`、`build-release.sh`、`verify-release.sh` |
| **項目 09** | 🟠 中 | 備援歸屬／費用可觀測 | 保留 Failover 原始 `requestedModelID`、`effectiveBackendType`、跨路由重試次數與 `MAX_TOKENS` 捨棄段 Token | `CloudTranscriptionModels.swift`、`Models.swift`、`GoogleAIStudioBackend.swift`、`VertexAIGeminiBackend.swift`、`JobModelDisplayHelper.swift`、`CloudJobDiagnostics.swift` |
| **項目 10** | 🟠 中 | Vertex 區域與摘要 | `transcribeDetailed` 前置區域預檢、備援模型不支援區域時自動切 `global`，以及全文摘要路由跟隨／重試／用量納管 | `VertexAIGeminiBackend.swift`、`GoogleAIStudioBackend.swift`、`TranscriptionEngine.swift` |
| **項目 11** | 🟠 中 | GCP 憑證併發／GCS | `uploadToGCS` HTTP 401 自動刷新、`GCloudAuthService` Single-Flight 併發去重，以及背景遠端清理獨立 Session | `GCloudAuthService.swift`、`VertexAIGeminiBackend.swift`、`GoogleAIStudioBackend.swift` |
| **項目 12** | 🟠 中 | 雲端手動續跑／重試 | `setSetting` 相等性守衛、分離「原設定重試」與「當前工具列設定續跑」、同步待啟動續跑子工作與跨專案冷卻解鎖 | `AppViewModel.swift`、`CloudJobContinuation.swift`、`JobRowView.swift`、`SettingsView.swift`、`ToolbarModelMenu.swift` |
| **項目 13** | 🟠 中 | 佇列／復原／休眠競態 | 暫停期間「開始轉文字」明確引導、復原目錄使用中禁刪、本機續跑防重入、雲端續跑完成清理父目錄、切半保留休眠與最新快照 | `AppViewModel.swift`、`QueueActionBar.swift`、`JobRowView.swift`、`QueueCompletionSleepCoordinator.swift`、`StartupInventory.swift` |
| **項目 14** | 🟠 中 | 隱私遮罩／設定防毀 | `JobDebugClipboard.dump(_ job:)` 與復原複製遮罩本機私密路徑／檔名；`settings.json` 損毀隔離備份與啟動寫盤收斂 | `JobDebugPanel.swift`、`RecoveryScanView.swift`、`AppViewModel.swift` |
| **項目 15** | 🟠 中 | 設定頁／長駐資源／信任鏈 | 「測試連線」取消重置、API Key 草稿防丟失、本機 Helper 取消即回收與每段釋放 Metal 快取、補齊受管理 Runtime 驗證 | `SettingsView.swift`、`ASRBackend.swift`、`qwen_asr_mlx_runner.py`、`AppViewModel.swift` |

### 1.2 核心設計不變量（Invariants）
1. **隱私與資安零退讓**：任何寫入剪貼簿診斷、持久化日誌或雲端清理訊息之字串，不得外洩使用者本機家目錄、客戶資料夾階層、私密音檔名、API Key、OAuth Token 或 GCS Bucket／物件路徑；非 Developer Mode 下絕不執行未通過簽章驗證的 `Application Support` 可寫目錄二進位檔。
2. **已付費／已推論成果最大化保留**：無論雲端分段或本機 Qwen v2 leaf，凡已通過驗證完成的進度，於使用者按取消、遭遇 `MAX_TOKENS` 截斷或跨次重啟續跑時皆不得被誤刪或誤判作廢。
3. **UI 顯示與實際執行契約一致**：工作列膠囊、佇列底部動作列、右鍵「用原工作設定重試」與完成後模型／後端徽章，必須 100% 如實反映實際送出的後端、模型、思考強度與計費歸屬。
4. **完全向下相容**：不破壞既有 `settings.json`（`schemaVersion = 2`）、`glossaries.json`、`job-journal.json`、`job-ledger.json`、`recent-jobs.json`、雲端 `segment-manifest.json`（v3）與本機 `rec2t-local-asr-v2` 檢查點格式，並通過既有全部 XCTest、Python 測試與 SelfTest。

### 1.3 非目標（Non-goals）
- 不變更單段最大音訊時長（20 分鐘／1,200 秒）、單段根預算（900s / 1,800s）或標準傳輸重試上限（每模型最多 4 次）。
- 不重構 `AppViewModel` 與 `TranscriptionEngine` 為多 Actor 架構，亦不引入任何第三方 SwiftPM 相依套件。
- 不涵蓋低優先度清單（第 16–18 項，如 Intel Experimental `transformers_runner` token 上限與 OpenCC 額外科系字表，可另案獨立排程）。

---

## 2. 詳細實作技術規格（項目 01–15）

### 2.1 項目 01：Vertex 429 雙層 Failover 錯誤過濾與跨模型 `thinkingLevel` 預設對齊

#### A. 問題根因與現況證據
1. `Sources/RecordToTextCore/TranscriptionEngine.swift:1689-1715`（初次切 Tier-1 `Google AI Studio`）與 `1724-1739`（後續分段沿用 sticky `.googleAIStudio`）的外層 `catch` 僅放行 `CancellationError`。當 AI Studio 因輸出達上限拋出 `CloudOutputTruncatedError`（`MAX_TOKENS`）、根期限耗盡拋出 `CloudSegmentDeadlineExceeded`、本機斷網拋出 `CloudNetworkRecoveryExhausted` 或遭遇明確內容安全攔截時，皆被誤當成 AI Studio 服務故障吞掉，強制改送 Tier-2 `backupVertex`（`gemini-4-carbon`，上限僅 32K），不僅破壞 `runCloudPipeline:2440` 的靜音感知對半切段，還會透過 `beginRouteFailover()` 洗掉 `.paused` / `.rootDeadline` 恢復狀態。
2. `TranscriptionEngine.swift:1625-1628` 在降級至備援模型（如由 `gemini-4-neon` 預設 `.high` 或 `gemini-4-hydrogen` 預設 `.xhigh` 降級至 `gemini-4-carbon`）時，呼叫 `GeminiGenerationConfig.resolvedThinkingLevel(job.snapshot.geminiThinkingLevel, modelID: modelID)`；該函式僅將 `.xhigh` 夾為 `.high`，導致 `maxOutputTokens = 32_768` 的 `gemini-4-carbon` 被迫以 `.high` 執行 20 分鐘音訊，極易思考爆滿 32K 截斷重跑。

#### B. 實作規格
1. **新增 AI Studio → Backup Vertex 錯誤路由判定函式**（`Sources/RecordToTextCore/TranscriptionEngine.swift`）：
   ```swift
   static func shouldFailoverFromAIStudioToBackupVertex(_ error: Error) -> Bool
   ```
   - **回傳 `false`（必須立即原樣 `throw error` 交還 `runCloudPipeline` 處置）**：
     - `error is CancellationError || Task.isCancelled`
     - `error is CloudOutputTruncatedError`（交還 `runCloudPipeline` 執行對半切段，且**維持** `failoverState.route = .googleAIStudio(modelID: activeModelID)`，使切出的兩個子段繼續在已接手的 AI Studio 完成，不退回已擁塞的 Vertex）
     - `error is CloudSegmentDeadlineExceeded || error is CloudRequestLimitExceeded`
     - `(error as? CloudServiceRecoveryExhausted)?.recovery.stopReason == .rootDeadline`（當 AI Studio 在 429 退避期間耗盡根預算轉為 `.rootDeadline` 時，必須立即停機保留 `.rootDeadline` 狀態，不得呼叫 `beginRouteFailover()` 重置）
     - `error is CloudNetworkRecoveryExhausted`
     - `Self.isExplicitGoogleSafetyBlock(error)`
     - `error is OutputContractValidationError || error is AudioSegmentationError || error is AudioServiceError`
   - **回傳 `true`（允許降級至 Tier-2 `backupVertex`）**：
     - `GoogleAIStudioError` 之 `.missingAPIKey`、`.invalidAPIKey`、`.permissionDenied`、`.modelNotFound`、`.quotaExceeded`、`.rateLimited`、`.emptyCompletedResponse`、`.fileUploadFailed`、`.fileProcessingTimedOut`、`.filesAPIUnsupported`、`.invalidJSONResponse`、`.incompleteResponse`（非明確 safety block）、`.emptyResponse`、`.transportMessageTooLarge`、`.audioPayloadTooLarge`、`.requestFailed`
     - `CloudServiceRecoveryExhausted`（僅限 `recovery.stopReason != .rootDeadline`，如 `.attemptsExhausted` 或 `.retryAfterExceedsBudget`）、`CloudEmptyResponseExhausted`、`CloudHTTPFailure`
   - **套用點**：於 `TranscriptionEngine.swift:1690`（注意：在進入 `runOnAIStudio` 前若 Vertex 已確認 429 觸發跳轉，若 AI Studio 回傳 `CloudOutputTruncatedError`，先將 `failoverState.route = .googleAIStudio(modelID: primaryModelID)` 鎖定，再重拋 `CloudOutputTruncatedError` 讓子段沿用 AI Studio 切段轉錄）與 `1726`（sticky `.googleAIStudio` 分支）：`guard Self.shouldFailoverFromAIStudioToBackupVertex(error) else { throw error }`。
2. **跨模型備援的 `thinkingLevel` 解析規格**（`Models.swift`、`JobSnapshotEngineSettings.swift`、`TranscriptionEngine.swift`）：
   - 於 `JobSnapshot`（`Sources/RecordToTextCore/Models.swift:643`）新增選填屬性並更新手寫序列化與憑證注入拷貝：
     ```swift
     public var geminiThinkingLevelsByModel: [String: GeminiThinkingLevel]?
     ```
     - `init` 預設值為 `nil`（寫入時正規化為 `dict?.isEmpty == true ? nil : dict`，確保未自訂分模型偏好時與舊快照 `Equatable` 完全相等）；同步更新 `JobSnapshot.CodingKeys`、`init(from:)`（`decodeIfPresent`）與 `encode(to:)`（`encodeIfPresent`）。
     - **關鍵拷貝點**：`JobSnapshot.withGoogleAIStudioAPIKey(_:)`（`Models.swift` 內，於每筆雲端工作啟動前由 `AppViewModel.swift:2586` 及 `CloudJobContinuation.swift:27` 呼叫）**必須完整保留 `geminiThinkingLevelsByModel`**，避免執行前被清空為 `nil`。
     - 於 `AppViewModel.enqueueValidatedJobs`、`JobSnapshot.withEngineSettings(_:)` 與 `JobSnapshot.withCloudContinuationSettings(_:)` 同步傳入 `settings.geminiThinkingLevelsByModel.isEmpty ? nil : settings.geminiThinkingLevelsByModel`。
   - 於 `JobSnapshot` 新增方法：
     ```swift
     public func effectiveThinkingLevel(forModelID targetModelID: String) -> GeminiThinkingLevel {
         if targetModelID == requestedModelID {
             return GeminiGenerationConfig.resolvedThinkingLevel(geminiThinkingLevel, modelID: targetModelID)
         }
         if let explicitPerModel = geminiThinkingLevelsByModel?[targetModelID] {
             return GeminiGenerationConfig.resolvedThinkingLevel(explicitPerModel, modelID: targetModelID)
         }
         return GeminiGenerationConfig.resolvedThinkingLevel(
             GeminiGenerationConfig.defaultThinkingLevel(modelID: targetModelID),
             modelID: targetModelID
         )
     }
     ```
   - `runOnAIStudio(modelID:)` 與 `runOnBackupVertex(modelID:)` 改呼叫 `job.snapshot.effectiveThinkingLevel(forModelID: modelID)`：
     - 同模型切 Tier-1 AI Studio（`targetModelID == primaryModelID`）：保留使用者在該工作選定的思考強度。
     - 跨模型降級至 Tier-2 `gemini-4-carbon`：若使用者曾為 Carbon 明確設定偏好（例如 `.low` 或 `.medium`）則採用該偏好，否則自動採用 Carbon 官方預設 **`.medium`**（同理若由 Carbon 備援至 Neon 則採用 Neon 預設 `.high` 或使用者對 Neon 的記憶值）。

---

### 2.2 項目 02：`CloudJobContinuation.make` 排除未完成截斷草稿誤判，解鎖第 1 段失敗工作重試

#### A. 問題根因與現況證據
- 當單段工作或多段工作的第 1 段（已完成分段數 `0`）因 `MAX_TOKENS` 寫出 `segment-0001.txt.partial.txt`，隨後因達切分上限或期限耗盡失敗時，`TranscriptionEngine.preserveCloudRecoveryData`（`3184-3228`）會將該未完成片段匯出為 `Temp-Recovery/<jobID>/partial-transcript.txt`（標頭含未完成草稿說明），`AppViewModel.markFailed`（`2954-2960`）隨即寫入 `job.failure.partialTranscriptPath`。
- `Sources/RecordToTextCore/CloudJobContinuation.swift:35-54` 將 `original.failure?.partialTranscriptPath != nil` 納入 `hasCompletedEvidence = true`，接著讀取 `segment-manifest.json` 發現 `completed.isEmpty`，遂於第 `53` 行拋出 `CloudResumeCheckpointError.invalidManifest("紀錄顯示已有完成片段，但檢查點沒有可沿用的片段；未自動從頭重做")`，導致使用者調降思考強度或換模型後點「重試」永久被擋死。

#### B. 實作規格
- 修改 `CloudJobContinuation.make(from:paths:preferredCloudSettings:)`（`Sources/RecordToTextCore/CloudJobContinuation.swift:34-60`）：
  1. 將「恢復狀態紀錄之已完成分段數」獨立定義為：
     ```swift
     let recordedCompletedSegmentCount = max(
         original.networkRecovery?.completedSegmentCount ?? 0,
         original.serviceRecovery?.completedSegmentCount ?? 0
     )
     ```
     **移除**以 `original.failure?.partialTranscriptPath != nil` 推論「已有正式完成分段」的條件（因 `partial-transcript.txt` 依設計允許僅包含 `.partial.txt` 截斷草稿供使用者手動檢視）。
  2. 檢查點決策矩陣改為：
     - **情況 A（`recoveryDirectory` 存在且 `segment-manifest.json` 存在）**：
       - 解碼 `AudioSegmentManifest`（若 JSON 損毀仍照常拋出解碼錯誤，不靜默重跑）。
       - 篩選 `completed = manifest.segments.filter { $0.status == .completed || $0.status == .completedWithGaps }`。
       - 若 `!completed.isEmpty`：呼叫 `CloudResumeCheckpointLoader.load(..., allowCrossCloudBackend: true)` 並驗證 `checkpoint.reusableSegments.count == completed.count`，設定 `recoveryPath = path`（沿用已完成分段續跑）。
       - 若 `completed.isEmpty` 且 `recordedCompletedSegmentCount > 0`：代表恢復狀態宣稱有完成分段但 manifest 中卻為 0，拋出 `CloudResumeCheckpointError.invalidManifest("紀錄顯示已有完成片段，但檢查點沒有可沿用的片段；未自動從頭重做")`。
       - 若 `completed.isEmpty` 且 `recordedCompletedSegmentCount == 0`（如第 1 段即 `MAX_TOKENS` 截斷失敗，僅留下草稿）：設定 `recoveryPath = nil`，合法建立從頭重送之新 `TranscriptionJob`。
     - **情況 B（`recoveryDirectory` 不存在，或目錄內無 `segment-manifest.json`）**：
       - 若 `recordedCompletedSegmentCount > 0`：拋出 `CloudResumeCheckpointError.missingManifest`。
       - 否則：設定 `recoveryPath = nil`，從頭重送。

---

### 2.3 項目 03：雲端 `MAX_TOKENS` 自適應對半切段加入中點搜尋視窗與最短靜音門檻

#### A. 問題根因與現況證據
- `Sources/RecordToTextCore/AudioSegmentation.swift:239-268` 的 `CloudAdaptiveSegmentPlanner.splitBoundary` 在整個 `[60s, duration - 60s]` 區間搜尋離中點最近的靜音，既未過濾極短靜音碎片，亦無中點偏移上限（對照外層 `SilenceAwareSegmentPlanner` 有 `searchWindow = 90s`、`minimumSilenceDuration = 0.35s`，本機 `qwen_asr_chunking.py:208` 亦有 `distance > window` 限制）。
- 若 1,200 秒高密度錄音僅在 `65s` 處有一處停頓，切點會落在 `65s`（產出 `65s` + `1,135s`），`1,135s` 子段繼續撞 `MAX_TOKENS`，連續 4 層遞迴皆切在邊緣後耗盡 `productionMaximumSplitDepth = 4` 失敗並浪費數倍輸出 Token。

#### B. 實作規格
- 擴充 `CloudAdaptiveSegmentPlanner`（`Sources/RecordToTextCore/AudioSegmentation.swift:235-269`）：
  ```swift
  public enum CloudAdaptiveSegmentPlanner {
      public static let productionMaximumSplitDepth = 4
      public static let productionMinimumChildDuration: TimeInterval = 60
      public static let defaultMinimumSilenceDuration: TimeInterval = 0.35
      public static let defaultMaximumMidpointDeviationRatio: Double = 0.15
      public static let minimumMidpointSearchWindow: TimeInterval = 30
      public static let maximumMidpointSearchWindow: TimeInterval = 120

      public static func splitBoundary(
          duration: TimeInterval,
          splitDepth: Int,
          silences: [DetectedSilence] = [],
          maximumSplitDepth: Int = productionMaximumSplitDepth,
          minimumChildDuration: TimeInterval = productionMinimumChildDuration,
          minimumSilenceDuration: TimeInterval = defaultMinimumSilenceDuration,
          maximumMidpointDeviation: TimeInterval? = nil
      ) -> TimeInterval?
  }
  ```
- **切點計算規則**：
  1. 基本守衛維持：`duration.isFinite && duration >= minimumChildDuration * 2 && splitDepth < maximumSplitDepth`。
  2. 計算中點 `midpoint = duration / 2` 與允許最大偏移量：
     `let deviation = max(0, maximumMidpointDeviation ?? min(max(duration * defaultMaximumMidpointDeviationRatio, minimumMidpointSearchWindow), maximumMidpointSearchWindow))`
     （以 1,200 秒母段為例：`deviation = 120s`，搜尋區間為 `[480s, 720s]`，保證最長子段不超過母段的 `60%`＝12 分鐘；以 600 秒母段為例：`deviation = 90s`，搜尋區間為 `[210s, 390s]`）。
  3. 有效邊界：`windowLower = max(minimumChildDuration, midpoint - deviation)`、`windowUpper = min(duration - minimumChildDuration, midpoint + deviation)`。若 `windowLower > windowUpper` 則直接回傳 `midpoint`。
  4. 候選靜音篩選：
     - `startSeconds.isFinite && endSeconds.isFinite && startSeconds >= 0 && endSeconds > startSeconds`
     - `silence.durationSeconds >= max(0, minimumSilenceDuration)`
     - `silence.midpointSeconds >= windowLower && silence.midpointSeconds <= windowUpper`
  5. 選取 `abs(candidate - midpoint)` 最小者；若出現等距並列（`abs(lhs - midpoint) == abs(rhs - midpoint)`），固定選取時間較早者（`lhs < rhs`）以確保跨次執行具決定性；若視窗內無合格靜音則退回精確 `midpoint`。

---

### 2.4 項目 04：本機 Qwen v2 Checkpoint 取消保護、UI 續跑偵測與跨 Job Identity 相容

#### A. 問題根因與現況證據
1. Apple Silicon 正式路徑（`qwen_asr_mlx_runner.py:1079-1100`）啟用 `checkpointV2` 後只寫入 `local-checkpoint-v2/roots/*.json`，舊版 v1 的 `chunk-checkpoints/` 全程為空。但 `TranscriptionEngine.swift:1178`（取消時清理空目錄）、`AppViewModel.swift:1841`（`canResumeLocalQwenJob`）與 `AppViewModel.swift:2929`（`localChunkRecoveryFailure`）都只檢查 v1 的 `LocalChunkCheckpoint.containsUsableCheckpoint`，導致：**取消時直接 `removeItem` 刪光已完成的 v2 檢查點**，失敗後 UI 也永遠不顯示「從檢查點續跑」。
2. `LocalCheckpointManifest.swift:346-347` 明確註記續跑只應比對較窄的 `inference.digest` 以容許 `presentation` 變動，但 `LocalCheckpointPlanner.openOrFreeze`（`LocalCheckpointPlanner.swift:531`）卻比對整份 `LocalIdentityDocument` 的雜湊 `loaded.digest == LocalDigest.sha256(identity.canonicalBytes())`。因續跑會建立新 `TranscriptionJob`（新 `jobID` 與 `presentation.jobUUID`），跨 Job 續跑 100% 觸發 `LocalPlannerError.frozenIdentityChanged`。

#### B. 實作規格
1. **新增 v2 檢查點結構可用性驗證並整合至 `LocalChunkCheckpoint`**（`LocalCheckpointValidator.swift` & `LocalChunkCheckpoint.swift`）：
   - 於 `LocalCheckpointValidator` 新增：
     ```swift
     public static func containsUsableCheckpointV2(
         in recoveryDirectory: URL,
         fileManager: FileManager = .default
     ) -> Bool
     ```
     - 驗證條件（任一失敗回傳 `false`，不拋例外）：
       1. `let layout = LocalCheckpointLayout(recoveryDirectory: recoveryDirectory)`；`identity.json` 與 `manifest.json` 均存在且非符號連結。
       2. `loadedIdentity = try loadIdentity(at: layout.identityURL, fileManager: fileManager)`、`manifest = try loadManifest(at: layout.manifestURL, fileManager: fileManager)`，並通過 `try validate(manifest: manifest, identity: loadedIdentity.document, identityDigest: loadedIdentity.digest)`。
       3. `silence = try LocalSilenceValidation.load(layout: layout, manifest: manifest, identity: loadedIdentity.document, fileManager: fileManager)`（為 `LocalSilenceValidation.load` 補上選填 `fileManager: FileManager = .default` 轉傳給 `readBytes`）驗證通過。
       4. 遍歷 `manifest.roots`：至少存在一個 root，其 `stateURL = try layout.resolve(relativePath: root.stateRelativePath)` 存在、通過 `rootState = try loadRootState(at: stateURL, fileManager: fileManager)` 與 `try validate(rootState: rootState, plan: root, manifest: manifest, silence: silence)`，且 `effectiveLeaves(in: rootState)` 包含至少一個 `leaf.state == .completed || leaf.state == .verifiedSilence || leaf.state == .gap`。
   - 區隔 v1 專用偵測與 v1/v2 通用可用性判定（`LocalChunkCheckpoint.swift:38-54` & `LocalCheckpointValidator.swift:196-211`）：
     - 於 `LocalChunkCheckpoint` 新增 `public static func containsUsableV1Checkpoint(in recoveryDirectory: URL, fileManager: FileManager = .default) -> Bool`（封裝原 `chunk-checkpoints/*.chunks.json` 檢查），並將 `LocalCheckpointValidator.detectLegacyV1(in:fileManager:)`（第 `204` 行）改呼叫 **`containsUsableV1Checkpoint`**，避免有效 v2 目錄被 `detectLegacyV1` 誤判為舊版 v1（保護 `LocalCheckpointV2Tests:1199` 契約）。
     - `LocalChunkCheckpoint.containsUsableCheckpoint(in:fileManager:)` 則擴充為 `containsUsableV1Checkpoint(in: recoveryDirectory, fileManager: fileManager) || LocalCheckpointValidator.containsUsableCheckpointV2(in: recoveryDirectory, fileManager: fileManager)`，一次修復 `TranscriptionEngine.swift:1178` 取消保護、`AppViewModel.canResumeLocalQwenJob`、`localChunkRecoveryFailure` 與 `RecoveryScanner`。
2. **修正 `LocalCheckpointPlanner.openOrFreeze` 跨 Job 續跑身分比對與 Digest 對齊**（`LocalCheckpointPlanner.swift:495-545` & `TranscriptionEngine.swift:3690-3745`）：
   - 新增 `LocalIdentityDocument.isResumeCompatible(with candidate: LocalIdentityDocument) -> Bool`：
     ```swift
     public func isResumeCompatible(with candidate: LocalIdentityDocument) -> Bool {
         schemaVersion == candidate.schemaVersion
             && source.sourceSHA256 == candidate.source.sourceSHA256
             && source.sourceByteCount == candidate.source.sourceByteCount
             && source.normalizationProfile == candidate.source.normalizationProfile
             && source.decoder == candidate.source.decoder
             && source.workStartSample == candidate.source.workStartSample
             && source.workEndSample == candidate.source.workEndSample
             && normalizationProfile == candidate.normalizationProfile
             && inference.digest == candidate.inference.digest
     }
     ```
     （刻意不比對 `jobID`、`presentation` 與非權威診斷欄位 `source.sliceStartSeconds` / `source.sourceLocator` 搬移差異，只要原始音訊內容 SHA-256、位元組數、解碼器、取樣區間與推論模型／詞庫／Prompt／MLX 版本完全相同即相容；若音訊、模型、詞庫或 Prompt 有任何變更仍嚴格拋出 `LocalPlannerError.frozenIdentityChanged`）。
   - 在 `LocalCheckpointPlanner.openOrFreeze` 第 `531` 行：
     - 將 `guard loaded.digest == LocalDigest.sha256(identity.canonicalBytes())` 改為 `guard loaded.document.isResumeCompatible(with: identity)`。
     - 驗證通過後，**不覆寫磁碟上的 `identity.json` 與 `manifest.json`**；`openOrFreeze` 回傳 `(manifest: LocalCheckpointManifest, effectiveIdentity: LocalIdentityDocument, loadedExisting: Bool)`（新建時回傳傳入之 `identity`，載入既有計畫時回傳磁碟上之 **`loaded.document`**）。
   - 在 `TranscriptionEngine.freezeLocalCheckpointV2`（`TranscriptionEngine.swift:3694-3765`）：
     - 將 `openOrFreeze` 回傳之 `effectiveIdentity` 存入 `LocalV2Plan.identity`，確保續跑時 `plan.identity.jobID == plan.manifest.jobID` 且 `plan.identity.digest == plan.manifest.identityDigest`（使後續 `localCheckpointV2Block`、`verifyLocalCheckpointV2Root` 與 `mergeLocalCheckpointV2` 對帳 100% 一致）。
   - 在 `TranscriptionEngine.preserveRecoveryData`（本機失敗寫入 `recovery.json` 時）：若寫入目標 `recoveryDirectory` 的目錄名稱本身為合法 UUID（例如沿用父工作 `Temp-Recovery/<parentUUID>`），`RecoveryMetadata.jobID` 使用該目錄對應之 UUID（`UUID(uuidString: recoveryDirectory.lastPathComponent) ?? job.id`），確保符合 `RecoveryScanner.swift:507` `metadata.jobID == expectedJobID` 的完整性契約，不會在二度中斷後被誤標為 `.damaged`。

---

### 2.5 項目 05：`qwen_asr_mlx_runner.py` 修正單一靜音片段回吐 Prompt 誤殺整段有效逐字稿

#### A. 問題根因與現況證據
- Qwen3-ASR 在無語音的靜音區段（如會議中場休息 1～2 分鐘）搭配詞庫 Prompt 時，常回吐送入的 Prompt／詞庫文字。
- 在 `Sources/RecordToTextApp/Resources/qwen_asr_mlx_runner.py`：
  - **v2 路徑**（`813-873, 968-976`）：`on_leaf_result` 呼叫 `clean_leaf_text` 將回吐清除為空字串並得到 `echo_only = True`，第 `819` 行立即把外層變數設為 `prompt_echo_only = True`。接著 `record_empty_leaf` 驗證該區間確實完全落在 `silence_plan` 內，合法寫入 `STATE_VERIFIED_SILENCE`（若未落在靜音區間，第 `879` 行早已拋出 `local_empty_unverified` 中止）。然而當整段 20 分鐘其餘所有正常語音 leaf 都轉錄完成後，第 `968` 行 `if prompt_echo_only:` 卻無條件發出 `prompt_echo_only` 錯誤並 `raise SystemExit(2)`，100% 誤殺合法完成的逐字稿。
  - **v1 路徑**（`1217-1226`）：只要任一 120 秒 chunk 的 `has_prompt_echo_only_chunk` 為真，立即在迴圈中途 `raise SystemExit(2)` 中止整段任務。

#### B. 實作規格
1. **v2 路徑修正**（`qwen_asr_mlx_runner.py:790-985`）：
   - 將 `prompt_echo_only = False` 更名為 `saw_echo_only_leaf = False`。
   - 在 `on_leaf_result` 中：
     - 若 `cleaned.strip()` 非空（該 leaf 移除開頭／結尾重複 Prompt 後仍有真實語音文字）：正常寫入 `STATE_COMPLETED`，**不**視為 `echo_only` 失敗。
     - 若 `not cleaned.strip()`：呼叫 `record_empty_leaf(node_id, result)`（此處若音訊非靜音會立即拋出 `CheckpointContractError("local_empty_unverified")`；只有整段被 `silence_index.covers` 證明為純靜音才會記為 `STATE_VERIFIED_SILENCE`），若 `echo_only` 為真則設 `saw_echo_only_leaf = True`。
   - 在所有 pending leaves 完成後（原第 `968` 行）：
     先計算 `leaves = ordered_covering_leaves(store.state)` 與 `final_text = rendered_text()`：
     - 若 `final_text.strip()` **非空**：代表本 root 已有真實轉錄文字（任何空 leaf 皆已通過 `STATE_VERIFIED_SILENCE` 嚴格靜音證明或標記為 `STATE_GAP`），正常寫出 `output` 並發出 `completed` 事件！
     - 若 `not final_text.strip()`：
       - 若全部 leaves 皆為 `STATE_VERIFIED_SILENCE`：維持既有全段已驗證靜音契約（寫出空檔，由 Swift 端 `OutputContractValidator.readLocalTranscript` 放行全靜音分段，若全檔皆無語音則由 `LocalMergeError.noSpeechContent` 報錯）。
       - 若存在非 `STATE_VERIFIED_SILENCE` 且 `saw_echo_only_leaf`：才執行 `preserve_partial_output()`、發出 `emit("error", code="prompt_echo_only", ...)` 並 `raise SystemExit(2)`。
2. **v1 舊路徑維持 Fail-Closed 設計不變**（`qwen_asr_mlx_runner.py:1217-1226`）：
   - **不更動 v1 路徑**：因舊版 v1 路徑未建立 `silence_plan` 靜音證明（無法區分「純靜音中場休息回吐」與「真實人聲片段模型失常只回吐 Prompt」），且 `LocalChunkCheckpoint.isStructurallyUsable` 要求 v1 已完成 chunk 非空且索引連續，故 v1 維持既有 `test_prompt_echo_in_later_chunk_fails_and_preserves_partial`（`Tests/qwen_asr_mlx_runner_test.py:109`）的 fail-closed 保護。

---

### 2.6 項目 06：詞庫回吐檢查排除真實講者冒號與短詞庫首句自然對話誤判

#### A. 問題根因與現況證據
- `Sources/RecordToTextCore/OutputContractValidator.swift:155-243` 的 `hasLeadingGlossaryEcho` 與 `Sources/RecordToTextApp/Resources/qwen_asr_chunking.py:314-328` 的 `remove_prompt_echo` 門檻僅 `terms.count >= 2`，且將全形／半形冒號 `:：` 與逗號 `,，` 納入詞庫分隔符。
- 當使用者為雙人訪談設定詞彙 `["王小明", "李大華"]`（或問候詞 `["早安", "大家好"]`），且錄音開頭第一句恰好為 `王小明：李大華，你好，我們開始吧` 或 `[00:00 - 05:00]\n王小明：李大華，今天…` 時：
  - 雲端管線直接拋出 `OutputContractValidationError.promptEcho`，將已付費完成的整段逐字稿作廢失敗；
  - 本機管線靜默把開頭真實對話 `王小明：李大華，` 刪除，變成 `你好，我們開始吧`。

#### B. 實作規格
1. **Swift 端 `OutputContractValidator` 規則收斂**（`Sources/RecordToTextCore/OutputContractValidator.swift:114, 199-243`）：
   - 先統一第 `114` 行（`hasPromptEcho` 內）的時間區間標題剝除正則與第 `37` 行一致：`#"(?m)^\[\d{2,}:\d{2}(?::\d{2})? - \d{2,}:\d{2}(?::\d{2})?\][\t ]*$"`（同時支援 `[MM:SS - MM:SS]` 與 `[HH:MM:SS - HH:MM:SS]`）。
   - 將詞間分隔符與清單結束符明確拆分為兩個集合：
     - **詞間分隔符 `isGlossaryListSeparator`**：空白、換行、`,，`、`、`、`;；`、`|/`、`。．.`（**明確排除 `:：`、`!！`、`?？`**——模型回吐詞庫清單不會寫成 `詞A：詞B`，而 `講者A：講者B` 是標準逐字稿講者歸屬格式）。
     - **清單區塊邊界符 `isGlossaryBlockTerminator`**：換行（`\n` / `\r`）或句末終止標點 `。．.!！?？；;`。
   - `hasLeadingGlossaryEcho(text:terms:)` 判定邏輯（對已剝除時間標題行並 `trimmingCharacters(in: .whitespacesAndNewlines)` 之文字檢查）：
     1. 依序匹配 `terms[0 ..< terms.count]`：`index == 0` 前不要求分隔符；**`index >= 1` 每個詞之前必須至少消耗 1 個 `isGlossaryListSeparator`**（若未消耗任何分隔符或前綴不匹配則回傳 `false`）。
     2. 匹配完最後一個詞後，連續消耗緊隨的所有 `isGlossaryListSeparator` 或 `isGlossaryBlockTerminator`，同時記錄 `consumedTrailingSeparator: Bool` 與 `consumedBlockTerminator: Bool`（是否包含換行或句末終止標點）：
        - 若消耗後 `remainder.isEmpty`（整段輸出**只有**詞庫清單與選填結尾標點，如 `"早安、大家好。"`）：**一律回傳 `true`（攔截）**。
        - 若 `remainder` 非空且 `terms.count >= 4`：回傳 `consumedTrailingSeparator`（攔截 4 詞以上完整清單回吐）。
        - 若 `remainder` 非空且 `2 <= terms.count <= 3`：回傳 **`consumedBlockTerminator`**（即獨立成行／成句如 `"王小明、李大華。\n..."` 回傳 `true` 攔截；僅以逗號緊接同句自然對話如 `"早安，大家好，今天我們來討論…"` 回傳 `false` 放行）。
2. **Python 端 `qwen_asr_chunking.py` 對齊**（`Sources/RecordToTextApp/Resources/qwen_asr_chunking.py:314-329`）：
   - `term_sequence` 詞間分隔正則移除 `:：`、`!！`、`?？`，改為 `r"(?:[\s,，、;；|/。．.]+)"`。
   - 尾端匹配正則同步移除 `:：` 並按詞數分流：
     - 當 `2 <= len(normalized_terms) <= 3` 時，尾端正則限定為 `r"(?:[\t ,，、]*(?:[。．.!！?？；;]+[\t ,，、]*|\r?\n)\s*|[\t ,，、]*$)"`（獨立成句、獨立成行或整塊僅有詞庫時才剝除，保護 `"早安，大家好，今天…"`）；
     - 當 `len(normalized_terms) >= 4` 時，尾端正則用 `r"(?:\s*(?:[。．.!！?？；;,，、|/]+|\r?\n)\s*|\s+|\s*$)"`。

---

### 2.7 項目 07：修正調降 `recentJobLimit` 時誤用 `.prefix(cap)`「刪新留舊」的歷史紀錄遺失 Bug

#### A. 問題根因與現況證據
- `JobRetentionPolicy.recentSummaries`（`Sources/RecordToTextCore/JobRetentionPolicy.swift:12-23`）與 `AppViewModel.persistJobs`（`3546`）皆將 `recentJobs` 按完成時間**由舊到新（升冪）**排列，裁切時取 `.suffix(normalizedLimit)` 保留最新紀錄。
- 但 `Sources/RecordToTextApp/AppViewModel.swift:683-689` 在使用者調降 `recentJobLimit`（例如 `10 -> 5`）時，卻寫 `recentJobs = Array(recentJobs.prefix(cap))` 並直接 `persistJobs()`，且未修剪 `self.jobs` 內的舊終態工作——導致在重啟後會**永久砍掉最新完成的紀錄、保留最舊紀錄**；在當次 session 內又會被 `persistJobs()` 從未修剪的 `self.jobs` 把終態工作重新塞回，造成 Stepper 看似失效且資料錯亂。

#### B. 實作規格
- 修改 `AppViewModel.setSetting`（`Sources/RecordToTextApp/AppViewModel.swift:683-689`）：
  ```swift
  if (keyPath as AnyKeyPath) == (\AppSettings.recentJobLimit as AnyKeyPath) {
      pruneHistoryIfNeeded()
      persistJobs()
  }
  ```
- **驗證執行順序**：
  1. `pruneHistoryIfNeeded()`（`3694-3704`）先對 `self.jobs` 呼叫 `JobRetentionPolicy.inMemoryJobs(jobs, terminalHistoryLimit: limit)`（保留非終態、未結案續跑祖先與**最新** `limit` 筆終態工作），再對 `self.recentJobs` 呼叫 `JobRetentionPolicy.recentSummaries(recentJobs, limit: limit)`（升冪排序後取 `.suffix(limit)` 保留**最新** `limit` 筆歷史摘要）。
  2. 接著 `persistJobs()` 將修剪後的 `jobs` 與 `recentJobs` 寫入 `job-journal.json`、`job-ledger.json` 與 `recent-jobs.json`，新舊 session 行為完全一致。

---

### 2.8 項目 08：修復 Release Universal 打包、二進位 SHA-256 校驗、損壞下載自癒與 GPL 防護

#### A. 問題根因與現況證據
1. `scripts/build-release.sh:16-23` 以 `UNIVERSAL=1` 呼叫 `build-app.sh` 後執行 `REQUIRE_UNIVERSAL=1 scripts/verify-release.sh`；但 `scripts/build-app.sh:73-77` 永遠只跑單架構 `arm64` 的 `fetch-bundled-ffmpeg.sh` 並複製純 `arm64` 的 `ffmpeg`/`ffprobe`，導致 `verify-release.sh:109-114` 檢查 helper 雙架構時 **100% 失敗退出**。
2. `scripts/fetch-bundled-ffmpeg.sh:21-26` 只要 `bin/ffmpeg` 與 `bin/ffprobe` 可執行且 `ffmpeg -encoders` 含 `libmp3lame` 即 `exit 0`，**完全跳過 SHA-256 雜湊驗證且未測試 `ffprobe`**；第 `32-42` 行若 `downloads/*.zip` 殘留下載半截壞檔，校驗失敗不刪檔，後續每次重跑因 `[[ ! -f "${dest}" ]]` 跳過重抓而永久卡死。
3. 釘選之 `martin-riedl.de` 靜態建置啟用了 GPL 編碼器（`x264`/`x265`），僅適合本機開發／內部測試，若誤直接走公證發佈會有授權合規風險。

#### B. 實作規格
1. **重構 `scripts/fetch-bundled-ffmpeg.sh` 支援多架構、二進位級 SHA-256 驗證與壞檔自癒**：
   - 支援參數 `TARGET_ARCHS="${TARGET_ARCHS:-arm64}"`（允許值：`arm64`、`x86_64`、`universal`）。
   - 目錄與上游 URL 規劃：
     - `arm64`：`runtime/macos-arm64/{bin,downloads}`（上游路徑 `macos/arm64/<arm64_build_id>_9.0/{ffmpeg,ffprobe}.zip`）
     - `x86_64`：`runtime/macos-x86_64/{bin,downloads}`（注意：`ffmpeg.martin-riedl.de` 對 Intel macOS 的上游下載路徑架構名為 **`macos/amd64/<intel_build_id>_9.0/{ffmpeg,ffprobe}.zip`**，目錄編號與 `arm64` 各自獨立釘選；同步於 `.gitignore` 新增 `runtime/macos-x86_64/bin/` 與 `runtime/macos-x86_64/downloads/` 以通過 `scripts/repo-hygiene.sh` 10 MiB 檢查，並於 `scripts/clean-development.py` 補入 `runtime/macos-x86_64/downloads`）
     - 支援外部自備 LGPL-only 二進位覆寫環境變數 `BUNDLED_FFMPEG_SOURCE_DIR`（`universal` 模式下支援目錄內直接放置已合併 Universal `ffmpeg`/`ffprobe`，或 `${BUNDLED_FFMPEG_SOURCE_DIR}/{arm64,x86_64}/{ffmpeg,ffprobe}` 子目錄）。
   - **雙層 SHA-256 釘選**：同時釘選 `ZIP_SHA256` 與解壓後執行檔本身的 `BIN_SHA256`（`FFMPEG_ARM64_BIN_SHA256`、`FFPROBE_ARM64_BIN_SHA256`、`FFMPEG_X86_64_BIN_SHA256`、`FFPROBE_X86_64_BIN_SHA256`）。
   - **快取命中驗證**：當 `bin/ffmpeg` 與 `bin/ffprobe` 已存在時，必須比對兩顆 binary 的 `shasum -a 256` 皆完全等於釘選之 `BIN_SHA256` 才跳過下載；任一雜湊不符（如釘選升級或檔案損毀）即自動重新解壓／重新下載。
   - **跨架構安全檢查**：以 `lipo -archs` 驗證解壓後 binary 架構符合目標架構（`arm64` 或 `x86_64`）；僅當目標架構與當前建置機 `uname -m` 相同時才執行 `"${bin}/ffmpeg" -hide_banner -encoders` 與 `"${bin}/ffprobe" -version` 動態自檢，避免無 Rosetta 環境執行異質 binary 失敗。
   - **損壞 Zip 自動重抓**：若既有 `${dest}` zip 的 SHA-256 不符，印出警告並 `rm -f "${dest}"` 後重新下載至臨時檔 `${dest}.part.$$`（`trap` 確保中斷清理），驗證新下載檔 SHA-256 通過後才 `mv -f "${dest}.part.$$" "${dest}"`。
2. **更新 `scripts/build-app.sh` 依 `UNIVERSAL` 組裝 Helper**：
   - 當 `UNIVERSAL == "1"`：
     執行 `TARGET_ARCHS=universal "${SCRIPT_DIR}/fetch-bundled-ffmpeg.sh"`，再對 `ffmpeg` 與 `ffprobe` 執行：
     ```zsh
     lipo -create \
       "${PROJECT_DIR}/runtime/macos-arm64/bin/${tool}" \
       "${PROJECT_DIR}/runtime/macos-x86_64/bin/${tool}" \
       -output "${HELPERS_DIR}/${tool}"
     chmod 755 "${HELPERS_DIR}/${tool}"
     ```
   - 當 `UNIVERSAL != "1"`：
     依宿主架構 `HOST_ARCH="$(uname -m)"`（正規化 `arm64` / `x86_64`）執行 `TARGET_ARCHS="${HOST_ARCH}" "${SCRIPT_DIR}/fetch-bundled-ffmpeg.sh"` 並 `ditto` 對應單架構 binary 至 `${HELPERS_DIR}/`。
3. **GPL 散佈合規防護閘門**（`scripts/fetch-bundled-ffmpeg.sh`、`scripts/build-app.sh` & `scripts/sign-app.sh`）：
   - `fetch-bundled-ffmpeg.sh` 於 `runtime/macos-<arch>/bin/.ffmpeg-license` 寫入授權來源標記（預設靜態源寫入 `gpl-dev-only`；外部 `BUNDLED_FFMPEG_SOURCE_DIR` 搭配 `BUNDLED_FFMPEG_LICENSE=lgpl` 寫入 `lgpl`）。
   - `build-app.sh` 組裝 Helpers 時（只要所含任一架構為 `gpl-dev-only` 即視為 `gpl-dev-only`），將標記寫出至 `.app` 外部旁側檔 **`${APP_PATH}.ffmpeg-license`**（絕不寫入 `Contents/Helpers/` 以免污染簽章或進入 `create-dmg.sh` 打包內容）。
   - `scripts/build-release.sh`（本地 Universal 結構驗證）正常通過；`scripts/sign-app.sh`（Developer ID 正式簽署）**僅在 `[[ -f "${APP_PATH}.ffmpeg-license" ]]` 且內容為 `gpl-dev-only` 且 `ALLOW_GPL_FFMPEG_DISTRIBUTION != 1` 時**輸出清楚錯誤提示並拒絕簽署（旁側檔不存在時放行，100% 相容既有 `OptimizationSpec20261125Tests:312` 臨時 `.app` 簽署測試）。

---

### 2.9 項目 09：雙層 Failover 完整保留原始 `requestedModelID`、`effectiveBackendType`、跨路由重試計數與 `MAX_TOKENS` 捨棄段已計費 Token

#### A. 問題根因與現況證據
1. `Sources/RecordToTextCore/TranscriptionEngine.swift:1586-1647` 在執行 Tier-1（`runOnAIStudio`）與 Tier-2（`runOnBackupVertex`）跳轉前，直接呼叫 `updateConfiguration(modelID:)` 覆寫後端設定，並以全新 `CloudModelAttempts()` 重置區段嘗試計數器：
   - Tier-1 切至 AI Studio 同模型時，`requestedModelID == effectiveModelID` 且 `fallbackReason == nil`、`CloudTranscriptionMetadata` 無實際執行後端欄位，使 UI、日誌與 `recent-jobs.json` 全部誤顯示為「Vertex AI 原生完成、重試 0 次、未使用備援（`cloudFallbackUsed: false`）」，掩蓋實際由 Google AI Studio API Key 計費的事實。
   - Tier-2 降級至 `gemini-4-carbon` 時，連 `metadata.requestedModelID` 都被覆寫成 `"gemini-4-carbon"`，導致 `requestedModelID == effectiveModelID`、`usedFallback == false`，`cloud_model_fallback_used` 警告永遠不觸發。
2. `GoogleAIStudioBackend.swift:735` 與 `VertexAIGeminiBackend.swift:1033` 皆在 `GeminiResponseMetadataParser.makeMetadata` **之前**呼叫 `parseCandidateText`；一旦回應因 `finishReason == "MAX_TOKENS"` 拋出 `CloudOutputTruncatedError`，該次 HTTP 200 回應已實際計費的 32K／64K `usageMetadata` 完全遺失，造成對半切段重跑後的總 Token 嚴重低估。

#### B. 實作規格
1. **擴充 `CloudTranscriptionMetadata` 與 `RecentJobSummary` 跨後端歸屬欄位**（`CloudTranscriptionModels.swift` & `Models.swift`，均為 Optional 保持雙向 Codable 相容）：
   ```swift
   // CloudTranscriptionModels.swift（維持既有 thinkingLevel / latencySeconds 型別，新增選填欄位預設皆為 nil）
   public struct CloudTranscriptionMetadata: Codable, Equatable, Sendable {
       public let requestedModelID: String
       public let effectiveModelID: String
       public let effectiveBackendType: ASRBackendType? // 新增（預設 nil）：nil 代表與 JobSnapshot.backendType 相同
       public let modelVersion: String?
       public let responseID: String?
       public let retryCount: Int
       public let fallbackReason: String?
       public let thinkingLevel: GeminiThinkingLevel
       public let latencySeconds: Double?
       public let usage: CloudUsageMetadata?
       public let discardedTruncatedUsage: CloudUsageMetadata? // 新增（預設 nil）：同段前序 MAX_TOKENS 捨棄嘗試之累計用量
       public let isSummary: Bool? // 新增（預設 nil）：全文摘要請求設為 true，計入總用量但不影響分段模型清單
   }
   ```
   - `CloudTranscriptionMetadata.usedFallback` 維持 `requestedModelID != effectiveModelID || fallbackReason != nil`（不單憑 `effectiveBackendType != nil` 判斷，避免原生 AI Studio 工作誤判為 fallback）。
   - `CloudTranscriptionMetadataAggregator` 更新：
     - 新增 `uniqueEffectiveBackendTypes(_ metadata: [CloudTranscriptionMetadata], defaultBackend: ASRBackendType) -> [ASRBackendType]`（與 `uniqueEffectiveModelIDs` 皆過濾掉 `isSummary == true` 的附加摘要項目）。
     - `totalUsage(_:)` 與 `totalEstimatedCostUSD(_:)` 同步將每筆項目的 `usage` 與 `discardedTruncatedUsage` 合併計入（包含 `isSummary == true` 之摘要 Token 與前序截斷重試 Token）。
   - `RecentJobSummary`（`Models.swift:1150`）新增選填 `public let effectiveBackendTypes: [ASRBackendType]?`（`init` 預設 `= nil`）。
2. **`transcribeDetailed` 支援傳入原始請求來源、跨路由重試基數與備援原因**（`GoogleAIStudioBackend.swift` & `VertexAIGeminiBackend.swift`）：
   - 兩後端之 `transcribeDetailed` 新增選填預設參數：
     ```swift
     requestedModelIDOverride: String? = nil,
     priorRetryCount: Int = 0,
     routeFallbackReason: String? = nil
     ```
   - `makeMetadata` 組裝時：
     - `requestedModelID = requestedModelIDOverride ?? preferredModelID`
     - `retryCount = priorRetryCount + localRetryCount`
     - `fallbackReason = [routeFallbackReason, localFallbackReason].compactMap { $0 }.joined(separator: "；").nilIfEmpty`
     - `effectiveBackendType` 分別固定填入 `.googleAIStudio` 與 `.vertexAI`。
   - 於 `TranscriptionEngine.transcribeVertexSegmentWithFailover`：
     - 在主 Vertex 拋出 429 跳轉前，讀取當前 `CloudNetworkContext.segmentAttempts` 已發送生成次數累加至 `priorFailedSends`（至少為已實際送出之次數）。
     - `runOnAIStudio` 傳入 `requestedModelIDOverride: primaryModelID`、`priorRetryCount: priorFailedSends`、`routeFallbackReason: "Vertex AI HTTP 429，自動切換至 Google AI Studio"`。
     - `runOnBackupVertex` 傳入 `requestedModelIDOverride: primaryModelID`、`priorRetryCount: priorFailedSends`、`routeFallbackReason: "Vertex AI HTTP 429，自動改用備援模型 \(modelID)"`。
3. **`JobModelDisplayHelper` 跨後端顯示對齊**（`Sources/RecordToTextApp/MainWindow/JobModelDisplayHelper.swift:122-182`）：
   - 當工作原始 `backendType == .vertexAI`，而實際完成分段之 `effectiveBackendTypes` 含 `.googleAIStudio` 時：
     - 若全數由 AI Studio 完成：顯示 `Vertex AI → AI Studio · <模型顯示名>`；
     - 若部分分段為 Vertex、部分為 AI Studio：顯示 `Vertex AI / AI Studio · <模型顯示名>`；
     - `fallbackTooltip` 對跨後端跳轉與跨模型降級皆回傳清楚的繁體中文說明（不再因 `effective == [requestedModelID]` 而回傳 `nil`）。
4. **擷取 `MAX_TOKENS` 截斷回應之 `usageMetadata`**：
   - 於 `GeminiResponseMetadataParser`（`GeminiResponseMetadataParser.swift`）公開 `public static func parseUsage(from data: Data) -> CloudUsageMetadata?` 與 `parseUsage(fromJSON json: [String: Any]?) -> CloudUsageMetadata?`。
   - `CloudOutputTruncatedError` 新增選填 `public let usage: CloudUsageMetadata?`（`init` 預設 `= nil`，使直接測試 `backend.parseCandidateText` 的既有 `CloudReliabilityTests:148,188` 保持 `usage == nil` 100% 通過）；於 `GoogleAIStudioBackend` 與 `VertexAIGeminiBackend` 的 `sendGenerateContentRequest` 捕捉 `CloudOutputTruncatedError` 時，解析該次 HTTP 200 回應之 `usage` 重新包裝拋出。
   - **連動拷貝點**：更新 **`CloudRecordingContext.redactedError`**（`CloudRecordingContext.swift:97-100`）與 `TranscriptionEngine.swift:2497` 組裝 `CloudOutputTruncatedError` 時同步傳遞 `usage: error.usage`，避免含「錄音背景」的工作洗掉截斷 Token；並於 `CloudDiagnosticCollector` / `CloudSegmentDiagnostic` 新增 `discardedUsage: CloudUsageMetadata?` 累加欄位，對半切段完成後掛載至首個完成子段之 `discardedTruncatedUsage`。

---

### 2.10 項目 10：Vertex 區域端點前置預檢、跨模型備援自動轉 `global`，以及全文摘要路由跟隨與重試／用量納管

#### A. 問題根因與現況證據
1. `VertexAIGeminiBackend.validateModelLocationCompatibility`（`VertexAIGeminiBackend.swift:240-256`）僅在設定頁「測試連線」呼叫，`transcribeDetailed`（`462-495`）並未呼叫——當 `settings.vertexAILocation` 停在 `asia-east1` 而使用者從主視窗工具列快選 `Vertex AI · Gemini 4 Neon / Hydrogen` 時，會先耗時完成 MP3 擷取與 GCS 上傳，最後才收到籠統的 HTTP 404。
2. 當使用者在 `asia-east1` 執行 `gemini-4-carbon` 遭遇 429，Tier-2 `backupVertexModelID` 切換為 `"gemini-4-neon"` 時，`runOnBackupVertex` 仍傳入 `asia-east1`，導致保底備援必撞 HTTP 404。
3. 開啟 `vertexAIIncludeSummary` 時，`TranscriptionEngine.swift:1500-1521` 的 `finalizeTranscript` 無視 `failoverState.route` 已切往 `.googleAIStudio`，仍直接裸呼叫無 `CloudBudgetContext`、無 `CloudNetworkContext`、無 `GeminiGenerationRetry` 的 `vertexAIBackend.summarizeTranscript`，且第 `880` 行直接丟棄摘要回應的 `CloudTranscriptionMetadata`（最高 64K 輸出＋全文輸入 Token 完全漏記）。

#### B. 實作規格
1. **`VertexAIGeminiBackend.transcribeDetailed` 前置區域相容性檢查**：
   - 於 `transcribeDetailed` 最開頭（`VertexAIGeminiBackend.swift:428`，**在呼叫 `gcloud` CLI 取得 Project ID／Access Token 以及任何音訊壓縮與 GCS 上傳之前**，對齊 `validateConnectionAndModel:268`）立即執行：
     ```swift
     try Self.validateModelLocationCompatibility(modelID: currentConfig.modelID, location: location)
     ```
2. **跨模型備援區域自動相容回退**：
   - 於 `VertexAIGeminiBackend` 新增：
     ```swift
     public static func compatibleLocation(forModelID modelID: String, preferredLocation: String) -> (location: String, didFallbackToGlobal: Bool)
     ```
     若 `validateModelLocationCompatibility(modelID: modelID, location: preferredLocation)` 拋錯，回傳 `("global", true)`，否則回傳 `(preferredLocation, false)`。
   - `TranscriptionEngine.runOnBackupVertex(modelID:)` 呼叫 `compatibleLocation`：若 `didFallbackToGlobal == true`，先發出 `.log(level: "info", message: "備援模型 \(modelID) 不支援區域 \(resolvedLocation)，已自動改用 global 端點。")`，並以 `"global"` 更新備援設定。
3. **全文摘要路由跟隨、重試保護與 Token 納管**：
   - 為保持既有 `GeminiHydrogenBackendTests:161`、`VertexStreamingTests:712` 與 `CloudReliabilityTests:462` 零破壞相容，保留 `VertexAIGeminiBackend.summarizeTranscript(...) -> String`（內部轉發新方法取 `.text`）與既有 `TranscriptionEngine.finalizeVertexTranscript` `String` 重載，並於 `VertexAIGeminiBackend` 與 `GoogleAIStudioBackend` 對稱新增：
     `func summarizeTranscriptDetailed(_ transcript: String, workingDirectory: URL? = nil, logger: ((_ level: String, _ message: String) -> Void)? = nil) async throws -> CloudTranscriptionResult`（回傳之 `metadata` 標記 `isSummary = true`）。
   - 於 `TranscriptionEngine.runVertexAIPipeline` 的 `finalizeTranscript`：
     - 建立獨立摘要 `CloudSegmentBudget(limit: .seconds(300))` 與 `CloudNetworkRecoveryContext`，包覆 `GeminiGenerationRetry.run(..., fallbackPolicy: .disabled, maxRateLimitSends: 2, ...)`。
     - 依 `failoverState.route` 動態分派：`.primaryVertex` → `vertexAIBackend.summarizeTranscriptDetailed`（若遇 429 依相同雙層順序備援一次）；`.googleAIStudio(let stickyModelID)` → `googleAIStudioBackend.summarizeTranscriptDetailed`；`.backupVertex(let stickyModelID)` → `vertexAIBackend.summarizeTranscriptDetailed`（相容 `location`）。
     - 摘要成功時將其 `metadata`（`isSummary == true`）附加至 `PipelineResult.cloudSegmentMetadata`（計入總 Token 與預估金額，但被 `uniqueEffectiveModelIDs` / `uniqueEffectiveBackendTypes` 排除而不污染分段模型標籤）；摘要失敗維持 `vertex_summary_failed` 警告並保留完整逐字稿。

---

### 2.11 項目 11：Vertex GCS 上傳 HTTP 401 自動刷新、`GCloudAuthService` Single-Flight 併發去重與背景遠端清理強化

#### A. 問題根因與現況證據
1. `GCloudAuthService`（`Sources/RecordToTextCore/GCloudAuthService.swift:54, 155-284`）內部持有單一 `ProcessRunner`（同時僅容許一個子程序，重入立即拋 `ProcessRunnerError.alreadyRunning`）。當正式環境 `waitForCleanup == false` 時，前一段結束觸發的 `Task.detached` 背景 `deleteGCSObjectShielded`（`VertexAIGeminiBackend.swift:1207`）與前景下一段（或摘要）可能同時因 Token 過期呼叫 `authService.getAccessToken()`，撞上 `alreadyRunning` 使前景工作誤報認證失敗中斷。
2. `GCloudAuthService` 將 `gcloud auth print-access-token` 輸出固定快取 30 分鐘，但 CLI 可能回傳僅剩數分鐘效期的既有 Token。`sendGenerateContentRequest` 有 401 自動刷新，但先執行的 `uploadToGCS`（`VertexAIGeminiBackend.swift:1135-1157`）遇到 HTTP 401 時既不 `invalidateToken()` 也不刷新重試，直接使任務失敗並讓過期 Token 持續污染快取。
3. `waitForCleanup == false` 的背景遠端刪除（GCS 與 Files API）僅給 5 秒總預算且沿用可能剛發生傳輸錯誤的原 `urlSession`。

#### B. 實作規格
1. **`GCloudAuthService` Single-Flight 併發請求合併**（`Sources/RecordToTextCore/GCloudAuthService.swift`）：
   - 新增內部協調狀態（由 `lock` 或專用內部 `actor` 管理）：
     - `private var inFlightTokenRefresh: (id: UUID, task: Task<String, Error>)?`
     - `private var inFlightProjectLookup: (id: UUID, task: Task<String, Error>)?`
   - 當多個呼叫者同時呼叫 `getAccessToken(forceRefresh:)`：
     - 若 `!forceRefresh` 且快取有效，直接回傳快取。
     - 若已有 `inFlightTokenRefresh` 正在執行：若 `!forceRefresh`，直接等待該共享 `Task.detached` 的結果；若 `forceRefresh == true`，先等待當前 `inFlightTokenRefresh` 結束（避免與同一個 `ProcessRunner` 撞鎖），若該次刷新啟動時間早於本次 `forceRefresh` 請求時間則再發起一次受保護刷新。
     - **取消隔離**：底層執行 `runner.run` 的共享 Task 不隨單一呼叫者取消而中斷（僅在超過 `timeout` 時由 `ProcessRunner` watchdog 終止），個別呼叫者以 `try await withTaskCancellationHandler` 在自身取消時提前拋出 `GCloudAuthError.cancelled`，確保背景清理逾時取消絕不波及前景轉錄取 Token。
   - `getDefaultProjectID` 套用相同 Single-Flight 合併機制（若同時有 Token 與 Project 查詢需呼叫同一 `runner`，透過內部非同步串列佇列排隊執行 `runner.run`，徹底消除 `ProcessRunnerError.alreadyRunning`）。
2. **`uploadToGCS` 支援 HTTP 401 Token 自動刷新重試一次**（`Sources/RecordToTextCore/VertexAIGeminiBackend.swift:471-482, 515-525, 1085-1158`）：
   - 同步擴充呼叫鏈 `prepareAudioPart` → `uploadToGCS` 新增參數 `authService: GCloudAuthService` 與 `onTokenRefreshed: ((String) -> Void)? = nil`（外層 `transcribeDetailed` 傳入 `onTokenRefreshed: { tokenBox.value = $0 }`，確保刷新後的 Token 回寫至外層 `tokenBox` 供後續 `generateContent` 使用）。
   - 將單次上傳封裝為內部閉包 `performUpload(bearerToken: String)`；當收到 `httpResponse.statusCode == 401` 或捕捉到 `CloudHTTPFailure(status: 401, stage: .upload)` 時（限重試 1 次）：
     1. 呼叫 `authService.invalidateToken()`；
     2. 執行 `let refreshed = try await CloudBudgetContext.perform(stage: "auth") { try await authService.getAccessToken(forceRefresh: true) }`；
     3. 記錄 `CloudDiagnosticContext.current?.retry(.authenticationRefresh)` 並呼叫 `onTokenRefreshed?(refreshed)`；
     4. 改用 `refreshed` 重新執行一次 `performUpload`（含 `confirmUpload` 內之 `gcsMetadata` 一併使用 `refreshed`）。
3. **遠端暫存檔背景清理強化**（`VertexAIGeminiBackend.deleteGCSObjectShielded` & `GoogleAIStudioBackend.deleteRemoteFileShielded`）：
   - `deleteGCSObject` 與 `deleteRemoteFile` 新增選填參數 `session: URLSession? = nil`（預設 `nil` 回退 `self.urlSession`）。
   - 當 `waitForCleanup == false` 時：
     - 建立帶 `protocolClasses` 相容之獨立短效清理 Session：`let cleanupSession = GeminiTransportHelper.makeInteractiveProbeSession(protocolClasses: urlSession.configuration.protocolClasses, timeoutSeconds: 10)`，於 `Task.detached` 內 `defer { cleanupSession.finishTasksAndInvalidate() }` 並傳入 `session: cleanupSession`。
     - 清理總預算由 `.seconds(5)` 調整為 `.seconds(15)`；`deleteGCSObject` 若首次回傳 `http_401`，先 `authService.invalidateToken()` + `getAccessToken(forceRefresh: true)` 再重送一次 `DELETE`。

---

### 2.12 項目 12：雲端手動續跑／重試（`resendCloudJob` / `retryJob`）路由鎖定、設定相等性守衛與跨專案冷卻解鎖

#### A. 問題根因與現況證據
1. `SettingsView.onDisappear`（`SettingsView.swift:105`）每次關閉設定視窗皆無條件呼叫 `commitVertexLocationDraft()` → `viewModel.setSetting(\.vertexAILocation, to: resolved)`，而 `AppViewModel.setSetting`（`AppViewModel.swift:648-674`）未檢查新舊值是否相同，導致使用者只是打開設定頁看一眼「一般」再關掉，就會把 `explicitCloudSelectionChangedSinceStartup` 誤設為 `true` 並觸發多餘磁碟寫入。
2. `JobRowView.swift:772` 右鍵選單「**用原工作設定重試**」與 `AppViewModel.retryWithoutGlossaryPrompt()`（`1997`）皆呼叫 `retryJob(id, usingCurrentSettings: false, permittingMissingPrompt: ...)`，但 `AppViewModel.swift:1786-1788` 對所有雲端工作一律攔截轉給 `resendCloudJob(id)`——既弄丟了 `permittingMissingPrompt`，又在 `explicitCloudSelectionChangedSinceStartup == true`（或跨後端）時**拿目前工具列設定覆寫掉原工作設定**，完全違反按鈕文案。
3. 當父工作已有 `continuationPending == true` 的 `.queued` 子工作（如重啟恢復或前次寫盤重試後），使用者切換工具列後端／模型／思考強度再按「重送未完成片段」，`resendCloudJob` 第 `1888-1889` 行直接沿用舊 `queued` 子工作而完全忽略新選設定；反之重啟後若工具列早已停在另一模型／思考強度（同後端），使用者未再點選單直接按續跑，又因 `explicitCloudSelectionChangedSinceStartup == false` 跑回舊模型。
4. `CloudJobContinuation.swift:61-63, 69` 的 `switchedRoute` 漏檢 `vertexAIProjectID` 與 `geminiThinkingLevel`，換了另一個有配額的 GCP Project ID 按重送仍被迫睡眠等待舊專案的 `serverNotBefore`。

#### B. 實作規格
1. **`AppViewModel.setSetting` 相等性守衛與草稿預設值保護**（`Sources/RecordToTextApp/AppViewModel.swift:648-691` & `SettingsView.swift:963-989`）：
   - 在 `var updated = settings; updated[keyPath: keyPath] = value` 之後（非 `googleAIStudioAPIKey` 分支），立即檢查：
     ```swift
     guard updated != settings else { return }
     ```
     若設定值完全未變，不更新 `@Published settings`、不將 `explicitCloudSelectionChangedSinceStartup` 設為 `true`、不觸發 `synchronizeQueuedEngineSettings()` 亦不排程寫盤。
   - `SettingsView.commitOutputSuffixDraft()`：當 `viewModel.settings.outputFilenameSuffix == nil && sanitized == OutputNameBuilder.defaultFinalSuffix` 時不呼叫 `setSetting`（保持舊設定檔 `nil` 語意不被 `onDisappear` 改成 `Optional("_逐字稿")` 而誤觸寫盤）；`commitVertexLocationDraft()` 亦僅在正規化值與 `viewModel.settings.vertexAILocation` 不同時才呼叫 `setSetting`。
2. **明確區分 `CloudResendRouteMode` 與補齊 `permittingMissingPrompt` 傳遞**（`AppViewModel.swift` & `JobRowView.swift`）：
   ```swift
   enum CloudResendRouteMode {
       case automatic        // 主按鈕預設：本次啟動曾切換雲端路由／思考強度或跨雲端後端時套用當前設定，否則沿用原設定（相容 AppServiceRecoveryTests）
       case preserveOriginal // 「用原工作設定重試」與詞庫不支援重試：強制鎖定 original.snapshot
       case currentSettings  // 「改用目前雲端設定續跑／重送」：強制套用當前非 localQwen 之 settings
   }

   func resendCloudJob(
       _ requestedID: UUID,
       routeMode: CloudResendRouteMode = .automatic,
       permittingMissingPrompt: Bool = false
   )
   ```
   - `retryJob(_ id: UUID, usingCurrentSettings: Bool = false, permittingMissingPrompt: Bool = false)`：
     - 當 `!usingCurrentSettings && oldJob.snapshot.backendType != .localQwen` 時：呼叫 `resendCloudJob(id, routeMode: .preserveOriginal, permittingMissingPrompt: permittingMissingPrompt)`（忠實履行「用原工作設定重試」，且若有可用雲端檢查點仍能沿用已完成分段）。
     - 當 `usingCurrentSettings == true`（UI 文案為「**用目前設定建立新工作**」）：維持走既有 `enqueueValidatedJobs` 建立套用最新詞庫、錄音背景與輸出資料夾之全新 `.queued` 工作，不劫持為檢查點續跑。
   - 在 `JobRowView` 的右鍵 `contextMenuItems` **以及列尾 `⋯` `terminalOverflowMenu`**：當雲端終態／暫停工作之 `snapshot` 與目前工具列雲端設定（後端、模型、思考強度或 Vertex 專案／區域）不同且 `settings.backendType != .localQwen` 時，同時提供清楚的兩項：
     - 「改用目前雲端設定續跑／重試（`<引擎·模型·思考>`）」→ `resendCloudJob(job.id, routeMode: .currentSettings)`
     - 「用原工作設定重試（`<原引擎·原模型>`）」→ `resendCloudJob(job.id, routeMode: .preserveOriginal)`
     消除 App 重啟後未動選單但想用工具列當前模型續跑的盲區，且 100% 保持 `AppServiceRecoveryTests.swift:104-111` 既有預設測試通過。
   - 當 `permittingMissingPrompt == true` 時，`resendCloudJob` 將 `continuation.id` 插入 `allowMissingPrompt`。
3. **待啟動 `.queued` 續跑子工作原地更新（不破壞 `.preserveOriginal` 鎖定）**（`AppViewModel.swift:1888-1896`）：
   - 維持 `JobSnapshotEngineSettings.canUpdateQueuedEngine` 排除 `continuationParentJobID != nil`（避免使用者剛選「用原工作設定重試」排入佇列後又被工具列切換意外改寫，亦保持 `AppCredentialMigrationTests:48` 契約）。
   - 當使用者再次點擊「重送／續跑」使 `resendCloudJob` 命中第 `1888-1889` 行既有 `continuationPending == true` 的 `queued` 子工作（`original.cloudContinuationID`）時：**保留 `queued.id` 不變**（相容 `AppServiceRecoveryTests:219`），透過 `CloudJobContinuation.make(from: original, paths: paths, preferredCloudSettings: preferredCloudSettings)` 重新計算並原地覆寫 `jobs[queuedIndex]` 的 `snapshot`、`serviceRecovery`（切換專案／模型／後端時自動解除舊 `serverNotBefore`）、`resumeFromRecoveryDirectory` 與 `logLines`（並在 `permittingMissingPrompt == true` 時加入 `allowMissingPrompt`）。
4. **`CloudJobContinuation` 路由變更與冷卻繼承修正**（`Sources/RecordToTextCore/CloudJobContinuation.swift:61-83`）：
   - 定義配額／路由變更 `switchedQuotaRoute`：
     ```swift
     let normalizedTargetProject = targetSnapshot.vertexAIProjectID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
     let normalizedOriginalProject = original.snapshot.vertexAIProjectID?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
     let switchedQuotaRoute = targetSnapshot.backendType != original.snapshot.backendType
         || targetSnapshot.requestedModelID != original.snapshot.requestedModelID
         || (targetSnapshot.backendType == .vertexAI && (
             targetSnapshot.vertexAILocation != original.snapshot.vertexAILocation
             || normalizedTargetProject != normalizedOriginalProject
         ))
     let switchedSettings = switchedQuotaRoute
         || targetSnapshot.geminiThinkingLevel != original.snapshot.geminiThinkingLevel
     ```
   - 第 `69` 行僅在 `!switchedQuotaRoute` 時才繼承 `original.serviceRecovery?.serverNotBefore`（切換 GCP Project ID、Location、Model 或 Backend 後立即放行，不再無故等待舊端點冷卻）；第 `75` 行日誌以 `switchedSettings` 判斷並顯示含思考強度之目標設定摘要。
5. **更新過時 UI 提示文案**：修正 `SettingsView.swift:217` 與 `ToolbarModelMenu.swift:134`，改為「新加入與等待中的工作會套用最新選擇；雲端中斷工作切換引擎／模型後點重送亦可改用新設定續跑。」

---

### 2.13 項目 13：佇列與復原操作競態防護（暫停引導、復原目錄保護、本機續跑防重入、雲端續跑完成清理、切半保留休眠與最新快照）

#### A. 問題根因與現況證據
1. `queuePausedForRecovery == true` 時，`QueueActionBar` 的「開始轉文字」仍顯示可點擊，按下後 `startQueuedJobs()` 設 `manualDrainRequested = true`，但 `nextRunnableJobID`（`AppViewModel.swift:2495`）回傳 `nil` 靜默無反應；且若隨後執行「一鍵清除未成功項目」（`1143` 行因 `hasQueuedJobs` 未重置 `manualDrainRequested`），後續 `refreshEnvironment()` 會意外自動啟動佇列。
2. `deleteRecovery(for:)`（`2046`）與 `confirmDeleteRecoveryScanItem()`（`2222`）未檢查 `protectedRecoveryScope(for: jobs)`，可在續跑子工作排隊或執行中直接刪掉其正在讀寫的父工作 `Temp-Recovery/<parentUUID>`。
3. `resumeLocalQwenJobFromCheckpoint`（`1953-1988`）無防重入與父子 ID 綁定，連點兩次會排入兩筆共用同一復原目錄的工作，第一筆完成刪目錄後第二筆全量重跑且父列按鈕殘留。
4. 雲端續跑子工作完整完成（`.complete`）後未清理祖先工作的 `Temp-Recovery/<ancestorUUID>`，私密片段文字永久殘留且下次啟動誤觸復原掃描提示。
5. 先勾選「完成後讓電腦休眠」再點「切分再依序轉」，`prepareAndSplitQueuedJob`（`1508, 1539, 1547`）以兩筆新 UUID 取代原 UUID 時觸發 `QueueCompletionSleepCoordinator.refresh:123` 誤判工作消失而靜默關閉休眠，且 `await ffprobe` 返回後用舊值拷貝 `job.snapshot` 覆寫掉等待期間使用者切換的模型／思考強度，亦未阻擋切分進行中的併發啟動。

#### B. 實作規格
1. **`queuePausedForRecovery` 明確引導與 `manualDrainRequested` 安全重置**：
   - `AppViewModel.startQueuedJobs()`（`1718-1722`）：若 `!continuationInFlight.isEmpty`（重送剛按、正在背景 `flushJobPersistence` 的數十毫秒瞬態視窗）則直接 `return` 不彈窗；若 `jobs.contains(where: \.isCloudRecoveryPaused) && nextRunnableJobID == nil`，**不設定 `manualDrainRequested = true`**，改彈出 `UserFacingAlert(title: "請先處理暫停中的雲端工作", message: "目前有雲端工作因連線或服務限流暫停中。請先對該工作點「重送未完成片段」或「取消」，佇列中的其他待轉工作即可開始執行。")`。
   - `QueueActionBar.swift:46-76`：當 `viewModel.jobs.contains(where: \.isCloudRecoveryPaused)` 為真時，狀態列明確顯示警示文字「佇列暫停中：請先重送或取消上方暫停的雲端工作」。
   - `cleanUpUnsuccessfulJobsAndResidualFiles()`（`1141-1147`）：只要 `activeJobID == nil && queueTask == nil`，清除後一律將 `manualDrainRequested = false` 重置。
2. **復原資料刪除保護（防止刪除使用中檢查點）**：
   - 於 `AppViewModel` 新增 `func isRecoveryDirectoryInUse(for job: TranscriptionJob) -> Bool`：檢查是否有任何非終態工作（`!other.stage.isTerminal`）的 `id == job.id` 或標準化 `other.resumeFromRecoveryDirectory` 等於標準化 `job.failure?.recoveryDirectory`。
   - 在 `deleteRecovery(for:)`、`confirmDeleteRecoveryScanItem()` 與 `confirmBulkCleanupNonRecoverable()` 刪除前強制檢查 `isRecoveryDirectoryInUse` / `isRecoveryItemProtected(..., scope: protectedRecoveryScope(for: jobs))`；若受保護則拒絕刪除並彈出提示，且 `JobRowView` 對 `viewModel.isRecoveryDirectoryInUse(for: job)` 為真時停用「刪除保留資料…」。
3. **本機 Qwen `resumeLocalQwenJobFromCheckpoint` 防重入、二代續跑目錄傳承與祖先清理收斂**：
   - 新增 `func localResumeStatus(_ id: UUID) -> String?`（對齊 `cloudResendStatus`）：沿 `continuationJobID` 鏈檢查若已有 `.queued` 子工作回傳 `"已排入續跑"`、執行中回傳 `"正在續跑…"`、已完成（`continuationCompleted == true`）回傳 `"續跑已完成"`。
   - `resumeLocalQwenJobFromCheckpoint(_ requestedID: UUID)` 比照 `resendCloudJob` 沿 `continuationJobID` 鏈定位至最新終態節點 `oldJob`，檢查 `guard localResumeStatus(requestedID) == nil, !isRecoveryDirectoryInUse(for: oldJob) else { return }`；建立 `resumed` 時設定 `resumed.continuationParentJobID = oldJob.id`、`jobs[index].continuationJobID = resumed.id`、`jobs[index].continuationCompleted = false`。
   - **二代續跑取消／重啟保護**：`AppViewModel.localChunkRecoveryFailure`（`2918-2943`）與 `AppViewModel.init` 中斷恢復（`344-364`）優先檢查該工作關聯之受管 `resumeFromRecoveryDirectory`（若無才回退 `paths.tempRecovery/<job.id>`），確保續跑子工作（`Child1`）中途再次被取消或遇到 App 重啟時仍保留原 `recoveryDirectory` 可繼續續跑。
   - **單次持久化 Flush 後清理祖先 `Temp-Recovery` 目錄**：在 `acceptCompletedResult`（`2730-2743`）當續跑子工作以 `resolvedOutputCompleteness == .complete` 完成時，於**單次** `persistJobs()` + `try await flushJobPersistence()` **之前**一併標記祖先鏈 `continuationCompleted = true`、記錄待刪受管 `Temp-Recovery/<ancestorUUID>` 清單並將祖先 `failure?.recoveryDirectory` / `partialTranscriptPath` 設為 `nil`（保持 `persistenceRevision` 僅遞增 1 次，相容 `AppServiceRecoveryTests:178,250` 休眠倒數）；待 `flushJobPersistence()` **成功返回後**執行磁碟 `removeItem`（若 `flushJobPersistence()` 失敗則還原記憶體內祖先 `failure` 路徑、不刪磁碟目錄）。`StartupInventory.recoveryReport` 新增選填預設參數 `completedAncestorDirectoryPaths: Set<String> = []` 排除自動彈窗誤報（手動開啟「復原掃描…」仍誠實呈現磁碟實際殘留）。
4. **音檔切半（`prepareAndSplitQueuedJob`）休眠繼承、快照保鮮與併發鎖定**：
   - 於 `QueueCompletionSleepCoordinator`（`QueueCompletionSleepCoordinator.swift:103`）新增：
     ```swift
     func replaceWork(_ oldID: UUID, with newIDs: [UUID]) {
         guard isEnabled, outcomes.removeValue(forKey: oldID) != nil else { return }
         guard !newIDs.isEmpty else { setEnabled(false, jobs: []); return }
         for newID in newIDs {
             knownJobs.insert(newID)
             outcomes[newID] = .pending
         }
     }
     ```
   - 在 `AppViewModel.prepareAndSplitQueuedJob`（`1535-1555`）：
     1. `await AudioProbeService(...).probe(...)` 返回後，重新由 `let latestJob = jobs[index]` 讀取最新 `latestJob.sourcePath` 與 **`latestJob.snapshot`** 建立 `splitJobs`（不沿用 `await` 前擷取的過期 `job.snapshot`）。
     2. 在 `jobs.replaceSubrange(index...index, with: splitJobs)` **之前**先呼叫 `queueSleep.replaceWork(id, with: splitJobs.map(\.id))`（使 `jobs` `didSet` 觸發 `refreshQueueSleep()` 時所有新切片 UUID 已在 `outcomes` 內，休眠設定無縫延續）。
     3. `nextRunnableJobID`（`2493-2499`）過濾條件加上 `!splittingJobIDs.contains($0.id)`；`QueueActionBar` 在 `!viewModel.splittingJobIDs.isEmpty` 時停用「開始轉文字」與「切分再依序轉」按鈕並顯示「正在切分音檔…」。

---

### 2.14 項目 14：除錯資訊／復原複製私密路徑去識別化，以及 `settings.json` 損毀隔離保護與啟動寫盤收斂

#### A. 問題根因與現況證據
1. `RecentJobSummary` 的 `JobDebugClipboard.dump(_ summary:)` 已嚴格去識別化（`JobDebugClipboardTests.swift:54-66`），但主視窗清單最常被使用者點擊回報問題的 `JobDebugClipboard.dump(_ job:)`（`Sources/RecordToTextApp/MainWindow/JobDebugPanel.swift:202-203, 211, 239`）卻明文輸出 `檔名：\(job.displayName)`、`來源：\(job.sourcePath)`（暴露 macOS 使用者名稱、客戶／受訪者資料夾階層與錄音檔名），並原樣輸出可能含完整路徑的 `technicalDetails` 與 `logLines`；`RecoveryScanView.swift:322-327`「複製復原資訊」同樣輸出明文 `sourcePath` 與 `directoryPath`。
2. `Sources/RecordToTextApp/AppViewModel.swift:231-246` 在 `settings.json` 或 `glossaries.json` 解碼失敗時，未像 `LenientCollectionLoader` 先搬移 `.corrupt-<timestamp>` 隔離備份，也無寫入阻擋旗標；緊接著第 `392, 431-435` 行 `beginCredentialLoading` 完成 Keychain 讀取（約數十毫秒）後**無條件執行 `persistSettings()` 與 `persistJobs()`**，直接將磁碟上原本可人工救援的 `settings.json` 覆寫為出廠預設值，也在每次正常啟動造成多餘磁碟寫入與 `persistenceRevision` 遞增。此外第 `261-277` 行在 `recoveredJournal != nil` 時仍多餘解析 `recent-jobs.json` / `job-ledger.json`，可能誤彈假損毀警告。

#### B. 實作規格
1. **`JobDebugClipboard.dump(_ job:)` 與 `RecoveryScanView` 私密路徑遮罩**（`JobDebugPanel.swift` & `RecoveryScanView.swift`）：
   - `JobDebugClipboard.dump(_ job: TranscriptionJob)`：
     - 移除 `檔名：\(job.displayName)` 與 `來源：\(job.sourcePath)` 兩行明文；改輸出不含檔名之 `來源格式：\(Self.redactedSourceFormat(for: job.sourcePath))`（例如 `.m4a`、`.mp3`、`.wav`；無副檔名時輸出 `（無副檔名）`）。
     - 新增純函式 `static func redactPaths(in text: String, job: TranscriptionJob) -> String`：
       - 收集需遮罩之敏感字串對（過濾空字串與根目錄 `"/"`，按字串長度由長到短排序替換，避免子路徑截斷）：
         1. `job.sourcePath` → `<source>`
         2. `job.outputPath` → `<output>`、`job.rawOutputPath` → `<raw-output>`
         3. `job.failure?.partialTranscriptPath` → `<partial-transcript>`、`job.failure?.recoveryDirectory` → `<recovery-dir>`
         4. 若 `!job.snapshot.outputDirectory.isEmpty && job.snapshot.outputDirectory != "/tmp"`：`job.snapshot.outputDirectory` → `<output-dir>`
         5. `NSHomeDirectory()` → `<home>`、`NSTemporaryDirectory().trimmingCharacters(in: CharacterSet(charactersIn: "/"))`（以 `/var/folders/...` 或 `NSTemporaryDirectory()` 完整前綴匹配）→ `<tmp>`
         6. 來源檔名與推導輸出檔名：含副檔名之完整檔名 `sourceLastComponent`（當含副檔名且長度 `>= 3`）及推導輸出檔名（`\(stem)\(outputSuffix).txt`）直接替換為 `<source-file>`；**無副檔名裸 `stem` 僅在長度 `>= 4`（或含非 ASCII 字元且長度 `>= 3`）、非純數字／時間碼且不屬於固定系統日誌保留詞時**才替換，防止 `01.m4a`、`20.m4a`、`開始.wav` 誤改壞 `HTTP 200`、時間戳或既有測試字尾。
       - 套用於 `dump(_ job:)` 輸出的 `failure.userMessage`、`failure.technicalDetails`、`diagnostics.debugSummary` 與 `job.logLines`（不修改記憶體內 `job.logLines` 原文與畫面內展開檢視 `expandedContent(for: job)`，確保既有 `JobDebugClipboardTests` 全數通過）。
   - `RecoveryScanView` 右鍵「複製復原資訊」同步移除明文 `sourcePath`，並對 `item.summary`、`item.detail`（含 `metadata.technicalError`）與 `item.directoryPath` 全部套用 `item.sourcePath`、`NSHomeDirectory()` 與系統暫存根目錄遮罩。
2. **`settings.json` / `glossaries.json` 損毀隔離保護與啟動寫盤收斂**（`Sources/RecordToTextApp/AppViewModel.swift`）：
   - 新增旗標 `private var settingsPersistenceLoadBlocked = false` 與 `private var glossaryPersistenceLoadBlocked = false`（被阻擋時 `persistSettings()` 回傳 `false` 不寫盤）。
   - 於 `init` 讀取 `settingsRepository.load` 失敗時（`235-238`）：
     - **區分 JSON 解碼損毀與系統 I/O 錯誤**（對齊 `LenientCollectionLoader:158`）：僅當錯誤為 **`DecodingError`** 且 `fileManager.fileExists(atPath: paths.settings.path)` 時，呼叫 `let backup = LenientCollectionLoader.quarantine(url: paths.settings, fileManager: fileManager)`；若 `backup != nil` 則提示原檔已備份為 `\(backup!)` 並允許後續儲存新設定；若 `backup == nil` **或錯誤為非 `DecodingError`（如檔案權限／I/O 暫時鎖定）**，保留原檔不動並設 `settingsPersistenceLoadBlocked = true` 拒絕覆寫原檔。
     - 對 `glossaryRepository.load` 失敗（`243-246`）套用完全相同的 `DecodingError` 判斷、`quarantine` 與 `glossaryPersistenceLoadBlocked` 保護。
   - 於 `init` 讀取工作紀錄時（`248-278`）：
     - 當 `let recoveredJournal` 成功返回非 `nil` 時，直接使用 `recoveredJournal.recentJobs` 與 `recoveredJournal.jobs`，**不再呼叫** `LenientCollectionLoader.loadRecentJobs` 與 `loadJobLedger`（僅於 `recoveredJournal == nil && !jobPersistenceLoadBlocked` 即首次無 journal 遷移舊檔時才呼叫 `LenientCollectionLoader`）。
   - 於 `beginCredentialLoading`（`425-435`）：
     - `.success` 分支：僅當 `legacySettingsCredentialMigrationPending` 為真時才呼叫 `self.persistSettings()`；僅當 `legacyLedgerCredentialMigrationPending` 為真時才呼叫 `self.persistJobs()`。
     - `.failure` 分支：移除無條件的 `self.persistJobs()`。

---

### 2.15 項目 15：設定頁「測試連線」取消重置、API Key 草稿保護、本機長駐 Helper 取消回收／每段 Metal 快取釋放，以及受管理 Runtime 驗證補齊

#### A. 問題根因與現況證據
1. `Sources/RecordToTextApp/Sheets/SettingsView.swift:1048-1139`：在「測試連線」執行中關閉設定視窗，`onDisappear` 取消 `apiKeyTestTask` / `vertexAuthTestTask`，而 Task 內 `guard !Task.isCancelled else { return }` 與 `catch is CancellationError { return }` 直接退出，未把 `isTestingAPIKey` / `isTestingVertexAuth` 設回 `false`。因 macOS `Settings` Scene 重開會保留 `@State`，Spinner 永遠轉動、測試按鈕在重啟 App 前永久 disabled。
2. `SettingsView.swift:264-288, 249-253`：`SecureField("Gemini API Key")` 無 `.onSubmit`，貼上新 Key 未按「儲存到 Keychain」就點「執行環境檢查…」或關閉視窗會靜默丟棄新 Key（且 `AppViewModel.setGoogleAIStudioAPIKey` 在 `@MainActor` 同步呼叫 Keychain I/O 可能短暫卡住 UI）。
3. `Sources/RecordToTextCore/ASRBackend.swift:926-929`：`HelperASRBackend.cancelCurrentJob()` 只對 `persistentSession` 送出 `SIGINT` 而未呼叫 `recyclePersistentSession()` 清空引用，取消後立刻啟動下一筆本機工作會拿到垂死程序導致 `Broken pipe` / exit 130；且 `qwen_asr_mlx_runner.py:1391-1435` 的 `--server` 迴圈在同模型每段完成後未執行 `gc.collect()` 與 `mx.clear_cache()`，長錄音多段連續推論會累積數 GB Metal 快取。
4. `Sources/RecordToTextApp/AppViewModel.swift:1515-1518`（佇列切半 `ffprobe`）與 `3123-3155`（模型下載 `python`）直接取 `runtimeCandidate()` 執行，當 `developerMode == false` 且落入 `Application Support/record-to-text/Runtimes/current/bin` 時繞過了 `RuntimeEnvironment.resolve` 的受管理元件簽章驗證。

#### B. 實作規格
1. **`SettingsView`「測試連線」取消與視窗關閉狀態重置**（`SettingsView.swift`）：
   - 新增 `@State private var apiKeyTestGeneration = UUID()` 與 `@State private var vertexAuthTestGeneration = UUID()`。
   - 在 `onDisappear` 取消 `apiKeyTestTask` 與 `vertexAuthTestTask` 時，**同步將 `isTestingAPIKey = false`、`isTestingVertexAuth = false` 設回 `false`**；並在兩個測試 Task 內部透過比對 `generation` 確保被取消的舊 Task 不會覆寫新狀態，且 `CancellationError` 分支於 `MainActor.run` 若 `generation` 仍為當前值時亦保底設回 `false`。
2. **Google AI Studio API Key 草稿防丟失與共用串列佇列非同步 Keychain I/O**（`SettingsView.swift` & `AppViewModel.swift`）：
   - 於 `AppViewModel` 建立單一共用串列佇列 `private let credentialIOQueue = DispatchQueue(label: "record-to-text.credential-io", qos: .userInitiated)`，統一承載 `beginCredentialLoading`、`setGoogleAIStudioAPIKey` 與 `clearGoogleAIStudioAPIKey`（含清除失敗回滾 `saveAPIKey(previousAPIKey)`）對 `credentialStore` 的讀寫（透過 `withCheckedContinuation` 回傳 `Result`），既避免 Keychain 彈窗阻塞 `@MainActor`，亦確保 `AppCredentialMigrationTests` 之非鎖定 `FakeCredentialStore` 完全執行緒安全。
   - `SettingsView` 之 `SecureField("Gemini API Key", ...)`：
     - 加上 `.onSubmit`：當草稿非空且有變更時自動觸發儲存。
     - 當 `normalizedAPIKeyDraft != normalizedInMemoryAPIKey` 時，在欄位下方顯示狀態提示（新輸入非空草稿顯示「尚未儲存，按 Return、關閉視窗或點儲存即寫入 Keychain」；清空草稿則提示「請按『清除』以從 Keychain 移除已存金鑰」）。
     - 在「執行環境檢查…」按鈕（`249`）與 `onDisappear` 關閉設定視窗時：若 `let draft = normalizedAPIKeyDraft, draft != normalizedInMemoryAPIKey`（非空新 Key 草稿），自動先 `await viewModel.setGoogleAIStudioAPIKey(draft)` 再刷新環境檢查（空白草稿不自動清除，防止誤清空既有憑證）。
   - 同步補齊 `SettingsView.swift:110-129` 遺漏的 `viewModel.settings.customPythonPath`、`customHelperPath`、`customGCloudPath`、`outputFilenameSuffix` `.onChange` 草稿同步，使「環境檢查 → 切換開發 Runtime」重設路徑後返回設定頁即時反映最新狀態。
3. **本機長駐 Helper 取消即回收與每段完成後釋放 MLX Metal 暫存**（`ASRBackend.swift` & `qwen_asr_mlx_runner.py`）：
   - `HelperASRBackend.cancelCurrentJob()`（`Sources/RecordToTextCore/ASRBackend.swift:812-819, 926-929`）：
     改為呼叫 `recyclePersistentSession()`（在 `sessionLock` 內原子將 `persistentSession = nil` 取出 `oldSession` 後，依序呼叫 `oldSession?.cancel()` 立即解除等待中的 continuation 並送出中斷，再呼叫 `oldSession?.stop()`）與 `runner.cancelCurrent()`。確保任何後續請求呼叫 `persistentSessionForRequest` 時必定建立全新 Python helper 程序。
   - `qwen_asr_mlx_runner.py`：
     抽取共用函式 `release_mlx_transient_cache()`（先執行 `gc.collect()`，再優先呼叫 `mx.clear_cache()`，僅於無 `clear_cache` 屬性時 fallback `mx.metal.clear_cache()`，並以 `try/except Exception: pass` 相容無 MLX 單測環境，**保留 `_MODEL_CACHE` 已載入權重不卸載**），於 `serve()` 迴圈（`1400-1435`）每筆單段轉錄請求結束的 `finally:` 區塊執行一次。
4. **模型下載與佇列切半補齊受管理 Runtime 信任鏈驗證**（`AppViewModel.swift` & `RuntimeEnvironment.swift`）：
   - 於 `RuntimeEnvironment`（`Sources/RecordToTextCore/RuntimeEnvironment.swift:318-376`）對齊既有 `resolve` 的 `releaseRuntimeVerifier` 契約公開單元件解析方法：
     ```swift
     public static func resolveComponent(
         _ component: RuntimeComponent,
         paths: ApplicationPaths,
         settings: AppSettings,
         bundledHelperURL: URL?,
         bundledFFmpegURL: URL? = nil,
         bundledFFprobeURL: URL? = nil,
         includeSystemAudioTools: Bool = true,
         developerRuntimeDiscovery: DeveloperRuntimeDiscovery? = nil,
         releaseRuntimeVerifier: ((ResolvedRuntime) throws -> Void)? = nil,
         fileManager: FileManager = .default
     ) throws -> URL
     ```
     - 若檔案不存在或不可執行，拋出 `RuntimeEnvironmentError.missingComponents([component])`。
     - 若 `runtime.managedComponents.contains(component)`（即 `developerMode == false` 且落入 `Application Support/record-to-text/Runtimes/current/bin/*`）：執行與 `RuntimeEnvironment.resolve`（`:363-374`）完全相同的 fail-closed 檢查——`releaseRuntimeVerifier == nil` 時拋出 `.releaseRuntimeNotVerified`，驗證拋錯時包裝為 `.releaseRuntimeVerificationFailed`；反之內嵌 `Contents/Helpers/ffprobe`、Homebrew `ffprobe` 或 `developerMode == true` 開發 Python 不屬 `managedComponents`，正常回傳 URL。
   - `AppViewModel.prepareAndSplitQueuedJob`（取 `.ffprobe`）與 `AppViewModel.performModelDownload`（取 `.python`）一律改透過 `RuntimeEnvironment.resolveComponent(...)` 取得可信 URL；`AppViewModel.modelDownloadEnvironment` 新增選填 `pythonURL: URL? = nil`（預設 `nil` 回退 `runtimeCandidate().python` 以相容 `OptimizationSpec20261125Tests:739`），由 `performModelDownload` 傳入已驗證之 `pythonURL`。

---

## 3. 逐檔修改清單（File-by-File Change Plan）

| 動作 | 檔案路徑（相對專案根目錄） | 目標型別／函式／區塊 | 修改重點摘要 | 對應項目 |
| :---: | :--- | :--- | :--- | :---: |
| 修改 | `Config/version.env` | `DEFAULT_BUILD_NUMBER` | 由 `25` 遞增至 `26` | 全域 |
| 修改 | `Sources/RecordToTextCore/TranscriptionEngine.swift` | `shouldFailoverFromAIStudioToBackupVertex`、`transcribeVertexSegmentWithFailover`、`runOnAIStudio`、`runOnBackupVertex`、`runVertexAIPipeline`、`freezeLocalCheckpointV2`、`preserveRecoveryData` | 過濾 AI Studio `MAX_TOKENS`/期限/斷網/安全錯誤不誤降級；跨模型備援對齊目標模型預設思考強度與相容區域；保留跨路由 `requestedModelID` 與累計重試次數；全文摘要跟隨有效路由並納管重試與 Token；續跑 v2 `identityDigest` 與 `recovery.json` `jobID` 對齊 | `01`, `04`, `09`, `10` |
| 修改 | `Sources/RecordToTextCore/CloudJobContinuation.swift` | `CloudJobContinuation.make` | 移除 `partialTranscriptPath != nil` 對已完成分段的誤判；`switchedQuotaRoute` 補入 `vertexAIProjectID` 解除跨專案舊冷卻，`switchedSettings` 補入 `geminiThinkingLevel` | `02`, `12` |
| 修改 | `Sources/RecordToTextCore/AudioSegmentation.swift` | `CloudAdaptiveSegmentPlanner.splitBoundary` | 新增最短靜音門檻（`0.35s`）與中點搜尋視窗（`15%`、夾限 `30s–120s`）及等距決定性選擇 | `03` |
| 修改 | `Sources/RecordToTextCore/LocalCheckpointValidator.swift` | `containsUsableCheckpointV2`、`detectLegacyV1` | 新增 v2 檢查點結構驗證；`detectLegacyV1` 改呼叫 `containsUsableV1Checkpoint` 避免誤判 v2 目錄 | `04` |
| 修改 | `Sources/RecordToTextCore/LocalChunkCheckpoint.swift` | `containsUsableV1Checkpoint`、`containsUsableCheckpoint` | 保留 v1 專用偵測並整合 v2 `containsUsableCheckpointV2` 雙軌可用性判定 | `04` |
| 修改 | `Sources/RecordToTextCore/LocalSilenceValidation.swift` | `load(layout:manifest:identity:fileManager:)` | 補上選填 `fileManager` 參數供 v2 檢查點驗證傳遞 | `04` |
| 修改 | `Sources/RecordToTextCore/LocalCheckpointManifest.swift` | `LocalIdentityDocument.isResumeCompatible(with:)` | 定義僅比對 `schemaVersion`、`source` 音訊身分、`normalizationProfile` 與 `inference.digest` 之續跑相容契約 | `04` |
| 修改 | `Sources/RecordToTextCore/LocalCheckpointPlanner.swift` | `openOrFreeze` | 既有計畫載入改用 `isResumeCompatible(with:)`，回傳磁碟凍結之 `effectiveIdentity`（`loaded.document`） | `04` |
| 修改 | `Sources/RecordToTextApp/Resources/qwen_asr_mlx_runner.py` | `transcribe_v2`、`release_mlx_transient_cache`、`serve` | v2 已驗證靜音 leaf 回吐 Prompt 不再誤觸全域 `prompt_echo_only`（v1 維持 fail-closed）；`serve()` 每筆請求 `finally` 釋放 Python GC 與 MLX 快取 | `05`, `15` |
| 修改 | `Sources/RecordToTextCore/OutputContractValidator.swift` | `hasPromptEcho`、`hasLeadingGlossaryEcho`、`isGlossaryListSeparator`、`isGlossaryBlockTerminator` | 統一 `MM:SS` 時間標題正則；移除 `:：` 詞間分隔符；`2–3` 詞短詞庫後方緊接同句對話時不誤判為詞庫回吐 | `06` |
| 修改 | `Sources/RecordToTextApp/Resources/qwen_asr_chunking.py` | `remove_prompt_echo` | 與 Swift 對齊移除 `:：` 分隔並保護 `2–3` 詞短詞庫首句自然對話前綴 | `06` |
| 修改 | `Sources/RecordToTextCore/CloudTranscriptionModels.swift` | `CloudTranscriptionMetadata`、`CloudOutputTruncatedError`、`CloudTranscriptionMetadataAggregator` | 新增選填 `effectiveBackendType`、`discardedTruncatedUsage`、`isSummary`，支援跨後端歸屬與截斷／摘要計費 Token 彙總 | `09`, `10` |
| 修改 | `Sources/RecordToTextCore/GeminiResponseMetadataParser.swift` | `parseUsage(from:)`、`parseUsage(fromJSON:)` | 公開獨立 `CloudUsageMetadata` 解析供 `MAX_TOKENS` 截斷回應提取已計費 Token | `09` |
| 修改 | `Sources/RecordToTextCore/CloudRecordingContext.swift` | `redactedError` | 重新包裝 `CloudOutputTruncatedError` 時完整保留 `usage: error.usage` | `09` |
| 修改 | `Sources/RecordToTextCore/Models.swift` | `JobSnapshot`、`RecentJobSummary` | `JobSnapshot` 新增選填 `geminiThinkingLevelsByModel`（同步更新 `CodingKeys`、`withGoogleAIStudioAPIKey`）與 `effectiveThinkingLevel(forModelID:)`；`RecentJobSummary` 新增選填 `effectiveBackendTypes` | `01`, `09` |
| 修改 | `Sources/RecordToTextCore/JobSnapshotEngineSettings.swift` | `withEngineSettings`、`withCloudContinuationSettings` | 同步傳遞正規化之 `geminiThinkingLevelsByModel` | `01`, `12` |
| 修改 | `Sources/RecordToTextCore/GoogleAIStudioBackend.swift` | `transcribeDetailed`、`sendGenerateContentRequest`、`summarizeTranscriptDetailed`、`deleteRemoteFileShielded`、`deleteRemoteFile` | 支援 `requestedModelIDOverride`/`priorRetryCount`/`routeFallbackReason`；捕捉截斷錯誤附加 `usage`；新增全文摘要支援；背景清理獨立短效 Session 與 15s 預算 | `09`, `10`, `11` |
| 修改 | `Sources/RecordToTextCore/VertexAIGeminiBackend.swift` | `transcribeDetailed`、`prepareAudioPart`、`compatibleLocation`、`summarizeTranscriptDetailed`、`uploadToGCS`、`deleteGCSObjectShielded`、`deleteGCSObject` | `gcloud` 前預檢區域相容性與備援自動回退 `global`；捕捉截斷錯誤附加 `usage`；新增 `summarizeTranscriptDetailed`；`prepareAudioPart`/`uploadToGCS` 與背景 `DELETE` 支援 HTTP 401 Token 自動刷新 | `09`, `10`, `11` |
| 修改 | `Sources/RecordToTextCore/GCloudAuthService.swift` | `getAccessToken`、`getDefaultProjectID` | 加入 Single-Flight 併發請求合併與非同步串列 `ProcessRunner` 保護，根除 `alreadyRunning` 競態 | `11` |
| 修改 | `Sources/RecordToTextCore/CloudJobDiagnostics.swift` | `CloudAttemptDiagnostic` / `CloudDiagnosticCollector` | 記錄 `MAX_TOKENS` 捨棄嘗試之 Token 用量供分段診斷展示 | `09` |
| 修改 | `Sources/RecordToTextCore/ASRBackend.swift` | `HelperASRBackend.cancelCurrentJob` | 取消時立即呼叫 `recyclePersistentSession()` 切斷垂死持久程序引用 | `15` |
| 修改 | `Sources/RecordToTextCore/RuntimeEnvironment.swift` | `resolveComponent` | 新增單一 Runtime 元件信任鏈解析 API，攔截未驗證受管理目錄執行檔 | `15` |
| 修改 | `Sources/RecordToTextCore/StartupInventory.swift` | `recoveryReport` | 排除 `continuationCompleted == true` 已結案祖先工作之殘留復原目錄誤報 | `13` |
| 修改 | `Sources/RecordToTextApp/AppViewModel.swift` | `init`、`beginCredentialLoading`、`setSetting`、`setGoogleAIStudioAPIKey`、`startQueuedJobs`、`retryJob`、`resendCloudJob`、`resumeLocalQwenJobFromCheckpoint`、`deleteRecovery`、`prepareAndSplitQueuedJob`、`acceptCompletedResult`、`performModelDownload` | `recentJobLimit` 改走 `pruneHistoryIfNeeded()`；`setSetting` 相等性守衛；`CloudResendRouteMode` 分離原設定重試與工具列續跑；待啟動續跑子工作同步；暫停佇列明確提示；復原目錄使用中禁刪、本機續跑防重入、雲端續跑完成清理父目錄；切半保鮮快照與休眠轉移；`settings.json`/`glossaries.json` 損毀隔離與啟動寫盤收斂；非同步 Keychain 寫入；補齊 `resolveComponent` | `07`, `12`, `13`, `14`, `15` |
| 修改 | `Sources/RecordToTextApp/QueueCompletionSleepCoordinator.swift` | `replaceWork(_:with:)` | 佇列工作切分為多筆切片時無縫轉移待完成休眠追蹤 UUID | `13` |
| 修改 | `Sources/RecordToTextApp/MainWindow/JobModelDisplayHelper.swift` | `displayBackendAndModel`、`fallbackTooltip` | 支援顯示 `Vertex AI → AI Studio` 跨後端跳轉標示與備援說明 tooltip | `09` |
| 修改 | `Sources/RecordToTextApp/MainWindow/JobDebugPanel.swift` | `JobDebugClipboard.dump(_ job:)`、`redactPaths` | 移除明文 `displayName`/`sourcePath`，統一遮罩錯誤訊息與日誌內之本機私密路徑與檔名 | `14` |
| 修改 | `Sources/RecordToTextApp/MainWindow/JobRowView.swift` | 重試／續跑按鈕與右鍵選單、刪除復原按鈕狀態 | 區分「用原工作設定重試」與「改用目前雲端設定續跑」；本機續跑顯示防重入狀態；續跑進行中停用父列刪除復原按鈕 | `12`, `13` |
| 修改 | `Sources/RecordToTextApp/MainWindow/QueueActionBar.swift` | 狀態提示與按鈕 `disabled` 條件 | `queuePausedForRecovery` 時顯示明確引導提示；`!splittingJobIDs.isEmpty` 時停用開始與切分按鈕 | `13` |
| 修改 | `Sources/RecordToTextApp/Sheets/RecoveryScanView.swift` | 複製復原資訊選單 | 移除明文 `sourcePath` 並遮罩家目錄與系統暫存路徑 | `14` |
| 修改 | `Sources/RecordToTextApp/Sheets/SettingsView.swift` | `testGoogleAIStudioAPIKey`、`testVertexAIAuthentication`、`googleAIStudioCredentialsSection`、`onDisappear`、`.onChange` | 視窗關閉取消測試時重置 `isTesting*`；API Key 支援 `.onSubmit`、未儲存提示與環境檢查／關視窗自動寫入非空新 Key；補齊自訂路徑 `.onChange` 同步與續跑說明文案 | `12`, `15` |
| 修改 | `Sources/RecordToTextApp/MainWindow/ToolbarModelMenu.swift` | 工具列提示文案 | 對齊跨後端／跨模型手動續跑說明文案 | `12` |
| 修改 | `.gitignore` | `runtime/macos-x86_64/*` | 新增忽略 `runtime/macos-x86_64/bin/` 與 `runtime/macos-x86_64/downloads/`，確保通過 `scripts/repo-hygiene.sh` 10 MiB 門檻 | `08` |
| 修改 | `scripts/fetch-bundled-ffmpeg.sh` | 多架構下載、二進位 SHA-256 驗證與壞檔重抓 | 支援 `TARGET_ARCHS=arm64|x86_64|universal`（Intel 對應上游 `macos/amd64`）、驗證解壓後 binary SHA-256、損壞 zip 自動刪除重抓並寫入授權標記 | `08` |
| 修改 | `scripts/build-app.sh` | Helpers 打包區段 | `UNIVERSAL=1` 時以 `lipo -create` 合併雙架構 `ffmpeg`/`ffprobe` 並寫出外部旁側 `${APP_PATH}.ffmpeg-license` | `08` |
| 修改 | `scripts/sign-app.sh` | 正式發佈簽署前檢查 | 當旁側 `${APP_PATH}.ffmpeg-license` 存在且為 `gpl-dev-only` 而未設定 `ALLOW_GPL_FFMPEG_DISTRIBUTION=1` 時阻擋誤簽公證發佈包 | `08` |
| 修改 | `scripts/clean-development.py` | `candidates` 清單 | 補入清理 `runtime/macos-x86_64/downloads` 快取目錄 | `08` |
| 新增／修改 | `Tests/RecordToTextCoreTests/*`、`Tests/qwen_asr_*.py` | 對應單元測試與整合測試 | 完整覆蓋 `AC-01`～`AC-15` 所有正常、邊界與回歸情境（詳見第 5 章） | `01`–`15` |

---

## 4. 向下相容、備份遷移與回滾策略

1. **JSON 持久化雙向相容性**：
   - `settings.json`（`schemaVersion = 2`）與 `glossaries.json` 欄位結構不變，無須升版遷移；新增之損毀隔離僅在 JSON 解碼失敗時搬移為 `.corrupt-<timestamp>`，正常檔案零影響。
   - `JobSnapshot.geminiThinkingLevelsByModel`、`CloudTranscriptionMetadata.effectiveBackendType`、`CloudTranscriptionMetadata.discardedTruncatedUsage`、`CloudTranscriptionMetadata.isSummary` 與 `RecentJobSummary.effectiveBackendTypes` **全部定義為 Optional（預設 `nil`）**：
     - 升級讀取舊版 `job-journal.json` / `job-ledger.json` / `recent-jobs.json` 時自動解碼為 `nil` 並退回既有行為；
     - 若回滾至舊版 App（build 25），Swift `JSONDecoder` 預設自動忽略未知 JSON keys，不會觸發解碼錯誤或檔案隔離。
2. **檢查點與復原目錄相容性**：
   - 雲端 `segment-manifest.json`（`schemaVersion = 3`）與本機 `rec2t-local-asr-v2` 磁碟格式完全不變；本機 `openOrFreeze` 放寬為 `isResumeCompatible` 後，既有 build 25 留下的 `Temp-Recovery/<UUID>/local-checkpoint-v2` 可直接在新版被辨識並無縫續跑。
3. **本機安裝備份與無損回滾**：
   - 重新打包安裝 `/Applications/record-to-text.app` 前，先確認無進行中工作，將現有版本備份至 `dist/install-backups/before-build26-<YYYYMMDD>.noindex/`；如需回滾，關閉 App 將備份複製回 `/Applications/` 即可立即恢復。

---

## 5. 驗收標準（Acceptance Criteria）與驗證測試計畫

### 5.1 逐項驗收標準（`AC-01` ～ `AC-15`）

- [ ] **AC-01（項目 01 — Failover 錯誤過濾與跨模型思考強度）**：
  1. 模擬 Vertex `gemini-4-neon` 回傳兩次 HTTP 429 切換至 Tier-1 `Google AI Studio (gemini-4-neon)`，且 AI Studio 第 1 次回應 `finishReason = "MAX_TOKENS"`（`CloudOutputTruncatedError`）：引擎**不得**切換至 Tier-2 `backupVertex (gemini-4-carbon)`，必須觸發靜音感知對半切段，並將切出的兩個子段繼續由 `Google AI Studio (gemini-4-neon)` 完成。
  2. 模擬 AI Studio 階段觸發 `CloudSegmentDeadlineExceeded`（含在 429 退避期間耗盡根預算轉為 `CloudServiceRecoveryExhausted(.rootDeadline)`）、`CloudNetworkRecoveryExhausted` 或明確 Safety Block（`PROHIBITED_CONTENT`）：必須原樣拋出或標記 `.blockedBySafety`，**不得**觸發 `runOnBackupVertex` 亦不得將 `serviceRecovery.state` 重置為 `.resolved`。
  3. 當 `Vertex AI · gemini-4-neon`（工作快照 `geminiThinkingLevel = .high`）或 `gemini-4-hydrogen`（`.xhigh`）在未自訂 Carbon 思考偏好下降級至 Tier-2 `gemini-4-carbon` 時，送出的 REST JSON `generationConfig.thinkingConfig.thinkingLevel` 必須為 **`"medium"`**（若使用者曾明確在設定將 Carbon 設為 `.low`，則送出 `"low"`）。

- [ ] **AC-02（項目 02 — 第 1 段截斷草稿重試解鎖）**：
  - 模擬雲端工作第 1 段因 `MAX_TOKENS` 寫出 `segment-0001.txt.partial.txt` 並於切段上限失敗（`completed.isEmpty`，但 `Temp-Recovery/<UUID>/partial-transcript.txt` 存在且 `job.failure?.partialTranscriptPath != nil`）：呼叫 `CloudJobContinuation.make(from: job, paths: paths)` 與 UI 點擊「重試」皆必須成功建立 `resumeFromRecoveryDirectory == nil` 的重送工作，**不得**拋出 `CloudResumeCheckpointError.invalidManifest`；而當 `serviceRecovery.completedSegmentCount == 1` 但 manifest 內 `completed.isEmpty` 時，仍須正確拋出 `invalidManifest` 阻擋靜默重做。

- [ ] **AC-03（項目 03 — 雲端 `MAX_TOKENS` 中點視窗切段）**：
  - 對 `duration = 1200` 秒音訊呼叫 `CloudAdaptiveSegmentPlanner.splitBoundary`，當唯一靜音位於偏斜邊緣 `65.0...66.0` 秒時，因超出中點搜尋視窗 `[480s, 720s]`，必須退回精確中點 **`600.0`** 秒；當 `540.0...541.0` 秒有 `1.0s` 靜音且 `595.0...595.1` 秒僅有 `0.1s` 極短碎片（`< 0.35s`）時，必須濾除 `0.1s` 碎片並選取 **`540.5`** 秒。

- [ ] **AC-04（項目 04 — 本機 Qwen v2 取消保護與跨 Job 續跑）**：
  1. 建立含至少 1 顆 `STATE_COMPLETED`（或 `STATE_VERIFIED_SILENCE`）leaf 的 `local-checkpoint-v2` 目錄（且無 v1 `chunk-checkpoints` 檔案）：`LocalChunkCheckpoint.containsUsableCheckpoint` 與 `AppViewModel.canResumeLocalQwenJob` 均必須回傳 **`true`**；模擬本機 v2 工作進行中完成第 1 個 leaf 後使用者按「取消」，`Temp-Recovery/<jobID>/local-checkpoint-v2` **必須完整保留不被刪除**，且工作列顯示「從檢查點續跑」。
  2. 點擊「從檢查點續跑」產生新 UUID 之 `TranscriptionJob` 進入 `freezeLocalCheckpointV2` -> `LocalCheckpointPlanner.openOrFreeze` 時，**不得**拋出 `frozenIdentityChanged`，必須成功沿用已完成 leaf 僅推論剩餘未完成區段；若續跑前修改了來源音檔內容、模型或詞庫，仍必須拋出 `frozenIdentityChanged` 拒絕混用。

- [ ] **AC-05（項目 05 — 本機 Qwen v2 單一靜音片段回吐不誤殺全文）**：
  - 在 `Tests/qwen_asr_mlx_runner_test.py` 模擬一段含 3 個 leaves 的 v2 轉錄（Leaf 1 正常語音、Leaf 2 完全落在 `silence_plan` 內但模型回吐完整 Prompt 文字、Leaf 3 正常語音）：`transcribe_v2` 必須將 Leaf 2 記為 `STATE_VERIFIED_SILENCE`、正常輸出合併 Leaf 1 + Leaf 3 的逐字稿並發出 `completed` 事件（退出碼 `0`），**不得**拋出 `prompt_echo_only`；若無靜音涵蓋或整段所有語音皆僅回吐 Prompt 導致最終有效文字為空，仍須報 `local_empty_unverified` / `prompt_echo_only`（退出碼 `2`），且既有 v1 fail-closed 測試 `test_prompt_echo_in_later_chunk_fails_and_preserves_partial` 保持通過。

- [ ] **AC-06（項目 06 — 雙人詞庫與講者冒號不誤判 `promptEcho`）**：
  1. 設定詞庫 `terms = ["王小明", "李大華"]`：對逐字稿 `"[00:00 - 05:00]\n王小明：李大華，你好，今天討論預算。"` 執行 `OutputContractValidator.validate` 必須**通過**，執行 Python `remove_prompt_echo` 必須**原字保留不刪減**。
  2. 設定詞庫 `terms = ["早安", "大家好"]`：對 `"早安，大家好，今天我們開始開會。"` 必須**通過且不刪減**；但對整段僅有 `"早安、大家好。"` 或獨立清單行 `"王小明、李大華。\n王小明：你好。"` 仍必須正確判定／剝除開頭詞庫回吐。

- [ ] **AC-07（項目 07 — `recentJobLimit` 保留最新紀錄）**：
  - 建立依時間先後完成的 `Job1`（最舊）～`Job6`（最新）共 6 筆紀錄，於 `AppViewModel` 將 `recentJobLimit` 由 `10` 調降為 `3`（分別測試當次 session 內與重啟 App 後）：`recentJobs` 與持久化檔案必須精確保留最新的 **`[Job4, Job5, Job6]`**，`jobs` 內超過上限的舊終態工作同步被修剪，不會再於 `persistJobs()` 回填。

- [ ] **AC-08（項目 08 — Universal Helper 打包、SHA-256 二進位驗證與壞檔自癒）**：
  1. 在 `downloads/ffmpeg.zip` 預先放入損壞位元組時執行 `fetch-bundled-ffmpeg.sh`，腳本會自動刪除壞 zip 重新下載並驗證解壓後 `ffmpeg` / `ffprobe` 二進位 SHA-256；若竄改既有 `bin/ffprobe` 1 個 byte，再次執行腳本必須偵測到 SHA-256 不符並重新解壓修復（不得因 `-x` 直接跳過）。
  2. `UNIVERSAL=1` 打包後，`lipo -archs dist/record-to-text.app/Contents/Helpers/ffmpeg` 與 `ffprobe` 均同時包含 `arm64 x86_64`，且 `REQUIRE_UNIVERSAL=1 ALLOW_UNSIGNED=1 scripts/verify-release.sh dist/record-to-text.app` 以退出碼 `0` 通過。

- [ ] **AC-09（項目 09 — Failover 後端歸屬、重試計數與截斷段 Token 統計）**：
  1. Vertex `gemini-4-neon` 經 2 次 429 後切至 Google AI Studio `gemini-4-neon` 成功完成：該段 `CloudTranscriptionMetadata` 之 `effectiveBackendType == .googleAIStudio`、`requestedModelID == "gemini-4-neon"`、`usedFallback == true`、`retryCount >= 2`；`RecentJobSummary.cloudFallbackUsed == true`，且 `JobModelDisplayHelper.displayBackendAndModel` 明確顯示 `Vertex AI → AI Studio · Gemini 4 Neon`。
  2. Tier-2 降級至 Vertex `gemini-4-carbon` 完成時，`metadata.requestedModelID` 保持 `"gemini-4-neon"`、`effectiveModelID == "gemini-4-carbon"`、`usedFallback == true`。
  3. 某段第 1 次請求回 HTTP 200 `MAX_TOKENS`（耗用 `40,000` tokens）後對半切兩子段（各耗用 `22,000` tokens）完成：工作總 Token 統計與分段診斷必須反映包含截斷請求之真實用量（或明確列出捨棄請求 Token），不漏算前次 `40,000` tokens。

- [ ] **AC-10（項目 10 — Vertex 區域前置預檢、備援轉 `global` 與摘要路由跟隨）**：
  1. `VertexAIGeminiBackend` 設定 `location = "asia-east1"`、`modelID = "gemini-4-neon"` 並配置 GCS Bucket 時，`transcribeDetailed` 在發送任何 GCS 上傳請求（0 網路請求）前即拋出區域不相容錯誤。
  2. `location = "asia-east1"`、`modelID = "gemini-4-carbon"` 遇 429 降級至備援 `gemini-4-neon` 時，自動改打 `aiplatform.googleapis.com`（`global`）成功完成，不打 `asia-east1-aiplatform.googleapis.com`。
  3. 開啟 `vertexAIIncludeSummary = true` 且分段已因 429 sticky 切換至 `Google AI Studio` 時，結尾全文摘要必須由 `Google AI Studio` 產生並將摘要 `usageMetadata` 計入總 Token。

- [ ] **AC-11（項目 11 — `GCloudAuthService` Single-Flight 與 GCS 上傳 401 自動刷新）**：
  1. 當 Token 快取為空或過期時，10 個並行 Task 同時呼叫同一個 `GCloudAuthService` 的 `getAccessToken()` 與 `getDefaultProjectID()`：底層 `ProcessRunner` 絕不拋出 `alreadyRunning`，所有呼叫者均成功取得結果且 `gcloud` Token 子程序僅執行 1 次；其中 1 個等待 Task 取消時不影響其餘 9 個 Task。
  2. 模擬 `uploadToGCS` 首次上傳回傳 HTTP `401`：自動觸發 `invalidateToken()` + `getAccessToken(forceRefresh: true)` 並以新 Token 重傳成功，外層後續 `generateContent` 亦沿用刷新後的新 Token。

- [ ] **AC-12（項目 12 — 手動續跑路由控制、設定守衛與跨專案冷卻解鎖）**：
  1. 開啟 `SettingsView` 未修改任何欄位即關閉：`explicitCloudSelectionChangedSinceStartup` 保持 `false` 且不觸發 `settings.json` 寫入。
  2. 使用者切換工具列至另一雲端模型後，對失敗雲端工作點右鍵「用原工作設定重試」：新工作 100% 維持 `original.snapshot` 的原後端、原模型與原思考強度；點擊 `retryWithoutGlossaryPrompt` 時 `allowMissingPrompt` 正確包含新續跑工作 ID。
  3. 對已有 `continuationPending == true` 之 `.queued` 子工作的暫停工作，切換工具列後端／思考強度再按「重送未完成片段」：該 `queued` 子工作保留原 `id` 並原地更新為新雲端設定；且當僅更換 `vertexAIProjectID` 重送時，不再繼承舊專案的 `serverNotBefore` 冷卻睡眠。
  4. 既有 `AppServiceRecoveryTests` 全數通過。

- [ ] **AC-13（項目 13 — 佇列暫停引導、復原目錄禁刪、本機防重入、雲端續跑清理與切半休眠）**：
  1. 當 `queuePausedForRecovery == true` 時點擊「開始轉文字」：彈出明確引導 Alert，且 `manualDrainRequested` 保持 `false`；執行「一鍵清除未成功項目」後呼叫 `refreshEnvironment()` 不會突襲自動啟動待轉佇列。
  2. 當父工作的 `Temp-Recovery/<parentUUID>` 正被排隊或執行中的續跑子工作引用時，`deleteRecovery(for: parent)` 拒絕刪除且磁碟目錄完好無損；雲端續跑子工作以 `.complete` 完成落盤後，`Temp-Recovery/<parentUUID>` 自動清理完畢，重啟 App 不再彈出復原掃描視窗。
  3. 本機 Qwen 失敗工作連點兩次「從檢查點續跑」僅會排入 1 筆續跑子工作。
  4. 勾選「完成後讓電腦休眠」後對待轉音檔執行「切成前後兩段」（並在 `ffprobe` 期間切換工具列思考強度）：`queueSleep.isEnabled` 全程維持 **`true`**，兩筆切片工作均套用最新思考強度，且兩筆切片皆完成後正常觸發休眠倒數。

- [ ] **AC-14（項目 14 — 除錯剪貼簿路徑遮罩與 `settings.json` 損毀隔離）**：
  1. 建立 `sourcePath = "/Users/alice/ConfidentialClient/王總訪談_2026.m4a"`、日誌與錯誤細節亦含該路徑與輸出目錄之 `TranscriptionJob`（及對應 `RecoveryScanItem`）：`JobDebugClipboard.dump(job)` 與復原掃描「複製復原資訊」輸出中**完全不含** `"alice"`、`"ConfidentialClient"` 與 `"王總訪談_2026"`，且既有 `JobDebugClipboardTests` 全數通過。
  2. 在 `settings.json` 寫入損壞 JSON 後啟動 `AppViewModel` 並等待 `waitForCredentialLoading()` 完成：原損壞內容被完整保留於 `settings.json.corrupt-*` 備份檔中不被覆寫銷毀（若遇非 `DecodingError` 之 I/O 讀取錯誤則阻擋寫盤不覆寫原檔）；一般正常啟動（無舊版明文 API Key 需遷移）時，`waitForCredentialLoading()` 完成後不會無故重寫 `settings.json` 或推進 `job-journal.json` 的 `revision`。

- [ ] **AC-15（項目 15 — 設定頁測試取消重置、API Key 草稿、Helper 取消回收／Metal 快取與 Runtime 驗證）**：
  1. 設定頁啟動「測試連線」後於回應前觸發 `onDisappear`：`isTestingAPIKey` 與 `isTestingVertexAuth` 立即重置為 `false`，重開設定頁按鈕可正常點擊。
  2. 設定頁 `SecureField("Gemini API Key")` 貼上非空新 Key 草稿後按 Return、點「執行環境檢查…」或關閉視窗，會自動經 `credentialIOQueue` 串列寫入 Keychain 並生效；清空欄位草稿但未按「清除」時關閉視窗不會誤刪既有已存金鑰。
  3. `HelperASRBackend.cancelCurrentJob()` 呼叫後 `hasPersistentSession` 立即變為 `false`，緊接執行下一筆工作會啟動全新 helper 程序；`qwen_asr_mlx_runner.py` `--server` 模式每完成一筆請求皆會呼叫 `release_mlx_transient_cache()`（由 Python mock 測試驗證 `gc.collect` 與 `mx.clear_cache` 呼叫次數）。
  4. 當 `developerMode == false` 且 `Runtimes/current/bin/python`（或 `ffprobe`）放有未簽章之偽造執行檔時，`performModelDownload` 與 `prepareAndSplitQueuedJob` 必須在 `RuntimeEnvironment.resolveComponent` 驗證階段拒絕執行並回報錯誤。

---

### 5.2 建議分批實作順序（Implementation Phases）

為控制每次變更半徑並確保每批皆可獨立通過完整測試套件，建議分三批落地：

1. **Batch 1 — 雲端 Gemini 備援、自適應切段、GCP 認證與手動續跑核心（項目 01、02、03、09、10、11、12）**
   - 集中處理 `TranscriptionEngine`、`CloudJobContinuation`、`AudioSegmentation`、`GoogleAIStudioBackend`、`VertexAIGeminiBackend`、`GCloudAuthService` 與雲端續跑 UI 接線。
2. **Batch 2 — 本機 Qwen v2 斷點續跑、靜音／詞庫防回吐與長駐 Helper 資源管理（項目 04、05、06、15-Helper/Runtime）**
   - 集中處理 `LocalCheckpoint*`、`OutputContractValidator`、`ASRBackend`、`RuntimeEnvironment` 與 `qwen_asr_mlx_runner.py` / `qwen_asr_chunking.py`。
3. **Batch 3 — 佇列／休眠競態、隱私去識別化、持久化防護、設定頁互動與 Universal 打包腳本（項目 07、08、13、14、15-Settings）**
   - 集中處理 `AppViewModel` 佇列與啟動防護、`QueueCompletionSleepCoordinator`、`JobDebugPanel`、`SettingsView` 與 `scripts/*`。

---

### 5.3 自動化與手動驗證指令

所有自動化測試嚴格使用本機合成音訊與 Mock `URLProtocol`／Mock Helper，**禁止**消耗真實付費雲端 API：

```bash
# 1. Python 本機推論與斷點單元測試
python3 -B Tests/qwen_asr_chunking_test.py
python3 -B Tests/qwen_asr_local_checkpoint_test.py
python3 -B Tests/qwen_asr_mlx_runner_test.py

# 2. Swift 專案完整驗證（版本契約、repo hygiene、SelfTest、PipelineSelfTest 與全部 XCTest）
SKIP_APP_BUNDLE=1 REQUIRE_XCTEST=1 scripts/run-checks.sh

# 3. 驗證開發版打包與簽章結構
scripts/package-development.sh
codesign --verify --deep --strict --verbose=2 dist/record-to-text.app

# 4. 驗證 Release Universal 雙架構打包與 verify-release 門檻（需完整 Xcode）
scripts/build-release.sh

# 5. 空白與 Git 差異整潔檢查
git diff --check
```
