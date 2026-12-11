## UI/UX implementation baseline — 2026-12-11

- Source: `cpn565-stack/record-to-text@cc51ca8c53bfe756958e3938581600cc2459730f` (0.2.1, build 31).
- The implementation branch starts from the verified GitHub tree. The earlier design proposal is now recorded in `docs/ui-workspace-spec-2026-12-11.md`.
- The previous Codex transcript only establishes an HTML proposal; unpushed work on the original Mac is not accessible in this environment. No changes on that Mac have been overwritten.
- Implement UXR-01 through UXR-18 for stages A, B and C. The explicitly deferred reader/search/gcloud identity-refresh projects remain outside this change.
- Preserve macOS 14, manual start, single queue runner, credentials/privacy, recovery, output and persistence contracts.
- Validate with the existing macOS CI and targeted presentation/probe tests. Native accessibility and performance evidence must be reported separately from code/build results.

## 實作內容（build 32）

本次完成規格 A／B／C 的程式範圍，保留既有 macOS 14、760×680 最小視窗、900×780 預設視窗、手動開始、單工、續跑保護與憑證儲存合約。

| 規格 | 實作位置與行為 |
| --- | --- |
| UXR-01–03 | `WorkspacePresentation` 統一主要動作優先序；`MainView`／`ComposerView`／`DropZoneView`／`QueueActionBar` 使用單欄區塊、三種匯入密度與底部操作列；paused＋queued 的開始引導仍可點。 |
| UXR-04–05 | `QueueSettingsSummary` 直接讀工作 snapshot，沿用 `canUpdateQueuedEngine`；比較模型、思考、專案、區域、GCS 與備援路由。詞庫、背景、輸出說明改為「加入時保留」。 |
| UXR-06–07 | `HistoryRowPresentation`、共享 header/details/surface；live 與 archived 保有不同合法能力；日期分組、前五筆／lazy older、排序及日期標籤快取、背景可用稿查找；Quick Look 和外部開啟各自重新檢查。 |
| UXR-08–09 | 擴充現有 DesignSystem，主要內容使用實色、28pt 常用操作範圍、語意字型；材料在提高對比／降低透明度時採不透明表面；取消持續光暈與耗時插值。 |
| UXR-10 | `ActiveJobProgressView` 保留準備／轉錄／繁體校正／寫檔，呈現真實片段事件；服務恢復、網路恢復維持原優先序與操作。重要狀態才發送無障礙通知。 |
| UXR-11 | 清理 preview 與刪除流程使用相同 record ID 集合；兩個命令明列 paused 與復原資料差異；確認前背景重掃殘留。錯誤呈現依既有診斷分類，詳情與合法重試能力保留。 |
| UXR-12–14 | Settings 分為一般／轉錄服務／輸出與詞庫／進階；secret-free `ConnectionProbeContext` 綁定 generation、憑證 revision、model/project/location/gcloud context，設定變更後失效；Keychain 狀態與測試結果分開。CLI fallback 指引修正。 |
| UXR-15–16 | 保留原生按鈕焦點、既有快捷鍵與全視窗單一 drop destination；補強圖示 label／hit target、長檔名優先、可展開詳情；新增原生尺寸／外觀合成畫面測試。 |
| UXR-17–18 | 新型別僅為呈現值與短期快取；未新增 persisted UI state 或 schema。body 不新增檔案 I/O／Keychain／gcloud；高頻進度不重排整份歷史。 |

### 依程式證據澄清的設計文字

原規格的例句「已完成 N／M 段」須細分事件意義。現有 cloud `percent|N|T` 在安全篩選略過片段時也會送出，不能證明 N 段都有成功逐字稿。本版使用「已處理 N／M 段」，最後一段處理完仍保留校正／寫檔；最終成功、含缺口和時間待核對另依真實輸出結果呈現。未解析 log 猜測成功數，也未更動 pipeline 事件或重試預算。

### 自動驗證

新增 `WorkspacePresentationTests`、`WorkspaceProgressPresentationTests`、`SettingsConnectionContextTests`、歷史呈現測試及 `WorkspaceNativeVisualTests`。後者在隔離資料夾建立合成來源／文字稿，實際以 AppKit／SwiftUI 渲染 760×680 的七種狀態亮暗、900×780／1200×900 的 active 狀態及 archived 畫面，另嘗試指定高對比 NSAppearance。CI 透過 `RECORD_TO_TEXT_UI_SNAPSHOT_DIR` 匯出 PNG 與 window activation JSON review artifact；檔名、內容、憑證 store 均為合成資料，不呼叫雲端轉錄。指定 NSAppearance 不代表系統 Increase Contrast 已生效；首輪高對比嘗試與普通深色圖片相同，因此不計為高對比驗收。

第一輪完整回歸發現並修正兩個問題：動畫 harness 改為觀察實際套用 state revision 的 native view transaction，排除無關 layout pass，保留原本 disable-animation 斷言；清理集合則排除 `persistJobs` 必定重新建立的受保護 terminal summary，讓數量、確認說明與儲存後結果一致。只剩受保護紀錄時不提供無效的清除操作。原生畫面 review 另外補上含缺口／時間待核對成果常駐的次要開稿入口。

大量歷史的日期分組另加入 view-local `HistoryDateLabelCache`，避免進度更新時為同一天的每筆紀錄重建 DateFormatter。快取最多 512 個日期標題，以本地日與 Calendar（含時區／locale）失效；不保存工作資料或持久化 UI state。測試覆蓋 500 筆日期反覆分組、跨日、時區／locale 及容量上限。改善幅度須以實際比較結果判讀。

`workspace-performance.yml` 在同一台 Apple Silicon runner 建立原始 `cc51ca8` 與候選版本，以相同 harness 跑 100／500 筆各五輪 Release。測量定義、原始結果格式與限制見 [performance-measurement.md](performance-measurement.md)；正常 XCTest 不啟用此昂貴測量。測量代理值與完整 UXR-18 人工互動驗收分開判讀。

已保留既有完整 CI，包括 Swift build、XCTest、Python／mock pipeline 與 App bundle／DMG 驗證。實際通過／失敗結果以 [PR #2](https://github.com/cpn565-stack/record-to-text/pull/2) 的 macOS workflow 紀錄為準；本文件不以靜態檢查冒充編譯通過。

### 仍需原生人工／效能驗收的證據

- 原生 PNG 是內容區渲染證據，不等於已操作完整 App 的原生 toolbar overflow、每個焦點環或 VoiceOver 旅程。
- `ddacba2` 的 CI 已成功輸出 28 張 PNG（含既有 8 張與新增 20 張），20 份 activation JSON 均記錄 visible=true、key=false、application_active=false。這批圖片可核對內容與布局，不能作為前景 accent 樣式驗收；指定高對比外觀的嘗試也不代表系統偏好已生效。
- 在使用者 Mac 啟用 Reduce Motion＋Reduce Transparency、Dark＋Increase Contrast，檢查文字、原生焦點、快捷鍵、Quick Look／外部開檔及工具列 overflow。程式已有偏好處理與純邏輯測試；真實系統偏好驗收須另外紀錄。
- 按規格在同一台 Apple Silicon Mac 以 Release 比較 100／500 筆歷史各五輪首次可互動、捲動、進度更新及 peak memory。未量測前不聲稱通過 >100ms／10% 門檻。
- 未使用真實付費音訊請求驗證雲端權限、帳單或品質；本次 UI 修改不改服務請求合約。

原生閱讀 inspector、全文搜尋、外部 gcloud 身分刷新仍為規格第 1.2 節明確列出的後續專案；不屬此次 A／B／C。
