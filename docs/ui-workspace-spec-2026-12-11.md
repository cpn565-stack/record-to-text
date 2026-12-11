# record-to-text UI／UX 優化規格書

日期：2026-12-11（Asia/Taipei）  
基準：`cpn565-stack/record-to-text@cc51ca8c53bfe756958e3938581600cc2459730f`，`0.2.1` build `31`  
狀態：A／B／C 已於 UI workspace 分支實作；驗證範圍與限制見 `ui-workspace-implementation-2026-12-11.md`。

目標：在既有轉錄工作流程上，完成更清楚、安靜、一致的原生 Mac 介面。

## 0. 文件效力與接手規則

本規格的「必須」指新版本的驗收要求；數字型 UI 尺寸、性能門檻與使用者任務目標均為本次提案，並非聲稱現況已達成。新規格明確取代完成歷史逐張卡片的視覺安排，其他產品行為依目前程式及較新的產品決策保留。

開始實作時，先確認分支、HEAD、本機未提交修改與現有 `work/ui-review/transcription-workspace.html`。使用者提供的紀錄只證明上輪寫了網頁示意稿，不能假設本機所有檔案都與 GitHub 一致。若 HEAD 已前進，先列差異再套用本規格；既有未提交工作保留並整合。

既有已定案設計承接：

- 「整理」選單維持靛藍 accent。
- 輸出檔名優先於 Token／詞庫等 extras；保留 filename layout priority。
- 最低 macOS 14；主視窗最小 760×680，預設 900×780。
- 拖入音檔後加入佇列，由使用者明確開始；沿用單工與現有排程、取消、重試、復原語意。
- Quick Look 與外部開啟是兩個不同動作。

來源：[S01] [S02] [S03]。

## 1. 成功定義與範圍

### 1.1 使用者要能做到的事

| 任務 | 新版成功條件 |
| --- | --- |
| 加入錄音 | 空白、僅歷史、執行中都能立即找到匯入入口；全視窗拖放仍有效 |
| 確認即將使用的設定 | 能分辨全域引擎、入列時詞庫／背景／輸出，以及保留原設定的續跑工作 |
| 開始工作 | 等待時有單一主要「開始轉文字」，既有 ⌘Return 可用 |
| 了解進度 | 能看懂目前階段、已完成片段，以及是否正在等待網路或服務 |
| 使用成果 | 從最新可用成果直接預覽或打開文字檔；警告不被隱藏 |
| 修復阻塞 | 缺金鑰、權限、模型、網路、部分稿等各有對應的下一步 |

設計驗收可找 3–5 位目標使用者做小型任務檢查：在不提示操作位置下，5 秒內找到開始或開稿入口，並能正確回答「這筆工作會用哪個引擎」。這是建議的可用性驗證方法與目標，不是已完成研究或統計承諾。

### 1.2 這次工作包

| 階段 | 必要工作 | 範圍 |
| --- | --- | --- |
| A：主視窗 | 資訊層級、輕量歷史列、主要動作、設定摘要、動效調整 | 呈現層與純 presentation mapping |
| B：狀態體驗 | 混合佇列、進度、暫停／失敗／缺口／缺檔、清理文案 | 沿用既有工作能力及狀態 |
| C：設定與驗證 | 連線 context、結果失效、gcloud 修復文案、服務分組 | UI controller；必要且小範圍的錯誤文案修正 |
| 後續 | 原生閱讀 inspector、全文搜尋、gcloud 身分刷新 | 另立規格及驗證，不阻擋本次視覺交付 |

本次不需要新增資料庫 schema、改轉錄 Prompt 或模型預設、改分段演算法、改自動重試預算、改正式輸出格式，或增加網站式帳號。這些邊界是為了讓改版可獨立 review 與回退。

## 2. 資訊架構

### UXR-01｜單欄工作區

主要檔案：`MainView.swift`、`ComposerView.swift`、`JobListView.swift`、`QueueActionBar.swift`。

垂直順序：原生工具列 → 匯入／設定摘要 → 目前工作／需處理 → 等待佇列 → 最近紀錄。底部工作操作列使用現有 safe-area inset，不能遮住最後一列。

| 區域 | 預設可見 | 可展開／選單 |
| --- | --- | --- |
| 工具列 | 引擎／模型、思考強度、詞庫、工具、設定 | 系統工具列 overflow；環境檢查、復原掃描、合併文字稿等 |
| 匯入 | 「加入錄音…」；已有工作時為次要按鈕 | 支援格式與既有多選功能 |
| 設定摘要 | 詞庫、補充詞數、錄音背景是否已填、輸出資料夾名 | 編輯補充詞／背景、完整路徑、Prompt 預覽 |
| 目前工作 | 檔名、目前狀態、進度或阻塞原因 | 工作設定、詳細診斷 |
| 等待列 | 檔名、順序、特殊設定提示 | 移除、切分、工作設定 |
| 最近紀錄 | 檔名、結果、完成時間、開稿入口 | 實際模型、詞庫、路徑、診斷與既有操作 |
| 底欄 | 等待數／執行狀態、開始或取消、休眠選項 | 切分動作、休眠倒數／失敗訊息 |

每個視窗狀態最多一個實色主要 CTA；「整理」的 accent 文字不計為實色 CTA。開始等待工作時，歷史的開啟操作降為次要樣式但仍可用；執行中可沒有實色 CTA，取消採清楚的次要按鈕。

驗收：同一畫面不出現匯入、開始、最新開稿三顆相同強度實色按鈕；常用操作位置穩定，不因結果更新大幅跳動。

### UXR-02｜匯入區的三種密度

沿用 `DropZoneView.resolveMode` 的既有策略，調整表面與文字：

- 全新空白：較大匯入區，可顯示三個簡短步驟。
- 只有歷史：單列匯入入口，保留可見按鈕與 ⌘O 提示。
- 有等待或執行工作：compact 入口，避免和目前工作爭焦點。

整個視窗保持一個 file-drop destination。拖放回饋以細框與短提示呈現，不能在每張列另外接收同一 drop 而產生重複匯入。錯誤格式、重複來源與輸出資料夾選擇沿用既有流程。純拖放不新增自動轉錄能力。[S04]

## 3. 畫面狀態與動作規則

### UXR-03｜狀態由既有資料推導

可新增唯讀的 `WorkspacePresentation`／`WorkspaceActionPolicy` 等型別，名稱由實作者決定；用途是統一畫面與按鈕層級，不取代 `JobStateMachine` 或排程器。不要額外持久化一份 UI 工作狀態。

畫面狀態需要同時考慮 active、queued、cloud recovery paused、credential loading、splitting、persistence error、sleep countdown 與 completion availability。不能只用一個 `hasJobs` 判斷所有畫面。

| 情境 | 主要內容 | 主要／次要行動 | 必須保留的語意 |
| --- | --- | --- | --- |
| 全新空白 | 匯入引導與精簡服務狀態 | 主要：加入錄音 | 不預先宣稱服務可用 |
| 僅有歷史 | standard 單列匯入與最近紀錄 | 主要：最新可用完整稿的開啟；若無則匯入 | 含缺口稿仍可開，但有警告 |
| 新工作等待 | 等待列、有效設定摘要 | 主要：開始轉文字；次要：切分 | 手動開始 |
| 混合續跑等待 | 一般列與「保留原設定」列 | 主要：開始；每列自己的細節 | 不用全域模型替代整批快照 |
| 憑證仍載入且已要求開始 | 載入訊息 | 可取消待開始意圖 | 不重複排程，不誤判為缺金鑰 |
| 音訊切分中 | 切分狀態 | 依現有能力停用衝突動作 | 不把切分當成已開始模型轉錄 |
| 正常執行 | 目前工作、四階段、已完成段數 | 次要：取消目前工作 | 單工，不新增暫停按鈕 |
| 執行＋等待 | 目前工作與下一批列表 | 次要：取消、加入錄音 | 全域改動不改執行中快照 |
| 網路等待／重試 | 原因、倒數、現有立刻重試能力 | 符合 canRetry 條件才顯示有效操作 | 結果未知提醒保留 |
| 服務冷卻／限流 | 原因、倒數與實際嘗試數 | 沿用既有服務恢復操作 | 不新增額外發送額度 |
| 暫停待處理 | 「需處理」標題及復原說明 | 原設定重送／依既有能力改設定續跑／取消 | 不暗示正在持續處理 |
| 取消中 | 「正在取消…」 | 防止同一取消重複觸發 | 到 terminal 後才移列 |
| 完整成功 | 最新成果與完成時間 | 無 active 且有 queued 時開始優先；無工作時開稿優先 | 輸出可用才給可成功開啟入口 |
| 完成含缺口 | 警告、可用成果與缺口範圍摘要 | 開稿、檢視缺口；依能力補缺口 | 不等同完整成功 |
| 完成但時間待核對 | 「段內時間待核對」 | 開稿與檢視說明 | 不標成音訊缺失 |
| 失敗／中斷／可復原 | 原因、已保留內容、下一步 | 只提供既有 capability 支援的重試／續跑 | 部分稿不是正式完整稿 |
| 輸出遺失 | 「文字檔已移除或搬移」 | 其他仍可用操作 | 來源檔遺失與輸出遺失分開 |
| 儲存工作紀錄失敗 | 頂端高可見提醒 | 既有重試／錯誤指引 | 不能被空狀態或完成慶祝蓋掉 |
| 休眠倒數 | 剩餘秒數與取消休眠 | 取消休眠 | 沿用 queueSleep 直接觀察與計時 |

焦點區規則：有 active 時顯示 active；無 active 而有阻塞工作時顯示第一個需處理工作，其餘在需處理清單；無上述且剛完成時可顯示一個短暫成果區。歷史中的同一筆成果不能又完整複製成第二張卡。合併展示不改 job ID 或 ledger。

CTA 判斷優先序：active／取消中／網路重試 → 無 active 的阻塞工作 → 一般等待 → 可用成果 → 空狀態。只要有 active，開始 CTA 就不能處於可啟動狀態；上一筆剛完成的成果只作次要入口。無 active 且有 paused＋queued 時，保留開始引導可點，由同一 action policy 決定復原與開始的視覺權重，不產生兩個實色 CTA。

既有暫停＋等待情境，`開始轉文字` 可點並提示先處理暫停工作，是明確產品決策；本版保留此引導路徑，在上方加清楚的需處理提示。不可自行把按鈕永久 disabled 而讓使用者沒有修復入口。[S01] [S05]

## 4. 設定生效時機與摘要

### UXR-04｜三種設定意義

| 類型 | 何時生效 | 畫面文字 |
| --- | --- | --- |
| 全域引擎／模型／思考等 | 更新符合 fresh queued 條件的工作，也供下一筆匯入使用 | 「套用至一般等待工作」 |
| 詞庫／補充詞／Prompt／錄音背景／輸出 | 匯入時捕捉；換引擎仍保留 | 「已加入的錄音保留加入時內容」 |
| 執行中／檢查點／續跑 | 保留各自合約；只有明確重送選項才按既有規則變更 | 「保留原設定」 |

實作應直接沿用 `canUpdateQueuedEngine` 和 `withEngineSettings`，不要重新寫較寬鬆的同步資格。Credential 本體不是可呈現的 snapshot metadata；不要為比較設定讀出、記錄或顯示 API key。[S06]

### UXR-05｜有效佇列摘要

底欄資料必須從待執行工作的 snapshot 組合得出，不用單一全域設定概括整批。可新增純函式產生：

- 相同一般設定：「等待 3 筆 · 使用目前選擇」。完整引擎名稱集中在工具列。
- 存在保留設定工作：「等待 3 筆 · 其中 1 筆保留原設定」。該列顯示實際引擎。
- 全部排隊都保留同一舊設定：「等待 2 筆 · 保留原工作設定」。
- 存在多種實際設定：「等待 3 筆 · 使用不同工作設定」。

比較 key 至少包含 backend、model、thinking、project／location，以及會影響路由的必要設定。不要只比較顯示名稱；不能忽略同模型不同專案／區域。詳細資料可以在展開後完整核對。

完成列的詳細資訊分「要求設定」與「實際使用」。若曾 fallback，顯示可由現有診斷證明的 backend／model；若舊資料缺少資訊，標示「未記錄」，不要從目前設定補造歷史。[S07]

驗收案例：先以 A 加入一般工作；改選 B，一般工作跟著變 B，詞庫／背景不變；再加入 A 的 checkpoint 工作，底欄正確顯示混合，checkpoint 維持 A。

## 5. 完成歷史與成果存取

### UXR-06｜共用輕量紀錄列

主要檔案：`JobListView.swift`、`JobRowView.swift`、`RecentJobRow.swift`、`AppComponents.swift`。

完成歷史同時包含 live terminal 與 archived summary。抽出共用的視覺內容或 `HistoryRowPresentation`，兩種來源保留各自可用行為與 action capability。不可為共用呈現而假造原始完整 Snapshot，或讓 archived 取得其資料不支持的「原設定重試／檢查點續跑」能力；保留來源可用時既有的「用目前設定建立新工作」。[S08] [S18]

預設列設計：

- 一行主識別：輸出檔名／工作名，優先可讀。
- 一行以內的結果與必要警告；一般成功可與時間同行。
- 右側動作位置固定；常用開稿操作與更多選單可由鍵盤到達。
- 取消、失敗、警告以圖示＋文字表達；顏色只是輔助。
- 一般完成列取消獨立陰影與整圈外框；hover／focus／選取可有淡色背景。
- 詳細資訊展開後才顯示 backend、model、詞庫、完整輸出路徑、原始來源與診斷。

密度提案：普通列自然高度約 48–56pt，警告列依內容增高；不固定所有列高度而截斷長警告。維持現有前五筆與較早紀錄的 lazy 展開，在這個範圍內加入今天／昨天／較早日期分組，日期依使用者本地 Calendar。缺少可靠時間顯示「時間未記錄」，不憑空補今天。

資料按既有 ID 去重，排序優先 completedAt，其次既有合理 fallback；等時資料使用穩定順序。進度事件不應重新排序所有歷史，也不造成焦點或捲動跳動。

### UXR-07｜Quick Look、開檔與缺檔

「快速預覽」維持原生 Quick Look；「打開文字檔」維持 `NSWorkspace.shared.open`。可見標籤與無障礙 label 必須一致。若示意稿用本地文字模擬預覽，必須標示示意，不等於原生功能已完成。[S09]

最新可用完整稿仍有清楚的開啟入口。含缺口成果也能開啟，但不成為無警告的完整成功主推薦。若沒有完整稿，允許將最新含缺口成果置於成果區，須同時帶警告，不能只留下空白。

當前五筆都不是可推薦的完整成果，而第六筆之後有可用完整稿時，提供一個可見的輕量開稿入口或明確的展開入口，不能讓主要操作藏在使用者須猜測的折疊區。入口指向原紀錄，不複製第二張完整卡；使用背景 availability resolver 按需找到候選，不在開啟畫面時同步掃描全歷史。

檔案狀態採既有背景檢查與快取。畫面回到前景或使用者點開時重新確認可用性，使用既有路徑驗證，不在 `body` 讀檔。未知狀態不假裝已確認存在；首次檢查和可用性更新不能觸發完成慶祝動畫。

更多選單與右鍵使用同一份 action policy 產生合法動作。右鍵至少涵蓋更多選單的必要能力；更多選單可省略已在同列明顯提供的主要動作。所有合法能力都須有鍵盤可達入口，重試設定與續跑語意不得分歧；保留「從頭重試」與「從檢查點續跑」的清楚差別。

## 6. 視覺系統

### UXR-08｜字體、間距與表面

以下為原生 pt 設計目標；互動網頁示意的 CSS 像素不是 SwiftUI 量測結果。

| 元素 | 規格提案 |
| --- | --- |
| 工作區標題 | 系統語意 title，約 22–24pt；畫面已有同義標題時避免再重複 |
| 當前工作檔名 | 17–20pt，semibold；長名必要時兩行 |
| 普通檔名／主要內容 | 13–14pt，依系統字型與視覺驗收調整 |
| 次要資料 | 12–13pt；必要警告不能降到微小 caption2 |
| 數字／時間 | monospaced digits，避免倒數抖動 |
| 水平外距 | 保留 24pt；以 4pt 尺度規劃內距 |
| 區塊間距 | 約 20–24pt；列內 8–12pt；以對齊表達群組 |
| 焦點容器 | 12pt 圓角；最多一個主要焦點表面 |
| 一般歷史列 | 無獨立陰影與整圈邊框；需要時用細分隔 |
| accent | 沿用 `systemIndigo`；主要 CTA、選取與「整理」 |
| 狀態色 | success／warning／danger 語意色＋圖示／文字 |
| 操作點擊範圍 | 常用列操作目標至少 28×28pt；適度留間距，不縮成細小圖示 |

新增 token 應集中於現有 DesignSystem，避免在每個 row 建立一套顏色。背景用語意色；深色模式不能只反轉淺色 HEX。一般文字對比以 4.5:1 作內部驗收目標，較大文字及非文字控制依實際對比要求檢查；此處是本案品質門檻。[W03]

### UXR-09｜材料與動效

macOS 14 使用現有標準材料；逐字稿和歷史清單使用易讀實色內容背景。Liquid Glass 僅可作將來 macOS 26+ 導航／控制的漸進增強，先確認建置 SDK，並在舊系統使用 fallback。[W01] [W02]

沿用 `AppMotion`，不再疊加獨立動畫系統。列新增／完成移位可有一次短動畫；高頻進度與數字變動只影響當前工作元件。主要依賴約 0.14–0.32 秒的既有 press／snappy／layout，成功強調若保留須短暫且不阻擋操作。

Reduce Motion 關閉位移、縮放和持續裝飾；可使用現有符合偏好的淡入／直接切換。增加對比、降低透明度啟用時，焦點區與底欄維持文字清晰，不能用低 opacity 淡化必要警告。

## 7. 進度與異常

### UXR-10｜誠實的進度呈現

保留四階段：準備音訊 → 模型轉錄 → 繁體校正 → 寫入檔案。階段來源使用現有 stage mapping，不能把雲端分段、資料上傳和完整工作完成混為一談。[S10]

- 只有來源能證明成功片段時才顯示「已完成 2／5 段」。本版既有 `percent|N|T` 事件也包含已處理但被略過的片段，因此實作顯示「已處理 2／5 段」，不把處理量當作成功數。
- 當前段仍執行時，顯示「處理第 3 段」與活動指示。
- 片段長度及耗時不同，2／5 不應直接標示成「總工作 40%」。
- 現有依經過時間插值的滑行若保留，只能表達活動；不能作為可存取性精確數值或剩餘時間。
- 未知工作量時使用不定進度；總量已知後可加入片段完成量，但指示區位置和尺寸穩定。
- 模型最後一段完成後，仍顯示校正／寫入；正式輸出提交完成才顯示成功。

不新增虛構 token streaming、逐字音訊同步或未經校準 ETA。狀態更新只在階段、片段完成或重要錯誤時宣告給 VoiceOver，不逐秒播報所有倒數。

### UXR-11｜錯誤文案與合法動作

| 分類 | 第一層文案例 | 下一步 | 技術細節 |
| --- | --- | --- | --- |
| API key 未設定 | 尚未設定 Google AI Studio 金鑰 | 前往轉錄服務設定 | 憑證狀態 |
| 憑證無效／401 | 登入或金鑰需要更新 | 更新金鑰／重新登入 | 保留錯誤碼，隱去 secret |
| 權限／403 | 目前帳號無法使用這個專案或模型 | 檢查專案與權限 | project、region、model；避免推測確切 IAM 原因 |
| 限流／429 | 服務忙碌或配額限制 | 沿用倒數／重送能力 | 實際嘗試數與可辨識分類 |
| 網路中斷 | 等待網路恢復 | 既有立刻重試／取消 | 結果未知時顯示重送風險 |
| 本機 Runtime 未備妥 | 本機轉錄環境尚未準備完成 | 環境檢查 | Python、helper、OpenCC 等所缺項目 |
| 已保留部分稿 | 轉錄未完成，已保留部分內容 | 檢視部分稿／可用續跑 | 不把部分稿當完整正式輸出 |
| 完成含缺口 | 逐字稿已產生，部分區間缺少內容 | 檢視缺口／開稿 | 真實缺口區間 |
| 時間待核對 | 逐字稿已產生，段內時間待核對 | 開稿／查看說明 | 不宣稱音訊缺失 |

上述是文案模板，實作時依真實 error classification 與 capability 決定動作。不能僅憑 HTTP code 承諾是哪一項配置錯誤。清理確認必須明列紀錄、復原資料和暫停工作數量；兩種清理命令沿用各自真實範圍，不把「清除未成功與殘留」與「刪除全部已結束」混為同一件事。[S11]

| 清理命令 | 實際作用範圍 | 必須保留與告知 |
| --- | --- | --- |
| 清除未成功項目與殘留檔 | 移除未受保護的失敗／取消／中斷／paused 紀錄，並刪除未受保護的 App 管理 temp／Temp-Recovery | 保留 completed（含缺口）、正式 TXT 與來源音訊；明列將移除的暫停工作與復原資料 |
| 刪除全部已結束 | 移除未受保護的 terminal 紀錄及最近紀錄；paused 為 interrupted 時也可能包含 | 保留來源、輸出與復原資料目錄；明列暫停紀錄數及失去原列續跑入口的影響 |

上述保護集合使用各命令原本的 policy；continuation ancestors／in-flight 等不能被 UI 自行解除保護。計數與確認文案從實際待移除集合取得，不僅按目前區塊標題估算。尤其不能承諾所有畫在「需處理」或舊「進行中」區的 paused 都會保留。[S19]

## 8. 服務設定與驗證體驗

### UXR-12｜設定頁分組

主要檔案：`Sheets/SettingsView.swift`、`Sheets/EnvironmentCheckView.swift`、`Sheets/OnboardingView.swift`。

設定按任務分為一般、轉錄服務、輸出與詞庫、進階。第一批可只重排現有 section，不一定需要新的 sidebar。服務選擇控制只保留現有後端及能力，並依選擇顯示所需設定。

| 服務 | 預設顯示 | 次要／進階內容 | 明確狀態 |
| --- | --- | --- | --- |
| Google AI Studio | API key、模型、驗證與儲存 | custom model ID、備援策略等 | 金鑰儲存狀態＋這組設定的驗證結果 |
| Vertex AI | CLI 登入說明、project、location、模型、驗證 | GCS bucket、custom gcloud path、備援策略等 | 驗證過的 project／location／model |
| 本機 Qwen | 模型、環境檢查、下載狀態 | Developer Mode、Python／helper 路徑 | 環境與模型分開；不可籠統顯示已連線 |

服務選擇旁用簡短「雲端處理」／「本機處理」說明資料邊界。詳細內容清楚說明雲端會傳送音訊、Prompt 和詞彙；本機首次模型下載仍可能需要網路。不得整個 App 一概標成離線。[S12]

保存沿用目前 draft 規則：Return、儲存按鈕或關閉視窗的既有行為，測試已失敗的 draft 不默默覆蓋已存設定，清除金鑰需要既有明確動作。UI 重排不能改成測試一按就永久套用未驗證內容。

### UXR-13｜連線結果與完整設定綁定

現有 `SettingsConnectionTestState` 的 generation 邏輯保留，但擴充完整驗證上下文。可新增如下概念型別（不是已編譯實作）：

```swift
struct ConnectionProbeContext: Equatable, Sendable {
    let backend: BackendType
    let credentialRevision: UUID
    let modelID: String
    let projectID: String?
    let location: String?
    let gcloudConfigurationIdentity: String?
}
```

`BackendType` 應使用 repo 的實際既有型別名稱；範例僅描述欄位。Credential revision 是畫面／controller 內不透明的版本識別，不是 API key、key 的顯示片段、可持久化雜湊或遠端帳號識別。不要把 key 複製到新的 view model、日誌、快照 fixture 或 JSON。

必須的結果規則：

1. 開始 probe 時捕捉 context 與 generation；測試期間清楚顯示測試中。
2. API key draft、backend、model、project、location、gcloud path／configuration 改動後，取消舊 probe 或至少使其 generation 失效；結果切為「設定已變更，尚未驗證」。
3. 完成時同時檢查 generation 和當前 context；A 的遲到成功不能標綠 B。
4. 未變更設定下的成功結果可保留在本次設定畫面，但標註對應模型／project 與驗證時間；不能把短暫成功保證成長期可用或能處理任意音訊。
5. 顯示保存狀態與服務驗證狀態兩個獨立概念。
6. 關閉畫面後取消任務，遲到結果不更新已失效 controller。
7. Keychain 不可用時的記憶體金鑰狀態保留；文字要指出重新啟動後可能需要重新輸入，不能顯示已保存。

建議文案：「已儲存 · 尚未驗證」、「這組設定連線可用」、「設定已變更，請重新驗證」、「本次可用，尚未存入 Keychain」。實際使用哪句取決於既有 credential storage state。[S13] [S14]

### UXR-14｜Vertex 登入與快取一致性

第一批修正 `GCloudAuthError` 無詳細訊息時的登入指引，與現有 `gcloud auth print-access-token` 一致。CLI 未登入時指向 `gcloud auth login`；ADC 說明不能作為本模式的等價替代。若未來支援 ADC，另立 credential mode 與相應的 token 流程。[S15] [W04]

後續改善可增加「重新讀取登入狀態」，但需要驗證：外部切換 gcloud account/config、設定頁 probe 建新 service、reusable engine 持有快取等情境。新的刷新必須作用在真正在執行的 service，並避免執行中無聲切換身分。

token 30 分鐘、project 5 分鐘是現有快取策略；畫面不得把 30 分鐘倒數標為已知憑證到期時間。既有 single-flight、token epoch 與有界 401 重試必須保留。UI 不能列出 token 本體，診斷複製也不能新增 bearer、API key 或完整上傳 URL。[S15]

## 9. 鍵盤、無障礙與尺寸

### UXR-15｜操作與焦點

| 操作 | 既有或建議契約 |
| --- | --- |
| 加入錄音 | 保留 ⌘O |
| 開始轉文字 | 保留 ⌘Return，沿用可執行條件 |
| 取消目前工作 | 保留 ⌘.，只在 active 可用 |
| 詞庫管理 | 保留 ⌘ShiftL |
| 合併文字稿 | 保留 ⌘ShiftM |
| 設定 | 保留系統 ⌘, |
| Quick Look | 可聚焦按鈕與既有選單路徑；若加 Space，先具備原生選取語意 |
| 展開／收合 | 使用原生 disclosure／button；VoiceOver 宣告展開狀態 |

不要直接用全域 Space 快捷鍵攔截文字輸入。清單若本次尚未使用原生選取模型，就保留按鈕焦點操作，不為了快捷鍵擴大成完整資料表改造。

Tab 順序依畫面閱讀順序；重新排序／完成移列後焦點盡量留在同一工作或下一個合理操作。hover 才顯示的輔助動作，VoiceOver、鍵盤 focus 時必須顯示；無 hover 也能經常駐更多選單取得。圖示按鈕要有功能名稱，不能只念「眼睛」或「三個點」。[S16]

### UXR-16｜原生尺寸與外觀矩陣

必測原生 760×680、900×780，另加一個較寬尺寸如 1200×900。長中文檔名 fixture 至少 60 個字，含副檔名；輸出路徑長、模型名稱長、警告兩行，以及五筆一般歷史同時存在。

寬度不足時先讓次要 extras 換行／展開，再使用原生工具列 overflow；不能將必要文字縮到不可讀。檔名可中間截斷並提供完整 tooltip／可存取性文字，關鍵狀態不能只剩省略號。

Light／Dark、Increase Contrast、Reduce Motion、Reduce Transparency 都需驗證；關鍵組合至少 Dark＋Increase Contrast、Reduce Motion＋Reduce Transparency。保留原生控制焦點環，不用自訂背景蓋掉。

互動網頁提案可支援 320／736／1024px 以便對話顯示，這不代表原生 App 降低最小尺寸，也不取代原生矩陣驗收。

## 10. 工程設計與性能

### UXR-17｜元件責任

| 檔案／模組 | 建議修改 | 必須保留 |
| --- | --- | --- |
| `MainView.swift` | 主視窗分區、少量 presentation state 接線 | 全視窗 drop、sheet、alert、queueSleep 直接觀察 |
| `ComposerView.swift`／`DropZoneView.swift` | 匯入表面、三密度、主要 CTA 層級 | 多選、重複確認、手動開始 |
| `SettingChipsBar.swift` | 摘要與白話文案、展開層級 | 詞庫／背景的原有資料流 |
| `ToolbarModelMenu.swift` | 控制外觀與清楚作用範圍 | 現有模型／思考設定同步 |
| `JobListView.swift` | 分區、穩定排序、共用完成呈現、日期分組 | ID 去重、主要完成稿 fallback、older lazy |
| `JobRowView.swift` | active／queued／需處理顯示及 action 接線 | 重試、續跑、缺口、部分稿與保護邏輯 |
| `RecentJobRow.swift` | 與 live terminal 共用視覺內容 | 封存資料實際具備的 capability |
| `ActiveJobProgressView.swift` | 已完成量／活動指示分開、簡化裝飾 | recovery 優先順序及真實階段 |
| `QueueActionBar.swift` | 混合設定摘要、主要動作與休眠排版 | 原有開始引導、取消與切分條件 |
| `QuickLookPreview.swift` | 通常沿用；僅有必要才改 label | 原生預覽與 URL 驗證 |
| `DesignSystem/*` | 補少量列／焦點 token | 語意色、4pt 間距、motion 偏好 |
| `Sheets/SettingsView.swift` | 分組、probe context 與失效 | Keychain draft／保存／清除規則 |
| `AppViewModel.swift` | 最少量唯讀 presentation adapter | 排程、持久化、遷移與輸出合約 |
| `GCloudAuthService.swift` | 本版僅修正錯誤引導；身份刷新後續 | token 取用、安全邊界與快取機制 |

新共用元件建議放 MainWindow；新 presentation type 不含 secret、不提供副作用、不儲存另一份工作真相。資料 mapping 由傳入 snapshot 生成；動作 callback 呼叫既有 ViewModel 方法。

### UXR-18｜性能與資料完整性門檻

- `body` 不直接讀檔、查 Keychain、執行 gcloud、解析逐字稿或存設定。
- 繼續用背景檔案檢查、可取消任務與狀態回寫；列表可用性刷新不要每個畫面 frame 都執行。
- 高頻進度不能帶動全列表 layout／blur 動畫；只用結構 ID 變化決定列表動畫。
- 保留 older history lazy 與可見範圍策略；只有量測顯示不足才擴大虛擬化。
- 重排 UI 不修改 recent／ledger 的 retention、schema、job ID、輸出路徑與正式輸出提交規則。
- 三種後端既有 credentials／privacy boundary 保留；憑證和正文不出現在新遙測、快照或診斷。

量測計畫：同一台 Apple Silicon Mac、同一工具鏈與 Release 設定，使用 100／500 筆合成歷史，各跑五輪冷啟動、捲動與 active progress 更新。記錄硬體、OS、fixture、首次可互動時間、主執行緒卡頓與記憶體。提案門檻為不新增可歸因於新版呈現層的 >100ms 主執行緒阻塞；首次可互動中位數與 peak memory 相較同基準不惡化超過 10%。若基準本身不穩，先報分布與原因，不把噪音當通過或失敗。這些是新驗收門檻，尚未量測。

## 11. 驗收案例與證據

### 11.1 必要案例

| ID | Fixture／操作 | 預期結果 | 對應規格 |
| --- | --- | --- | --- |
| F01 | 全新空白→匯入一檔 | 加入 queued，沒有自動轉錄；主 CTA 變開始 | 01–03 |
| F02 | 僅三筆歷史 | 匯入仍可見；最新可用完整稿可開；無空的工作底欄 | 01、06、07 |
| F03 | 三筆一般 queued，切模型與思考 | 三筆引擎同步；詞庫／背景／輸出不變 | 04、05 |
| F04 | queued 一般工作＋checkpoint／continuation | 摘要顯示混合，續跑列保留原設定 | 04、05 |
| F05 | active＋兩筆 queued，切全域引擎 | active 不變；符合資格 queued 更新；畫面說明清楚 | 03–05 |
| F06 | 雲端第3／5段→校正→寫入 | 顯示已處理2段與目前活動；直到輸出成功才完成 | 10 |
| F07 | offline、結果未知、重試倒數 | 顯示對應原因與既有合法動作，重送提示保留 | 03、11 |
| F08 | 429 冷卻、重試上限耗盡 | 嘗試數準確；不產生新 UI 自動重試 | 10、11 |
| F09 | 暫停 cloud＋queued，點開始 | 既有先處理暫停引導可到達；不啟動衝突工作 | 03 |
| F10 | 完整成功／含缺口／時間待核對 | 三種結果辨識清楚；都只提供真實 capability | 06、07、11 |
| F11 | 來源刪除、輸出刪除分開測；前五筆不可推薦，第六筆可用 | 兩種可用性分開；可用完整稿入口明確可達，不同步掃全歷史 | 07 |
| F12 | API key 測試A→改key/model→A完成 | A結果不能把B標為成功 | 13 |
| F13 | Vertex測試A→改project/location→A完成 | 顯示需重新驗證；context match 才顯示成功 | 13 |
| F14 | Keychain寫入失敗／記憶體有效／重開 | 保存與驗證狀態不同；沒有假保存成功 | 12、13 |
| F15 | 兩個清理命令各驗一次，皆含paused與受保護ancestor | 兩種作用範圍正確；明列暫停影響，復原目錄刪除行為不混淆 | 11 |
| F16 | 所有工作完成＋休眠倒數 | 倒數及取消更新；不因新的元件封裝失去觀察 | 03、17 |
| F17 | 760×680＋60字檔名＋長模型＋警告 | 無水平捲動／必要操作截斷；檔名優先 | 08、16 |
| F18 | 相同成果分別建立live與archive fixture；另測restart | 共用欄位與視覺一致，各自合法動作保留；不假定重啟即轉archive | 06、07 |
| F19 | 全鍵盤＋VoiceOver＋Reduce Motion | 主要旅程可完成；隱藏動作可找到；焦點穩定 | 09、15 |
| F20 | 100／500筆歷史＋active更新 | 符合量測門檻；無全列表高頻動畫 | 18 |

### 11.2 測試方式

純視覺可逆變更以原生快照與人工檢視為主，不為每個 padding 或顏色寫實作鏡像測試。只對有實際邏輯風險的部分增加單元測試：主要動作決策、混合佇列摘要、probe context 過期防護、live／archive 共用映射與必要狀態分組。

沿用並按變更範圍執行既有 `MainWindowRedesignTests`、`MainWindowPolishTests`、`MainWindowMotionTests`；credential／probe 改動使用既有 migration 與敏感序列化測試確認界線。測試只有查核核心行為時才擴大到完整 pipeline；不把純 UI 修改變成重跑昂貴雲端轉錄的理由。[S17]

快照要真的渲染 active fixture，不能拿 paused 冒充執行中。至少保留 empty、queued、active＋queued、paused、completed、warning、missing-output 的亮暗與最小寬樣本，另檢查焦點環／高對比／減少動態效果的代表場景。

測試報告分開列：程式編譯、單元測試、原生畫面、無障礙、性能、真實服務測試。沒有跑的項目標記未執行與理由，不能用 HTML 的檢查取代原生 App 測試。

## 12. 建議提交順序

| 提交 | 內容 | 完成條件 |
| --- | --- | --- |
| 1 | 固定 baseline／記錄工作樹、建立必要 fixtures 與 presentation policy | 舊行為可重現；無覆寫未提交修改 |
| 2 | 兩種完成來源共用輕量歷史列、日期與動作位置 | F02、F10、F11、F18；原生快照 |
| 3 | 主視窗／匯入密度／唯一主要CTA／混合設定摘要 | F01、F03、F04、F05、F09 |
| 4 | 進度、異常、清理與休眠呈現 | F06–F10、F15、F16；既有行為不變 |
| 5 | 設定分組／probe context／gcloud文案 | F12–F14；憑證回歸 |
| 6 | 最小尺寸、鍵盤、可存取性、性能與文件 | F17、F19、F20；交付證據完整 |

每筆提交只處理可獨立審查的問題；實作者可以再拆分，避免一次全面重寫 `AppViewModel`。若一批不符合驗收，回退該批呈現改動，不回退或清除使用者資料。因本提案第一階段不改儲存 schema，回退應不需資料遷移。

## 13. 可直接交給 Codex 的接續指令

```text
請接續 record-to-text 的 UI／UX 優化。

先讀本規格與 review，檢查目前 repo 的 HEAD、分支、未提交修改，以及
work/ui-review/transcription-workspace.html。報告基準為 cc51ca8（0.2.1 build 31）；
若已更新，先說明與本規格有關的差異。保留並整合現有工作。

採用原生單欄轉錄工作區。先實作第12節提交2與3所列的主要視覺改進，
在確認狀態正確後完成進度與設定驗證。完成列要同時覆蓋 JobRowView 與
RecentJobRow，並沿用原生 Quick Look 與外部開啟的差異。

保留：macOS14、最小760×680、預設900×780、整理靛藍、輸出檔名優先、
手動開始、單工、目前的重試／續跑／取消／清理／休眠、Keychain與JSON排除secret。
一般fresh queued引擎會同步；running/checkpoint/continuation保留自己的設定；
詞庫／背景／輸出為加入時的內容。不要把這些全部改成同一套freeze規則。

不要在這批建立新editor、資料庫、登入系統或全域架構重寫。
只為新增的狀態決策與probe過期防護補必要測試；視覺用原生快照和人工檢視。
依第11節建立驗收紀錄。沒有原生環境、真實雲端測試或可見截圖時如實標記。
交付每批改動摘要、具體畫面、測試結果與尚待驗證項目。
```

## 14. 來源與追蹤

以上尺寸、分區與排版屬本次設計提案。下列來源用於確認既有行為、已定案約束和平台能力。

[S01]: https://github.com/cpn565-stack/record-to-text/blob/cc51ca8c53bfe756958e3938581600cc2459730f/docs/archive/ui-polish-followup-spec-2026-12-08.md#L3-L29
[S02]: https://github.com/cpn565-stack/record-to-text/blob/cc51ca8c53bfe756958e3938581600cc2459730f/Sources/RecordToTextApp/RecordToTextApp.swift#L94-L160
[S03]: https://github.com/cpn565-stack/record-to-text/blob/cc51ca8c53bfe756958e3938581600cc2459730f/Package.swift
[S04]: https://github.com/cpn565-stack/record-to-text/blob/cc51ca8c53bfe756958e3938581600cc2459730f/Sources/RecordToTextApp/MainWindow/DropZoneView.swift
[S05]: https://github.com/cpn565-stack/record-to-text/blob/cc51ca8c53bfe756958e3938581600cc2459730f/Sources/RecordToTextApp/AppViewModel.swift#L1879-L1898
[S06]: https://github.com/cpn565-stack/record-to-text/blob/cc51ca8c53bfe756958e3938581600cc2459730f/Sources/RecordToTextCore/JobSnapshotEngineSettings.swift#L3-L40
[S07]: https://github.com/cpn565-stack/record-to-text/blob/cc51ca8c53bfe756958e3938581600cc2459730f/Sources/RecordToTextApp/MainWindow/JobModelDisplayHelper.swift
[S08]: https://github.com/cpn565-stack/record-to-text/blob/cc51ca8c53bfe756958e3938581600cc2459730f/Sources/RecordToTextApp/MainWindow/JobListView.swift
[S09]: https://github.com/cpn565-stack/record-to-text/blob/cc51ca8c53bfe756958e3938581600cc2459730f/Sources/RecordToTextApp/MainWindow/QuickLookPreview.swift
[S10]: https://github.com/cpn565-stack/record-to-text/blob/cc51ca8c53bfe756958e3938581600cc2459730f/Sources/RecordToTextApp/MainWindow/ActiveJobProgressView.swift
[S11]: https://github.com/cpn565-stack/record-to-text/blob/cc51ca8c53bfe756958e3938581600cc2459730f/Sources/RecordToTextApp/MainWindow/MainView.swift#L190-L226
[S12]: https://github.com/cpn565-stack/record-to-text/blob/cc51ca8c53bfe756958e3938581600cc2459730f/SECURITY.md
[S13]: https://github.com/cpn565-stack/record-to-text/blob/cc51ca8c53bfe756958e3938581600cc2459730f/Sources/RecordToTextApp/Sheets/SettingsView.swift
[S14]: https://github.com/cpn565-stack/record-to-text/blob/cc51ca8c53bfe756958e3938581600cc2459730f/Sources/RecordToTextApp/AppViewModel.swift#L846-L1018
[S15]: https://github.com/cpn565-stack/record-to-text/blob/cc51ca8c53bfe756958e3938581600cc2459730f/Sources/RecordToTextCore/GCloudAuthService.swift
[S16]: https://github.com/cpn565-stack/record-to-text/blob/cc51ca8c53bfe756958e3938581600cc2459730f/Sources/RecordToTextApp/DesignSystem/AppComponents.swift#L170-L211
[S17]: https://github.com/cpn565-stack/record-to-text/tree/cc51ca8c53bfe756958e3938581600cc2459730f/Tests/RecordToTextCoreTests
[S18]: https://github.com/cpn565-stack/record-to-text/blob/cc51ca8c53bfe756958e3938581600cc2459730f/Sources/RecordToTextApp/MainWindow/RecentJobRow.swift#L81-L106
[S19]: https://github.com/cpn565-stack/record-to-text/blob/cc51ca8c53bfe756958e3938581600cc2459730f/Sources/RecordToTextApp/AppViewModel.swift#L1204-L1268
[W01]: https://developer.apple.com/design/human-interface-guidelines/materials
[W02]: https://developer.apple.com/documentation/swiftui/view/glasseffect(_:in:)
[W03]: https://developer.apple.com/design/human-interface-guidelines/accessibility
[W04]: https://docs.cloud.google.com/docs/authentication/troubleshoot-adc

| 規格 | 主要依據 |
| --- | --- |
| UXR-01–03 | [S01] [S02] [S04] [S05] |
| UXR-04–05 | [S06] [S07] |
| UXR-06–07 | [S08] [S09] |
| UXR-08–09 | 現有 DesignSystem、[W01] [W02] [W03] |
| UXR-10–11 | [S10] [S11] |
| UXR-12–14 | [S12] [S13] [S14] [S15] [W04] |
| UXR-15–18 | [S02] [S16] [S17]；本次工程提案 |
