# UI Motion Polish Spec 2026-12-11（主視窗與設定頁絲滑微動效完整規格書）

- **制定日期**：2026-12-11
- **目標版本**：`0.2.1` build `30`（基準：`a1b6b69` build `29`，`chore(release): bump build 29 and update CHANGELOG for core optimization items 01-06`）
- **參考標竿**：`@dev_ya`（Yanis Lebzar）微互動設計語言（Blur-Crossfade 模糊交叉轉場、高阻尼無過衝彈簧、`matchedGeometryEffect` 單一實體跨區滑移、`.numericText()` 數字槽輪滾動、抗擠壓 `.clipped()` 折疊展開、按壓縮放與即時狀態膠囊變形），轉化為符合 macOS 原生工具 App 克制審美的實作規範。
- **範圍**：`Sources/RecordToTextApp` 呈現層與 `Tests/RecordToTextCoreTests` 測試層。**不改** `RecordToTextCore` 業務邏輯、持久化格式、佇列排程、雲端／本機轉錄管線或既有功能行為。
- **平台契約**：macOS 14.0+（Swift tools 5.10、Swift 5 語言模式 / SwiftPM，零外部依賴）。**嚴禁**使用 macOS 15+ / 26+ 專屬 API。原生的型別化 `Transition.blurReplace` 雖自 macOS 14 可用（注意 `AnyTransition.blurReplace` 成員拼法無效），為精確控制模糊半徑、縮放比例及位移並統一 `AnyTransition` 介面，全專案模糊縮放轉場一律採本規格定義之 `AppBlurScaleModifier`／`AnyTransition.appBlurScale(radius:scale:yOffset:)` 實作。

---

## 1. 設計哲學與四大核心不變量（Invariants）

### 1.1 為什麼這樣設計會「極度絲滑」且不花俏
1. **以「微模糊＋透明＋微縮放（Blur-Crossfade）」消除硬切換閃爍**：人眼對銳利文字與邊框的瞬間跳變極度敏感。所有模式切換、文字狀態替換與區塊進退場，皆在 `opacity` 之外疊加 `3–6pt` 短暫高斯模糊與 `0.97–0.99` 微縮放，抹除交替瞬間的生硬閃爍。
2. **全域高阻尼零過衝彈簧，僅在明確物理事件給微回彈**：90% 的版面高度插值、卡片跨區滑移、滑塊移動均使用高阻尼無過衝彈簧（`bounce: 0.0`），呈現精密機械般的柔順減速而非廉價果凍晃動；僅在「拖放吸納」、「完成打勾」與「驗證失敗短抖動」賦予克制的物理回彈。
3. **單一實體空間連續性（Spatial Continuity）**：工作從「等待中 → 進行中 → 已結束」跨區移動，以及設定頁三張引擎卡的選取框切換，皆由同一視覺實體滑移到位，讓視線無須重新搜尋焦點。
4. **多感官微編排同步（Micro-Choreography）**：單一操作牽動的圖示變形、數字滾動、容器高度與底色變化共用同一條時間曲線，搭配 `.clipped()` 抗擠壓剪裁，杜絕文字被壓扁或重折行跳動。

### 1.2 核心工程不變量（必守防呆）
1. **高頻狀態零動效抖動（High-Frequency Isolation）**：`AppViewModel` 於轉錄期間會高頻更新 `jobs`（`progressCurrent`、`logLines` 等）。**嚴禁**對 `viewModel.jobs`、`viewModel.recentJobs`、`activeJob` 或整筆 `TranscriptionJob` 綁定 `.animation(..., value:)`，亦**嚴禁**使用無 `value:` 的隱式 `.animation(_:)`；列表、Composer 及底部列只針對結構、模式與相關橫幅顯示狀態（如 `ListStructureSignature`、`BarMode`、`DropZoneView.Mode`）觸發版面動畫，進度比例、秒數、筆數與人類可讀摘要只驅動各自的小元件。
2. **初次掛載與背景磁碟檢查零閃爍（Zero Mount Flicker & Disabled-Animation Transaction）**：`JobRowView.refreshCachedState` 與 `RecentJobRow.refreshAvailability` 保留既有背景 I/O 與取消檢查；在主執行緒寫回狀態時，**絕對不可**使用 `withAnimation`，且必須以 `Transaction(animation: nil)` 設定 `disablesAnimations = true`，用同一個 `withTransaction` 包住本列 `@State` 更新及同步 `onOutputAvailabilityResolved` 回呼（涵蓋可能改變 `missingOutputIDs`、`primaryCompletedID`、`revealed` 的更新）。磁碟結果到達即顯示新狀態；首次顯示既有完成列、捲動重掛載及檔案狀態修正均不得播放完成彈跳。
3. **無障礙動態減量 100% 退化與單向彈跳事件（`accessibilityReduceMotion` & Unidirectional Triggers）**：從 `@Environment(\.accessibilityReduceMotion)` 讀取系統設定，透過 `AppMotion.resolved`、`AppMotion.perform`、`AppMotion.transition` 或局部明確 `reduceMotion` 分支控制。開啟「減少動態效果」時，所有位移、縮放、模糊、彈跳、數字滾動、符號替換動效、呼吸光暈與錯誤抖動一律退化為立即更新或純 `.opacity` 變化。事件型彈跳只由允許動效（`!reduceMotion`）時發生的正向事件遞增單向整數 trigger，拖離、階段回退、切換 Reduce Motion 或重新掛載都不觸發。
4. **尊重 AppKit 原生選單與既有版面尺寸契約**：保留原生 `Menu`（工具列膠囊、`⋯`、「整理」維持靛藍 accent）、`Popover`、`Sheet` 與 `confirmationDialog` 外殼行為；`ComposerView` 於 `.standard` 靜止態 `fittingSize.height <= 150pt`；完成列檔名保留 `layoutPriority(1)`、單行 `StatusBadge` 與 extras tooltip；`ToolbarThinkingMenu` 保留單一前導 `Image` 及 AppKit toolbar bridge 行為；新增 `.clipped()` 只用在展開子面板、`ComposerView` 的 `.padding(AppSpacing.lg)` 與 `.appCardSurface` 之間，以及 `QueueActionBar` 內容容器；次要完成列按鈕維持固定佔位、VoiceOver、完整鍵盤操作與 `@FocusState`，卡片陰影、邊框與右側 `⋯` 位置皆保留。

---

## 2. 項目總覽（UIM-01 ～ UIM-10）

| ID | 模組主題 | 主要涉及檔案 |
| :---: | :--- | :--- |
| **UIM-01** | `AppMotion` 物理曲線系統、macOS 14 `appBlurScale` 轉場、按壓 `ButtonStyle` 與錯誤抖動原語 | `DesignSystem/AppMotion.swift`（新增）、`DesignSystem/AppComponents.swift` |
| **UIM-02** | `ComposerView` ＆ `DropZoneView` 三段模式高度平滑插值、模糊變形與磁吸拖放回饋 | `MainWindow/ComposerView.swift`、`MainWindow/DropZoneView.swift`、`MainWindow/MainView.swift` |
| **UIM-03** | `QueueActionBar` 毛玻璃底部列滑入退場、等待／執行模式交叉變形與計數槽輪 | `MainWindow/MainView.swift`、`MainWindow/QueueActionBar.swift` |
| **UIM-04** | `JobListView` 工作卡片跨區 `matchedGeometryEffect` 空間滑移與低頻結構簽章隔離 | `MainWindow/JobListView.swift` |
| **UIM-05** | `ActiveJobProgressView` 進度條連續線性滑行、4 步里程碑動態推進與計時器槽輪 | `MainWindow/ActiveJobProgressView.swift` |
| **UIM-06** | `JobRowView` ＆ `RecentJobRow` 狀態圖示替換、抗擠壓折疊面板、懸停動作與完成慶祝回饋 | `MainWindow/JobRowView.swift`、`MainWindow/RecentJobRow.swift`、`MainWindow/JobListView.swift` |
| **UIM-07** | `Copy → ✓ 已複製` 自動復位膠囊狀態機、設定晶片與工具列思考指針動態切換 | `DesignSystem/AppComponents.swift`、`MainWindow/SettingChipsBar.swift`、`MainWindow/JobDebugPanel.swift`、`MainWindow/ToolbarModelMenu.swift`、`Sheets/SettingsView.swift` |
| **UIM-08** | 設定頁／新手引導：三引擎卡 `matchedGeometryEffect` 滑動選取框、API Key 測試失敗抖動與步驟過渡 | `Sheets/BackendSelectionCard.swift`、`Sheets/SettingsView.swift`、`Sheets/OnboardingView.swift`、`Sheets/GlossaryManagerView.swift` |
| **UIM-09** | 效能隔離、防打斷與 Reduce Motion 全域稽核（移除舊有散落 `.easeOut`／`.easeInOut`） | 全 `Sources/RecordToTextApp` 視圖層 |
| **UIM-10** | 自動化動效契約測試、8 張淺／深色實繪快照驗收與 Build 30 交付 | `Tests/RecordToTextCoreTests/MainWindowMotionTests.swift`（新增）、`Config/version.env`、`CHANGELOG.md` |

---

## 3. 詳細技術規格

### UIM-01：`AppMotion` 物理曲線系統、轉場與觸覺原語

1. **新增 `Sources/RecordToTextApp/DesignSystem/AppMotion.swift`**：
   集中管理所有動畫曲線、Reduce Motion 閘道、macOS 14 相容之 Blur-Scale 轉場、按壓縮放樣式與錯誤抖動修飾符：

   ```swift
   import SwiftUI

   /// Centralized motion tokens and accessibility-safe animation primitives (macOS 14+).
   enum AppMotion {
       /// Fast, crisp micro-interaction spring (hover reveals, pill switches, copy feedback, numeric ticks).
       static let snappy: Animation = .snappy(duration: 0.22, extraBounce: 0.0)

       /// High-damping, zero-overshoot layout spring (height morphs, cross-section card moves, accordions, action bar).
       static let layout: Animation = .spring(duration: 0.32, bounce: 0.0)

       /// Subtle tactile bounce reserved strictly for physical arrival events (file drop target, job completion highlight).
       static let celebrate: Animation = .spring(duration: 0.38, bounce: 0.20)

       /// Smooth fade-out curve for transient completion highlights.
       static let highlightSettle: Animation = .smooth(duration: 0.50, extraBounce: 0.0)

       /// Continuous linear interpolation bridging 0.35s periodic progress ticks without stepping.
       static let progressGlide: Animation = .linear(duration: 0.38)

       /// Micro-press spring for custom plain-styled interactive pills and cards.
       static let press: Animation = .snappy(duration: 0.14, extraBounce: 0.0)

       /// Returns `nil` when Reduce Motion is enabled so value-driven `.animation(_:value:)` becomes instant.
       static func resolved(_ animation: Animation, reduceMotion: Bool) -> Animation? {
           reduceMotion ? nil : animation
       }

       /// Executes `updates` inside `withAnimation` only when Reduce Motion is disabled.
       static func perform(_ animation: Animation, reduceMotion: Bool, _ updates: () -> Void) {
           if reduceMotion {
               updates()
           } else {
               withAnimation(animation, updates)
           }
       }

       /// Degrades spatial/blur transitions to pure `.opacity` when Reduce Motion is active.
       static func transition(_ transition: AnyTransition, reduceMotion: Bool) -> AnyTransition {
           reduceMotion ? .opacity : transition
       }
   }

   /// macOS 14-compatible equivalent of Blur-Crossfade (`opacity + gaussian blur + subtle scale + optional y-offset`).
   struct AppBlurScaleModifier: ViewModifier {
       let blurRadius: CGFloat
       let scale: CGFloat
       let opacity: Double
       let yOffset: CGFloat

       func body(content: Content) -> some View {
           content
               .opacity(opacity)
               .blur(radius: blurRadius)
               .scaleEffect(scale)
               .offset(y: yOffset)
       }
   }

   extension AnyTransition {
       static func appBlurScale(
           radius: CGFloat = 5,
           scale: CGFloat = 0.975,
           yOffset: CGFloat = 0
       ) -> AnyTransition {
           .modifier(
               active: AppBlurScaleModifier(blurRadius: radius, scale: scale, opacity: 0, yOffset: yOffset),
               identity: AppBlurScaleModifier(blurRadius: 0, scale: 1, opacity: 1, yOffset: 0)
           )
       }
   }

   /// Subtle tactile press feedback for custom `.plain` capsule chips and selection cards.
   /// Never apply to native AppKit `.bordered` / `.borderedProminent` buttons or `Menu` controls.
   struct TactileSurfaceButtonStyle: ButtonStyle {
       var pressedScale: CGFloat = 0.97
       var isLocked: Bool = false
       @Environment(\.accessibilityReduceMotion) private var reduceMotion

       func makeBody(configuration: Configuration) -> some View {
           let shouldScale = configuration.isPressed && !isLocked && !reduceMotion
           configuration.label
               .scaleEffect(shouldScale ? pressedScale : 1.0)
               .animation(reduceMotion ? nil : AppMotion.press, value: configuration.isPressed)
       }
   }

   /// High-damping 2-cycle horizontal decay shake (~190ms) for explicit validation failures.
   private struct ErrorShakeModifier: ViewModifier {
       let trigger: Int
       let reduceMotion: Bool

       func body(content: Content) -> some View {
           if reduceMotion {
               content
           } else {
               content.keyframeAnimator(initialValue: CGFloat.zero, trigger: trigger) { view, xOffset in
                   view.offset(x: xOffset)
               } keyframes: { _ in
                   CubicKeyframe(-6, duration: 0.045)
                   CubicKeyframe(5, duration: 0.045)
                   CubicKeyframe(-3, duration: 0.045)
                   CubicKeyframe(1.5, duration: 0.030)
                   CubicKeyframe(0, duration: 0.025)
               }
           }
       }
   }

   extension View {
       func appErrorShake(trigger: Int, reduceMotion: Bool) -> some View {
           modifier(ErrorShakeModifier(trigger: trigger, reduceMotion: reduceMotion))
       }
   }
   ```

2. **更新 `SettingChip`（`Sources/RecordToTextApp/DesignSystem/AppComponents.swift:192-267`）**：
   - 新增 `@State private var isHovered = false` 與 `@Environment(\.accessibilityReduceMotion) private var reduceMotion`。
   - 將 `.buttonStyle(.plain)` 改為 `.buttonStyle(TactileSurfaceButtonStyle(pressedScale: 0.97, isLocked: isLocked))`。
   - 未鎖定（`!isLocked`）且 `isHovered` 時：邊框不透明度微幅提升（例如一般態 hairline → `Color(nsColor: .separatorColor).opacity(0.75)`，啟用態 `0.28 → 0.42`），背景加上極淡高光過渡，並綁定 `.animation(AppMotion.resolved(AppMotion.snappy, reduceMotion: reduceMotion), value: isHovered)` 及 `value: isActive`、`value: isError`。
3. **於 Commit 1 同步建立 `Tests/RecordToTextCoreTests/MainWindowMotionTests.swift`**：
   - 先行覆蓋 `AppMotion.resolved`、`AppMotion.perform`、`AppMotion.transition` 三個閘道在 `reduceMotion == true` 與 `false` 的行為（`AnyTransition` 未實作 `Equatable`，驗證正式閘道採用的可比較選擇或可觀察呈現行為，不比對 SwiftUI 私有型別名稱或除錯字串）。

---

### UIM-02：`ComposerView` ＆ `DropZoneView` 三段模式變形與磁吸拖放回饋

**現況問題**：`ComposerView.swift:28-46` 與 `DropZoneView.swift:51-90` 在 `.hero`（空狀態）↔ `.standard`（僅有歷史紀錄）↔ `.compact`（排隊或執行中）切換時完全無高度插值與內容過渡；全視窗拖放提示覆層（`MainView.swift:49-66`）閃現閃退。

**實作規格**：
1. **`ComposerView.swift`**：
   - 讀取 `@Environment(\.accessibilityReduceMotion) private var reduceMotion`。
   - 在外層 `VStack`（`.padding(AppSpacing.lg)` 之後、`.appCardSurface(radius: AppRadius.composer)` 之前）加上 `.clipped()`，並加上：
     `.animation(AppMotion.resolved(AppMotion.layout, reduceMotion: reduceMotion), value: dropZoneMode)`
   - `if dropZoneMode != .hero { Divider().transition(.opacity) }`，讓分隔線隨高度收放平滑淡入淡出。
   - **尺寸契約**：`.standard` 靜止態 `fittingSize.height` 必須維持 `<= 150pt`（不可增加額外常駐垂直 padding）。
2. **`DropZoneView.swift`**：
   - 保留 `MainView` 唯一的全視窗 `.onDrop` 與同一個拖放狀態，`isTargeted` 由 `MainView` 持有並經 `ComposerView` 傳入。
   - `switch mode` 的 `.hero`、`.standard`、`.compact` **內部內容分支**各自加上明確 `.id(mode)` 與 `.transition(AppMotion.transition(.appBlurScale(radius: 5, scale: 0.98), reduceMotion: reduceMotion))`。
   - 三種模式的前導圖示（`waveform.badge.plus` ↔ `arrow.down.doc.fill`）在允許動效時加上 `.contentTransition(.symbolEffect(.replace))`，並以單向事件計數器 `dropBounceTrigger` 控制 `.symbolEffect(.bounce, value: dropBounceTrigger)`——**僅在拖入的 `false → true` 且 `!reduceMotion` 事件遞增一次**，拖離或切換 Reduce Motion 不彈跳；標題文字平滑切換。
   - 當 `isTargeted` 變化時，懸停外框加上極克制的磁吸放大 `.scaleEffect(isTargeted && !reduceMotion ? 1.008 : 1.0)`，並將原本第 85 行 `.easeOut(duration: 0.15)` 升級為 `AppMotion.resolved(AppMotion.celebrate, reduceMotion: reduceMotion)`。
3. **`MainView.swift` 全視窗拖放覆層（第 `49-66` 行）**：
   - 讀取 `@Environment(\.accessibilityReduceMotion) private var reduceMotion`。
   - 將 `.overlay { if isDropTargeted { ... } }` 內部邊框加上 `.transition(.opacity)`，頂部浮動膠囊 `Label("放開以加入錄音佇列", ...)` 加上 `.transition(AppMotion.transition(.appBlurScale(radius: 6, scale: 0.94, yOffset: -8), reduceMotion: reduceMotion))`，於 `.overlay` 容器掛上 `.animation(AppMotion.resolved(AppMotion.snappy, reduceMotion: reduceMotion), value: isDropTargeted)`，並保留滑鼠事件穿透（`.allowsHitTesting(false)`）。

---

### UIM-03：`QueueActionBar` 底部毛玻璃動作列進出與狀態變形

**現況問題**：`MainView.swift:37-41` 的 `QueueActionBar` 直接由 `if` 控制生硬跳出／消失；點擊「開始轉文字」切換為「取消目前工作」、或出現休眠倒數橫幅時無平滑過渡。

**實作規格**：
1. **`MainView.swift` 底部進出動畫**：
   - 抽出 `let showsQueueActionBar = QueueActionBar.shouldShow(for: viewModel)`。
   - 於 `.safeAreaInset(edge: .bottom, spacing: 0)` 內以容器包裹 `if showsQueueActionBar`，為 `QueueActionBar` 加上：
     `.transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))`
     並在該 inset 容器綁定 `.animation(AppMotion.resolved(AppMotion.layout, reduceMotion: reduceMotion), value: showsQueueActionBar)`。
2. **`QueueActionBar.swift` 內部低頻狀態機與數字滾動**：
   - 讀取 `@Environment(\.accessibilityReduceMotion) private var reduceMotion`。
   - 定義低頻狀態簽章（**嚴禁**綁定 `viewModel.jobs` 或 `activeJob` 全物件）：
     ```swift
     enum BarMode: Equatable {
         case active
         case queued
         case sleepOnly
     }

     static func resolveBarMode(hasActiveJob: Bool, hasQueuedJobs: Bool) -> BarMode {
         if hasActiveJob { return .active }
         if hasQueuedJobs { return .queued }
         return .sleepOnly
     }
     ```
   - 整列是否出現仍由 `QueueActionBar.shouldShow(for: viewModel)` 決定；`resolveBarMode` 以 active 優先、再判斷 queued、兩者皆無時回傳 `.sleepOnly`。
   - `activeBarContent` 與 `queuedBarContent` 切換加上 `.transition(AppMotion.transition(.appBlurScale(radius: 4, scale: 0.985), reduceMotion: reduceMotion))`。
   - 休眠倒數／訊息橫幅與 `hasCloudRecoveryPausedJob` 橘色暫停提示加上 `.transition(AppMotion.transition(.appBlurScale(radius: 4, scale: 0.98, yOffset: 4), reduceMotion: reduceMotion))`。
   - 裁切（`.clipped()`）僅限 `QueueActionBar` 內容容器，並僅對低頻狀態綁定動畫：
     - `value: Self.resolveBarMode(hasActiveJob: viewModel.hasActiveJob, hasQueuedJobs: viewModel.hasQueuedJobs)` → `AppMotion.layout`
     - `value: viewModel.queueSleep.countdownUntil != nil`、`value: viewModel.queueSleep.message`、`value: hasCloudRecoveryPausedJob`、`value: isSplittingAudio` → `AppMotion.layout`
   - 等待筆數文字（`等待 \(count) 筆`、`另有 \(queuedCount) 筆等待`）加上 `.contentTransition(.numericText())` 與 `.animation(AppMotion.resolved(AppMotion.snappy, reduceMotion: reduceMotion), value: viewModel.queuedJobCount)`。

---

### UIM-04：`JobListView` 工作卡片跨區 `matchedGeometryEffect` 空間導引與結構簽章隔離

**現況問題**：`JobListView.swift:70, 88, 144` 三個區塊皆使用 `LazyVStack` 且無重排／跨區動畫。當工作由「等待中」升至「進行中」，或完成後落入「已結束」頂部時，卡片瞬間消失並瞬移。

**隱藏陷阱與防呆**：
- `LazyVStack` 會延遲子視圖測量並破壞跨區塊 `matchedGeometryEffect`。由於「進行中」（通常 1～2 筆）、「等待中」（通常個位數）與「已結束前 5 筆（`primarySlice`）」筆數皆極小，此三處**改用標準 `VStack(spacing: AppSpacing.sm)`**；唯獨「較早紀錄（`olderSlice`）」折疊區內可能累積數十至上百筆歷史紀錄，**維持 `LazyVStack`** 以兼顧效能！
- 執行中工作完成時仍留在 `viewModel.jobs`（屬於 `FinishedJobItem.live(job)`，同樣渲染 `JobRowView` 且擁有相同 `UUID`），因此跨區共用同一個 `@Namespace` ID 即可讓同一張卡片連貫滑入「已結束」第一列。

**實作規格**：
1. 於 `JobListView` 新增 `@Namespace private var jobCardNamespace`。
2. 新增純結構簽章型別，並提供正式簽章計算供 `JobListView` 與單元測試共用（確保測試直接驗證正式計算在高頻進度／日誌更新下**不會**改變此簽章）：
   ```swift
   struct ListStructureSignature: Equatable {
       let activeIDs: [UUID]
       let queuedIDs: [UUID]
       let primaryFinishedIDs: [UUID]
       let olderFinishedCount: Int
       let primaryCompletedID: UUID?
       let hasResidualBanner: Bool
   }
   ```
3. 將 `active`、`queued`、`primarySlice` 的列表容器由 `LazyVStack` 改為 `VStack(spacing: AppSpacing.sm)`，並為其中每一列掛上：
   - `.matchedGeometryEffect(id: job.id, in: jobCardNamespace)`（`primarySlice` 使用 `item.id`）
   - `.transition(AppMotion.transition(.appBlurScale(radius: 4, scale: 0.975, yOffset: 6), reduceMotion: reduceMotion))`
4. 各區塊本身（`if !active.isEmpty`、`if !queued.isEmpty`、`if !finished.isEmpty`、`residualCleanupBanner`）加上 `.transition(AppMotion.transition(.appBlurScale(radius: 4, scale: 0.99), reduceMotion: reduceMotion))`。
5. 在 `JobListView` 最外層 `VStack` 僅針對 `value: structureSignature` 綁定 `AppMotion.resolved(AppMotion.layout, reduceMotion: reduceMotion)`（**嚴禁**綁定 `viewModel.jobs`）。
6. 區塊標題計數（`進行中 · N`、`等待中 · N`、`已結束 · N`）與 `organizeMenuTitle`（「整理 · N 筆未成功」）加上 `.contentTransition(.numericText())`，分別綁定各自計數值以 `AppMotion.snappy` 滾動更新。

---

### UIM-05：`ActiveJobProgressView` 進度條連續滑行、4 步里程碑推進與計時槽輪

**現況問題**：`BreathingProgressBar`（`ActiveJobProgressView.swift:305`）每 `0.35s` 取樣一次但未對寬度做動畫插值，進度呈階梯跳動；`StageStepperView`（`211-292`）切換階段圖示與連接線為瞬間硬切；倒數與耗時秒數無數字滾動。

**實作規格**：
1. **`BreathingProgressBar` 零階梯感連續滑行**：
   - 保留省電的 `TimelineView(.periodic(from: .now, by: reduceMotion ? 1 : 0.35))`（不改為無限 120Hz loop 以免背景耗電）。
   - 對填色 `Capsule` 的 `.frame(width: activeWidth)` 補上平滑線性插值：
     `.animation(reduceMotion ? nil : AppMotion.progressGlide, value: fraction)`
     使每 `0.35s` 的推進無縫銜接成連續滑行；當 `completedSegments` 增加時同樣平滑推進至新段位。
2. **`StageStepperView` 4 步里程碑動態推進**：
   - 讀取 `@Environment(\.accessibilityReduceMotion) private var reduceMotion`。
   - 每個節點 `Image(systemName: symbolName(for: index))` 在允許動效時使用符號替換（`.contentTransition(.symbolEffect(.replace))`），並以單向事件 trigger 控制 `.symbolEffect(.bounce, value: stepBounceTrigger)`——**僅在 `activeIndex` 實際向前推進跨過里程碑且 `!reduceMotion` 時**遞增對應節點 trigger，初次掛載、階段回退或切換 Reduce Motion 不彈跳。
   - 節點間連接線（`maxWidth: 26, height: 1.5` 圓角線條）：底層維持分隔線灰底，上層疊加 `AppColors.success.opacity(0.65)` 填色層，以 `.scaleEffect(x: index < activeIndex ? 1 : 0, y: 1, anchor: .leading)` 從左至右平滑填滿。
   - 整個 `StageStepperView` 綁定 `.animation(AppMotion.resolved(AppMotion.layout, reduceMotion: reduceMotion), value: activeIndex)`。
3. **進度／復原提示切換與計時數字槽輪**：
   - 定義輕量列舉 `private enum ProgressDisplayMode: Equatable { case serviceRecovery(CloudServiceRecovery.State), networkRecovery(CloudNetworkRecovery.State), cloudSegments, determinate, indeterminate }`，讓 `progressOrRecoveryBody` 在正常進度與冷卻／斷網等待提示間切換時，以 `.appBlurScale(radius: 4, scale: 0.985)` 搭配 `AppMotion.layout` 平滑過渡。
   - `serviceRecoveryCallout` 與 `networkRecoveryCallout` 的倒數秒數文字加上 `.contentTransition(.numericText(countsDown: true))` 與 `.animation(AppMotion.resolved(AppMotion.snappy, reduceMotion: reduceMotion), value: remaining)`。
   - `cloudSegmentProgress` 的 `· 本段已耗時 \(segSeconds) 秒` 與 `JobElapsedView`（`ActiveJobProgressView.swift:437`）的時間字串加上 `.contentTransition(.numericText())`（並於 `TimelineView` 內對秒數變化綁定 `AppMotion.resolved(AppMotion.snappy, reduceMotion: reduceMotion)`）。

---

### UIM-06：`JobRowView` ＆ `RecentJobRow` 卡片微動效、抗擠壓折疊面板與完成慶祝回饋

**實作規格**：
1. **狀態圖示替換、執行中左邊條進退場與無動畫磁碟回寫（`JobRowView.swift`、`RecentJobRow.swift`）**：
   - `statusIconView`（`199-209` 行）：`Image(systemName: statusSymbol)` 在允許動效時加上 `.contentTransition(.symbolEffect(.replace))`，完成綠勾以單向事件計數器 `completionBounceTrigger` 控制 `.symbolEffect(.bounce, value: completionBounceTrigger)`——**只對該工作剛轉入完成態（非完成 → `.completed`、輸出可用且 `!reduceMotion`）的事件彈跳**，首次顯示既有完成列、捲動重掛載及檔案狀態修正均不得播放完成彈跳。
   - `JobRowView.refreshCachedState` 與 `RecentJobRow.refreshAvailability`：保留既有背景 I/O 與取消檢查；在主執行緒寫回狀態時，以 `Transaction(animation: nil)` 設定 `disablesAnimations = true`，用同一個 `withTransaction` 包住本列狀態更新及同步 `onOutputAvailabilityResolved` 回呼（涵蓋 `missingOutputIDs`、`primaryCompletedID`、`revealed` 的連動更新），兩個函式皆禁止使用 `withAnimation`。
   - 左側藍色執行指示條（`70-77` 行）：加上 `.transition(reduceMotion ? .opacity : .scale(scale: 0.35, anchor: .leading).combined(with: .opacity))`，並在卡片外層針對 `value: isRunningJob` 與 `value: isCompletionHighlighted` 綁定動畫。
   - 完成高光閃爍（`JobListView.swift:288-318` `handlePotentialCompletionTransition`）：進場由 `.easeOut(0.2)` 改為 `AppMotion.celebrate`，停留 `1.4s` 後退場由 `.easeOut(0.45)` 改為 `AppMotion.highlightSettle`，保留取消過期清除工作的行為。
2. **抗擠壓折疊面板（日誌、診斷與「較早紀錄」）**：
   - **`JobRowView.logHeaderControls`（`479-500` 行）與 `RecentJobRow.diagnosticsSection`（`280-295` 行）**：
     - 統一使用原生按鈕語意與單一 `Image(systemName: "chevron.right")`，透過 `.rotationEffect(.degrees(isExpanded ? 90 : 0))` 平滑旋轉（不再硬切兩個不同 SF Symbol），保留展開／收合的輔助使用標籤。
     - 展開標題中的日誌行數（`展開日誌（12）`）加上 `.contentTransition(.numericText())`。
     - `toggleLogExpansion()` 與 `toggleDiagnostics()` 改用 `AppMotion.perform(AppMotion.layout, reduceMotion: reduceMotion)`。
     - `expandedDebugPanel` 加上 `.transition(AppMotion.transition(.appBlurScale(radius: 4, scale: 0.985, yOffset: -4), reduceMotion: reduceMotion))`，面板外層包裹區加上 `.clipped()` 防止展開／收合過程文字擠壓外溢。
   - **`JobListView`「較早紀錄（N）」折疊區（`JobListView.swift:150-164`）**：
     - 將原生無動畫的 `DisclosureGroup` 改為自訂標題列原生按鈕（`chevron.right` 90° 旋轉 ＋ `Text("較早紀錄（\(olderSlice.count)）").contentTransition(.numericText())`），點擊時以 `AppMotion.perform(AppMotion.layout, reduceMotion: reduceMotion)` 切換 `isOlderHistoryExpanded`；下方保留 `LazyVStack` 並加上 `.transition(AppMotion.transition(.appBlurScale(radius: 4, scale: 0.99, yOffset: -6), reduceMotion: reduceMotion))` 與外層 `.clipped()`。內容容器需留足繪製卡片陰影的空間，裁切邊界避免緊貼卡片外緣，並維持既有無障礙標籤與按鈕語意。
3. **執行中日誌摘要平滑換句（`JobRowView.swift:462-467`）**：
   - 當 `isRunningJob` 顯示 `status = JobDebugClipboard.statusSummary(from: job.logLines)` 時，為該 `Text(status)` 加上 `.id(status)`、`.transition(AppMotion.transition(.appBlurScale(radius: 3, scale: 0.99), reduceMotion: reduceMotion))` 與 `.animation(AppMotion.resolved(AppMotion.snappy, reduceMotion: reduceMotion), value: status)`（`statusSummary` 已過濾底層 HTTP／budget 雜訊，僅在人類可讀狀態句更新時柔和交替）。
4. **次要完成列懸停動作顯露（`JobRowView.swift:599-601`、`RecentJobRow.swift:361-363`）**：
   - 保留不變的按鈕佔位（**不可**用 `if revealed` 以免擠動右側 `⋯` 與觸發版面跳動），在既有 `.opacity(revealed ? 1 : 0)` 旁加上 `.scaleEffect(revealed || reduceMotion ? 1.0 : 0.96, anchor: .trailing)`，並將動畫改為 `AppMotion.resolved(AppMotion.snappy, reduceMotion: reduceMotion)`（保留 `UIF-07` 的 VoiceOver 與 `@FocusState` 完整行為）。

---

### UIM-07：`Copy → ✓ 已複製` 自動復位膠囊、設定晶片與工具列指針動態

**實作規格**：
1. **新增共用複製確認元件／狀態控制（`AppComponents.swift`）**：
   ```swift
   /// Reusable copy action button that morphs `icon + label` into a green confirmation
   /// state with blur-scale width adaptation and automatically resets after `resetDelay`.
   struct AnimatedCopyButton: View {
       let title: String
       var copiedTitle: String = "已複製"
       var systemImage: String = "doc.on.doc"
       var controlSize: ControlSize = .regular
       var borderless: Bool = false
       var resetDelay: Duration = .milliseconds(1600)
       let action: () -> Void

       @Environment(\.accessibilityReduceMotion) private var reduceMotion
       @State private var isCopied = false
       @State private var resetTask: Task<Void, Never>?
       ...
   ```
   - 點擊時執行 `action()`，以 `AppMotion.perform(AppMotion.snappy, reduceMotion: reduceMotion)` 設 `isCopied = true`：
     - 圖示由 `systemImage` 經 `.contentTransition(.symbolEffect(.replace))` 切換為 `"checkmark"`（渲染 `AppColors.success`）。
     - 文字以 `.id(isCopied)` 搭配 `.appBlurScale(radius: 3, scale: 0.97)` 在 `title` 與 `copiedTitle` 間交叉淡變，按鈕膠囊寬度平滑自適應。
   - 啟動 `resetTask`（先取消前一次未完成 task），`1.6s` 後以 `AppMotion.snappy` 自動復位回 `isCopied = false`；`onDisappear` 取消 `resetTask`。
   - **套用位置**：
     - `JobDebugPanel.swift`（`ExpandableDebugTextPanel` 頂部工具列）：取代原本不會自動復位的 `copiedUUID` 按鈕，保留開發者模式複製 UUID 按鈕。
     - `SettingsView.swift`（「資料與關於」分頁）：取代 `copiedAppSupportPath` 與 `copiedBundlePath` 兩顆「複製路徑」按鈕（刪除該兩個舊 `@State Bool`）。
2. **`SettingChipsBar.swift` 與 `ToolbarModelMenu.swift` 微動效**：
   - `SettingChipsBar`：
     - 切換本機 Qwen ↔ 雲端引擎時，`recordingContextChip` 的出現／消失加上 `.transition(AppMotion.transition(.appBlurScale(radius: 4, scale: 0.95), reduceMotion: reduceMotion))`，於 `FlowLayout` 綁定 `value: viewModel.settings.backendType != .localQwen`（`AppMotion.layout`）。
     - `temporaryTermsChip` 的圖示（`plus.bubble` ↔ `exclamationmark.triangle.fill`）加上 `.contentTransition(.symbolEffect(.replace))`；晶片文字與 Popover 內的詞彙計數加上 `.contentTransition(.numericText())`。
   - `ToolbarThinkingMenu` ＆ `ToolbarModelMenu`（`ToolbarModelMenu.swift`）：
     - `ToolbarThinkingMenu` 前導儀表指針圖示（`gauge.with.dots.needle.33percent` / `50percent` / `67percent` / `exclamationmark.triangle.fill`）與 `ToolbarModelMenu` 後端圖示加上 `.contentTransition(.symbolEffect(.replace))`（注意維持單一前導 `Image` 以相容 AppKit toolbar bridge，不破壞 `testThinkingCapsuleLeadingSymbolTracksLevelAndExists`）。

---

### UIM-08：設定頁與新手引導之滑動選取框、API Key 錯誤抖動與分頁過渡

**實作規格**：
1. **`BackendSelectionRow` ＆ `BackendSelectionCard` 滑動選取框（`Sheets/BackendSelectionCard.swift`）**：
   - **`BackendSelectionRow` 是三張引擎卡的共用父層**：在 `BackendSelectionRow` 宣告 `@Namespace private var backendSelectionNamespace` 與 `@Environment(\.accessibilityReduceMotion) private var reduceMotion`，由其 `HStack` 內的 `ForEach` 把同一個 `Namespace.ID` 傳給每張 `BackendSelectionCard`。設定頁與新手引導各自建立一個 `BackendSelectionRow` 實例。
   - 只有選取卡（`isSelected == true`）顯示靛藍高亮底色（`AppColors.accent.opacity(0.07)`）與 `1.5pt` 靛藍描邊；將兩者組成單一圖層，只掛一次 `.matchedGeometryEffect(id: "selectedBackendCard", in: backendSelectionNamespace)`。
   - 點擊切換三張引擎卡時，以 `AppMotion.perform(AppMotion.snappy, reduceMotion: reduceMotion)` 更新選取，保留原有引擎切換、快取與環境更新行為，使選取框在三張卡片間水平滑移到位（而非一邊熄滅、另一邊閃現）。
   - `BackendSelectionCard` 的 `.buttonStyle(.plain)` 升級為 `TactileSurfaceButtonStyle(pressedScale: 0.985)`，支援輕微按壓觸感與 hover 邊框微亮。
2. **`SettingsView` 引擎表單過渡與連線測試失敗抖動（`Sheets/SettingsView.swift`）**：
   - 僅對「轉錄引擎」分頁下方依 `viewModel.settings.backendType` 切換的引擎專屬設定表單，加上 `.id(viewModel.settings.backendType)` 與 `.transition(AppMotion.transition(.appBlurScale(radius: 4, scale: 0.99), reduceMotion: reduceMotion))`，隨上方滑動選取框同步柔順切換。
   - 新增獨立失敗計數器 `@State private var apiKeyFailureShakeTrigger = 0` 與 `@State private var vertexFailureShakeTrigger = 0`：
     - 僅當立即驗證失敗（`setImmediateFailure`）或本次有效請求收到失敗結果（`complete(..., succeeded: false, ...)` 回傳 `true`）時，才在允許動效下遞增對應 trigger；取消、過期回應與成功都不觸發。
     - AI Studio 將 `.appErrorShake(trigger: apiKeyFailureShakeTrigger, reduceMotion: reduceMotion)` 套在 `SecureField("Gemini API Key", ...)`；Vertex AI 套在測試按鈕或結果列。
   - `unsavedHint`、`apiKeyTestState.result` 與 `vertexAuthTestState.result` 提示文字區塊加上 `.transition(AppMotion.transition(.appBlurScale(radius: 3, scale: 0.98, yOffset: -3), reduceMotion: reduceMotion))` 與外層 `AppMotion.layout` 過渡。
3. **`OnboardingView.swift` 與 `GlossaryManagerView.swift` 曲線統一**：
   - `OnboardingView`（`87-105` 行）：將步驟切換 `.easeOut(duration: 0.18)` 升級為 `AppMotion.layout`，步驟內容依前進／後退方向套用 `.appBlurScale(radius: 5, scale: 0.98)`。
   - `GlossaryManagerView`（`359, 452-468` 行）：統一改用 `AppMotion.perform(AppMotion.snappy, reduceMotion: reduceMotion)`，詞彙數量文字加上 `.contentTransition(.numericText())`。

---

### UIM-09：效能隔離、散落舊曲線清理與無障礙稽核

實作完成 UIM-01 ～ UIM-08 後，執行全視圖層清查：
1. `Sources/RecordToTextApp` 中原本散落的 `.easeOut(duration: 0.12 / 0.15 / 0.18 / 0.2 / 0.45)` 與 `.easeInOut(duration: 0.15 / 0.2)` 應**全數收斂至 `AppMotion` token**。`BreathingProgressBar` 的 `1.4s` 呼吸光暈只豁免曲線規則，仍須在 Reduce Motion 時停用，且不可略過整個 `ActiveJobProgressView.swift`。
2. 逐一檢查所有 `.animation(` 呼叫：
   - 100% 具備明確 `value:` 參數（零隱式 `.animation(...)`）。
   - 100% 經過 `AppMotion.resolved(..., reduceMotion: reduceMotion)`（或明確三元 `reduceMotion ? nil : ...`）。
   - 無任何 `.animation` 綁定於 `viewModel.jobs`、`viewModel.recentJobs`、`activeJob` 或整筆 `TranscriptionJob`。
3. 確認 `JobRowView.refreshCachedState` 與 `RecentJobRow.refreshAvailability` 內部無任何 `withAnimation`，且主執行緒寫回與同步 `onOutputAvailabilityResolved` 回呼包在同一個 `disablesAnimations = true` 的 `withTransaction` 中。

---

## 4. 非目標（Non-goals）

- **不改動任何業務與資料層**：不觸碰 `Sources/RecordToTextCore`、持久化 JSON、佇列／休眠／復原邏輯、隱私遮罩邏輯。
- **不替換 macOS 原生選單與對話框外殼**：不自製取代 `Menu`、`Popover`、`.sheet`、`.alert`、`.confirmationDialog`。
- **不引入高耗能背景特效**：不使用常駐 `60/120fps` Metal shader、全息彩虹漸層、粒子飛點弧線或單字級 `FlowLayout` 飛字特效。

---

## 5. 測試、視覺快照驗收與 Build 30 交付

### 5.1 新增單元與渲染測試（`Tests/RecordToTextCoreTests/MainWindowMotionTests.swift`）

| 驗收編號 | 測試內容 |
| :---: | :--- |
| **AC-UIM-01** | （Commit 1 建立、Commit 6 保留執行）`AppMotion.resolved` 在 `reduceMotion == true` 時回傳 `nil`、`false` 時回傳非空 `Animation`；`AppMotion.perform` 於兩種模式下皆同步更新狀態一次；`AppMotion.transition` 驗證正式閘道採用的可比較轉場選擇或可觀察呈現行為（不比對 SwiftUI 私有型別名稱或除錯字串）。 |
| **AC-UIM-03** | `QueueActionBar.resolveBarMode` 四組布林真值表驗證：執行中工作高頻更新進度時正式計算仍維持 `.active` 不跳變；並驗證排隊、執行、純休眠及整列隱藏條件。 |
| **AC-UIM-04** | `JobListView.ListStructureSignature` 高頻隔離測試：模擬同一執行中工作連續更新 `progressCurrent`、`progressUnit` 與 `logLines` 50 次，以 View 採用的正式計算產生簽章並斷言**完全相等**；驗證新增排隊工作、升為執行中及轉為完成確實改變簽章。 |
| **AC-UIM-02/08** | 持續掛載之離屏 `NSHostingView` 狀態切換測試：<br>1. `ComposerView` 經持續掛載之 `NSHostingView` 依序切換 `.hero → .standard → .compact`，各模式尺寸 `> 0` 且 `.standard` 靜止高度 `<= 150pt`。<br>2. `MainView` 對同一工作經 `queued → active → completed` 後皆可正常 layout。<br>3. `BackendSelectionRow` 依序選取三個 `ASRBackendType` 並維持 compact 高度契約（`< 85pt`）。<br>4. 以可控制的本機失敗結果驗證 `SettingsView` 失敗觸發對應 `appErrorShake`，並透過將 `reduceMotion` 布林值傳入正式呈現元件直接驗證 `true / false` 兩種狀態皆可正常 layout（不連真實服務或私人 Keychain）。 |
| **磁碟回寫回歸** | 沿用「最新完成工作的輸出檔遺失、下一筆可用」fixture，涵蓋 live 與 archived 列的可用性回報：驗證下一筆立即成為主要列、對應按鈕更新，且正式寫回路徑使用 `disablesAnimations = true` 的 `Transaction`（單憑最終 PNG 或主要列 ID 不足以證明回寫過程零動畫）。 |
| **AC-UIM-09** | 原始碼靜態契約掃描測試：掃描 `Sources/RecordToTextApp` 所有 `.swift` 檔，辨識跨行呼叫與巢狀括號、排除註解與字串字面量，斷言每個 `.animation(...)` 呼叫皆帶 `value:` 引數（呼吸光暈的 `withAnimation(...)` 仍受 Reduce Motion 稽核，無須為其豁免 `.animation` 掃描）。 |
| **既有回歸** | `MainWindowPolishTests`、`MainWindowRedesignTests` 及全套 XCTest 100% 綠燈。 |

### 5.2 視覺快照驗收（8 張淺／深色 PNG）

```bash
RECORD_TO_TEXT_UI_SNAPSHOT_DIR=/tmp/rtt-ui-snapshots \
  swift test --disable-sandbox --scratch-path .build --filter "MainWindowPolishTests|MainWindowMotionTests"
```

抽檢重點（注意時序界線：現有快照在等候約 `0.55s` 後取樣，**只能佐證當下靜止畫面**；初次掛載與磁碟回寫零動畫由 `Transaction.disablesAnimations` 機制與磁碟回寫回歸測試共同保證）：
1. 靜止態快照（`empty`、`history`、`queued-active`、`paused` 淺／深共 8 張）不得出現任何殘留半透明或高斯模糊偽影，文字對齊正常。
2. `ComposerView`、工作卡片、`QueueActionBar` 與展開面板沒有因 `.clipped()` 切掉正常陰影或邊框（注意：`JobListView` 卡片陰影在每張 `JobRowView`／`RecentJobRow` 自身，`.clipped()` 僅加在**展開子面板**、**`ComposerView` 內層**與 **`QueueActionBar` 內容容器**，且展開面板容器須留足陰影邊距，不可緊貼卡片外緣裁切）。

### 5.3 完整檢查與升版交付順序

1. 開發過程中（包含 Commit 0、Commit 1～6 與任何審查修正提交前）：
   - `swift build --disable-sandbox --scratch-path .build --product record-to-text`
   - `swift test --disable-sandbox --scratch-path .build --filter "MainWindow"`
2. 更新 `Config/version.env`：`DEFAULT_BUILD_NUMBER=30`（`MARKETING_VERSION` 維持 `0.2.1`；`Config/Info.plist` 佔位值不動）。
3. 更新 `CHANGELOG.md`：於 `[Unreleased]` → `### Changed` 最上方新增 `0.2.1 build 30：主視窗與設定頁絲滑微動效升級（見 docs/archive/ui-motion-spec-2026-12-11.md，涵蓋 UIM-01～UIM-10）…`。
4. 歸檔規格書：`git mv UI_MOTION_SPEC_20261211.md docs/archive/ui-motion-spec-2026-12-11.md`。
5. 執行最終完整檢查（帶相同快照目錄環境變數，確保快照測試在完整檢查中也實際執行）：`RECORD_TO_TEXT_UI_SNAPSHOT_DIR=/tmp/rtt-ui-snapshots SKIP_APP_BUNDLE=1 REQUIRE_XCTEST=1 scripts/run-checks.sh`，確認全綠且輸出 `Version contract OK: 0.2.1 (30)` 與 `✅ 全部驗證通過！`。
6. 建置正式版 App 供實機手感驗收：`CONFIGURATION=release scripts/build-app.sh`（產出於 `dist/record-to-text.app`，**不要覆蓋 `/Applications/record-to-text.app`**）。

### 5.4 Commit 切分順序（單一代理循序執行）

0. `docs(ui): add UI motion polish spec for build 30 (UIM-01..10)`（起點 A 先提交納入勘誤後之規格書）
1. `feat(ui): add AppMotion spring tokens, blur-scale transition, and tactile primitives`（UIM-01，並建立 `MainWindowMotionTests.swift` 覆蓋三個閘道）
2. `feat(ui): smooth DropZone mode morphing and QueueActionBar transitions`（UIM-02、UIM-03）
3. `feat(ui): cross-section card geometry glide and continuous progress animations`（UIM-04、UIM-05）
4. `feat(ui): anti-squish log accordions, animated copy pills, and chip transitions`（UIM-06、UIM-07）
5. `feat(ui): sliding backend selection highlight and API key failure shake`（UIM-08、UIM-09）
6. `test(ui): add motion polish tests, bump build 30, and archive motion spec`（擴充 UIM-10 測試與 §5.3）

---

## 6. 給執行代理的注意事項

- 開始前確認 `git status` 乾淨且基準在 `a1b6b69`（或包含本規格書之 commit）之上；不乾淨即停手回報，禁止 `stash`、`reset`、`--amend` 或 `git push`。
- 項目集中在同一批 SwiftUI View 檔，請由**單一代理依 §5.4 順序循序執行**，不要開平行寫入子代理。
- `JobRowView.swift`（~1105 行）與 `SettingsView.swift`（~1365 行）請使用 ranged `read_file`（每次 `<= 200` 行）分段檢視並精準套用 hunk，禁止整檔覆寫。
- 檢查視覺快照時遵循圖片 token 衛生規範：僅抽檢 2～3 張代表圖（或委託唯讀子代理回傳純文字結論），不要將 8 張 PNG 一次讀入主對話上下文。
- 任何測試 fixture 一律使用合成假檔名（如 `interview-a.m4a`），嚴禁寫入真實私人檔名、逐字稿或憑證。
