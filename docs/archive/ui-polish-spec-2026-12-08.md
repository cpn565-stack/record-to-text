# UI Polish Spec 2026-12-08（主視窗視覺減噪）

- **目標版本**：`0.2.1` build `27`（基準：`be0bc6c` build `26` 之後、只新增本規格書的 commit `docs: add UI polish spec 2026-12-08`）
- **範圍**：只動 `Sources/RecordToTextApp` 的 SwiftUI 呈現層，以及對應的 `Tests/RecordToTextCoreTests`。**不改** `RecordToTextCore`、ViewModel 行為、持久化格式、設定頁（`Sheets/*`）。
- **原則**：資訊與功能一個都不能少，只調整**層級、位置、顏色強度**。所有被移位的動作，都必須還能從 `⋯` 選單或右鍵選單操作。
- **平台**：macOS 14+（`Package.swift` `.macOS(.v14)`），主要在 macOS 26 上驗收。不要使用 macOS 26 專屬 API（例如 `glassEffect`）。

---

## 0. 現況問題（基準截圖：淺色、900×780、16 筆已結束紀錄）

1. Composer 有三層框：白卡片 → 虛線拖放框 → 膠囊按鈕。已經有 16 筆紀錄時，大型拖放區仍約 260pt 高，列表被擠到下半部。
2. 卡片（`controlBackgroundColor`）和視窗底色在 macOS 26 淺色模式下幾乎一樣白，層次只靠 hairline。
3. 「來源與輸出檔都找不到」的紀錄：橘色資料夾圖示＋整塊橘色框＋灰掉的 👁／打開文字檔，每筆約 160pt，比成功紀錄還搶眼。
4. 失敗列：紅框裡放錯誤文字＋「在 Finder 顯示復原資料」「刪除保留資料…」，下面又有一排藍色連結「展開日誌（82）」「複製除錯資訊」。
5. 「已結束」標題右邊並排「清除未成功項目（8）」按鈕和紅字「刪除全部已結束」，破壞性動作常駐又搶眼。
6. 狀態列太長：`完成 13:24 · 耗時… · AI Studio · Gemini 4 Carbon · 107.5k tokens · 詞庫：工研院`。
7. 每筆完成紀錄都常駐 👁＋「打開文字檔」，畫面重複。
8. 膠囊列：「+ 補充詞彙」已有圖示又多一個「+」；「詞庫」膠囊一直是醒目的靛藍色，看起來像被選取。
9. 工具列「思考：中」膠囊開頭出現 `⌃⌄`，看起來像數字調整器；兩顆膠囊的自訂 `chevron.up.chevron.down` 和系統選單的 ⌄ 重複。

---

## 1. 項目一覽

| ID | 名稱 | 主要檔案 |
|---|---|---|
| UI-01 | 拖放區改成三種模式（hero／standard／compact） | `DropZoneView.swift`、`ComposerView.swift` |
| UI-02 | 移除框中框 | `ComposerView.swift`、`DropZoneView.swift` |
| UI-03 | 畫布底色＋卡片表面統一 | `AppColors.swift`、`AppComponents.swift`、`MainView.swift`、`JobRowView.swift`、`RecentJobRow.swift` |
| UI-04 | 「檔案已移除」紀錄改成精簡列 | `JobRowView.swift`、`RecentJobRow.swift` |
| UI-05 | Callout 減重＋失敗列次要動作收進 `⋯` | `AppComponents.swift`、`JobRowView.swift`、`RecentJobRow.swift` |
| UI-06 | 「已結束」標題改用「整理」選單 | `JobListView.swift` |
| UI-07 | 狀態列拆成兩行 | `JobRowView.swift`、`RecentJobRow.swift` |
| UI-08 | 非主要完成列的動作按鈕改成滑鼠移入才顯示 | `JobRowView.swift`、`RecentJobRow.swift`、`AppComponents.swift` |
| UI-09 | 膠囊文字與空值樣式 | `SettingChipsBar.swift`、`AppComponents.swift` |
| UI-10 | 膠囊 active 樣式降低強度 | `AppComponents.swift` |
| UI-11 | 工具列膠囊圖示 | `ToolbarModelMenu.swift` |
| UI-12 | 設計 Token 整理 | `AppSpacing.swift`、`AppComponents.swift` |

---

## 2. 詳細規格

### UI-01 拖放區三種模式

新增 `DropZoneView.Mode`，並提供純函式 resolver，方便單元測試：

```swift
extension DropZoneView {
    enum Mode: Equatable { case hero, standard, compact }

    static func resolveMode(hasQueuedOrActiveWork: Bool, hasAnyHistory: Bool) -> Mode {
        if hasQueuedOrActiveWork { return .compact }
        return hasAnyHistory ? .standard : .hero
    }
}
```

- `DropZoneView` 原本的 `compact: Bool` 改成 `mode: Mode`。`showOnboardingSteps` 只在 `.hero` 生效。
- `ComposerView` 的呼叫方式：
  - `hasQueuedOrActiveWork = viewModel.hasQueuedJobs || viewModel.hasActiveJob`
  - `hasAnyHistory = !(viewModel.jobs.isEmpty && viewModel.recentJobs.isEmpty)`
  - 同時更新原本關於 D-04 的註解：D-04 擔心的是「只剩歷史紀錄時拖放入口不明顯」，改由 `.standard` 解決。`.standard` 有主要按鈕，而且整個視窗都能拖放。
- **`.hero`**：維持現有內容（38pt 圖示、標題、格式、`borderedProminent` large 按鈕、步驟提示）。
- **`.standard`（新增）**：單列橫向排版，高度目標約 64–72pt。
  - 左側是 40×40 圓角方塊（`RoundedRectangle(cornerRadius: AppRadius.row)`），填 `AppColors.accent.opacity(0.10)`，中間放 `waveform.badge.plus`（20pt，hierarchical，accent）。
  - 中間 `VStack(alignment: .leading, spacing: 2)`：
    - `Text("將錄音拖入視窗")`，`.headline`
    - `Text("或按 ⌘O 選擇 · M4A、MP3、WAV、AAC、FLAC")`，`.caption`，`.secondary`
  - `Spacer(minLength: AppSpacing.sm)`
  - 右側 `Button("選擇錄音檔…")`，`.borderedProminent`，`.controlSize(.regular)`，保留 `.help`。
- **`.compact`**：維持現有內容。
- 拖曳中（`isTargeted`）三種模式都會把標題換成「放開以加入佇列」，圖示換成 `arrow.down.doc.fill`（維持現有行為）。
- 無障礙：`.accessibilityLabel` 中，`.hero` 與 `.standard` 用「錄音檔拖放區」，`.compact` 用「加入更多錄音檔拖放區」。

### UI-02 移除框中框

- `ComposerView` 保留**唯一一張**外卡片（套用 UI-03 的 `appCardSurface(radius: AppRadius.composer)`），內距 `AppSpacing.lg`。
- `DropZoneView` 自己的底色和虛線框只在以下情況出現：
  - `.hero`：保留虛線框（空狀態需要明確的放置目標）。
  - 任何模式只要 `isTargeted == true`：顯示 accent 虛線框（2pt）＋ accent `statusTintOpacity` 底色。
  - `.standard`／`.compact` 平常：**不畫底色、不畫框**，內距歸零，直接排在卡片內。
- `ComposerView` 在 DropZone 和 `SettingChipsBar` 之間：`.hero` 不加分隔線；`.standard`／`.compact` 插入 `Divider()`，上下間距各 `AppSpacing.md`（取代原本 VStack 的 spacing）。
- `MainView` 整個視窗的拖放 overlay（`isDropTargeted` 時的 accent 外框＋「放開以加入錄音佇列」膠囊）維持不變。

### UI-03 畫布底色＋卡片表面

1. `AppColors` 新增 dynamic canvas 色：

   ```swift
   static let canvas = Color(nsColor: NSColor(name: "RecordToTextCanvas") { appearance in
       let match = appearance.bestMatch(from: [.aqua, .darkAqua, .accessibilityHighContrastAqua, .accessibilityHighContrastDarkAqua])
       switch match {
       case .aqua: return NSColor(white: 0.955, alpha: 1)
       default: return .windowBackgroundColor
       }
   })
   ```

   淺色模式略灰，卡片（`controlBackgroundColor`＝白）就會浮起來。深色與高對比模式沿用系統色。
2. `MainView` 的 `.background(AppColors.windowBackground)` 改成 `.background(AppColors.canvas)`。
3. `AppComponents.swift` 新增共用 modifier：

   ```swift
   struct AppCardSurface: ViewModifier {
       var radius: CGFloat = AppRadius.row
       var fill: Color = AppColors.cardBackground
       var borderColor: Color? = nil       // nil = 預設 hairline
       var borderWidth: CGFloat = 1
       @Environment(\.colorSchemeContrast) private var contrast
       @Environment(\.colorScheme) private var scheme
       func body(content: Content) -> some View {
           content
               .background(fill, in: RoundedRectangle(cornerRadius: radius))
               .overlay {
                   RoundedRectangle(cornerRadius: radius)
                       .stroke(borderColor ?? AppColors.cardBorder(colorSchemeContrast: contrast), lineWidth: borderWidth)
               }
               .shadow(color: .black.opacity(scheme == .dark || contrast == .increased ? 0 : 0.05), radius: 2, y: 1)
       }
   }
   extension View {
       func appCardSurface(radius: CGFloat = AppRadius.row, fill: Color = AppColors.cardBackground,
                           borderColor: Color? = nil, borderWidth: CGFloat = 1) -> some View { ... }
   }
   ```

   `AppColors.cardBorder(colorSchemeContrast:)`：standard 為 `separatorColor.opacity(0.35)`，increased 為 `0.9`。`hairlineBorder` 保留，其他地方繼續使用。
4. 改用 `appCardSurface` 的地方：
   - `ComposerView`（`radius: AppRadius.composer`）
   - `JobRowView.body`：`fill: rowBackground`、`borderColor: rowBorderColor`、`borderWidth: isCompletionHighlighted ? 1.5 : 1`。`rowBorderColor` 非 highlight 時回傳 `nil`。
   - `RecentJobRow.body`
   - 執行中左側 accent 色條維持不變。
5. **陰影不可被裁切**：`MainView` 的 `ScrollView` 內容外層已有水平 `AppSpacing.xxl`、垂直 `AppSpacing.xl` padding，陰影（約 3pt）不會被 ScrollView 邊緣截平。因此：**不要**移除或縮小這組外層 padding；**不要**在 `JobListView` 的列表容器、`ComposerView` 或任何 row 外層加 `.clipped()`／`.clipShape(...)`。

### UI-04 「檔案已移除」紀錄改成精簡列

**適用條件**：`stage == .completed`，而且 `fileStatus` 是 `.outputMissing` 或 `.sourceAndOutputMissing`。下文稱為 **unavailable 模式**。`JobRowView`（completed）與 `RecentJobRow` 都要做。

- **狀態圖示**：`questionmark.folder`，顏色用 `AppColors.neutral`（不要橘色）。
- **標題**：`.foregroundStyle(.secondary)`。
- **metadata 行**：
  - 先放 `StatusBadge(text: fileStatus == .outputMissing ? "文字檔已移除" : "檔案已移除", color: AppColors.neutral)`
  - 再接 `Text(" " + statusWithCompletionTime() + " · " + backendAndModel)`，`.caption`，`.tertiary`
  - **不顯示**耗時、tokens、詞庫。
- **不顯示**：輸出檔名行、warnings callout（gap／timestamp／missing notice 都不顯示，因為文字稿已經不在）、👁、「打開文字檔」、「重送未完成片段」。
- **`⋯` 選單**照常顯示，內容不變（因為 `outputIsAvailable == false`，「在 Finder 顯示」本來就會隱藏）。
- **列內距**：垂直方向改成 `AppSpacing.sm`，水平維持 `AppSpacing.md`。
- **`.sourceMissing`（文字稿還在，只有原始錄音不在）**：
  - 維持一般完成列：綠色勾勾、`AppColors.success`。
  - 不顯示橘色 callout。
  - 在輸出檔名行尾端加 `StatusBadge(text: "原始錄音已移除", color: AppColors.neutral)`。
- `statusColor`／`statusSymbol`：只有 unavailable 模式或 `.hasGaps` 才偏離綠色。`.sourceMissing` 不再變成 warning 色。
- 實作建議：在兩個 row 各加一個 `private var isOutputUnavailable: Bool`，避免條件散落各處。

### UI-05 Callout 減重＋次要動作收進 `⋯`

1. **`InlineCallout`**：
   - 底色維持 `color.opacity(AppColors.statusTintOpacity)`
   - standard contrast **不畫 stroke**；increased contrast 保留 `color.opacity(0.5)` 1pt stroke
   - padding 改成水平 `AppSpacing.md`、垂直 `10`
2. **失敗／中斷／暫停列（`terminalFailureOrRecoveryCallout`）**：
   - 錯誤文字：`.caption.weight(.medium)`，failed 時用 danger 色（維持）。
   - callout 內**只保留**：
     - `failure.partialTranscriptPath != nil` 時顯示「打開未完成稿」，改成 `.buttonStyle(.link)`、`.font(.caption)`
     - 原有的「先前請求結果未知…」提示
   - **移除** callout 內的「在 Finder 顯示復原資料」、「刪除保留資料…」，以及本機 Qwen 續跑按鈕（header 的 `terminalPrimaryRetryButton` 已經涵蓋續跑）。
3. **補進選單**：在 `terminalOverflowMenu` 與 `completedOverflowMenu` 中，`job.failure?.recoveryDirectory != nil` 時，於「從列表刪除」上方新增：

   ```swift
   Section("復原資料") {
       if job.failure?.partialTranscriptPath != nil { Button { openPartialTranscript } label: { Label("打開未完成稿", systemImage: "doc.text") } }
       Button { viewModel.revealRecovery(for: job) } label: { Label("在 Finder 顯示復原資料", systemImage: "folder") }
       Button(role: .destructive) { isDeleteRecoveryPresented = true } label: { Label("刪除保留資料…", systemImage: "trash.slash") }
           .disabled(viewModel.isRecoveryDirectoryInUse(for: job))
   }
   ```

   `contextMenuItems` 也要補上同樣三項（純文字 Button）。
4. **完成含缺口列（`completedWarningsCallout`）**：callout 只留 gap／timestamp 文字，`recoveryArtifactButtons` 移除（已改由上一點的選單提供）。`recoveryArtifactButtons` 不再使用就刪掉。
5. **日誌列（`logHeaderControls`，以及 `RecentJobRow.diagnosticsSection` 的按鈕列）**：
   - 移除行內「複製除錯資訊」按鈕（`⋯` 和右鍵選單都已經有）。
   - 展開按鈕從 `.link` 改成 `.plain`，`.foregroundStyle(.secondary)`，`.font(.caption)`，保留 chevron 和 `JobDebugClipboard.logToggleTitle(...)` 文字。
   - 執行中的工作也套用相同樣式。

### UI-06 「已結束」標題改用「整理」選單

把 `JobListView` 標題列右側的兩顆按鈕換成一個 `Menu`：

```swift
Menu {
    if viewModel.hasUnsuccessfulItemsToClean {
        Button { viewModel.requestUnsuccessfulCleanup() } label: {
            Label(unsuccessfulCleanupButtonTitle + "…", systemImage: "xmark.bin")
        }
        .disabled(viewModel.isUnsuccessfulCleanupRunning)
    }
    if viewModel.hasFinishedJobs {
        Divider()
        Button(role: .destructive) { isClearFinishedJobsPresented = true } label: {
            Label("刪除全部已結束…", systemImage: "trash")
        }
    }
} label: {
    Text(organizeMenuTitle)   // "整理" 或 "整理 · 8 筆未成功"
}
.menuStyle(.borderlessButton)
.fixedSize()
.font(.callout)
.foregroundStyle(.secondary)
.help("清除未成功項目與殘留暫存，或從列表移除全部已結束紀錄（不刪檔案）")
.accessibilityLabel("整理已結束紀錄")
```

- `organizeMenuTitle`：`unsuccessfulJobCount > 0` 時顯示 `"整理 · \(n) 筆未成功"`，否則顯示 `"整理"`。
- `hasUnsuccessfulItemsToClean` 和 `hasFinishedJobs` 都是 false 時，不顯示這個選單。
- 兩個 confirmationDialog 的文案與行為都不變。
- 沒有已結束紀錄時的 `residualCleanupBanner` 維持不變（它是獨立情境）。

### UI-07 狀態列拆成兩行

適用於完成列（`JobRowView.completedTrailingMetadata`、`RecentJobRow.trailingMetadata` 的 completed 分支）：

- **第 2 行（metadata）**：`[狀態＋時間（狀態色）] · 耗時 X · 後端 · 模型`。tokens 與詞庫從這一行移除。
- **第 3 行（輸出行，`completedOutputLine`）**：`doc.text` 圖示 ＋ 輸出檔名（可點，維持現有 Button 與 `.help(outputPath)`）＋ 尾端 `Text(" · " + extras)`，`.caption`，`.tertiary`。
  - `extras` 依序為 `cloudTokenSummary`、`"詞庫：\(name)"`，空的就略過，用 `" · "` 串接。
  - 檔名 `.lineLimit(1).truncationMode(.middle)`，`.layoutPriority(1)`；extras `.lineLimit(1)`。
  - UI-04 的「原始錄音已移除」badge 放在 extras 之後。
- 非完成列（失敗、取消、中斷、等待、執行中）的 metadata 內容不變。
- `JobRowView.metadataLine` 與 `RecentJobRow.metadataLine` 的 `.lineLimit(2)` 改成 `.lineLimit(1)`，`.truncationMode(.tail)`；`.help(fallbackHelp ?? "")` 保留。
- 實作：`JobRowView` 用 `job.cloudTokenSummary` 和 `job.snapshot.glossaryName`；`RecentJobRow` 用 `summary.cloudTokenSummary` 和 `summary.glossaryName`。兩者各抽成 `private var completedExtras: [String]`。

### UI-08 非主要完成列：滑鼠移入才顯示動作按鈕

新增純函式（放在 `AppComponents.swift` 或新檔 `MainWindow/RowActionVisibility.swift`）：

```swift
enum RowActionVisibility {
    static func revealsSecondaryActions(isPrimary: Bool, isHovered: Bool, assistiveAccessActive: Bool) -> Bool {
        isPrimary || isHovered || assistiveAccessActive
    }
    @MainActor static var isAssistiveAccessActive: Bool {
        NSWorkspace.shared.isVoiceOverEnabled || NSApplication.shared.isFullKeyboardAccessEnabled
    }
}
```

- 兩種 row 都加 `@State private var isHovered = false`，在最外層 `.onHover { isHovered = $0 }`。
- **只適用於** `stage == .completed` 而且**不是** unavailable 模式的列。受控元件是 `TranscriptQuickLookButton` 與「打開文字檔」。
- 以下元件**永遠顯示**：
  - `⋯`
  - 「重送未完成片段／重新送出」（缺口復原屬於重要動作）
  - 失敗列的重試
  - 執行中的停止
  - 等待中的 ✕
- 隱藏方式：用 `.opacity(revealed ? 1 : 0)` ＋ `.allowsHitTesting(revealed)` 包住受控元件的 `HStack`，**保留佔位**，避免滑鼠移入時版面跳動。動畫 `.easeOut(duration: 0.12)`；`reduceMotion` 時不加動畫。
- `isPrimaryCompleted && outputIsAvailable` 的那一列維持常駐，按鈕仍是 `borderedProminent`。
- 隱藏狀態下，右鍵選單仍有「快速預覽」「打開文字檔」，功能不會遺失。
- 不要用 `.accessibilityHidden`，隱藏時元件仍要留在無障礙樹中。

### UI-09 膠囊文字與空值樣式

- `SettingChip` 新增參數 `isPlaceholder: Bool = false`。為 true 時，`chipForeground` 回傳 `.secondary`（error 和 locked 的優先順序不變）。
- 補充詞彙膠囊：
  - 空值文字由 `"+ 補充詞彙"` 改成 `"補充詞彙"`
  - `isPlaceholder: count == 0 && !hasRawInput && !hasError`
  - 圖示維持 `plus.bubble`
- 錄音背景膠囊：`isPlaceholder: count == 0 && !hasError`，文字維持「錄音背景：未填寫」。
- 詞庫膠囊：`selectedName == nil` 時 `isPlaceholder: true`。
- accessibility value 不變。

### UI-10 膠囊 active 樣式降低強度

`SettingChip`：

| 狀態 | 背景 | 邊框 |
|---|---|---|
| active（現在 0.10／0.45） | `AppColors.accent.opacity(0.06)` | `AppColors.accent.opacity(0.28)` |
| 預設（現在 `windowBackground.opacity(0.75)`） | `AppColors.cardBackground` | hairline（不變） |

- 預設背景改成 `cardBackground`，是因為 Composer 卡片本身已經是 cardBackground，膠囊只靠 hairline 區分，會更乾淨。
- error 與 locked 樣式不變。

### UI-11 工具列膠囊圖示

**原因（已從程式碼確認）**：macOS 工具列裡的 `Menu`（`.menuStyle(.button)`）轉成 AppKit 按鈕時，會把 label `HStack` 中**第一個** `Image` 搬到文字左側當開頭圖示，並自動在右側補上系統下拉箭頭。`ToolbarThinkingMenu` 不是 xhigh 時沒有開頭圖示，尾端的 `chevron.up.chevron.down` 就是 HStack 裡唯一的 Image，於是被搬到「思考：中」前面，變成 `⌃⌄ 思考：中 ⌄`。`ToolbarModelMenu` 開頭已有 backend 圖示，所以沒有出現同樣的錯位，但自訂 chevron 仍然多餘。修法就是：移除自訂 chevron，並保證每顆膠囊 label 的第一個 Image 是有意義的開頭圖示。

- `ToolbarModelMenu` label：**移除**尾端自訂的 `Image(systemName: "chevron.up.chevron.down")`。開頭的 backend 圖示和文字保留。
- `ToolbarThinkingMenu` label：
  - 移除尾端自訂 `chevron.up.chevron.down`。
  - 非 xhigh 時，開頭加 `Image(systemName: "brain")`，`.foregroundStyle(.secondary)`。
  - xhigh 時維持 `exclamationmark.triangle.fill`（warning 色），**取代** brain 圖示，不要兩個並列。
- 不要加 `.menuIndicator(.hidden)`，保留系統的單一 ⌄。
- 不要改 `MainView` 的 `ToolbarItemGroup`／`HStack(spacing: 6)` 結構，也**不要**改用 `ControlGroup`（會改變 AppKit 轉接方式，結果更難預測）。
- 已知限制：圖示被搬成 AppKit 按鈕圖示後可能以單色（template）呈現，`.foregroundStyle(.secondary)`、warning 色不一定生效。這是現況就有的行為，**不算**驗收失敗，也不要為此加 workaround。
- **驗收**：用 `scripts/build-app.sh` 產生的新版 `.app`（不要覆蓋 `/Applications`）實機截圖。每顆膠囊只能出現一個下拉指示，思考膠囊開頭是 brain 圖示，不是 `⌃⌄`；xhigh 時開頭是三角警示。如果截圖仍不符合，**停手**並回報截圖與觀察，不要嘗試其他改法。

### UI-12 設計 Token 整理

- `AppCard`：`cornerRadius: 13` 改成 `AppRadius.card`，stroke 改用 `AppColors.cardBorder(colorSchemeContrast:)`，維持 `.regularMaterial`（Sheets 使用，**不加陰影**）。
- `AppColors.swift` 裡的 `View.adaptiveGlassSurface(in:)`：兩個分支內容相同，收斂成單一實作並保留函式名稱。註解說明未來可在 macOS 26 SDK 改用 glass。
- 所有新程式碼的間距與圓角都要使用 `AppSpacing`／`AppRadius`，不要寫死數字。例外：UI-01 的 40×40 方塊、UI-05 的垂直 10、shadow 參數。

---

## 3. 不做的事（Non-goals）

- 不改設定頁、Onboarding、Glossary、Environment、Recovery、PromptPreview 等 Sheets。
- 不調整執行中進度列（`ActiveJobProgressView`）與底部 `QueueActionBar`，只會自然套用到新的 canvas 底色。
- 不合併同名重複紀錄，不改排序與 `visibleFinishedLimit = 5`。
- 不新增或移除任何功能、快捷鍵與 confirmationDialog 文案（UI-06 選單標題除外）。
- 不碰 `RecordToTextCore`（包括 `RecentJobFileStatus.displayName` 字串）。

---

## 4. 測試與驗收

### 4.1 單元測試（新增於 `Tests/RecordToTextCoreTests/MainWindowPolishTests.swift`，`@testable import RecordToTextApp`）

| AC | 內容 |
|---|---|
| AC-UI-01 | `DropZoneView.resolveMode`：(false,false)→`.hero`；(false,true)→`.standard`；(true,false)→`.compact`；(true,true)→`.compact` |
| AC-UI-08 | `RowActionVisibility.revealsSecondaryActions` 真值表：isPrimary 或 isHovered 或 assistive 任一為 true 時回傳 true，其餘回傳 false |
| AC-UI-RENDER | 沿用 `MainWindowRedesignTests.testMainViewRendersAllFourCoreStatesAtMinimumAndDefaultWindowSizes` 的 fixture 寫法，新增一個 test：fixture 要包含 completed（檔案存在）、completed（輸出不存在）、completed（只有來源不存在）、failed（有 recoveryDirectory 與 partialTranscriptPath）、hasGaps。在 760×680 與 900×780 下 `NSHostingView` 能 layout，`fittingSize.height > 0`，而且不 crash |
| 既有 | `MainWindowRedesignTests` 與全部既有 XCTest 必須維持綠燈 |

### 4.2 視覺快照（opt-in，不進 CI 判定）

- 在同一個測試檔新增 `testWriteVisualSnapshots()`：只有環境變數 `RECORD_TO_TEXT_UI_SNAPSHOT_DIR` 有設定時才執行，否則 `throw XCTSkip`。
- 用 `NSHostingView(rootView: MainView(viewModel:))`，尺寸 900×780，分別設 `hosting.appearance = NSAppearance(named: .aqua)` 和 `.darkAqua`。layout 完成後先 spin run loop 約 0.5 秒，讓 row 的非同步 `fileStatus` 檢查完成，再用 `bitmapImageRepForCachingDisplay` 與 `cacheDisplay` 輸出 PNG。
- 情境：`empty`（hero）、`history`（4.1 的混合 fixture，standard 模式）、`queued-active`（compact，含執行中與等待）。每個情境輸出淺色與深色共 2 張，總共 6 張。
- Fixture 檔名一律使用假名（例如 `interview-a.m4a`），**不可**使用真實錄音或逐字稿內容。
- 執行方式：

  ```bash
  RECORD_TO_TEXT_UI_SNAPSHOT_DIR=/tmp/rtt-ui-snapshots swift test --disable-sandbox --scratch-path .build --filter MainWindowPolishTests
  ```

- **截圖審閱**：6 張以上屬於批次截圖。若目前 session 已超過 150k tokens，請交給子代理做純文字審閱，不要直接把圖片讀進主 session。審閱清單：
  1. standard 模式下 Composer 高度不超過約 150pt（含膠囊列）
  2. 沒有框中框
  3. 「檔案已移除」列是單行、灰色、沒有橘色
  4. 失敗列 callout 沒有邊框，裡面沒有 Finder／刪除按鈕
  5. 標題列只有一個「整理」選單
  6. 狀態列是單行，tokens 和詞庫在輸出行
  7. 深色模式沒有白色殘塊或看不見的文字
  8. 淺色模式下卡片底邊的微陰影完整，沒有被截平

### 4.3 完整檢查與交付

**順序很重要**：`run-checks.sh` 會先跑 `check-version.sh` 與 `repo-hygiene.sh`，所以完整檢查必須在升版、CHANGELOG、歸檔都完成之後才跑，才算驗到最終狀態。

1. 開發過程中（每個 commit 前）：`swift build --disable-sandbox --scratch-path .build --product record-to-text`，以及 `swift test --disable-sandbox --scratch-path .build --filter MainWindow`。
2. `Config/version.env` 的 `DEFAULT_BUILD_NUMBER` 改成 `27`（`MARKETING_VERSION` 維持 `0.2.1`；`Config/Info.plist` 的 `0.0.0`／`0` 佔位**不要動**）。
3. `CHANGELOG.md` 的 `[Unreleased]` 下新增 `### Changed` 段落，寫一條 `0.2.1 build 27：主視窗視覺減噪…`，摘要 UI-01～UI-12。
4. 用 `git mv UI_POLISH_SPEC_20261208.md docs/archive/ui-polish-spec-2026-12-08.md` 歸檔本檔（沿用現有慣例）。
5. **最終完整檢查**：`SKIP_APP_BUNDLE=1 REQUIRE_XCTEST=1 scripts/run-checks.sh` 全綠，輸出需包含 `Version contract OK: 0.2.1 (27)`。失敗就修正後重跑，不可略過。
6. 實機驗收：用 `scripts/build-app.sh` 產生 `.app` 並回報路徑。**不要覆蓋 `/Applications/record-to-text.app`**（使用者正在使用），等使用者同意後才安裝。

### 4.4 建議 commit 切分

1. `refactor(ui): add canvas color, appCardSurface, and unify radii`（UI-03、UI-12）
2. `feat(ui): three-mode drop zone and single-layer composer`（UI-01、UI-02）
3. `feat(ui): quieter job rows — unavailable rows, callouts, two-line metadata, hover actions`（UI-04、UI-05、UI-07、UI-08）
4. `feat(ui): organize menu, chip placeholders, toolbar icons`（UI-06、UI-09、UI-10、UI-11）
5. `test(ui): main window polish tests and opt-in snapshots`
6. `chore(release): bump build 27, update CHANGELOG, archive UI polish spec`（4.3 第 2～4 步；commit 前先跑完 4.3 第 5 步）

---

## 5. 給執行代理的注意事項

- 以 `docs: add UI polish spec 2026-12-08` 這個 commit 為基準，開始前先確認 `git status` 乾淨。若不乾淨，停手回報，不要 stash 或丟棄使用者的變更。
- 由**單一代理依 4.4 順序循序執行**，不要開平行子代理（這 12 項集中在彼此相依的同一批 View 檔）。
- **禁止 `git push`**；禁止 `--amend`、rebase、reset 或改寫任何既有 commit。每一步都用新 commit。
- `JobRowView.swift` 約 1000 行，請用 ranged `read_file`（每次 200 行以內）分段讀取，不要整檔重寫。修改請用精準 hunk。
- 不要把私人錄音檔名、逐字稿或憑證寫進測試、記憶或 commit message。
- 規格與現有程式碼衝突時（例如某個屬性名稱不存在），以「不改行為、只改呈現」為原則自行對齊，並在完成報告中列出偏差。
