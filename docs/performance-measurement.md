# Workspace presentation performance measurement — v3

這個 harness 為 UXR-18 提供可重現的**呈現層比較證據**。v3 量測 **initially-expanded workspace render proxy**：在同一台 Apple Silicon Mac，使用原生 `NSWindow`、固定尺寸 container、`NSHostingView<MainView>`，比較兩版一開始就展開歷史的合成工作畫面。

這個初始狀態只存在於 runner 建立的臨時 measurement worktrees。正式 App 仍預設收合較早歷史；呼叫者的 checkout、HEAD 與產品檔案不會被改寫。這不是預設收合畫面的首次互動時間，也不是完整的正式 App 冷啟動、所有主執行緒卡頓、VoiceOver、鍵盤旅程或 WindowServer 幀率測量。報告固定標示 `partial_evidence_not_full_UXR18_acceptance`。

## 為什麼有 v3

[v1 的實際 CI 結果](https://github.com/cpn565-stack/record-to-text/actions/runs/48767728237)顯示：20 次 process 都能掛載可見原生內容，但 AX 按鈕準備沒有證實展開歷史，native scroll range 只有 0–25 pt。因此 v1 的 progress、scroll、peak RSS 比較標為 inconclusive，不能把它當成已展開 100／500 列的證據。

v2 已改用兩版相同、可稽核的初始 UI 狀態 patch，並將測量用 test target 限制為同一份 harness。但 [v2 實際結果](https://github.com/cpn565-stack/record-to-text/actions/runs/48773106997)顯示，候選版初始 native document extent 估計較小，捲動後才達到完整範圍：100 筆由約 1,151–1,274 pt 增至約 5,500 pt，500 筆由約 5,031–5,243 pt 增至約 28,300 pt。所有輪次都有 29 次位置變化。把整份文件的 extent 下限放進首次呈現條件，對尚未走訪 lazy rows 的場景不成立；v2 候選約 10 秒的數值包含等待此門檻的 deadline，不能解讀為產品首次呈現回歸。

v3 僅修正這個 readiness 定義：可見視窗、onAppear、非零 native clip viewport、正值 scroll range，再完成有效 bitmap，即表示第一個可見內容已呈現。展開契約仍由相同的 source instrumentation，加上未改動的**捲動後** extent／span／位置變化下限確認。初始估計完整保留在 raw，作為診斷資料，不再要求它預先反映未走訪的 lazy rows。產品來源、測量資料量、樣本數、噪音與 10% 門檻均未改動。

v1／v2 原始檔及摘要仍可保留、閱讀與按原版條件重新彙整。v3 reader 依 manifest 選擇版本，拒絕混用不同版本的 raw JSON；不能將不同 harness 版本或不同 runner 的候選數值當成 paired before/after 改善。v2 的 10 秒 deadline 結果保留為 inconclusive，不重新解讀成 v3 結果。最終 v3 比較只使用同一 run 內的 baseline/candidate。

## 固定條件

| 項目 | 設定 |
| --- | --- |
| 基準版本 | `cc51ca8c53bfe756958e3938581600cc2459730f` |
| 主機 | 同一個 macOS／Apple Silicon runner；兩版在同一 job 順序執行 |
| 工具鏈 | 同一個 `swift` executable；版本寫入 manifest |
| Build | `swift test -c release -Xswiftc -DDEBUG` |
| 測試 seam | 兩版既有 `installSnapshotFixture(jobs:activeJobID:)` |
| UI fixture | 僅臨時 measurement worktrees 的既有 older-history State 初始值從 false 改 true |
| 測試 target | 僅臨時 worktrees 的既有 test target 加入 `sources: ["WorkspacePerformanceTests.swift"]` |
| 視窗 | 可見原生 NSWindow，content 900×780 pt、Aqua |
| 系統偏好 | Reduce Motion 使用 runner 實際偏好並記錄；不改寫系統設定 |
| 前景狀態 | 記錄 mount／結束時實際 key-window、application-active 值，不假設取得前景焦點 |
| 工作資料 | 100 或 500 筆 live completed history，加一筆 synthetic active cloud job |
| 輪數 | 每個大小、每個版本各 5 個獨立 XCTest process，共 20 次 |
| 每輪進度 | 10 次既有 DEBUG fixture publication，以及同步 native layout/display |
| 每輪捲動 | 30 次原生 clip-view 移動與同步 layout/display |

`-DDEBUG` 為 Release 測試啟用既有 fixture seam；編譯仍使用 Release 最佳化，Core/App targets 和其他 Release 條件不變。測量 binary 具有明列的 fixture instrumentation，因此不是正式發行 binary。一般 `swift test` 未設 opt-in environment 時立即 `XCTSkip`，不建立視窗或檔案。

Fixture 在獨立 temporary directory 建立設定、合成來源檔及小型 TXT。設定於 AppViewModel 初始化前就關閉通知、開啟檔案、Finder 顯示與首次導覽，休眠維持關閉。Credential store 是回傳 nil 的 stub；不讀寫真實 Keychain、不執行 gcloud、模型下載、雲端轉錄或音訊處理。active ID 只供 UI 呈現，不呼叫開始佇列。

## 執行方式與來源稽核

保留完整 git history，在同一台 Mac 準備乾淨的 input worktrees：

```bash
git worktree add --detach ../record-to-text-ui-baseline cc51ca8c53bfe756958e3938581600cc2459730f
python3 scripts/measure-workspace-performance.py \
  --baseline ../record-to-text-ui-baseline \
  --candidate . \
  --output /tmp/record-to-text-workspace-performance-v3
```

Runner 先驗證兩個 input worktrees 都沒有未提交或未追蹤變更、baseline HEAD 符合指定 commit，並從 candidate commit 讀取已提交的 v3 harness。若有未提交變更就拒絕，不悄悄改測另一版本。

接著從這兩個固定 commit 建立**各自獨立的臨時 detached worktree**。所有 build、harness 複製及下列 instrumentation 都只發生在臨時 worktrees；呼叫者的 `--candidate .` 不會被 patch 或拿來 build。正常結束、build/test 失敗及 Python 例外都會經過 `finally` 移除本次建立的臨時 worktrees；cleanup 狀態寫入 manifest。硬性終止主機／process 無法保證執行 finally，但仍不會改寫 input 來源檔。

兩版都先完整驗證，再套用同一套精確 patch：

1. `Sources/RecordToTextApp/MainWindow/JobListView.swift` 的 `@State private var isOlderHistoryExpanded = false` 必須精確且唯一匹配，僅將該行改為 `true`。
2. `Package.swift` 的既有 `RecordToTextCoreTests` declaration 必須精確且唯一匹配，且僅有一個 test target；在原本 path 後加入 `sources: ["WorkspacePerformanceTests.swift"]`，其餘 targets、dependencies、resources 和語言設定保持原值。
3. 複製 candidate commit 的**同一份** harness 至兩版。任何來源、needle 或 harness 不符合契約都拒絕執行；每輪前再次核對 patched source 與 harness hash。

每一項 patch 的原 commit、相對路徑、原始／修改後 SHA-256、recipe、unified diff 與 diff SHA-256 都保存到 artifact 的 manifest／instrumentation 目錄。Raw JSON 記錄 source-fixture identifier 及 UI／Package patch hash，彙整時對照 manifest。Artifact 不包含整個 repo 或 build directory。

兩版各 build 一次；build 時不開 opt-in，harness 只會 skip。每輪量測則用新 process 執行：

```text
swift test -c release -Xswiftc -DDEBUG \
  --filter WorkspacePerformanceTests/testMeasureWorkspacePresentation --skip-build
```

每個大小的奇數輪按 baseline→candidate 執行，偶數輪按 candidate→baseline 執行。這降低固定先後順序的偏差，但不清除 OS／檔案快取，也不保證沒有 runner 或熱節流噪音。v3 每次都建立乾淨測量 worktrees 並 build，因此沒有 runner 層的 `--skip-build` 選項。

預設 build timeout 為每版 1,800 秒，每次量測 timeout 為 180 秒，可用 `--build-timeout`、`--run-timeout` 調整。每個 timeout 只終止該次呼叫的 process group，避免殘留編譯／XCTest process 干擾後續輪次。

若需要重新彙整，這一步不需要 macOS：

```bash
python3 scripts/measure-workspace-performance.py --summarize /tmp/record-to-text-workspace-performance-v3
```

不要覆寫既有結果目錄。已有 `manifest.json` 時 runner 會要求換目錄，保留上一輪證據。

## 指標與 native 狀態驗證

| JSON 欄位 | 測量區間 | 限制 |
| --- | --- | --- |
| `initially_expanded_render_proxy_ms` | 建立 window／container／hosting view 起，到 `onAppear`、非零 native clip viewport 與正值 scroll range，最後完成一次 bitmap `cacheDisplay` | 一開始就展開的 fixture；不是預設收合畫面、App process launch 或真人首次互動；包含 1 ms readiness polling 排程 |
| `mount_construct_sync_ms` | 同步建立及掛載 visible window | 不包含後續排程與 display |
| `mount_layout_and_draw_sections_ms` | readiness loop 各次同步 layout/display，及最後 bitmap draw | 不包含 loop 間的 await／polling |
| `active_progress_publish_ms` | 10 次共同 DEBUG seam 的同步 array／active-ID publication | 不是真正 engine callback；seam 重新指定整個 job array 及同一 active ID |
| `active_progress_layout_ms` | 每次 publication 後讓出一次 Task，強制 native layout/display 的同步 MainActor 區段 | 不包含區段外的 SwiftUI／Core Animation／run-loop 工作，不能單看 0.x ms 就推論畫面更新沒有延遲 |
| `active_update_to_layout_wall_proxy_ms` | publication 開始到上述 layout 結束，包含 `Task.yield` 排程與其間 deferred work | 是 wall-clock proxy，不能解讀為連續 main-thread blocking；摘要另列每 process median |
| `scroll_layout_ms` | clip-view 位置更新、`reflectScrolledClipView`、同步 layout/display | 不是真實觸控板、compositor frame pacing；不包含每次之間的 10 ms pacing |
| `peak_rss_*_bytes` | Darwin `getrusage(RUSAGE_SELF).ru_maxrss` 的 process lifetime high-water mark | 包含獨立 harness XCTest、合成 fixture、AppKit 與 bitmap；不是 App 單獨 footprint |
| `max_instrumented_sync_section_ms` | 分開計時的同步 mount／publish／layout／scroll 區段最大值 | 未覆蓋所有 run-loop callbacks，不能證明不存在其他 >100 ms 卡頓 |

Mount readiness 的輪詢 deadline 為 10 秒，固定 250 ms settling 在 mount 計時之後。展開驗證不再依賴 AX：除 source-fixture 契約外，完成捲動後的 native scroll range 須至少達到每筆歷史 20 pt，即 100 筆 ≥2,000 pt、500 筆 ≥10,000 pt；30 次操作至少有 20 次位置改變，實際觀察到的位置 span 至少達 range 下限的一半。這個保守門檻用來排除 v1 實際只有 0–25 pt 的折疊假場景，不是 row-height 或效能驗收門檻。

Extent、移動距離或位置變化不足時，保留 raw 並將 v3 比較標為 inconclusive。Native scroll／extent 只證明畫面具有相應範圍，不代表全部 500 列同時常駐或所有內容已人工驗證。

Window 以 visible、固定 container 掛載，避免 detached hosting view 沒有有效內容的假量測。Key-window 和 application-active 必須在同一輪前後、兩版所有輪次保持一致，否則比較 inconclusive。兩者都為 false 時仍可比較該背景視窗場景，但不能當成前景 accent、對比或真人互動證據。Bitmap 只涵蓋 content view，不是完整 titlebar／toolbar 或 WindowServer 提交證據。

Darwin RSS 單位依 Apple XNU 的 [getrusage man page](https://github.com/apple/darwin-xnu/blob/main/bsd/man/man2/getrusage.2) 為 bytes，不套用 Linux KiB 換算。

## 產物與解讀

```text
result-directory/
  manifest.json
  instrumentation/baseline-JobListView.swift.diff
  instrumentation/candidate-JobListView.swift.diff
  instrumentation/baseline-Package.swift.diff
  instrumentation/candidate-Package.swift.diff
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

Raw JSON 保存 process ID、OS、architecture、hardware model、記憶體容量、thermal state、實際前景狀態、fixture 大小、全部 samples、metric definitions 與 limitations。Reduce Motion 從 `NSWorkspace.shared.accessibilityDisplayShouldReduceMotion` 讀取；缺失、跨輪不同或輪內改變會使比較 inconclusive。固定 fixture 時間由 runner 一次產生，避免日期分組使用不同資料。

彙整先對每個 process 的 10 次 progress／30 次 scroll 取指定 median 或 maximum，再比較五輪 process-level 分布。報告保留全部五輪值、median、min／max、p10／p90、population CV 和 range／median；不把同 process 的多次更新當成獨立啟動樣本。特別保留 `active_update_to_layout_wall_proxy_median_ms`，和 sync layout 並列解讀 deferred 等待。

噪音篩選政策為：五輪 CV >0.20，或 `(max−min)/median >0.50`，該指標即 unstable。這是明列的操作判斷，**不是原規格門檻、信賴區間或統計顯著性檢定**。Baseline／candidate 不穩、輪次不足、instrumentation 稽核不符、主機／前景偏好不一致、build provenance 不明、startup inventory 未完成或 thermal state 過高，相關結果都列為 inconclusive。

對穩定且可比較的代理指標：

- Candidate median 增加超過 10%：`potential_proxy_regression`，需要檢查 raw 分布、畫面差異與 profiler。
- 否則：`within_10_percent_proxy_band`，只表示該代理指標落在比較帶內。
- Candidate 的 instrumented 同步區段新增 >100 ms，而 baseline 未觀察到：標記 investigate，不自動宣稱原因已歸屬新版呈現層。

`.github/workflows/workspace-performance.yml` 是獨立 macOS job，取得完整 history、驗證 arm64、建立 baseline input worktree，再呼叫上述 runner。Raw、logs、instrumentation、manifest 和摘要以 `always()` 上傳。Workflow 成功僅表示測量完成且結果可讀，**不是完整效能門檻通過**。Build／test process 失敗或缺少有效 raw JSON 時回傳 exit code 2。

完整 UXR-18 的正式 App 首次可互動、所有主執行緒卡頓與 App footprint 仍需 Instruments／Signposts／Time Profiler 量測，保留同主機、同工具鏈與原始分布。鍵盤、VoiceOver 和 toolbar overflow 是獨立驗收，不能由這份效能資料推論通過。
