# record-to-text 開發交班｜2026-12-12 離線交付完成

使用者已要求續工。A–G 程式與 H 離線交付已完成，原先的暫停指示和報告組裝待辦均已解除。以下兩份歷史交接只供追溯。

## 目前交付

- 獨立工作樹 `record-to-text-astra`，分支 `codex/reliability-reader-astra-20261212`。PR #2 基準 `267ffb3`，開發包 `edd4806`，完整測試 `903aaa4`。本次收尾只改文件及本機報告，沿用已驗證的測試件。原工作樹 `record-to-text` 的兩份未追蹤文件保留原狀。
- [第一次試用與回退](development-0.2.2-33.md) · [OpenAI 傳送內容和估價](openai-contracts-2026-12-12.md) · [Q01–Q44](acceptance-0.2.2-33.md) · [離線 HTML 與 57 張快照](../dist/acceptance-0.2.2-33/index.html) · [測試清單](../dist/acceptance-0.2.2-33/checks.txt)。
- [0.2.2（33）DMG](../dist/record-to-text-0.2.2-development.dmg) 的 SHA-256 為 `f6ca78ee28314fd77bff60c51678cc06ce7b414cb858c3cdfe447a134c90c6fb`。arm64 Release，App 為 ad hoc 簽署，DMG 未簽署，未公證。本次重驗版本、架構、簽章結構、App 主程式和 DMG 雜湊及映像檔完整性。[舊候選件](../dist/checkpoints/a1bb303/candidate/)仍保留。
- 完整回歸紀錄有 802 項 XCTest，800 通過、2 跳過、0 失敗。報告引用的 88 個方法都核對到通過紀錄。Python 151 項、自測 72 項、模擬管線 10 個情境通過。WebKit 已核對正式報告的寬窄畫面、待驗篩選、Q28 搜尋及放大圖。原始紀錄與組裝工具在本機 `dist/checkpoints/903aaa4/`。所有 `dist/` 檔案均留在 Git 之外。

## 後續驗證

- 38 項離線通過。[Q02、Q15、Q20、Q22、Q25、Q26](development-0.2.2-33.md#manual) 尚缺完整情境。兩版均有超過 100 ms 的同步區段，[20 輪量測](acceptance-0.2.2-33.md#performance)重新彙整一致，前景效能尚未驗收。
- 開發版與日用版在同一 macOS 帳號下共用資料。請使用隔離測試環境，保留舊版與備份。未安裝、未讀取日用資料、未使用真實錄音或付費 API、未推送或發布。依[規格第 13 節](transcription-reliability-ui-openai-astra-spec-2026-12-12.md#pilot)，待使用者指定音檔、服務和預算後再安排試驗。

---

<details>
<summary>歷史交接 · 13:03 台北時間（下列收尾工作已完成）</summary>

當時已完成全部離線回歸，依使用者要求暫停。以下保留續工前的檢查點供追溯。

### 當時的工作樹

- 本機工作樹 `record-to-text-astra`，分支 `codex/reliability-reader-astra-20261212`，HEAD `903aaa4`。先看 `git status -sb`。原工作樹 `record-to-text` 仍為 main `cc51ca8`，不要動它的兩份未追蹤文件。2026-12-12 查詢 [PR #2](https://github.com/cpn565-stack/record-to-text/pull/2) 仍開啟，基準 `267ffb3`。
- 依[委託](record-to-text-agent-prompt-2026-12-12.md)及[規格 12–14 節](transcription-reliability-ui-openai-astra-spec-2026-12-12.md#acceptance)只做離線交付。使用隔離資料、合成 WAV、假憑證、假傳輸與假休眠。日用版和開發版在同一帳號共用資料。未安裝、未用真實音檔、未呼叫付費 API、未推送，均留待另行指定。
- 最新程式是 `edd4806`，之後 `903aaa4` 只增加測試。已核對兩者的 Sources、Config、Package.swift、scripts 和 runtime 一致。前段工作已完成，若僅補文件不需再打包。

### 當時已完成

- `c9108a3` 保護講者及時間標籤，編輯、另存期間阻擋休眠。`d39e150` 修正長稿分頁、組合字偏移、晚到搜尋移動選文與 2,712.5 秒定位。`ffafbe6` 防止舊批次確認誤刪單筆部分稿，保護混有壞列的遷移資料。這些問題先在測試重現，修正後對應回歸通過。
- `edd4806` 覆聽只檢查所需音訊工具，新增三尺寸原生捲動和切換服務測試。`903aaa4` 補標題空稿、處理中換檔、同名發布、選段傳送範圍、重新導向及回退驗證。
- 新開發包 0.2.2（33），arm64 Release，App 為 ad hoc 簽署，DMG 未簽署，未公證。檔案為 `dist/record-to-text.app` 及 `dist/record-to-text-0.2.2-development.dmg`。新 DMG SHA-256 為 `f6ca78ee28314fd77bff60c51678cc06ce7b414cb858c3cdfe447a134c90c6fb`。已驗證校驗碼、hdiutil、唯讀掛載後的 verify-release、App 全檔內容比對，已卸載。原候選件在 `dist/checkpoints/a1bb303/candidate/`，雜湊以 22f56520 起頭。
- `dist/acceptance-0.2.2-33/` 已有 `release.txt`、`changes.txt` 及 `perf/`。PR #2 對 edd4806 各 100／500 筆、各 5 輪全部完成，原始數據重新彙整一致，暫時工作樹已移除。500 筆首次可見內容中位數 639.8 → 525.1 ms。兩版皆有超過 100 ms 的同步區段，部分指標不穩，不能宣稱完整效能通過。
- 暫停前正在跑的完整回歸已正常結束，無進行中程序。XCTest 802 項，800 通過、2 跳過、0 失敗。跳過項目是本機真模型及另外執行的效能套件。Python 151 項、自測 72 項及模擬管線 10 情境通過。已留存 57 張合成 PNG。搜尋中位數 61.04 ms，播放位置偏差最大 81.95 ms。

### 當時待辦（已完成）

1. 保留未提交文件 `README.md`、`CHANGELOG.md`、`SECURITY.md`、`docs/product-spec.md`、本筆記、[開發說明](development-0.2.2-33.md) 和 [服務說明](openai-contracts-2026-12-12.md)。尚未建立最終 `docs/acceptance-0.2.2-33.md`、`dist/acceptance-0.2.2-33/index.html` 和 `checks.txt`，目前指向這些檔案的連結要等組裝後才有效。
2. 本輪原始測試結果、快照、驗收表及 HTML 模板、組裝工具已保存到本機 `dist/checkpoints/903aaa4/`，不依賴暫存目錄。**使用者要求繼續後**，先檢閱 `assemble-evidence.py` 再從上述工作樹根目錄執行 `python3 dist/checkpoints/903aaa4/assemble-evidence.py`。它會核對所有 88 個引用的測試是否通過，寫入測試摘要、快照、Markdown 與自含式 HTML。若有錯誤核對來源後處理，不要直接改通過數。Q01–Q44 草稿列 38 項通過，Q02、15、20、22、25、26 仍缺完整情境。保留這些限制，尤其前景鍵盤、VoiceOver、離線占位檔與磁碟滿。
3. 報告預覽版已用 WebKit 在 1180 和 390 px 驗證過捲動寬度、6 項待驗篩選、Q28 圖片跳轉與放大關閉。正式組裝後可用 `ReportSmoke.swift` 重驗，參數依序是最終 HTML 的絕對路徑及新建測試輸出資料夾。核對 Markdown 連結、PNG 數、`git diff --check`、`scripts/repo-hygiene.sh`，只在獨立開發分支提交文件，交付連結及限制。不要將 dist 或原始測試日誌加入 Git。
4. 若改產品程式，保留這次測試件並重跑相應隔離驗證、打包與校驗；若只改測試則重跑測試並註明版本。

</details>

<details>
<summary>歷史交接 · 11:17 台北時間（舊候選件）</summary>

> **歷史交接。** 使用者稍後已要求繼續。以下保留 11:17 的狀態。請從 [開發版說明](development-0.2.2-33.md) 取得最新測試件驗證值，並查閱 [Q01–Q44](acceptance-0.2.2-33.md)。

11:17 暫停前只查核前次進度、保存離線證據及撰寫此筆記。沒有改產品程式、重跑整套測試、安裝、推送或發出付費請求。沒有等候中的建置或測試。

### 當時的工作樹

- 進入 `record-to-text-astra`，分支 `codex/reliability-reader-astra-20261212`，HEAD `a1bb303`。已確認包含 PR #2 的 `267ffb3`。原工作樹 `record-to-text` 仍是 main `cc51ca8`，保留原有兩份未追蹤文件。
- 先看 [開發委託](record-to-text-agent-prompt-2026-12-12.md) 和 [詳細規格第 12–14 節](transcription-reliability-ui-openai-astra-spec-2026-12-12.md#acceptance)。只做 A–G 和 H 離線交付。使用獨立資料根目錄、暫存、假金鑰、模擬傳輸及合成音訊。勿直接啟動開發包讀取日用資料。真實錄音、付費試驗、正式安裝與遠端變更另待指定。
- 前手未提交修改為 `CHANGELOG.md`、`README.md`、`SECURITY.md`、`docs/product-spec.md`，另有未追蹤的 `docs/openai-contracts-2026-12-12.md`。本筆記也未提交。先看 git status 和 diff，保留這些內容。
- 已有 A 可靠性 `2c9e58b`、B 介面 `8a8b0f8`、C 閱讀器 `7409ede`、D 服務 `2832ed7`、E 覆聽 `b5725db`、F 一般稿 `5df06ae`、G 深度稿 `925a00d`。H 已做到 `a1bb303`，含啟動版本修正、當機復原、回退與佇列授權測試。

### 已核對的交付候選

- 0.2.2（33）Release，arm64，App 為 ad hoc 簽署，DMG 未簽署，未公證。前手已跑打包與結構驗證。檔案為 `dist/record-to-text.app`、`dist/record-to-text-0.2.2-development.dmg` 和同名 `.sha256`。當時重核舊候選檔的 DMG SHA-256 通過，值為 `22f565207a0d346ab363b89d0a3929296e4679825d81149ba0ef9c204d689bcf`。
- 前手 11:08 完整檢查紀錄顯示 Python 151 項通過，XCTest 789 項中 787 通過、2 跳過、0 失敗。跳過的是本機真模型和獨立效能測試。長稿搜尋中位數 62.12 ms，合成音訊播放位置最大誤差 87.50 ms。這些數據不能證明真人操作或雲端品質。
- 本輪已把檢查摘要、45 張合成快照與先前效能摘要存到 [本機檢查點](../dist/checkpoints/a1bb303/)，在 Git 忽略目錄。原始紀錄在當時私人暫存目錄的 `delivery-checks`、`package`、`deliveryshots/`、`perf/`，可能被系統清掉。R1–R5 最初失敗證據見 `dist/checkpoints/392e7f9/red.txt`。

### 當時待辦（已接手）

1. **兩項靜態疑點，尚未重現或修正。** 在 `AstraReviewTests` 加上「講者 1：」與「片段 00:15:00.000 · S1：」的標籤內替換案例，核對 `AstraReview.swift` 會否允許錯改，另驗證正文仍可採用。用假休眠服務測試倒數中打開校訂視窗、尚未按套用及另存進行中，核對 `ReaderSession.editing/saving` 與 `AppViewModel.sleepIsBlocked` 是否立即阻止休眠。先測後修。
2. **完成 H。** 補寫 README 已連結但缺少的 `docs/acceptance-0.2.2-33.md` 和 `docs/development-0.2.2-33.md`。逐一對應 Q01–Q44、測試名稱、快照與限制。前景鍵盤、VoiceOver、系統高對比沒有完整實測。補上第一次試用順序、相容性、備份及 `scripts/restore-reader-backup.py` 的回退說明。修正 README、SECURITY 與產品說明中把所有部分稿一概寫成只能人工取回的舊敘述。
3. **效能需標版本。** 先前五輪 100／500 筆比較為 `267ffb3` 對 `591d922`，部分指標不穩。依 `docs/performance-measurement.md` 用乾淨獨立工作樹指定 `--baseline-revision 267ffb31c57e096750e8939e05db0fa60c277a36`，再與最終程式提交比較。
4. **若程式有改，先另存現有測試件。** 在隔離環境依規格 12.5 重跑 `SKIP_APP_BUNDLE=1 REQUIRE_XCTEST=1 scripts/run-checks.sh`，設新的 `RECORD_TO_TEXT_UI_SNAPSHOT_DIR`。再用 `scripts/package-development.sh` 重建、驗證並更新檔案雜湊與測試數。不要將舊證據套用到新程式。

</details>
