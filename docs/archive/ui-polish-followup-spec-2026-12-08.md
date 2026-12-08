# UI Polish Follow-up Spec 2026-12-08（主視窗減噪後續修正）

- **目標版本**：`0.2.1` build `28`（基準：`c6b2a19` build `27`，`feat(ui): gauge needle icon for thinking capsule`）
- **來源**：build 27 推送後的程式碼審查與 6 張淺／深色實繪快照審查（`MainWindowPolishTests.testWriteVisualSnapshots`）。
- **範圍**：`Sources/RecordToTextApp` 呈現層、`AppViewModel` 的**唯讀**計數屬性與一個 `#if DEBUG` 測試注入點，以及 `Tests/RecordToTextCoreTests`。**不改** `RecordToTextCore`、持久化格式、佇列／續跑行為、Sheets。
- **原則**：延續 `docs/archive/ui-polish-spec-2026-12-08.md`——功能不增不減，只修正層級、顏色、對齊與一致性；被收起的動作都必須仍可從 `⋯` 或右鍵操作。
- **平台**：macOS 14+，不使用 macOS 26 專屬 API。
- **使用者決議（2026-12-08，已定案）**：(1)「整理」選單**保留靛藍色 accent**；(2) 輸出行**維持檔名優先**（不反轉 `layoutPriority`），只補徽章不斷行與 extras tooltip。執行代理不得再更動這兩點。

---

## 0. 審查結論（哪些採納、哪些調整）

| 來源建議 | 結論 | 規格 |
|---|---|---|
| `⋯` 被染成靛藍色 | **採納**。已證實 `.foregroundStyle` 對 borderless `Menu` 無效（「整理」選單同樣寫了 `.foregroundStyle(.secondary)` 仍呈 accent），必須改 menu style／tint | UIF-01 |
| 最新完成稿檔案被移走時沒有常駐「打開文字檔」 | **採納**，改以列回報可用性的方式實作（`JobListView` 本身不知道檔案狀態） | UIF-02 |
| 輸出行 `.layoutPriority(1)` 擠掉 Token／詞庫 | **部分採納（使用者已同意）**。檔名優先是 UI-07 的刻意設計（檔名是輸出主識別），**不反轉**；只修徽章被擠壓與補上被截斷 extras 的 tooltip | UIF-03 |
| 「整理 · N 筆未成功」計數錯位 | **採納並擴大**：另發現「一鍵清除」會刪掉顯示在「進行中」的暫停雲端工作，但確認對話框沒有說明 | UIF-04 |
| 本機 Qwen 右鍵缺「從檢查點續跑」 | **採納**，並把右鍵與 `⋯` 的重試動作改由同一份清單產生，避免再次分歧 | UIF-05 |
| 精簡列 `⋯` 偏上、缺口列重複 ⚠ | **採納** | UIF-06 |
| 隱藏按鈕未跟隨 VoiceOver／鍵盤焦點 | **採納** | UIF-07 |
| 快照沒有真正的執行中狀態 | **採納**，保留原暫停情境另存一組 | UIF-08 |

**不採納（附理由）**

- 反轉檔名與 extras 的 `layoutPriority`：見 UIF-03。
- 「整理」選單改回灰色：實繪中 accent 文字＋系統 ⌄ 讓它一眼可辨識為選單，且是「已結束」標題列唯一動作。保留 accent，只刪掉無效的 `.foregroundStyle(.secondary)`，並記為與 UI-06 的刻意偏差（**使用者 2026-12-08 已確認保留靛藍色**）。
- 快照審查提到的 `QueueActionBar` 三點：右側按鈕組已是 `HStack(alignment: .center)`；勾選框是原生 `.checkbox`；暫停時「開始轉文字」**本來就可點**（build 26 項目 13：點擊後會跳出「請先處理暫停中的雲端工作」引導），不是 disabled 樣式錯誤。

---

## 1. 項目一覽

| ID | 名稱 | 主要檔案 |
|---|---|---|
| UIF-01 | `⋯` 改為中性色並抽成共用元件 | `AppComponents.swift`、`JobRowView.swift`、`RecentJobRow.swift`、`JobListView.swift` |
| UIF-02 | 主要完成列略過已移除輸出 | `JobListView.swift`、`JobRowView.swift`、`RecentJobRow.swift` |
| UIF-03 | 輸出行徽章不被擠壓、extras 補 tooltip | `AppComponents.swift`、`JobRowView.swift`、`RecentJobRow.swift` |
| UIF-04 | 「整理」計數只算已結束區，清除對話框標明暫停工作 | `AppViewModel.swift`（唯讀屬性）、`JobListView.swift`、`MainView.swift` |
| UIF-05 | 終態列重試動作統一（右鍵 ⊇ `⋯`） | `JobRowView.swift` |
| UIF-06 | 精簡列垂直置中、缺口提示去重複圖示 | `JobRowView.swift`、`RecentJobRow.swift` |
| UIF-07 | 次要動作可見性跟隨 VoiceOver 與鍵盤焦點 | `AppComponents.swift`、`JobRowView.swift`、`RecentJobRow.swift` |
| UIF-08 | 快照補真正執行中情境 | `AppViewModel.swift`（`#if DEBUG`）、`MainWindowPolishTests.swift` |

---

## 2. 詳細規格

### UIF-01 `⋯` 改為中性色並抽成共用元件

**現況**：`MainView.swift:172` 的 `.tint(AppColors.accent)` 會傳到每個 `Menu`。`.menuStyle(.borderlessButton)` 的 label 由 AppKit 依 tint 上色，所以下列四處 `⋯` 全是靛藍色，包括等待列灰色 `✕` 旁邊、以及已灰階化的「檔案已移除」列：

- `JobRowView.swift:531-550`（等待列 `⋯`）
- `JobRowView.swift:659-717`（`completedOverflowMenu`）
- `JobRowView.swift:752-835`（`terminalOverflowMenu`）
- `RecentJobRow.swift:365-415`（`overflowMenu`）

**規格**：

1. 在 `AppComponents.swift` 新增共用元件（取代四處重複的 `menuStyle`／`menuIndicator`／`frame(width: 24)`／`help`／`accessibilityLabel`）：

   ```swift
   /// Neutral trailing overflow menu for job rows; must never inherit the window accent tint.
   struct RowOverflowMenu<Content: View>: View {
       var help: String = "更多操作"
       @ViewBuilder let content: Content

       var body: some View {
           Menu {
               content
           } label: {
               Image(systemName: "ellipsis")
                   .foregroundStyle(.secondary)
           }
           .menuStyle(.button)
           .buttonStyle(.borderless)
           .menuIndicator(.hidden)
           .tint(.secondary)
           .frame(width: 24)
           .help(help)
           .accessibilityLabel("更多操作")
       }
   }
   ```

   - 改用 `.menuStyle(.button)` + `.buttonStyle(.borderless)`（與工具列膠囊同一套 AppKit 轉接方式，會遵守 foreground／tint）。
   - 等待列使用 `RowOverflowMenu(help: "更多佇列操作")`。
2. 驗收以快照為準：淺色與深色下 `⋯` 的顏色要和同列 `✕`／次要文字同一層級的灰色。**如果 `.menuStyle(.button)` 仍呈 accent**，依序改試：(a) 保留 `.borderlessButton` 只加 `.tint(Color(nsColor: .secondaryLabelColor))`；(b) 仍失敗就停手，回報兩種寫法的截圖，不要再改其他做法。
3. 點擊區域不可縮小：`⋯` 的可點範圍至少 24×20pt（可加 `.contentShape(Rectangle())`）。
4. `JobListView.swift:131-136` 的「整理」選單：**保留** accent，刪除無效的 `.foregroundStyle(.secondary)`，並在旁邊加一行註解說明是刻意保留 accent（與 UI-06 的偏差）。

### UIF-02 主要完成列略過已移除輸出

**現況**：`JobListView.swift:58` 的 `primaryCompletedID = finished.first(where: \.isSeamlessCompleted)?.id` 只看 stage 與完整性。如果最新一筆的文字檔被移走，它會變成灰色精簡列（沒有按鈕），而第二筆真正可開的文字稿仍被當成次要列，`打開文字檔` 平常 `opacity(0)`，整個視窗就沒有任何常駐的開啟入口。

**規格**：

1. `JobListView` 新增 `@State private var missingOutputIDs: Set<UUID> = []`。
2. `JobRowView` 與 `RecentJobRow` 新增參數 `var onOutputAvailabilityResolved: ((UUID, Bool) -> Void)? = nil`。在既有的背景檢查（`JobRowView.refreshCachedState`、`RecentJobRow.refreshAvailability`）寫回 `@State` 之後，**只對 `stage == .completed` 的列**呼叫 `onOutputAvailabilityResolved(id, computed.outExists)`。
3. `JobListView.finishedRow` 傳入 callback，更新 `missingOutputIDs`（存在就移除、不存在就加入）。現有 `.onChange(of: Set(viewModel.jobs.map(\.id)))` 與 recent 的 onChange 同步 prune `missingOutputIDs`。
4. 抽出純函式，供單元測試：

   ```swift
   static func resolvePrimaryCompletedID(
       candidates: [(id: UUID, isSeamlessCompleted: Bool)],
       missingOutputIDs: Set<UUID>
   ) -> UUID? {
       candidates.first { $0.isSeamlessCompleted && !missingOutputIDs.contains($0.id) }?.id
   }
   ```

   `body` 改用這個函式。
5. 已知且可接受的行為：
   - 列還沒回報前，一律當成「可用」，所以第一次畫面可能先把最新一筆當主要列，回報後才換到下一筆。不要為此加 loading 狀態。
   - 收合在「較早紀錄」裡的列（`LazyVStack` 沒有建立）不會回報，視為可用。
6. 不要在 `body` 或 `JobListView` 裡直接呼叫 `FileManager`（維持 build 26 起「不在 render 時查檔案」的規則）。

### UIF-03 輸出行徽章不被擠壓、extras 補 tooltip

**現況**：`JobRowView.swift:333-379`、`RecentJobRow.swift:193-239`。檔名 `.layoutPriority(1)` 是 UI-07 的刻意設計，**維持不變**。但：

- 「原始錄音已移除」`StatusBadge` 在外層 `HStack` 裡是預設 priority 而且沒有 `lineLimit`，窄視窗時會被擠到換行（直排斷字）。
- extras 被截成 `…` 後，沒有任何方式看到完整的 Token／詞庫。

**規格**：

1. `StatusBadge`（`AppComponents.swift:102-114`）的 `Text` 加上 `.lineLimit(1)` 與 `.fixedSize(horizontal: true, vertical: false)`。這是全域修改，會套用到設定頁與復原掃描的徽章；徽章本來就是短字，這是預期行為。
2. 兩個 row 的 extras `Text` 加上 `.help(extras.joined(separator: " · "))`。
3. 驗收：在 760pt 寬度、檔名 60 個中文字的 fixture 下，徽章維持單行完整顯示，檔名中間截斷，extras 尾端截斷且滑鼠移上去看得到完整內容。

### UIF-04 「整理」計數只算已結束區，清除對話框標明暫停工作

**現況**：

- `JobListView.swift:225-229` 會把 `isCloudRecoveryPaused` 的工作放在「進行中」，但 `unsuccessfulJobCount`（`AppViewModel.swift:1172-1185`）也把它算進去（暫停工作是 `.interrupted`，不在 `protectedJobIDsForUnsuccessfulCleanup` 保護範圍內）。結果「已結束 · 1」底下只有一筆成功紀錄，右邊卻寫「整理 · 1 筆未成功」。
- **更重要的是**：「一鍵清除」本來就會移除暫停工作（`AppViewModel.swift:1204-1206` 的註解寫明），但使用者是從「已結束」標題列按下去的，確認對話框（`MainView.swift:175-189`）也只寫「N 筆未成功紀錄（失敗／取消／中斷）」，不會想到上方「進行中」的暫停工作會一起被清掉。
- `unsuccessfulJobCount == 0` 但有可清暫存目錄時，標題只寫「整理」，看不出有東西可清。

**規格**：

1. `AppViewModel` 新增**唯讀**屬性，放在 `unsuccessfulJobCount` 旁邊，判斷式與 `JobListView.isActiveSectionJob` 的暫停條件一致：

   ```swift
   /// Unsuccessful records the cleanup would remove that are shown in the 進行中 section.
   var pausedUnsuccessfulJobCount: Int {
       let protected = protectedJobIDsForUnsuccessfulCleanup()
       return jobs.filter {
           !protected.contains($0.id) && Self.isUnsuccessfulStage($0.stage) && $0.isCloudRecoveryPaused
       }.count
   }
   ```

2. `JobListView` 的標題改成純函式，供單元測試：

   ```swift
   static func organizeMenuTitle(finishedUnsuccessfulCount: Int, cleanableRecoveryItemCount: Int) -> String {
       if finishedUnsuccessfulCount > 0 { return "整理 · \(finishedUnsuccessfulCount) 筆未成功" }
       if cleanableRecoveryItemCount > 0 { return "整理 · \(cleanableRecoveryItemCount) 項暫存" }
       return "整理"
   }
   ```

   `finishedUnsuccessfulCount = max(0, unsuccessfulJobCount - pausedUnsuccessfulJobCount)`。
3. 選單內的清除項目維持現有 `unsuccessfulCleanupButtonTitle`（反映實際清除範圍）；`pausedUnsuccessfulJobCount > 0` 時在後面加上「（含 \(n) 筆暫停中）」。
4. `MainView.unsuccessfulCleanupConfirmationMessage`：`pausedUnsuccessfulJobCount > 0` 時，在 summary 後面加一句：「其中 \(n) 筆是上方「進行中」暫停的雲端工作，清除後無法再續跑。」
5. 行為不變：清除範圍、保護規則、`residualCleanupBanner` 的觸發條件都不改。

### UIF-05 終態列重試動作統一（右鍵 ⊇ `⋯`）

**現況**：`JobRowView.contextMenuItems`（`JobRowView.swift:863-946`）和 `terminalOverflowMenu`（`752-835`）各寫一份重試邏輯，已經分歧：

- 本機 Qwen 有檢查點時，右鍵**沒有**「從檢查點續跑」，而且把從頭重跑寫成「用原工作設定重試」；`⋯` 則明確寫「用原工作設定從頭重試」。
- 雲端在設定沒變時，右鍵呼叫 `retryJob`，`⋯` 呼叫 `resendCloudJob(.preserveOriginal)`（結果相同，但寫法不一致）。

**規格**：

1. 新增純函式與列舉：

   ```swift
   enum TerminalRetryAction: Equatable {
       case resumeLocalCheckpoint      // 從檢查點續跑
       case restartLocalFromScratch    // 用原工作設定從頭重試
       case retryLocal                 // 用原工作設定重試（沒有檢查點時）
       case resendWithCurrentCloud     // 改用目前雲端設定續跑／重試（…）
       case resendWithOriginalCloud    // 用原工作設定重試（…）
   }

   static func terminalRetryActions(
       isCloud: Bool,
       localResumeAvailable: Bool,
       differsFromCurrentCloud: Bool,
       includeHeaderPrimary: Bool
   ) -> [TerminalRetryAction]
   ```

   | 情境 | `includeHeaderPrimary == false`（`⋯`） | `includeHeaderPrimary == true`（右鍵） |
   |---|---|---|
   | 雲端、設定不同 | `[.resendWithCurrentCloud, .resendWithOriginalCloud]` | 同左 |
   | 雲端、設定相同 | `[.resendWithOriginalCloud]` | 同左 |
   | 本機、有檢查點 | `[.restartLocalFromScratch]` | `[.resumeLocalCheckpoint, .restartLocalFromScratch]` |
   | 本機、無檢查點 | `[]`（標題列已有「重試」） | `[.retryLocal]` |

2. 新增 `@ViewBuilder private func terminalRetryMenuItems(includeHeaderPrimary: Bool)`，依清單產生按鈕，`⋯` 與右鍵都用它。每個 action 的呼叫、標題與 disabled 條件**沿用現有寫法**：
   - `.resumeLocalCheckpoint` → `resumeLocalQwenJobFromCheckpoint`，disabled 條件同 `terminalPrimaryRetryButton`（`localResumeStatus != nil || isRecoveryDirectoryInUse`）。
   - 雲端兩項 → `resendCloudJob(_, routeMode:)`，`.disabled(resendStatus != nil)`。右鍵不再呼叫 `retryJob`。
   - 本機兩項 → `retryJob`。
3. 右鍵選單可以使用 `Label`（含圖示），與 `⋯` 一致。
4. 「用目前設定建立新工作」「檢視轉錄提示」「日誌」「復原資料」等其他項目不在本項範圍，維持原樣。

### UIF-06 精簡列垂直置中、缺口提示去重複圖示

1. **精簡列 `⋯` 置中**：`JobRowView.headerRow`（`163-188`）與 `RecentJobRow.headerRow`（`99-123`）的 `HStack(alignment: .top, ...)` 改成 `HStack(alignment: isOutputUnavailable ? .center : .top, ...)`。一般列維持 `.top`（按鈕對齊標題行）。
2. **缺口提示去重複 ⚠**：標題列左邊已經是橘色 `exclamationmark.triangle.fill`。`JobRowView.completedWarningsCallout`（`381-403`）與 `RecentJobRow.warningsCallout`（`241-263`）內：
   - 缺口訊息從 `Label(gapMessage, systemImage: "exclamationmark.triangle.fill")` 改成純 `Text(gapMessage)`（字型與顏色不變）。
   - 時間標記提示也改成純 `Text`，讓兩行左緣對齊，與失敗列 callout（純文字）一致。
   - 只有時間標記提示、沒有缺口的完成列：標題列是綠勾，callout 的橘色底已經表達警示，不需要另外的圖示。

### UIF-07 次要動作可見性跟隨 VoiceOver 與鍵盤焦點

**現況**：`RowActionVisibility.isAssistiveAccessActive`（`AppComponents.swift:126-128`）是 static 計算屬性，只在 `body` 重算時讀一次。App 開著時才打開 VoiceOver，列不會重繪；鍵盤 Tab 到隱藏的按鈕時，按鈕仍是 `opacity(0)`（`allowsHitTesting(false)` 不影響鍵盤焦點）。

**規格**：

1. 函式改為四個輸入：

   ```swift
   static func revealsSecondaryActions(
       isPrimary: Bool, isHovered: Bool, isFocused: Bool, assistiveAccessActive: Bool
   ) -> Bool {
       isPrimary || isHovered || isFocused || assistiveAccessActive
   }
   ```

2. 兩個 row 新增：
   - `@Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled`
   - `@FocusState private var focusedSecondaryAction: SecondaryAction?`（`enum SecondaryAction { case quickLook, openText }`），在 `TranscriptQuickLookButton` 與「打開文字檔」加上 `.focused($focusedSecondaryAction, equals: ...)`。
3. `assistiveAccessActive` 改為 `voiceOverEnabled || NSApplication.shared.isFullKeyboardAccessEnabled`；`isFocused` 為 `focusedSecondaryAction != nil`。
4. `RowActionVisibility.isAssistiveAccessActive` 不再使用就刪除。
5. 仍然不可使用 `.accessibilityHidden`。

### UIF-08 快照補真正執行中情境

**現況**：`MainWindowPolishTests.makeQueuedActiveScenarioModel`（`360-435`）先把 `.transcribing` 寫進磁碟再建立 `AppViewModel`，啟動復原（`AppViewModel.swift:385-408`）把它轉成 `.interrupted`＋暫停。所以 `queued-active` 快照實際拍到的是橘色暫停列，沒有拍到藍色左邊條、`ActiveJobProgressView` 與底部「取消目前工作」。`jobs` 與 `activeJobID` 是 `private(set)`，測試無法直接設定。

**規格**：

1. 在 `AppViewModel.swift` **同一個檔案**（`private(set)` 的 setter 只有同檔可用）新增：

   ```swift
   #if DEBUG
   extension AppViewModel {
       /// Snapshot/test seam only: installs in-memory jobs without persisting,
       /// scheduling the queue, or starting an engine.
       func installSnapshotFixture(jobs fixtureJobs: [TranscriptionJob], activeJobID fixtureActiveID: UUID?) {
           jobs = fixtureJobs
           activeJobID = fixtureActiveID
       }
   }
   #endif
   ```

   - 不呼叫 `persistJobs()`、`scheduleQueueIfNeeded()`。
   - Release 建置（`scripts/build-app.sh` 使用 `-c release`）不會包含這段。
2. 測試情境調整：
   - `queued-active`：用一般流程建立 model（磁碟只放已結束紀錄），再呼叫 `installSnapshotFixture`，放入 1 筆 `.transcribing`（`progressUnit = "waiting|2|4"`）＋2 筆 `.queued`，`activeJobID` 設為執行中那筆。
   - 新增 `paused` 情境：沿用現在「寫磁碟再啟動」的做法，保留暫停列的覆蓋。
   - 快照總數由 6 張變成 8 張（4 情境 × 淺／深）。
3. 新增單元測試 `testSnapshotFixtureKeepsRunningStateForRendering`：installSnapshotFixture 之後，`model.jobs` 中該筆仍是 `.transcribing`、`model.activeJobID` 等於該筆、`QueueActionBar.shouldShow(for:)` 為 `true`；結束時呼叫 `stopAllForTermination()` 不會 crash。

---

## 3. 不做的事（Non-goals）

- 不改 `RecordToTextCore`、持久化格式、清除範圍與保護規則、續跑／重送行為。
- 不改 Sheets（設定、Onboarding、Glossary、Environment、Recovery、PromptPreview）。
- 不改 `QueueActionBar`、`ActiveJobProgressView` 的版面。
- 不處理 build 27 審查中的核心問題（續跑子工作遺失 `Temp-Recovery` 關聯、`ProcessRunner` stdin、摘要備援、遮罩補漏等），那些另案處理。

---

## 4. 測試與驗收

### 4.1 單元測試（加在 `Tests/RecordToTextCoreTests/MainWindowPolishTests.swift`）

| AC | 內容 |
|---|---|
| AC-UIF-02 | `resolvePrimaryCompletedID`：(a) 第一筆可用就選第一筆；(b) 第一筆在 `missingOutputIDs` 時選第二筆；(c) 跳過非 seamless；(d) 全部缺檔回傳 `nil` |
| AC-UIF-04 | `organizeMenuTitle`：(3,0)→「整理 · 3 筆未成功」；(0,2)→「整理 · 2 項暫存」；(0,0)→「整理」；(1,5)→優先顯示未成功。另以 fixture 驗證：1 筆暫停雲端工作＋1 筆成功時，`pausedUnsuccessfulJobCount == 1` 且 `unsuccessfulJobCount - pausedUnsuccessfulJobCount == 0` |
| AC-UIF-05 | `terminalRetryActions` 依 §UIF-05 表格的 8 個組合逐一斷言 |
| AC-UIF-07 | `revealsSecondaryActions` 四輸入真值表（16 組），取代舊的三輸入測試 |
| AC-UIF-08 | `testSnapshotFixtureKeepsRunningStateForRendering` |
| 既有 | `MainWindowRedesignTests`、`MainWindowPolishTests` 其餘測試與全部 XCTest 維持綠燈；`testThinkingCapsuleLeadingSymbolTracksLevelAndExists` 不受影響 |

### 4.2 視覺快照（opt-in）

```bash
RECORD_TO_TEXT_UI_SNAPSHOT_DIR=/tmp/rtt-ui-snapshots \
  swift test --disable-sandbox --scratch-path .build --filter MainWindowPolishTests < /dev/null
```

8 張屬於批次截圖，交給子代理做純文字審閱。審閱清單：

1. 所有列的 `⋯` 都是中性灰，與等待列的 `✕` 同一層級（淺／深色）。
2. `history`：最新一筆「檔案已移除」時，下一筆可用完成列常駐 `打開文字檔`（`borderedProminent`）。
3. 精簡列的 `⋯` 與圖示、標題區塊垂直置中。
4. 缺口列的 callout 內沒有第二顆 ⚠。
5. `queued-active`：執行中列有藍色左邊條、淡藍底與進度列，底部列顯示「取消目前工作」。
6. `paused`：暫停列維持橘色暫停圖示；「已結束」右側不再顯示「1 筆未成功」。
7. 深色模式沒有白色殘塊或看不清的文字。

### 4.3 完整檢查與交付

**順序很重要**：`run-checks.sh` 會先跑 `check-version.sh` 與 `repo-hygiene.sh`，完整檢查必須在升版、CHANGELOG、歸檔都完成之後才跑。

> [!IMPORTANT]
> 在代理的終端機中執行 `scripts/run-checks.sh` 時，**一定要加 `< /dev/null`**。`ProcessRunner` 目前沒有關閉子程序的 stdin，`pipeline-self-test` 呼叫的 `ffmpeg` 在有 TTY 的背景環境會收到 `SIGTTIN` 而永久停住（build 27 審查時已重現）。這個問題本規格不修。

1. 開發過程中（每個 commit 前）：`swift build --disable-sandbox --scratch-path .build --product record-to-text`，以及 `swift test --disable-sandbox --scratch-path .build --filter MainWindow < /dev/null`。
2. `Config/version.env` 的 `DEFAULT_BUILD_NUMBER` 改成 `28`（`MARKETING_VERSION` 維持 `0.2.1`；`Config/Info.plist` 的佔位值不要動）。
3. `CHANGELOG.md` 的 `[Unreleased]` → `### Changed` 新增一條 `0.2.1 build 28：主視窗減噪後續修正…`，摘要 UIF-01～UIF-08。
4. `git mv UI_POLISH_FOLLOWUP_SPEC_20261208.md docs/archive/ui-polish-followup-spec-2026-12-08.md`。
5. **最終完整檢查**：`SKIP_APP_BUNDLE=1 REQUIRE_XCTEST=1 scripts/run-checks.sh < /dev/null` 全綠，輸出包含 `Version contract OK: 0.2.1 (28)`。
6. 實機驗收：用 `scripts/build-app.sh` 產生 `.app` 並回報路徑。**不要覆蓋 `/Applications/record-to-text.app`**，等使用者同意後才安裝。

### 4.4 建議 commit 切分

1. `refactor(ui): neutral RowOverflowMenu and non-wrapping status badges`（UIF-01、UIF-03）
2. `fix(ui): pick an available primary completed row and center unavailable rows`（UIF-02、UIF-06）
3. `fix(ui): scope organize count to finished rows and warn about paused cleanup`（UIF-04）
4. `refactor(ui): share terminal retry actions between context and overflow menus`（UIF-05）
5. `fix(a11y): reveal hover actions on VoiceOver and keyboard focus`（UIF-07）
6. `test(ui): running-state snapshot fixture and follow-up polish tests`（UIF-08 與 §4.1）
7. `chore(release): bump build 28, update CHANGELOG, archive follow-up spec`（§4.3 第 2～4 步；commit 前先跑完第 5 步）

---

## 5. 給執行代理的注意事項

- 以 `c6b2a19` 之上的規格提交 `docs: add UI polish follow-up spec (build 28)` 為基準，開始前確認 `git status` 乾淨；不乾淨就停手回報，不要 stash 或丟棄使用者的變更。
- 由**單一代理依 §4.4 順序循序執行**，不要開平行子代理（項目集中在同一批 View 檔）。
- **禁止 `git push`**；禁止 `--amend`、rebase、reset 或改寫任何既有 commit。
- `JobRowView.swift` 約 1080 行、`AppViewModel.swift` 約 4150 行，請用 ranged `read_file`（每次 200 行以內）分段讀取，用精準 hunk 修改，不要整檔重寫。
- 不要把私人錄音檔名、逐字稿或憑證寫進測試、記憶或 commit message；fixture 一律用假名（例如 `interview-a.m4a`）。
- 規格與現有程式碼衝突時（例如屬性名稱不同），以「不改行為、只改呈現」為原則自行對齊，並在完成報告中列出偏差。UIF-01 第 2 點的停手條件必須遵守。
