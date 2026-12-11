# Workspace presentation performance measurement

這個 harness 為 UXR-18 提供可重現的**呈現層比較證據**。它使用原生 `NSWindow`、固定尺寸 container、`NSHostingView<MainView>` 與合成工作，在同一台 Apple Silicon Mac 比較 baseline 和候選版本。

它沒有量測完整的正式 App 冷啟動、真人首次可互動時間、所有主執行緒卡頓、VoiceOver、鍵盤旅程或 WindowServer 幀率。報告固定標示 `partial_evidence_not_full_UXR18_acceptance`，不會把代理指標包裝成完整規格通過。

## 固定條件

| 項目 | 設定 |
| --- | --- |
| 基準版本 | `cc51ca8c53bfe756958e3938581600cc2459730f` |
| 主機 | 同一個 macOS／Apple Silicon runner；兩版在同一 job 順序執行 |
| 工具鏈 | 同一個 `swift` executable；版本寫入 manifest |
| Build | `swift test -c release -Xswiftc -DDEBUG` |
| 測試 seam | 兩版既有 `installSnapshotFixture(jobs:activeJobID:)`；不改正式 product code |
| 視窗 | 可見原生 NSWindow，content 900×780 pt、Aqua；Reduce Motion 使用 runner 實際偏好並記錄，兩版各輪須一致 |
| 工作資料 | 每次 100 或 500 筆 live completed history，加一筆 synthetic active cloud job |
| 輪數 | 每個大小、每個版本各 5 個獨立 XCTest process，共 20 次 |
| 每輪進度 | 50 次既有 DEBUG fixture publication，以及同步 native layout/display |
| 每輪捲動 | 嘗試展開較早歷史後，30 次原生 clip-view 移動與同步 layout/display |

`-DDEBUG` 只為 Release 測試啟用既有 fixture seam；編譯仍使用 Release 最佳化。這不是未加 DEBUG flag 的正式發行 binary。一般 `swift test` 沒有設置 opt-in environment 時會立即 `XCTSkip`，不建立視窗或檔案，不讓常態測試多跑這些量測。

Fixture 在獨立 temporary directory 建立設定、合成來源檔及小型 TXT。設定於 AppViewModel 初始化前就關閉通知、開啟檔案、Finder 顯示與首次導覽，休眠維持關閉。Credential store 是回傳 nil 的 stub；沒有讀寫真實 Keychain、gcloud、模型下載、雲端轉錄或音訊處理。fixture 的 active ID 只供 UI 呈現；不呼叫開始佇列。

## 執行方式

保留完整 git history，在同一台 Mac 建立獨立 baseline worktree：

```bash
git worktree add --detach ../record-to-text-ui-baseline cc51ca8c53bfe756958e3938581600cc2459730f
python3 scripts/measure-workspace-performance.py \
  --baseline ../record-to-text-ui-baseline \
  --candidate . \
  --output /tmp/record-to-text-workspace-performance
```

Runner 會將候選版本的 **同一份** `WorkspacePerformanceTests.swift` 複製到 baseline；如果 baseline 已有不同 harness，或有其他修改，會拒絕執行。它不修改 baseline product code。Manifest 保存 harness SHA-256、兩版 commit、工作樹狀態、工具鏈和主機資料。

接著先各 build 一次；build 時未開 opt-in，harness 只會 skip。每輪量測則加入 `--skip-build`，用新 process 執行：

```text
swift test -c release -Xswiftc -DDEBUG \
  --filter WorkspacePerformanceTests/testMeasureWorkspacePresentation --skip-build
```

每個大小的奇數輪按 baseline→candidate 執行，偶數輪按 candidate→baseline 執行。這降低固定先後順序的偏差，但不清除 OS／檔案快取，也不保證沒有共享 runner 或熱節流噪音。

預設 build timeout 為每版 1,800 秒、每次量測 timeout 為 180 秒。可用 `--build-timeout`、`--run-timeout` 調整。`--skip-build` 是手動除錯選項：省略 build 時 provenance 標記為 unverified，摘要會標為 inconclusive。

若測量中斷或需要重新彙整，這一步不需要 macOS：

```bash
python3 scripts/measure-workspace-performance.py --summarize /tmp/record-to-text-workspace-performance
```

不要覆寫既有結果目錄。Runner 若看到已有 `manifest.json` 會要求換目錄，以保留上一輪證據。

## CI 接線

`.github/workflows/workspace-performance.yml` 是獨立 macOS job，取得完整 git history、驗證 arm64、建立固定 baseline worktree，然後呼叫上述 runner。測量不與普通 build/test 共用同一 runner process。Raw JSON、build/test logs、manifest、JSON／Markdown 摘要應以 `always()` 上傳，讓失敗或缺少的輪次也可檢查。

Workflow job 的成功只表示 runner 完成並產生可讀結果。**不是效能門檻通過**：不穩定、未展開歷史、缺少有效 native scroll、proxy 變慢等情況都寫在摘要。Build／test process 失敗或缺少有效 raw JSON 時 runner 回傳 exit code 2。

## 指標的確切含義

| JSON 欄位 | 測量區間 | 不涵蓋的部分 |
| --- | --- | --- |
| `mount_first_render_proxy_ms` | 建立 window／container／hosting view 起，到可見 window 的 `onAppear`、native scroll document 已有 layout，最後完成一次 native bitmap `cacheDisplay` | App process launch、fixture 準備、真人事件處理、稍後的背景檔案可用性；包含 1 ms readiness polling 的排程時間 |
| `mount_construct_sync_ms` | 同步建立及掛載 visible window 的區段 | 後續排程與 display |
| `mount_layout_and_draw_sections_ms` | readiness loop 中各次同步 layout/display，及最後 bitmap draw | loop 間的 await／polling |
| `active_progress_publish_ms` | 50 次共同 DEBUG seam 的同步 array／active-ID publication | 真正 engine callback；這個 seam 會重新指定整個 job array 及同一 active ID |
| `active_progress_layout_ms` | 每次 publication 後讓出一次 Task，強制 `layoutSubtreeIfNeeded`＋`displayIfNeeded` 的同步 MainActor 區段 | 區段外的 SwiftUI／Core Animation／run-loop 工作 |
| `active_update_to_layout_wall_proxy_ms` | publication 開始到上述 layout 結束，包含 `Task.yield` 排程 | 不能解讀為連續 main-thread blocking |
| `scroll_layout_ms` | clip-view 位置更新、`reflectScrolledClipView`、同步 layout/display | 真實觸控板事件、compositor frame pacing、每次之間的 10 ms pacing |
| `peak_rss_*_bytes` | Darwin `getrusage(RUSAGE_SELF).ru_maxrss`，於指定階段讀取 process lifetime high-water mark | 不是 App 單獨 footprint；包含 XCTest、合成 fixture、AppKit、bitmap 及 AX setup |
| `max_instrumented_sync_section_ms` | 上述分開計時的同步 mount／publish／layout／scroll 區段之最大值 | 未覆蓋所有 run-loop callbacks，不能證明不存在其他 >100 ms 卡頓 |

Initial mount 完成後另有 250 ms 的固定**未計時** settling。較早歷史透過 App 內的 `NSAccessibilityProtocol.accessibilityPerformPress()` 準備，並檢查按鈕已變為展開狀態；這個操作不是 VoiceOver 可用性驗證。找不到按鈕、展開狀態未確認、沒有 native scroll 或位置沒有改變時，報告保留原值並標記相關比較 inconclusive，不默默把折疊的五列當成 500 列捲動。

Window 以 visible、固定 container 掛載，避免 detached NSHostingView 尚未建立有效內容的假量測。Bitmap 仍只涵蓋 content view，不是完整 titlebar／toolbar 或 WindowServer 提交證據。

Darwin 的 RSS 單位依 Apple XNU 的 [getrusage man page](https://github.com/apple/darwin-xnu/blob/main/bsd/man/man2/getrusage.2) 為 bytes；不要套用 Linux 的 KiB 換算。AX 準備使用 [Apple 的 NSAccessibilityProtocol](https://developer.apple.com/documentation/appkit/nsaccessibilityprotocol)，不執行外部 Accessibility 自動化或要求系統權限。

## 產物與解讀

```text
result-directory/
  manifest.json
  raw/baseline-100-round-1.json
  raw/candidate-100-round-1.json
  ...
  logs/build-baseline.log
  logs/build-candidate.log
  logs/baseline-100-round-1.log
  ...
  summary.json
  summary.md
```

每個 raw JSON 有 process ID、OS、architecture、hardware model、記憶體容量、thermal state、fixture 大小、所有 samples、metric definitions 與 limitations。Reduce Motion 從 `NSWorkspace.shared.accessibilityDisplayShouldReduceMotion` 讀取，記入 `configuration.reduce_motion`，並確認同一輪前後未變；兩版任一輪缺失、不同或改變，都讓比較標為 inconclusive。Harness 不覆寫唯讀 SwiftUI 環境偏好，也不修改 runner 系統設定。固定 fixture 時間由 runner 一次產生後傳給所有輪次，避免兩版的歷史日期分組使用不同資料。

彙整分兩層：先對每個 process 的 50 次 progress／30 次 scroll 取指定 median 或 maximum，再比較五輪 process-level 分布。報告保留全部五輪值、median、min／max、p10／p90、population coefficient of variation（CV）與 range／median，不把 250 次同 process 內更新當成 250 個獨立啟動樣本。

此 harness 的噪音篩選政策為：五輪 CV > 0.20，或 `(max−min)/median > 0.50`，則該指標 unstable。這是明列的操作判斷，**不是原規格門檻、信賴區間或統計顯著性檢定**。Baseline 或 candidate 不穩、輪次不足、主機不符、build provenance 不明、startup inventory 未完成或 thermal state 過高時，相關結果列為 inconclusive。

對穩定且可比較的代理指標：

- Candidate median 增加超過 10%：`potential_proxy_regression`，需要檢查 raw 分布、畫面差異與 profiler。
- 否則：`within_10_percent_proxy_band`，只表示該代理指標落在比較帶內。
- Candidate 的 instrumented 同步區段新增 >100 ms，且 baseline 未觀察到：標記 investigate，不自動宣稱原因已歸屬新版呈現層。

完整 UXR-18 的真人首次可互動、所有主執行緒卡頓與 App footprint 仍需正式 App 的 Instruments／Signposts／Time Profiler 量測，並保留同主機、同工具鏈與原始分布。鍵盤、VoiceOver 和 toolbar overflow 屬獨立驗收，不能由這份效能資料推論通過。
