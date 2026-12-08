# record-to-text 續跑復原繼承、子程序 TTY 防凍、雲端摘要備援與隱私計費修補技術規格書（Build 28／項目 01–06）

- **制定日期**：2026-12-08
- **基準版本**：`0.2.1`（`DEFAULT_BUILD_NUMBER=27`，基準 commit `c6b2a19`）
- **目標版本**：`0.2.1`（`DEFAULT_BUILD_NUMBER=28`）
- **目標平台**：macOS 14.0+（Swift 5.10 / SwiftPM，零外部套件依賴）
- **前序參考規格**：[`optimization-spec-2026-12-08.md`](optimization-spec-2026-12-08.md)（Build 26 項目 01–15）、[`archive/ui-polish-spec-2026-12-08.md`](archive/ui-polish-spec-2026-12-08.md)（Build 27 UI 降噪）

---

## 1. 必要性評估、規格範疇與設計不變量

### 1.1 六項優化建議之必要性與優先度評估總覽

經逐一核對目前 `main`（`c6b2a19`）原始碼，6 項建議所指出的問題**全部真實存在**。以下為工程必要性分級與納入範疇：

| 規格編號 | 優先度 | 必要性判定 | 模組領域 | 修改主題摘要 | 主要涉及檔案 |
| :---: | :---: | :---: | :--- | :--- | :--- |
| **項目 01** | 🔴 P0 | **必做**（防永久卡死／防重複計費） | 續跑復原目錄繼承 | 雲端與本機續跑子工作於冷卻等待或前置階段取消、失敗、重啟時，補齊 `Temp-Recovery/<parentID>` 受管目錄繼承與 `recovery.json` 驗證相容 | `ApplicationPaths.swift`、`CloudJobContinuation.swift`、`AppViewModel.swift` |
| **項目 02** | 🔴 P0 | **必做**（防終端機／CI `SIGTTIN` 無限凍結） | 子程序 `stdin` 與 `ffmpeg` | `ProcessRunner.run` 預設綁定 `FileHandle.nullDevice`，並為所有音訊轉檔／切片／靜音偵測 `ffmpeg` 呼叫補上 `-nostdin`（保留 `-version` 原簽章） | `ProcessRunner.swift`、`AudioServices.swift`、`SilenceAwareSegmentation.swift`、`PipelineSelfTest.swift` |
| **項目 03** | 🟠 P1 | **必做**（UI 承諾與實際計費引擎一致） | 多代續跑設定路由 | 點擊祖先工作列「用原工作設定重試（`<原引擎·原模型>`）」時，在沿用末代子工作最新檢查點的同時，還原被點擊列之雲端引擎／模型／思考設定 | `JobSnapshotEngineSettings.swift`、`CloudJobContinuation.swift`、`AppViewModel.swift` |
| **項目 04** | 🟠 P1 | **必做**（防最後一步摘要功虧一簣與重試翻倍） | Vertex 全文摘要備援 | 補齊 sticky `.googleAIStudio` 摘要失敗時降級至 Tier-2 `backupVertex`，並修正摘要 `priorRetryCount + retryCount` 重複累加 `2x` 問題 | `TranscriptionEngine.swift` |
| **項目 05** | 🟠 P1 | **必做**（防測試失敗壞 Key 覆蓋好 Key 與儲存競態） | 設定頁 API Key 儲存 | 阻擋「測試連線明確失敗」之未提交草稿在關閉視窗時自動覆寫原 Keychain 金鑰、清理過時手動儲存文案，並將 `setGoogleAIStudioAPIKey` 改為串列排隊不丟棄 | `SettingsView.swift`、`AppViewModel.swift` |
| **項目 06** | 🟠 P1 | **建議同批完成**（6B 隱私／摘要費用必做；6A 低成本閉環） | 截斷計費歸屬與剪貼簿遮罩 | **6A**：記錄 `MAX_TOKENS` 捨棄段所屬模型並寫入 manifest 待吸收池，修正跨模型降級與跨暫停續跑成本低估；**6B**：修正 `RecentJobSummary` 費用徽章讀取，補齊 GCS Bucket／切半衍生名／2 字中文檔名／復原掃描路徑遮罩 | `CloudTranscriptionModels.swift`、`AudioSegmentation.swift`、`CloudResumeCheckpoint.swift`、`VertexAIGeminiBackend.swift`、`GoogleAIStudioBackend.swift`、`TranscriptionEngine.swift`、`JobDebugPanel.swift`、`RecoveryScanView.swift`、`AppViewModel.swift` |

### 1.2 核心設計不變量（Invariants）
1. **已付費／已推論檢查點零遺失**：續跑子工作尚未寫出自身有效檢查點前，無論發生冷卻中取消、前置環境檢查失敗或 App 強制結束重啟，皆必須退回繼承有效的祖先 `Temp-Recovery/<ancestorID>`，既不得觸發 `missingManifest` 永久鎖死，亦不得丟失關聯從第 1 段重頭計費。
2. **背景子程序零 TTY 互動阻塞**：所有經 `ProcessRunner` 啟動之外部工具在任何互動終端機、背景 PTY 或 GUI LaunchServices 環境下，皆不得因讀取 controlling terminal 觸發 `SIGTTIN` / `SIGTTOU` 暫停。
3. **本機 Qwen v2 解碼器簽章相容**：補齊 `ffmpeg -nostdin` 時，**不得**變動 `LocalDecoderIdentity.capture`（`ffmpeg -hide_banner -version`）之標準輸出與簽章雜湊，確保既有 `local-checkpoint-v2` 斷點不因升級失效。
4. **隱私遮罩與持久化雙向相容**：所有新增 JSON 欄位一律為 `Optional`（預設 `nil`），無須升版 schema，舊版與新版資料可雙向安全解碼；剪貼簿診斷不得外洩 GCS Bucket、2 字中文私密音檔名、切半衍生檔名或跨帳號 `/Users/<name>` 路徑。

### 1.3 非目標（Non-goals）
- 不支援需要透過 `ProcessRunner` 向子程序 `stdin` 動態餵入資料的互動模式（本機 Qwen 常駐 Helper 係於 `ASRBackend.swift:484` 獨立管理 `Process` 與 `inputPipe`，不經由 `ProcessRunner`）。
- 不改變多代雲端續跑的單鏈拓樸（不在父工作上分叉出多條平行子工作鏈，一律接續於末代終態子工作之後以保留最新已完成分段與單一清理鏈）。

---

## 2. 詳細實作技術規格（項目 01–06）

### 2.1 項目 01：雲端／本機續跑子工作於前置或冷卻階段之 `Temp-Recovery/<parentID>` 繼承防護

#### A. 問題根因與現況證據
1. 當雲端續跑子工作由 `CloudJobContinuation.make` 建立時（`Sources/RecordToTextCore/CloudJobContinuation.swift:73-82`），子工作帶有 `resumeFromRecoveryDirectory = Temp-Recovery/<parentID>`（且同配額路由未過期時繼承 `serviceRecovery` 進入 `.coolingDown`，其中 `completedSegmentCount > 0`），但此時 `Temp-Recovery/<childID>` **尚未建立**。
2. **重啟 App 永久卡死**：於冷卻倒數或前置階段重啟 App 時，`AppViewModel.init`（`Sources/RecordToTextApp/AppViewModel.swift:403-408`）僅檢查 `paths.tempRecovery.appendingPathComponent(interruptedJob.id.uuidString)`，因 `<childID>` 目錄不存在而寫入 `failure.recoveryDirectory = nil`，卻在 `393-395` 行保留了 `serviceRecovery`（`completedSegmentCount > 0`）。下次使用者點重送時，`CloudJobContinuation.make`（`60-61` 行）見 `original.failure?.recoveryDirectory == nil && recordedCompletedSegmentCount > 0`，直接拋出 `CloudResumeCheckpointError.missingManifest` 永久擋死。
3. **取消時遺失已完成分段**：於冷卻倒數或建立自身 `segment-manifest.json` 前按取消，`AppViewModel.markCancelled`（`3179-3204`）將 `cloudDiagnostics` 覆寫為 `nil`、`cancellationRecoveryFailure(jobID: id, ...)` 只找 `<childID>` 回傳 `nil`，且 `3202-3203` 清空 `serviceRecovery = nil`；下次重試因既無 `recoveryDirectory` 亦無 `completedSegmentCount`，會從第 1 段重頭轉錄並重複計費。
4. **前置錯誤進 `markFailed` 遺失繼承目錄**：若雲端或本機 Qwen 續跑子工作在進入管線前（如 `RuntimeEnvironment.resolve` 拋出非 `PipelineExecutionError`）或管線尚未建立新復原目錄前失敗，`AppViewModel.markFailed`（`3327-3354`）僅取 `pipelineError?.recoveryDirectory?.path`（為 `nil`），導致雲端與本機 Qwen 子工作雙雙遺失 `resumeFromRecoveryDirectory` 指向的祖先檢查點。

#### B. 隱藏實作陷阱（Agent 必讀防呆）
1. **跨模組可見性**：`CloudJobContinuation` 位於 `RecordToTextCore`，而 `AppViewModel.managedTempRecoveryDirectory` 目前定義於 `RecordToTextApp`（`AppViewModel.swift:3272`）。**必須**將受管目錄驗證邏輯下沉至 `RecordToTextCore` 的 `ApplicationPaths`。
2. **`cancellationRecoveryFailure` 的 `metadata.jobID == jobID` 陷阱（`AppViewModel.swift:3256`）**：當子工作（`jobID = childID`）退回父工作目錄 `Temp-Recovery/<parentID>` 時，該目錄內 `recovery.json` 記載的 `metadata.jobID` 是 **`parentID`** 而非 `childID`！若未將驗證條件改為「`metadata.jobID` 等於該候選目錄名稱之 UUID」，fallback 仍會永遠回傳 `nil`。
3. **雲端候選目錄優先序必須「子工作自身有效檢查點優先，父目錄次之」**：雲端續跑進入 `TranscriptionEngine` 後會建立全新的 `Temp-Recovery/<childID>` 並拷貝舊分段、寫入新完成分段（例如父目錄完成 1 段、子目錄已完成 3 段後在第 4 段取消）。因此雲端查找順序必須先找「自身 `<jobID>` 且已具備 `segment-manifest.json`」，若自身尚未寫出有效檢查點（含目錄未建立、或剛建立空目錄尚未寫出 manifest）才退回 `resumeFromRecoveryDirectory`。

#### C. 實作規格
1. **於 `ApplicationPaths` 新增受管復原目錄解析方法**（`Sources/RecordToTextCore/ApplicationPaths.swift`）：
   ```swift
   public extension ApplicationPaths {
       /// Validates that `path` is a direct `<Temp-Recovery>/<UUID>` child managed by this app.
       func managedTempRecoveryDirectory(at path: String?) -> URL? {
           guard let path, !path.isEmpty else { return nil }
           let managedRoot = tempRecovery.standardizedFileURL.resolvingSymlinksInPath()
           let candidate = URL(fileURLWithPath: path, isDirectory: true)
               .standardizedFileURL
               .resolvingSymlinksInPath()
           guard candidate.deletingLastPathComponent().path == managedRoot.path,
                 UUID(uuidString: candidate.lastPathComponent) != nil
           else {
               return nil
           }
           return candidate
       }

       /// Resolves the best available cloud recovery directory for a job:
       /// prefers `preferredOwnDirectory` (or `<Temp-Recovery>/<jobID>`) when it contains
       /// `segment-manifest.json`, then falls back to `inheritedPath` if valid and containing
       /// `segment-manifest.json`, and finally to any existing own directory.
       func resolveCloudRecoveryDirectory(
           jobID: UUID,
           explicitRecoveryPath: String? = nil,
           inheritedRecoveryPath: String? = nil,
           requireManifest: Bool = false,
           fileManager: FileManager = .default
       ) -> URL? {
           let ownDir = tempRecovery.appendingPathComponent(jobID.uuidString, isDirectory: true)
           let candidates: [URL] = [
               managedTempRecoveryDirectory(at: explicitRecoveryPath),
               ownDir,
               managedTempRecoveryDirectory(at: inheritedRecoveryPath)
           ].compactMap { $0 }

           var seen = Set<String>()
           let uniqueCandidates = candidates.filter {
               seen.insert($0.standardizedFileURL.resolvingSymlinksInPath().path).inserted
           }

           if let withManifest = uniqueCandidates.first(where: {
               fileManager.fileExists(
                   atPath: $0.appendingPathComponent(RecoveryScanner.segmentManifestFileName).path
               )
           }) {
               return withManifest
           }
           guard !requireManifest else { return nil }
           return uniqueCandidates.first(where: { fileManager.fileExists(atPath: $0.path) })
       }
   }
   ```
   - `AppViewModel.managedTempRecoveryDirectory(at:paths:)`（`AppViewModel.swift:3272`）改為直接委派 `paths.managedTempRecoveryDirectory(at: path)`，保持既有呼叫點相容。

2. **強化 `CloudJobContinuation.make` 支援自癒繼承目錄**（`Sources/RecordToTextCore/CloudJobContinuation.swift:39-62`）：
   - 將原本單一 `if let path = original.failure?.recoveryDirectory` 改為透過：
     ```swift
     let resolvedRecoveryURL = paths.resolveCloudRecoveryDirectory(
         jobID: original.id,
         explicitRecoveryPath: original.failure?.recoveryDirectory,
         inheritedRecoveryPath: original.resumeFromRecoveryDirectory,
         requireManifest: false
     )
     ```
   - 若 `let directoryURL = resolvedRecoveryURL`（使用 `path = directoryURL.path`）且其下存在 `segment-manifest.json`，執行既有 `AudioSegmentManifest` 解碼與 `CloudResumeCheckpointLoader.load` 驗證；如此即使升級前已寫入 `job-ledger.json` 且 `failure.recoveryDirectory == nil` 的中斷子工作，只要 `resumeFromRecoveryDirectory` 仍指向完好的父目錄，點擊重送即可原地自癒續跑。

3. **補齊 `AppViewModel.init` 啟動中斷收斂**（`Sources/RecordToTextApp/AppViewModel.swift:403-408`）：
   - 雲端未完成工作轉 `.interrupted` 時，改以 `let resolvedDirectory = paths.resolveCloudRecoveryDirectory(jobID: interruptedJob.id, explicitRecoveryPath: interruptedJob.failure?.recoveryDirectory, inheritedRecoveryPath: interruptedJob.resumeFromRecoveryDirectory, fileManager: fileManager)` 取得目錄，並同步填入 `recoveryDirectory: resolvedDirectory?.path` 與對應 `partialTranscriptPath`（若該目錄下存在 `partial-transcript.txt`）。

4. **補齊 `cancellationRecoveryFailure` 與 `markCancelled`**（`Sources/RecordToTextApp/AppViewModel.swift:3178-3188, 3219-3270`）：
   - `cancellationRecoveryFailure` 新增參數 `preferredRecoveryDirectory: String? = nil`：
     - 依序嘗試 `[paths.tempRecovery.appendingPathComponent(jobID.uuidString, isDirectory: true), paths.managedTempRecoveryDirectory(at: preferredRecoveryDirectory)].compactMap { $0 }`（去重）。
     - 對每個候選 `directory` 檢查 `recovery.json`、`segment-manifest.json`、`partial-transcript.txt` 非空，且將第 `3256` 行條件改為：
       ```swift
       let directoryJobID = UUID(uuidString: directory.lastPathComponent)
       guard
           let metadata = try? decoder.decode(RecoveryScanner.RecoveryMetadata.self, from: metadataData),
           metadata.schemaVersion >= 2,
           directoryJobID != nil,
           metadata.jobID == directoryJobID,
           (directoryJobID == jobID || directory.path == paths.managedTempRecoveryDirectory(at: preferredRecoveryDirectory)?.path),
           metadata.recoveryKind == "cloudCheckpoint"
       else {
           continue
       }
       ```
     - 回傳第一個通過驗證的 `JobFailure`。
   - `markCancelled`（`3179-3187`）：
     - 傳入 `preferredRecoveryDirectory: jobs[index].resumeFromRecoveryDirectory`。
     - `jobs[index].cloudDiagnostics` 優先從 `recoveryFailure?.recoveryDirectory`（或自身目錄）載入 `CloudJobDiagnostics.load(manifestURL:)`，若為 `nil` 則保留既有 `jobs[index].cloudDiagnostics`（不得無故清空繼承自父工作的診斷紀錄）。

5. **補齊 `markFailed` 雲端與本機 Qwen 前置失敗繼承**（`Sources/RecordToTextApp/AppViewModel.swift:3322-3356`）：
   - `jobs[index].cloudDiagnostics = pipelineError?.cloudDiagnostics ?? jobs[index].cloudDiagnostics`
   - 解析 `recoveryDirectory`：
     - 若 `jobs[index].snapshot.backendType == .localQwen`：若 `pipelineError?.recoveryDirectory?.path != nil` 則採用之，否則呼叫 `Self.localChunkRecoveryFailure(jobID: id, stage: stage, paths: paths, fileManager: fileManager, technicalDetails: "", preferredRecoveryDirectory: jobs[index].resumeFromRecoveryDirectory)?.recoveryDirectory` 退回受管有效 chunk checkpoint。
     - 若為雲端後端：以 `paths.resolveCloudRecoveryDirectory(jobID: id, explicitRecoveryPath: pipelineError?.recoveryDirectory?.path, inheritedRecoveryPath: jobs[index].resumeFromRecoveryDirectory, fileManager: fileManager)?.path` 決定最終 `recoveryDirectory`（若 `pipelineError?.recoveryDirectory` 存在但無 manifest 而父目錄有 manifest，會自動退回父目錄；若 `pipelineError?.recoveryDirectory` 本身即有 manifest 則優先採用）。

---

### 2.2 項目 02：`ProcessRunner` 預設關閉子程序 `stdin` 與 `ffmpeg -nostdin` 防 `SIGTTIN` 凍結

#### A. 問題根因與現況證據
- `Sources/RecordToTextCore/ProcessRunner.swift:211-218` 建立 `Process()` 時僅綁定 `standardOutput` 與 `standardError`，未設定 `process.standardInput`，使子程序直接繼承父程序的 `STDIN_FILENO`。
- `ProcessRunner.swift:335-338` 於 `process.run()` 後呼叫 `setpgid(pid, 0)` 將子程序移入獨立背景 process group。當父程序由互動終端機、SSH/tmux 或自動化測試 PTY 執行（如 `scripts/run-checks.sh` -> `PipelineSelfTest`）時，父程序擁有 controlling TTY，而子程序屬於背景 process group。
- `ffmpeg` 預設會開啟互動鍵盤監聽（嘗試對 TTY stdin 執行 `tcgetattr`/`read`），核心立即向該背景 process group 發出 `SIGTTIN` 將 `ffmpeg` 凍結為 `STAT = T`（Stopped），導致 `PipelineSelfTest` 與轉錄前處理卡死直至 watchdog 逾時。

#### B. 隱藏實作陷阱（Agent 必讀防呆）
1. **確認無其他 `ProcessRunner` 呼叫端依賴 `stdin`**：全專案唯一需要寫入子程序 `stdin` 的是常駐 Python Helper（`Sources/RecordToTextCore/ASRBackend.swift:484`），該處直接使用 `Foundation.Process` 與 `Pipe()`，**未經過** `ProcessRunner`。因此 `ProcessRunner.run` 預設全面設為 `FileHandle.nullDevice` 完全安全，且能同時保護 `ffprobe`、`opencc`、`gcloud`（防止無憑證時卡在互動提示）與一次性 `python3`。
2. **嚴禁變動 `LocalDecoderIdentity.capture` 的 `-version` 輸出**：`Sources/RecordToTextCore/LocalSourceIdentity.swift:278-284` 執行 `ffmpeg -hide_banner -version` 並對 stdout 計算 SHA-256 存入 `local-checkpoint-v2`。該呼叫在 `ProcessRunner` 已綁定 `FileHandle.nullDevice` 後即無 TTY 風險，**保持原參數 `["-hide_banner", "-version"]` 不變**，確保 100% 相容既有本機 v2 檢查點。
3. **別漏掉靜音偵測 `SilenceAwareSegmentation.swift`**：除 `AudioServices.swift` 4 處與 `PipelineSelfTest.swift` 1 處外，`Sources/RecordToTextCore/SilenceAwareSegmentation.swift:200` 的 `FFmpegSilenceDetector.detect` 亦透過 `ProcessRunner` 呼叫 `ffmpeg`，必須一併補上 `-nostdin`。

#### C. 實作規格
1. **`ProcessRunner.run` 預設綁定 `/dev/null` 作為標準輸入**（`Sources/RecordToTextCore/ProcessRunner.swift:211-216`）：
   ```swift
   process.executableURL = executableURL
   process.arguments = arguments
   process.standardInput = FileHandle.nullDevice
   process.standardOutput = stdoutPipe
   process.standardError = stderrPipe
   ```
2. **所有媒體處理 `ffmpeg` 參數統一於最前方加入 `"-nostdin"`**（雙重保險，即便未來有人重構 process 啟動方式亦不會開啟鍵盤互動）：
   - `Sources/RecordToTextCore/AudioServices.swift`：
     - `FFmpegService.normalize`（第 `284` 行）：`["-nostdin", "-hide_banner", "-loglevel", "error", "-y", ...]`
     - `FFmpegService.extractSegment`（第 `340` 行）：`["-nostdin", "-hide_banner", "-loglevel", "error", "-y", ...]`
     - `FFmpegService.compressForCloud`（第 `383` 行）：`["-nostdin", "-hide_banner", "-loglevel", "error", "-y", ...]`
     - `FFmpegService.extractSegmentForCloud`（第 `440` 行）：`["-nostdin", "-hide_banner", "-loglevel", "error", "-y", ...]`
   - `Sources/RecordToTextCore/SilenceAwareSegmentation.swift`：
     - `FFmpegSilenceDetector.detect`（第 `200` 行）：`var arguments = ["-nostdin", "-hide_banner", "-nostats"]`
   - `Tools/PipelineSelfTest/PipelineSelfTest.swift`：
     - 測試音檔產生器（第 `76-77` 行）：`["-nostdin", "-hide_banner", "-loglevel", "error", "-y", ...]`

---

### 2.3 項目 03：多代雲端續跑時點擊祖先列「用原工作設定重試」精確還原該列快照設定

#### A. 問題根因與現況證據
- `Sources/RecordToTextApp/MainWindow/JobRowView.swift:748-778`（更多選單）與 `889-905`（右鍵選單）在任一筆終態雲端工作列上顯示「用原工作設定重試（`\(originalCloudEngineLabel)`）」，其中 `originalCloudEngineLabel` 取自**被點擊列** `job.snapshot` 的後端與模型。
- 當工作經歷多代續跑（例如父工作 `Job A` 為 `Vertex AI · Gemini 4 Neon`，使用者第一次改用 `Google AI Studio · Gemini 4 Carbon` 續跑產生子工作 `Job B`，而 `Job B` 亦失敗／中斷）時，`AppViewModel.resendCloudJob(_ requestedID: UUID, routeMode:)`（`Sources/RecordToTextApp/AppViewModel.swift:1989-2019`）會先沿 `cloudContinuationID` 走到最後一代終態子工作 `original = Job B`。
- 隨後在 `case .preserveOriginal:` 分支中設定 `preferredCloudSettings = nil`，導致 `CloudJobContinuation.make(from: original, preferredCloudSettings: nil)` 直接沿用末代子工作 `Job B` 的 `AI Studio · Carbon`，而非使用者在 `Job A` 列上點擊看到的 `Vertex AI · Neon`。

#### B. 實作規格
1. **於 `JobSnapshot` 新增以參考工作快照覆寫雲端路由設定之輔助方法**（`Sources/RecordToTextCore/JobSnapshotEngineSettings.swift`）：
   ```swift
   /// Restores cloud backend/model/thinking/region choices from a specific job snapshot
   /// (e.g. an ancestor row clicked by the user) while preserving segmentation/output contracts
   /// and keeping transient Keychain API keys nil.
   func withCloudContinuationSnapshot(_ reference: JobSnapshot) -> JobSnapshot {
       guard reference.backendType != .localQwen else {
           return withGoogleAIStudioAPIKey(nil)
       }
       return JobSnapshot(
           modelID: modelID,
           modelRevision: modelRevision,
           language: language,
           glossaryID: glossaryID,
           glossaryName: glossaryName,
           terms: terms,
           prompt: prompt,
           cloudRecordingContext: cloudRecordingContext,
           outputLocationMode: outputLocationMode,
           outputDirectory: outputDirectory,
           keepRawTranscript: keepRawTranscript,
           outputFilenameSuffix: outputFilenameSuffix,
           rawFilenameSuffix: rawFilenameSuffix,
           backendType: reference.backendType,
           googleAIStudioAPIKey: nil,
           googleAIStudioModelID: reference.googleAIStudioModelID,
           vertexAIProjectID: reference.vertexAIProjectID,
           vertexAILocation: reference.vertexAILocation,
           vertexAIModelID: reference.vertexAIModelID,
           vertexAIGCSBucket: reference.vertexAIGCSBucket,
           vertexAIIncludeSummary: reference.vertexAIIncludeSummary,
           geminiThinkingLevel: reference.geminiThinkingLevel,
           geminiThinkingLevelsByModel: reference.geminiThinkingLevelsByModel,
           cloudFallbackPolicy: reference.cloudFallbackPolicy,
           vertexFastRateLimitFailover: reference.vertexFastRateLimitFailover,
           silenceAwareCloudSegmentation: silenceAwareCloudSegmentation,
           localSilenceAwareSegmentation: localSilenceAwareSegmentation
       )
   }
   ```
2. **擴充 `CloudJobContinuation.make` 支援 `preservedSnapshot`**（`Sources/RecordToTextCore/CloudJobContinuation.swift:15-28, 84-101`）：
   ```swift
   public static func make(
       from original: TranscriptionJob,
       paths: ApplicationPaths,
       preferredCloudSettings: AppSettings? = nil,
       preservedSnapshot: JobSnapshot? = nil
   ) throws -> TranscriptionJob
   ```
   - `targetSnapshot` 決策順序：
     1. 若 `let preservedSnapshot, preservedSnapshot.backendType != .localQwen`：`targetSnapshot = original.snapshot.withCloudContinuationSnapshot(preservedSnapshot)`
     2. 否則若 `let preferredCloudSettings, preferredCloudSettings.backendType != .localQwen`：`targetSnapshot = original.snapshot.withCloudContinuationSettings(preferredCloudSettings)`
     3. 否則：`targetSnapshot = original.snapshot.withGoogleAIStudioAPIKey(nil)`
   - 注意：`switchedQuotaRoute` 與 `switchedSettings` 維持比較 `targetSnapshot` 與 `original.snapshot`（因此若 `Job B` 在 `AI Studio` 有 `serverNotBefore` 冷卻，點擊 `Job A` 切回 `Vertex AI` 會自動令 `switchedQuotaRoute == true`，解除不屬於 `Vertex AI` 的冷卻等待）。
   - 當 `switchedSettings == true` 時，若此次設定來自 `preservedSnapshot != nil`（而非 `preferredCloudSettings != nil`），日誌前綴寫為：
     - `recoveryPath == nil ? "改回原工作雲端設定（\(targetSnapshot.engineDisplayName)\(thinkingSuffix)）重新送出。" : "改回原工作雲端設定（\(targetSnapshot.engineDisplayName)\(thinkingSuffix)）續跑未完成片段；已完成片段會驗證並沿用。"`
3. **更新 `AppViewModel.resendCloudJob`**（`Sources/RecordToTextApp/AppViewModel.swift:1989-2019`）：
   - 在走訪 `cloudContinuationID` 鏈之前先記錄被點擊列：`let requestedJob = jobs.first(where: { $0.id == requestedID })`。
   - 走訪至最後一代終態子工作 `original = jobs[index]`（**保持不變**，以確保沿用 `Job B` 已推進的最新分段檢查點並維持單一祖先鏈）。
   - 當 `routeMode == .preserveOriginal` 時：
     - `preferredCloudSettings = nil`
     - `let preservedSnapshot = (requestedJob?.id != original.id && requestedJob?.snapshot.backendType != .localQwen) ? requestedJob?.snapshot : nil`
     - 傳入 `CloudJobContinuation.make(from: original, paths: paths, preferredCloudSettings: preferredCloudSettings, preservedSnapshot: preservedSnapshot)`。

---

### 2.4 項目 04：Vertex 全文摘要補齊 sticky AI Studio 二層備援並修正 `retryCount` 雙倍累加

#### A. 問題根因與現況證據
1. **缺少 sticky `.googleAIStudio` → Tier-2 `backupVertex` 摘要備援**：
   - 於 `Sources/RecordToTextCore/TranscriptionEngine.swift:1765-1810`（`summarizeVertexTranscriptWithFailover` 的 `case .primaryVertex:`），若摘要在 Vertex 遇 429 切往 Tier-1 `Google AI Studio` 後又失敗，有完整 `do/catch` 檢查 `Self.shouldFailoverFromAIStudioToBackupVertex(error)` 並降級至 Tier-2 `runSummaryOnVertex(modelID: backupModelID, ...)`。
   - 但若音訊分段期間**已經**切換至 sticky `.googleAIStudio(stickyModelID)`，進入摘要時走第 `1812-1818` 行的 `case let .googleAIStudio(stickyModelID):`，該分支直接 `return try await runSummaryOnAIStudio(...)` 而無 `do/catch`！一旦 AI Studio 在最後一步摘要遭遇 429／配額耗盡／Key 限制，整份已完成所有音訊分段轉錄的工作就會直接失敗。
2. **摘要 `retryCount` 被重複計算 `2x`**：
   - `TranscriptionEngine.swift:1698-1706` 與 `1749-1757` 在 `GeminiGenerationRetry.run` 閉包內將 `priorRetryCount: priorRetryCount + retryCount` 傳入 `summarizeTranscriptDetailed`。
   - 然而 `GoogleAIStudioBackend.sendGenerateContentRequest`（`GoogleAIStudioBackend.swift:825, 831`）與 `VertexAIGeminiBackend.sendGenerateContentRequest`（`VertexAIGeminiBackend.swift:1135`）內部已經透過 `let localRetryCount = max(retryCount, (CloudNetworkContext.generation?.count ?? 1) - 1)` 計算同一個 `CloudModelAttempts` 作用域內的本輪重試次數，並回傳 `max(0, priorRetryCount) + localRetryCount`！（對照音訊分段轉錄 `transcribeDetailed` 僅傳入跨路由前序失敗次數 `priorRetryCount`，不加本輪 `retryCount`）。
   - 這導致摘要若在同一路由內重試 `k` 次，`metadata.retryCount` 會被算成 `priorRetryCount + k + k = priorRetryCount + 2k`。

#### B. 實作規格
修改 `TranscriptionEngine.summarizeVertexTranscriptWithFailover`（`Sources/RecordToTextCore/TranscriptionEngine.swift:1691-1828`）：
1. **消除本輪 `retryCount` 重複累加，並對齊跨路由失敗嘗試次數統計**：
   - `runSummaryOnAIStudio` 與 `runSummaryOnVertex` 新增選填參數 `attemptsBox: CloudModelAttempts = CloudModelAttempts()`，並以 `CloudNetworkContext.$segmentAttempts.withValue(attemptsBox)` 包裹 `GeminiGenerationRetry.run`。
   - 在 `GeminiGenerationRetry.run` 閉包中（原 `1698` 與 `1749` 行），改為 `{ _, _, _ in` 並傳入 **`priorRetryCount: priorRetryCount`**（移除 `+ retryCount`）。
2. **於 `case .primaryVertex:` 使用真實發送次數計算 `priorSends`**（對齊 `transcribeVertexSegmentWithFailover:1987-1990`）：
   - 建立 `let primaryAttempts = CloudModelAttempts()` 傳入首次 `runSummaryOnVertex`；catch 後計算：
     `var priorSends = max(primaryAttempts.totalGenerationSends, (error as? CloudServiceRecoveryExhausted)?.recovery.attempts ?? 1)`
   - 若嘗試 Tier-1 `runSummaryOnAIStudio` 亦失敗並準備降級 Tier-2，建立 `let studioAttempts = CloudModelAttempts()` 並在 catch 中累加：
     `priorSends += max(studioAttempts.totalGenerationSends, (error as? CloudServiceRecoveryExhausted)?.recovery.attempts ?? 1)`
3. **於 `case let .googleAIStudio(stickyModelID):` 補齊 Tier-2 `backupVertex` 降級保護**（原 `1812-1818` 行）：
   ```swift
   case let .googleAIStudio(stickyModelID):
       let studioAttempts = CloudModelAttempts()
       do {
           return try await runSummaryOnAIStudio(
               modelID: stickyModelID,
               priorRetryCount: 0,
               routeFallbackReason: "Vertex AI HTTP 429，自動切換至 Google AI Studio",
               attemptsBox: studioAttempts
           )
       } catch {
           if error is CancellationError || Task.isCancelled {
               throw CancellationError()
           }
           guard job.snapshot.vertexFastRateLimitFailover,
                 Self.shouldFailoverFromAIStudioToBackupVertex(error)
           else {
               throw error
           }
           let priorSends = max(
               studioAttempts.totalGenerationSends,
               (error as? CloudServiceRecoveryExhausted)?.recovery.attempts ?? 1
           )
           update(
               .log(
                   level: "warning",
                   message: "Google AI Studio 全文摘要失敗（\(error.localizedDescription)），自動改用 Vertex AI 備援模型（\(backupModelID)）完成摘要。"
               )
           )
           summaryNetwork.service.beginRouteFailover()
           return try await runSummaryOnVertex(
               modelID: backupModelID,
               preferredLocation: resolvedLocation,
               priorRetryCount: priorSends,
               routeFallbackReason: "Vertex AI HTTP 429，自動改用備援模型 \(backupModelID)",
               fastFailover: false
           )
       }
   ```

---

### 2.5 項目 05：設定頁 API Key 自動儲存防呆、文案一致性與憑證寫入串列化

#### A. 問題根因與現況證據
1. **測試失敗草稿在關閉視窗時覆寫原本可用金鑰**：
   - `Sources/RecordToTextApp/Sheets/SettingsView.swift:168-176` 的 `.onDisappear`（以及第 `354-360` 行點擊「執行環境檢查…」）只要見到 `normalizedAPIKeyDraft != normalizedInMemoryAPIKey` 且草稿非空，便無條件自動呼叫 `setGoogleAIStudioAPIKey(pendingAPIKey)`。
   - 若使用者原本 Keychain 內已有可用金鑰，貼上另一組錯誤金鑰點「測試連線」得到明確驗證失敗（`apiKeyTestState.succeeded == false`），隨後直接關閉設定視窗想放棄此次修改，`.onDisappear` 仍會把該組已確認失敗的錯誤草稿寫入 Keychain 覆蓋原金鑰！
2. **殘留手動儲存舊文案**：
   - `SettingsView.swift:1212-1214` 測試連線成功訊息仍顯示 `（請記得按「儲存到 Keychain」以套用至工作）`。
   - `AppViewModel.swift:826` `.absent` 狀態說明仍顯示 `尚未儲存憑證。貼上後請按「儲存到 Keychain」。`。
3. **`setGoogleAIStudioAPIKey` 併發重入直接丟棄請求**：
   - `Sources/RecordToTextApp/AppViewModel.swift:848` 開頭為 `guard !isGoogleAIStudioCredentialLoading, !isGoogleAIStudioCredentialSaving else { return false }`。
   - 若使用者在欄位按 Return（觸發非同步 `setGoogleAIStudioAPIKey`）後立刻點「執行環境檢查…」或立刻關閉視窗，或啟動載入 `credentialLoadingTask` 尚未結束即貼上新 Key，第二次呼叫會直接 `return false` 被靜默丟棄，導致緊接執行的 `refreshEnvironment()` 讀到尚未更新的舊憑證狀態。

#### B. 實作規格
1. **精確追蹤「已測試失敗之草稿」並阻擋自動儲存**（`Sources/RecordToTextApp/Sheets/SettingsView.swift`）：
   - 擴充 `SettingsConnectionTestState`（第 `55-96` 行）：
     - 新增 `private(set) var testedInput: String?`
     - `begin(testedInput: String? = nil) -> UUID`：記錄 `self.testedInput = testedInput`
     - `clearResult()` / `cancelForDisappear()`：一併將 `testedInput = nil`
     - `setImmediateFailure(_ message: String, testedInput: String? = nil)`：記錄 `self.testedInput = testedInput`
   - 於 `testGoogleAIStudioAPIKey()`（第 `1187` 行）呼叫 `apiKeyTestState.begin(testedInput: key)`。
   - 更新 `GoogleAIStudioAPIKeyDraftPolicy`（第 `30-53` 行）：
     ```swift
     static func isConfirmedFailedDraft(
         normalizedDraft: String?,
         testState: SettingsConnectionTestState
     ) -> Bool {
         guard let normalizedDraft else { return false }
         return testState.succeeded == false && testState.testedInput == normalizedDraft
     }

     static func pendingAutoSaveDraft(
         normalizedDraft: String?,
         normalizedInMemoryAPIKey: String?,
         testState: SettingsConnectionTestState = .init()
     ) -> String? {
         guard let normalizedDraft,
               normalizedDraft != normalizedInMemoryAPIKey,
               !isConfirmedFailedDraft(normalizedDraft: normalizedDraft, testState: testState)
         else {
             return nil
         }
         return normalizedDraft
     }
     ```
   - 同步更新 `unsavedDraftHint(normalizedDraft:normalizedInMemoryAPIKey:testState:)`：
     - 當 `isConfirmedFailedDraft(...) == true` 時，提示改為：`"此金鑰測試未通過，關閉視窗不會自動覆蓋原設定；若仍要套用請按「儲存到 Keychain」"`。
     - 一般未儲存非空草稿提示維持：`"尚未儲存，按 Return、關閉視窗或點儲存即自動寫入 Keychain"`。
   - **互動語意保證**：
     - `.onDisappear`（`168` 行）與「執行環境檢查…」（`354` 行）均傳入 `testState: apiKeyTestState`：若當前草稿剛測試失敗且未再修改，關閉視窗時**自動放棄草稿、保留原 Keychain 金鑰**（下次重開 `onAppear -> syncAllDraftsFromSettings` 自動顯示原金鑰）；一旦使用者修正草稿任一字元，`normalizedDraft != testState.testedInput`，自動儲存即恢復啟用。
     - 使用者主動點擊「儲存到 Keychain」按鈕（`407` 行）或於輸入框按 Return `.onSubmit`（`385` 行）屬明確手動提交，仍允許寫入（`.onSubmit` 直接對非空 `normalizedAPIKeyDraft != normalizedInMemoryAPIKey` 寫入並 `clearResult()`）。
2. **統一自動儲存文案**（`SettingsView.swift:1212-1214`、`AppViewModel.swift:825-831`）：
   - `SettingsView.swift:1212-1214`：將 `needsSaveWarning` 分支改為：
     `"連線成功：API Key 與模型 \(modelSummary) 可用（按 Return、點「儲存到 Keychain」或關閉視窗即自動套用）。"`
   - `AppViewModel.swift:826`（`case .absent:`）改為：
     `"尚未儲存憑證。貼上後按 Return、點「儲存到 Keychain」或關閉視窗即自動儲存。"`
3. **將 `AppViewModel.setGoogleAIStudioAPIKey` 改為 `@MainActor` 串列 Task 鏈（不丟棄併發請求）**（`Sources/RecordToTextApp/AppViewModel.swift`）：
   - 於 `AppViewModel` 新增私有狀態：
     ```swift
     private var credentialMutationTask: Task<Bool, Never>?
     private var activeCredentialMutationCount = 0
     ```
   - 修改 `setGoogleAIStudioAPIKey(_ apiKey: String?) async -> Bool`（第 `847` 行）：
     - **移除** `guard !isGoogleAIStudioCredentialLoading, !isGoogleAIStudioCredentialSaving else { return false }` 的丟棄邏輯。
     - 改為排入串列鏈並等待完成：
       ```swift
       @discardableResult
       func setGoogleAIStudioAPIKey(_ apiKey: String?) async -> Bool {
           let previousMutation = credentialMutationTask
           let loadingTask = credentialLoadingTask
           activeCredentialMutationCount += 1
           isGoogleAIStudioCredentialSaving = true
           defer {
               activeCredentialMutationCount = max(0, activeCredentialMutationCount - 1)
               isGoogleAIStudioCredentialSaving = activeCredentialMutationCount > 0
           }

           let task = Task { @MainActor [weak self] () -> Bool in
               await loadingTask?.value
               _ = await previousMutation?.value
               guard let self else { return false }
               return await self.performSetGoogleAIStudioAPIKeyBody(apiKey)
           }
           credentialMutationTask = task
           return await task.value
       }
       ```
     - 其中 `performSetGoogleAIStudioAPIKeyBody(_ apiKey: String?) async -> Bool` 封裝原有的 `normalized == nil ? clearGoogleAIStudioAPIKey() : performCredentialIO { ... }` 邏輯（且若 `normalized == Self.normalizedAPIKey(settings.googleAIStudioAPIKey)`、`googleAIStudioCredentialStorageState == .stored` 且 `!hasPendingGoogleAIStudioCredentialMigration`，可直接快速回傳 `true` 免重複寫 Keychain）。
     - 同時修正 `beginCredentialLoading`（`AppViewModel.swift:510-512`）：由於任何在載入期間呼叫的 `setGoogleAIStudioAPIKey` 皆會 `await loadingTask?.value` 在載入完成**之後**串列執行，載入與寫入順序徹底確定、零競態；因此按 Return 後立刻點「執行環境檢查…」時，`await viewModel.setGoogleAIStudioAPIKey(...)`（或補等在途 `await viewModel.waitForPendingCredentialSaves()`）必定在最新憑證落盤後才執行 `refreshEnvironment()`！（於「執行環境檢查…」按鈕之 `else` 分支亦補上 `await viewModel.waitForPendingCredentialSaves()` 再呼叫 `refreshEnvironment()`，確保剛按完 Return 使 `pendingAutoSaveDraft == nil` 時仍會等該筆在途 Return 寫入完成）。

---

### 2.6 項目 06：`MAX_TOKENS` 捨棄段跨模型／跨續跑計費歸屬，以及剪貼簿隱私遮罩補漏

#### A. 問題根因與現況證據
1. **6A — `MAX_TOKENS` 捨棄段計費歸屬與跨暫停續跑遺失**：
   - `Sources/RecordToTextCore/CloudTranscriptionModels.swift:261-276` 的 `CloudTranscriptionMetadataAggregator.totalEstimatedCostUSD` 將 `item.discardedTruncatedUsage` 與 `item.usage` 合併後，一律用子段最終完成的 `item.effectiveModelID` 計價。若父段以高單價 `gemini-4-hydrogen` 或 `gemini-4-neon` 跑滿 `64K` output tokens 觸發 `MAX_TOKENS`，切段後子段因 429 Failover 或手動續跑降級為 `gemini-4-carbon`，前次 `64K` tokens 會被誤用 Carbon 低費率計價，嚴重低估成本。
   - `Sources/RecordToTextCore/TranscriptionEngine.swift:2526, 2755, 2798` 的 `pendingDiscardedUsageByRoot` 僅存於 `runCloudPipeline` 區域記憶體變數；若父段撞 `MAX_TOKENS` 對半切出子段 A、B 後，子段 A 因 429 冷卻暫停或使用者按取消，稍後續跑時 `pendingDiscardedUsageByRoot` 為空字典，前次已寫入 `segment-manifest.json` `discardedDiagnostics` 的捨棄段費用便永遠不會計入最終 `cloudSegmentMetadata` 與 `RecentJobSummary.cloudEstimatedCostUSD`。
   - `Sources/RecordToTextApp/MainWindow/JobDebugPanel.swift:492-503` 的 `developerBadges(for summary: RecentJobSummary)` 忽略了 `summary.cloudEstimatedCostUSD`，直接用 `summary.effectiveModelIDs?.first ?? summary.modelID` 單一費率重算 `summary.cloudUsage`，導致跨模型工作在歷史列表顯示失真費用。
2. **6B — 剪貼簿隱私遮罩缺口**：
   - `Sources/RecordToTextApp/MainWindow/JobDebugPanel.swift:225-276`（`JobDebugClipboard.redactPaths(in:job:)`）：
     1. 尚未遮罩 `job.snapshot.vertexAIGCSBucket` 及日誌／錯誤中的 `gs://<bucket>/...` URI。
     2. 當工作帶有 `job.sourceSlice`（如「切成前後兩段」）且在完成前失敗（`job.outputPath == nil`）時，第 `256-259` 行只註冊了 `"\(stem)\(suffix).txt"`，未註冊 `TranscriptionEngine.outputSuffix` 產生的 `"\(stem)\(suffix)_第\(partIndex)-\(partCount)段.txt"`。
     3. `shouldRedactBareStem`（第 `395` 行）要求 `trimmed.count >= 4 || (hasNonASCII && trimmed.count >= 3)`，導致 **2 字中文私密檔名**（如 `王總.m4a`、`薪資.wav`、`林博.mp3`）在日誌或切片標題中出現裸名 `王總` 時未被遮罩。
   - `Sources/RecordToTextApp/Sheets/RecoveryScanView.swift:323` 呼叫 `JobDebugClipboard.dump(item)` 時未傳入 `systemTempRoot`；且 `JobDebugPanel.swift:304-336` 在 `item.sourcePath == nil`（孤立項目）時未對 `item.directoryPath` 呼叫 `extractUserHomePrefix`，若路徑含其他使用者家目錄前綴 `/Users/<other>/...` 將不會被替換為 `<home>`。

#### B. 實作規格（6A：分模型捨棄段計費與 Manifest 持久化）
1. **新增分模型捨棄用量結構並擴充 `CloudOutputTruncatedError` 與 `CloudTranscriptionMetadata`**（`Sources/RecordToTextCore/CloudTranscriptionModels.swift`）：
   ```swift
   public struct CloudDiscardedModelUsage: Codable, Equatable, Sendable {
       public let modelID: String
       public let usage: CloudUsageMetadata

       public init(modelID: String, usage: CloudUsageMetadata) {
           self.modelID = modelID
           self.usage = usage
       }
   }
   ```
   - `CloudOutputTruncatedError` 新增選填屬性 `public let effectiveModelID: String?`（`init` 預設 `nil`，於 `VertexAIGeminiBackend.swift` 與 `GoogleAIStudioBackend.swift` 拋出截斷錯誤時填入 `effectiveModelID`）。
   - `CloudTranscriptionMetadata` 新增選填屬性：
     `public let discardedTruncatedByModel: [CloudDiscardedModelUsage]?`（`init` 預設 `nil`，保持 JSON 100% 向下相容），並提供合併方法：
     ```swift
     public static func mergedDiscardedEntries(
         _ lhs: [CloudDiscardedModelUsage]?,
         _ rhs: [CloudDiscardedModelUsage]?
     ) -> [CloudDiscardedModelUsage]? {
         let combined = (lhs ?? []) + (rhs ?? [])
         guard !combined.isEmpty else { return nil }
         var order: [String] = []
         var byModel: [String: CloudUsageMetadata] = [:]
         for entry in combined {
             if let existing = byModel[entry.modelID] {
                 byModel[entry.modelID] = existing.merged(with: entry.usage)
             } else {
                 order.append(entry.modelID)
                 byModel[entry.modelID] = entry.usage
             }
         }
         return order.compactMap { id in byModel[id].map { CloudDiscardedModelUsage(modelID: id, usage: $0) } }
     }
     ```
   - 新增 `withDiscardedTruncatedEntries(_ entries: [CloudDiscardedModelUsage]?) -> CloudTranscriptionMetadata`：同時更新 `discardedTruncatedByModel`（同模型歸併）與彙總後的 `discardedTruncatedUsage`（讓既有讀取 `discardedTruncatedUsage` 的統計與測試完全無縫相容）。
   - 更新 `CloudTranscriptionMetadataAggregator.totalEstimatedCostUSD(_ metadata:)`（`256-281` 行）：
     - 對每筆 `item`：
       1. 若 `let u = item.usage`：計算 `u.estimatedCostUSD(modelID: item.effectiveModelID)`（若無法計價回傳 `nil`，與現有契約一致）。
       2. 若 `let entries = item.discardedTruncatedByModel, !entries.isEmpty`：逐筆以 **`entry.usage.estimatedCostUSD(modelID: entry.modelID)`** 累加！
       3. 否則若 `let legacyDiscarded = item.discardedTruncatedUsage`（舊版無 `discardedTruncatedByModel` 之紀錄）：維持以 `legacyDiscarded.estimatedCostUSD(modelID: item.effectiveModelID)` 計價。

2. **於 `AudioSegmentManifest` 與 `CloudResumeCheckpoint` 持久化待吸收捨棄用量**：
   - `AudioSegmentManifest`（`Sources/RecordToTextCore/AudioSegmentation.swift:121-133`）新增選填欄位：
     `public var pendingDiscardedByRoot: [String: [CloudDiscardedModelUsage]]?`（以 `rootID.uuidString` 為 key，預設 `nil`）。
   - `CloudResumeCheckpoint`（`Sources/RecordToTextCore/CloudResumeCheckpoint.swift:25-34, 297-300`）新增：
     `public var pendingDiscardedByRoot: [UUID: [CloudDiscardedModelUsage]] = [:]`
     於 `CloudResumeCheckpointLoader.load` 從 `manifest.pendingDiscardedByRoot` 還原有效 `UUID` 鍵值（若舊版 manifest 無 `pendingDiscardedByRoot`，但 `manifest.discardedDiagnostics` 存在 `.split` 捨棄用量且該時間區段內尚無任何已完成子段吸收 `discardedTruncatedUsage`，亦可選填從最後一筆 `attempt.modelID` 回填，新產生的 manifest 則一律以 `pendingDiscardedByRoot` 精確追蹤）。
   - `TranscriptionEngine.runCloudPipeline`（`Sources/RecordToTextCore/TranscriptionEngine.swift`）：
     - 初始化：`var pendingDiscardedByRoot: [UUID: [CloudDiscardedModelUsage]] = resumeCheckpoint?.pendingDiscardedByRoot ?? [:]`，並同步寫入新建 `segmentManifest.pendingDiscardedByRoot`。
     - 捕捉 `CloudOutputTruncatedError` 時（第 `2795-2800` 行）：以 `let truncatedModel = truncation.effectiveModelID ?? diagnosticCollector.currentModelID ?? job.snapshot.requestedModelID` 將 `CloudDiscardedModelUsage(modelID: truncatedModel, usage: truncatedUsage)` 併入 `pendingDiscardedByRoot[rootID]`，並在寫出 `segmentManifest`（無論 `.split` 分支 `2834` 行或切段上限失敗分支 `2873` 行）前同步更新 `segmentManifest.pendingDiscardedByRoot`（空字典正規化為 `nil`）。
     - 子段完成 `budget.commit` 時（第 `2752-2766` 行）：以 `pendingDiscardedByRoot.removeValue(forKey: rootID)` 取出待吸收陣列呼叫 `result.metadata.withDiscardedTruncatedEntries(...)`，並同步將 `segmentManifest.pendingDiscardedByRoot` 移除該 `rootID` 後寫入 `segmentManifestURL`（原子性確保「正好吸收一次，絕不漏算或重複計算」）。

3. **修正 `JobDebugClipboard.developerBadges(for summary: RecentJobSummary)`**（`Sources/RecordToTextApp/MainWindow/JobDebugPanel.swift:497-501`）：
   ```swift
   if let cost = summary.cloudEstimatedCostUSD
       ?? summary.cloudUsage?.estimatedCostUSD(
           modelID: summary.effectiveModelIDs?.first ?? summary.modelID
       )
   {
       badges.append("預估 \(CloudUsageMetadata.formatCostUSD(cost))")
   }
   ```

#### C. 實作規格（6B：剪貼簿隱私遮罩全面補齊）
1. **遮罩 GCS Bucket 與 `gs://` URI**（`Sources/RecordToTextApp/MainWindow/JobDebugPanel.swift`）：
   - 於 `redactPaths(in:job:)` 中：
     - 若 `let bucket = job.snapshot.vertexAIGCSBucket?.trimmingCharacters(in: .whitespacesAndNewlines), !bucket.isEmpty`：
       解析純 bucket 名稱（剝除可能的前綴 `gs://` 與尾隨 `/`），若非空則加入替換：
       - `("gs://\(cleanBucket)", "gs://<gcs-bucket>")`
       - `(cleanBucket, "<gcs-bucket>")`
   - 於 `applyReplacements(_:to:)` 完成字串替換後，再執行一層正則清洗所有殘留 `gs://` URI（涵蓋執行途中曾更改設定或來自歷史錯誤字串的任意 bucket 與物件路徑）：
     - 將 `gs://(?!<gcs-bucket>(?:$|/))[A-Za-z0-9._-]+(?:/[^\s"'<>；，。、）)]*)?` 替換為 `"gs://<gcs-bucket>/<redacted>"`（若無 `/object` 則為 `"gs://<gcs-bucket>"`），並將 `gs://<gcs-bucket>/[^\s"'<>；，。、）)]+`（非 `<redacted>` 者）統一遮罩物件路徑尾端為 `"gs://<gcs-bucket>/<redacted>"`。
2. **遮罩切半工作衍生檔名**（`JobDebugPanel.swift:255-260`）：
   - 當 `!stem.isEmpty` 時，除了既有的 `derivedFinal` 與 `derivedRaw`，若 `let slice = job.sourceSlice`：
     - 同步加入 `"\(stem)\(job.snapshot.outputFilenameSuffix)_第\(slice.partIndex)-\(slice.partCount)段.txt"` → `"<source-file>"`
     - 同步加入 `"\(stem)\(job.snapshot.rawFilenameSuffix)_第\(slice.partIndex)-\(slice.partCount)段.txt"` → `"<source-file>"`
     - 同步加入無副檔名切片衍生詞幹 `"\(stem)\(job.snapshot.outputFilenameSuffix)_第\(slice.partIndex)-\(slice.partCount)段"` 與 `"\(stem) · \(slice.displayName)"` → `"<source-file>"`
3. **放寬非 ASCII 裸檔名遮罩門檻至 2 字（保護 `王總.m4a` 等 2 字中文檔名）**（`JobDebugPanel.swift:252-275, 315-321, 381-406`）：
   - `fileName`（含副檔名，如 `王總.m4a` 本身即 6 字元 `>= 3` 已會遮罩；若無副檔名或單字加短副檔名如 `王.a`，放寬為 `!ext.isEmpty` 即遮罩 `sourceLastComponent`）。
   - `shouldRedactBareStem(_ stem:)` 第 `395` 行門檻改為：
     ```swift
     guard trimmed.count >= 4 || (hasNonASCII && trimmed.count >= 2) else {
         return false
     }
     ```
   - 同步擴充 `reservedBareStemWords` 加入除錯輸出與系統日誌固定使用的 2 字中文技術詞彙，防止誤遮罩診斷欄位標籤：
     `"開始", "完成", "失敗", "取消", "警告", "重試", "預估", "耗時", "狀態", "版本", "工作", "後端", "模型", "摘要", "片段", "分段", "音訊", "轉錄", "設定", "測試", "檢查", "錯誤", "未知", "正常", "等待", "暫停", "續跑", "重送", "切片", "詞庫", "提示", "環境", "網路", "服務", "時間", "長度", "費用", "格式", "來源", "輸出", "目錄", "檔案", "診斷", "日誌", "總計", "思考", "備援", "區域", "端點", "上傳", "下載", "驗證", "清理", "休眠"`。
4. **補齊復原掃描 `systemTempRoot` 傳遞與孤立項目 `<home>` 萃取**（`AppViewModel.swift`、`RecoveryScanView.swift`、`JobDebugPanel.swift`）：
   - `AppViewModel.swift:145` 將 `private let systemTempRoot: URL?` 暴露唯讀路徑字串屬性：`var systemTempRootPath: String? { systemTempRoot?.path }`。
   - `RecoveryScanView.swift:38-44, 322-326`：將 `systemTempRoot: viewModel.systemTempRootPath` 傳入 `RecoveryScanRow`，並於右鍵選單呼叫 `JobDebugClipboard.dump(item, systemTempRoot: systemTempRoot)`。
   - `JobDebugClipboard.dump(_ item:systemTempRoot:)`（`JobDebugPanel.swift:323-336`）：
     - 無論 `item.sourcePath` 是否為 `nil`，一律對 `item.directoryPath`（以及 `item.summary`、`item.detail` 中可能出現的 `/Users/<username>`）補做家目錄前綴遮罩：
       - `if let dirHome = extractUserHomePrefix(from: item.directoryPath) { replacements.append((dirHome, "<home>")) }`
       - 並在 `applyReplacements` 中或額外以正則將任何 `/Users/(?!Shared(?:/|$))[A-Za-z0-9._-]+` 統一替換為 `"<home>"`，確保孤立項目與跨帳號路徑 100% 不外洩使用者帳號名稱。

---

## 3. 檔案級變更清單（File-by-File Change Matrix）

| 動作 | 檔案路徑 | 主要修改型別／函式 | 變更摘要 | 對應項目 |
| :---: | :--- | :--- | :--- | :---: |
| 修改 | `Sources/RecordToTextCore/ApplicationPaths.swift` | `managedTempRecoveryDirectory`、`resolveCloudRecoveryDirectory` | 下沉受管 `Temp-Recovery/<UUID>` 路徑驗證與「自身 manifest 優先、繼承父目錄次之」解析輔助方法 | `01` |
| 修改 | `Sources/RecordToTextCore/CloudJobContinuation.swift` | `CloudJobContinuation.make` | 支援 `resolveCloudRecoveryDirectory` 退回 `resumeFromRecoveryDirectory`，並新增 `preservedSnapshot` 參數還原被點擊祖先列設定 | `01`, `03` |
| 修改 | `Sources/RecordToTextCore/JobSnapshotEngineSettings.swift` | `JobSnapshot.withCloudContinuationSnapshot` | 從指定參考 `JobSnapshot` 複製雲端引擎／模型／思考／區域設定，保留原分段與輸出契約 | `03` |
| 修改 | `Sources/RecordToTextCore/ProcessRunner.swift` | `ProcessRunner.run` | 預設設定 `process.standardInput = FileHandle.nullDevice`，杜絕背景 process group 讀取 TTY 觸發 `SIGTTIN` | `02` |
| 修改 | `Sources/RecordToTextCore/AudioServices.swift` | `FFmpegService`（4 個轉檔／切片方法） | `normalize`、`extractSegment`、`compressForCloud`、`extractSegmentForCloud` 參數最前方加入 `"-nostdin"` | `02` |
| 修改 | `Sources/RecordToTextCore/SilenceAwareSegmentation.swift` | `FFmpegSilenceDetector.detect` | `silencedetect` 呼叫參數最前方加入 `"-nostdin"` | `02` |
| 修改 | `Tools/PipelineSelfTest/PipelineSelfTest.swift` | `PipelineSelfTest.run` | 合成測試音檔之 `ffmpeg` 參數加入 `"-nostdin"` | `02` |
| 修改 | `Sources/RecordToTextCore/CloudTranscriptionModels.swift` | `CloudDiscardedModelUsage`、`CloudOutputTruncatedError`、`CloudTranscriptionMetadata`、`CloudTranscriptionMetadataAggregator` | 新增分模型捨棄用量紀錄與 `totalEstimatedCostUSD` 分模型精確計價；`CloudOutputTruncatedError` 攜帶 `effectiveModelID` | `06` |
| 修改 | `Sources/RecordToTextCore/AudioSegmentation.swift` | `AudioSegmentManifest` | 新增選填 `pendingDiscardedByRoot: [String: [CloudDiscardedModelUsage]]?` | `06` |
| 修改 | `Sources/RecordToTextCore/CloudResumeCheckpoint.swift` | `CloudResumeCheckpoint`、`CloudResumeCheckpointLoader.load` | 載入並傳遞 `pendingDiscardedByRoot` 供續跑接力 | `06` |
| 修改 | `Sources/RecordToTextCore/VertexAIGeminiBackend.swift` | `sendGenerateContentRequest` | 拋出 `CloudOutputTruncatedError` 時填入 `effectiveModelID` | `06` |
| 修改 | `Sources/RecordToTextCore/GoogleAIStudioBackend.swift` | `sendGenerateContentRequest` | 拋出 `CloudOutputTruncatedError` 時填入 `effectiveModelID` | `06` |
| 修改 | `Sources/RecordToTextCore/TranscriptionEngine.swift` | `summarizeVertexTranscriptWithFailover`、`runCloudPipeline` | 摘要補齊 sticky `.googleAIStudio` → Tier-2 `backupVertex` 降級、移除 `+ retryCount` 雙倍計算；`runCloudPipeline` 將 `pendingDiscardedByRoot` 同步寫入／移出 `segmentManifest` | `04`, `06` |
| 修改 | `Sources/RecordToTextApp/AppViewModel.swift` | `init`、`setGoogleAIStudioAPIKey`、`waitForPendingCredentialSaves`、`googleAIStudioCredentialStorageDescription`、`resendCloudJob`、`markCancelled`、`cancellationRecoveryFailure`、`markFailed`、`systemTempRootPath` | 補齊啟動／取消／失敗之 `Temp-Recovery` 繼承回退；`.preserveOriginal` 傳遞被點擊列快照；API Key 儲存串列化不丟棄並更新文案；暴露 `systemTempRootPath` | `01`, `03`, `05`, `06` |
| 修改 | `Sources/RecordToTextApp/Sheets/SettingsView.swift` | `GoogleAIStudioAPIKeyDraftPolicy`、`SettingsConnectionTestState`、`onDisappear`、`engineSettings`、`testGoogleAIStudioAPIKey` | 阻擋已測試失敗草稿在關視窗／環境檢查時自動覆寫原金鑰；環境檢查前等待在途儲存；清理舊手動儲存提示文案 | `05` |
| 修改 | `Sources/RecordToTextApp/MainWindow/JobDebugPanel.swift` | `JobDebugClipboard` | `developerBadges(for summary:)` 優先讀取 `summary.cloudEstimatedCostUSD`；補齊 GCS Bucket／`gs://` URI、切半衍生名、2 字中文裸檔名與 `/Users/<name>` 遮罩 | `06` |
| 修改 | `Sources/RecordToTextApp/Sheets/RecoveryScanView.swift` | `RecoveryScanView`、`RecoveryScanRow` | 傳遞 `viewModel.systemTempRootPath` 至 `JobDebugClipboard.dump(item, systemTempRoot:)` | `06` |
| 新增／修改 | `Tests/RecordToTextCoreTests/OptimizationSpec20261208Build28Tests.swift`（及既有相關測試檔） | `AC-01` ～ `AC-06` 單元與整合測試 | 完整覆蓋 6 大項正反邊界情境（詳見第 5 章） | `01`–`06` |
| 修改 | `Config/version.env`、`CHANGELOG.md` | `DEFAULT_BUILD_NUMBER=28` | 所有測試通過後遞增 Build 號並補登變更紀錄 | 收尾 |

---

## 4. 向下相容、持久化遷移與回滾策略

1. **JSON 結構 100% 雙向無縫相容**：
   - `CloudTranscriptionMetadata.discardedTruncatedByModel` 與 `AudioSegmentManifest.pendingDiscardedByRoot` 皆為 synthesized `Codable` 之 `Optional` 屬性（預設 `nil`）：
     - 讀取 Build 27 及更早版本留下的 `job-ledger.json`、`recent-jobs.json` 與 `segment-manifest.json`（v3）時自動解碼為 `nil`，退回既有 `discardedTruncatedUsage` 計價邏輯，不拋出解碼錯誤；
     - 同時保留寫入彙總欄位 `discardedTruncatedUsage`，若回滾至 Build 27，舊版 `JSONDecoder` 會自動忽略未知欄位並繼續讀取 `discardedTruncatedUsage`。
2. **既有受損中斷紀錄原地自癒**：
   - 若使用者在升級 Build 28 前已有一筆處於 `.interrupted` 且 `failure.recoveryDirectory == nil`、但 `resumeFromRecoveryDirectory` 仍指向有效 `Temp-Recovery/<parentID>` 的雲端續跑子工作，`CloudJobContinuation.make` 新增的 `resolveCloudRecoveryDirectory` 會在點擊重送時自動找回父目錄檢查點，無須手動清除佇列。
3. **本機 Qwen v2 斷點零影響**：
   - `LocalDecoderIdentity.capture` 的 `ffmpeg -hide_banner -version` 參數與輸出隻字未改，既有 `Temp-Recovery/<UUID>/local-checkpoint-v2` 的 `decoder.signature` 完全相符。

---

## 5. 驗收標準（Acceptance Criteria）與執行步驟指南

### 5.1 逐項驗收標準（`AC-01` ～ `AC-06`）

- [ ] **AC-01（項目 01 — 續跑子工作前置／冷卻階段復原目錄繼承）**：
  1. **冷卻中重啟 App**：父工作完成第 1/2 段後因 HTTP 429（帶未來 `serverNotBefore`）中斷，建立續跑子工作（此時僅 `Temp-Recovery/<parentID>` 存在，`<childID>` 尚未建立）；模擬重新初始化 `AppViewModel` 後，子工作轉為 `.interrupted` 且 `child.failure?.recoveryDirectory == Temp-Recovery/<parentID>`，隨後對子工作呼叫 `CloudJobContinuation.make` 或 `resendCloudJob` 必須成功建立第 3 代續跑工作（`resumeFromRecoveryDirectory == Temp-Recovery/<parentID>`），**不得**拋出 `CloudResumeCheckpointError.missingManifest`。
  2. **冷卻／前置中按取消**：上述子工作在尚未建立 `Temp-Recovery/<childID>` 前呼叫 `cancelJob(child.id)`，取消後 `child.failure?.recoveryDirectory` 必須保留 `Temp-Recovery/<parentID>`（通過 `recovery.json` `metadata.jobID == parentID` 驗證），且 `child.cloudDiagnostics` 不被清空；緊接點擊重送必須從第 2 段續跑而非從第 1 段重做。若子工作已進入管線完成第 2/3 段寫入 `Temp-Recovery/<childID>` 後才取消，則優先保留更新的 `Temp-Recovery/<childID>`。
  3. **前置檢查進 `markFailed`**：模擬雲端與本機 Qwen 續跑子工作在進入 `TranscriptionEngine` 前因環境錯誤進入 `markFailed`（非 `PipelineExecutionError`），`job.failure?.recoveryDirectory` 均須保留受管之 `Temp-Recovery/<parentID>`，`canResumeLocalQwenJob` 與雲端續跑檢查皆維持 `true`。

- [ ] **AC-02（項目 02 — 子程序 `stdin` 關閉與 `ffmpeg -nostdin` 防凍結）**：
  1. 新增 `ProcessRunner` 單元測試：執行 `/bin/cat`（無參數，若 `stdin` 未關閉會永久等待輸入），必須在極短時間內以退出碼 `0`、空 `stdout` 正常返回，證明 `standardInput` 已綁定 `FileHandle.nullDevice`。
  2. 在附帶真實 PTY 的環境（例如 `python3 -c 'import pty, os, sys; ...'` 或互動終端機）執行 `SKIP_APP_BUNDLE=1 REQUIRE_XCTEST=1 scripts/run-checks.sh`，`PipelineSelfTest` 全數場景與靜音偵測皆須順暢通過，無任何 `ffmpeg` 子程序進入 `STAT = T`（`SIGTTIN`）。
  3. `LocalCheckpointV2Tests` 全部通過，`LocalDecoderIdentity.capture` 簽章行為不變。

- [ ] **AC-03（項目 03 — 多代續跑「用原工作設定重試」快照還原）**：
  - 建立父工作 `Job A`（`Vertex AI · gemini-4-neon · high`，已完成第 1/3 段），以 `routeMode: .currentSettings` 改用 `Google AI Studio · gemini-4-carbon · medium` 產生子工作 `Job B` 並模擬 `Job B` 在完成第 2/3 段後失敗（且帶 AI Studio 的 `serverNotBefore` 冷卻）：
    - 對**父工作 `Job A`** 呼叫 `resendCloudJob(jobA.id, routeMode: .preserveOriginal)`：新產生的 `Job C` 必須掛載於 `Job B` 之後（沿用 `Job B` 已完成的 1、2 段檢查點），但 `Job C.snapshot` 必須還原為 **`Vertex AI · gemini-4-neon · high`**，且因配額路由已從 AI Studio 切回 Vertex AI，`Job C.serviceRecovery` 不得繼承 `Job B` 的冷卻鎖定。
    - 對**子工作 `Job B`** 呼叫 `resendCloudJob(jobB.id, routeMode: .preserveOriginal)`：新產生的 `Job C` 則維持 `Job B` 自身的 `Google AI Studio · gemini-4-carbon · medium`。

- [ ] **AC-04（項目 04 — Vertex 全文摘要 sticky AI Studio 二層備援與 `retryCount` 修正）**：
  1. 開啟 `vertexAIIncludeSummary = true` 與 `vertexFastRateLimitFailover = true`（並配置 AI Studio Key）：模擬第 1 段音訊因 Vertex 429 切換至 sticky `Google AI Studio (gemini-4-neon)` 完成轉錄，接著在全文摘要階段模擬 AI Studio 回傳 HTTP 429（或 `quotaExceeded`）：摘要**不得**直接失敗，必須自動降級至 Tier-2 `Vertex AI (gemini-4-carbon)` 完成摘要並產出含摘要之最終文字稿。若 AI Studio 摘要回報明確 Safety Block 或 `CancellationError`，則原樣中止不降級。
  2. 模擬摘要在同一後端經歷 1 次 HTTP 503 重試後於第 2 次發送成功：摘要之 `CloudTranscriptionMetadata.retryCount` 必須精確為 **`1`**（而非舊版的 `2`）；若先在 Primary Vertex 失敗 2 次發送切至 AI Studio 並在 AI Studio 經歷 1 次重試後成功，摘要之 `retryCount` 必須精確為 **`3`**。

- [ ] **AC-05（項目 05 — 設定頁測試失敗草稿不覆寫原金鑰與串列寫入）**：
  1. 初始已儲存有效金鑰 `"AIzaValidKey111"`：當草稿改為 `"AIzaBrokenKey222"` 且 `apiKeyTestState` 標記該草稿測試失敗（`succeeded == false, testedInput == "AIzaBrokenKey222"`）時，`GoogleAIStudioAPIKeyDraftPolicy.pendingAutoSaveDraft(...)` 必須回傳 **`nil`**（模擬關視窗不會覆蓋 `"AIzaValidKey111"`）；若使用者隨後將草稿改為 `"AIzaEditedKey333"`（尚未測試或測試成功），`pendingAutoSaveDraft` 恢復回傳 `"AIzaEditedKey333"`。
  2. 清理後全專案 `Sources/` 不再殘留 `"請記得按「儲存到 Keychain」"` 或 `"貼上後請按「儲存到 Keychain」"` 舊字串。
  3. 使用慢速 Mock `GoogleAIStudioCredentialStoring`（首次寫入延遲 80ms）：連續併發呼叫 `Task { await model.setGoogleAIStudioAPIKey("AIzaFirst") }` 與 `await model.setGoogleAIStudioAPIKey("AIzaSecond")`，第二次呼叫**不得**回傳 `false` 被丟棄，兩次呼叫結束後 Keychain 與 `model.settings.googleAIStudioAPIKey` 必須確定收斂為最新的 **`"AIzaSecond"`** 且 `isGoogleAIStudioCredentialSaving == false`。

- [ ] **AC-06（項目 06 — `MAX_TOKENS` 跨模型／跨續跑計費與剪貼簿隱私遮罩）**：
  1. **跨模型截斷計費**：父段由 `gemini-4-neon` 耗用輸入 `10,000` / 輸出 `64,000` tokens 觸發 `MAX_TOKENS`，對半切段後兩個子段降級由 `gemini-4-carbon` 完成（各耗用輸入 `5,000` / 輸出 `8,000` tokens）：`CloudTranscriptionMetadataAggregator.totalEstimatedCostUSD` 必須精確等於 `usage_neon.estimatedCostUSD(modelID: "gemini-4-neon")! + 2 * usage_carbon.estimatedCostUSD(modelID: "gemini-4-carbon")!`，不得以 Carbon 費率低估前次 Neon 捨棄段。
  2. **跨暫停續跑保留截斷計費**：第 1 段正常完成，第 2 段撞 `MAX_TOKENS` 對半切為第 2、3 段後於第 2 段因 429 暫停中斷；從該 `Temp-Recovery` 檢查點續跑完成第 2、3 段後，最終工作的總 Token 與 `totalEstimatedCostUSD` 必須完整包含暫停前第 2 段母段的 `MAX_TOKENS` 捨棄用量，且恰好計算 1 次。
  3. **`RecentJobSummary` 費用徽章**：跨模型 Failover 工作的 `RecentJobSummary` 呼叫 `JobDebugClipboard.developerBadges(for: summary)` 顯示之金額必須與 `JobDebugClipboard.developerBadges(for: job)`（即 `summary.cloudEstimatedCostUSD`）完全一致。
  4. **隱私遮罩**：建立 `sourcePath = "/Users/chen/機密客戶/王總.m4a"`、`sourceSlice = .init(partIndex: 1, partCount: 2, ...)`、`vertexAIGCSBucket = "corp-secret-audio-bucket"`，並在 `logLines` 與 `failure.technicalDetails` 放入 `"上傳至 gs://corp-secret-audio-bucket/jobs/123/王總.mp3 失敗；目標輸出 王總_逐字稿_第1-2段.txt；裸名 王總"`：
     - `JobDebugClipboard.dump(job)` 輸出中**完全不得包含** `"chen"`、`"機密客戶"`、`"corp-secret-audio-bucket"`、`"王總_逐字稿_第1-2段.txt"` 或 `"王總"`（同時保留日誌固定中文標籤如 `"狀態"`、`"模型"`、`"摘要"` 不被誤遮罩）。
     - 對 `sourcePath = nil`、`directoryPath = "/Users/otheruser/Library/Application Support/record-to-text/Temp-Recovery/<UUID>"` 且自訂 `systemTempRoot = "/Volumes/WorkScratch/rec2t-tmp"` 的 `RecoveryScanItem` 呼叫 `JobDebugClipboard.dump(item, systemTempRoot: ...)`，輸出中**完全不得包含** `"otheruser"` 或 `"WorkScratch"`。

---

### 5.2 Agent 建議分批執行順序（Implementation Workflow）

請執行實作的 Agent 依下列兩批順序推進，每批完成後立即跑單測確認綠燈，避免大範圍同時改動難以定位回歸：

1. **Batch 1 — 核心可靠性、子程序防凍、續跑路由與雲端摘要／計費（項目 01、02、03、04、06A）**
   - 步驟 1：先落地項目 02（`ProcessRunner.swift`、`AudioServices.swift`、`SilenceAwareSegmentation.swift`、`PipelineSelfTest.swift`），確保後續在任何終端機／Agent 背景環境跑 `PipelineSelfTest` 與 `swift test` 永不觸發 `SIGTTIN`。
   - 步驟 2：落地項目 01 與項目 03（`ApplicationPaths.swift`、`JobSnapshotEngineSettings.swift`、`CloudJobContinuation.swift`、`AppViewModel.swift` 續跑與取消／失敗回退）。
   - 步驟 3：落地項目 04 與項目 06A（`CloudTranscriptionModels.swift`、`AudioSegmentation.swift`、`CloudResumeCheckpoint.swift`、`VertexAIGeminiBackend.swift`、`GoogleAIStudioBackend.swift`、`TranscriptionEngine.swift`）。
   - 步驟 4：撰寫並通過 Batch 1 測試（`AC-01`、`AC-02`、`AC-03`、`AC-04`、`AC-06.1`、`AC-06.2`）。

2. **Batch 2 — 設定頁憑證防護、剪貼簿隱私遮罩與版本收尾（項目 05、06B + Build 28 驗證）**
   - 步驟 1：落地項目 05（`AppViewModel.swift` 串列 `setGoogleAIStudioAPIKey` 與文案、`SettingsView.swift` 測試失敗草稿保護與環境檢查等待）。
   - 步驟 2：落地項目 06B（`JobDebugPanel.swift`、`RecoveryScanView.swift`、`AppViewModel.systemTempRootPath`）。
   - 步驟 3：補齊 Batch 2 測試（`AC-05`、`AC-06.3`、`AC-06.4`），確認既有 `JobDebugClipboardTests`、`AppCredentialMigrationTests`、`AppServiceRecoveryTests`、`AppCancellationRecoveryTests`、`VertexFailoverAndContinuationTests` 全數綠燈。
   - 步驟 4：更新 `Config/version.env`（`DEFAULT_BUILD_NUMBER=28`）與 `CHANGELOG.md`，執行下方完整驗證鏈。

---

### 5.3 自動化驗證指令清單

所有測試嚴格使用本機合成音訊與 Mock `URLProtocol`／Mock Store，**禁止**發送真實付費雲端請求：

```bash
# 1. 針對本次新增規格測試快速迭代驗證
swift test --filter OptimizationSpec20261208Build28Tests

# 2. 針對受影響既有測試套件進行回歸驗證
swift test --filter "AppCancellationRecoveryTests|AppServiceRecoveryTests|VertexFailoverAndContinuationTests|AppCredentialMigrationTests|JobDebugClipboardTests|LocalCheckpointV2Tests"

# 3. Python 本機推論與斷點測試
python3 -B Tests/qwen_asr_chunking_test.py
python3 -B Tests/qwen_asr_local_checkpoint_test.py
python3 -B Tests/qwen_asr_mlx_runner_test.py

# 4. 完整專案檢查鏈（含版本契約、repo hygiene、SelfTest、帶 ffmpeg 之 PipelineSelfTest 與全部 XCTest）
SKIP_APP_BUNDLE=1 REQUIRE_XCTEST=1 scripts/run-checks.sh

# 5. Git 差異空白與格式整潔檢查
git diff --check
```
