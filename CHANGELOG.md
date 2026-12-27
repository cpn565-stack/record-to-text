# Changelog

所有值得注意的變更會記錄在此。版本採 Semantic Versioning。

## [0.2.2] 2026-12-27 重構分支開發版（40）

- 在重構分支整合第 38、39 版修正，保留獨立的雲端協調器、本機管線、Astra 話輪索引與佇列控制器。復原檢查點會保存已核對的話輪檔案。

## [0.2.2] 2026-12-27 本機開發測試版（39）

- 本機辨識子程序關閉管線時，App 可繼續執行。取消會解除等候，異常或過長的 JSONL 回應會回收子程序，最多重啟一次。
- 雲端轉錄前在本機核對全段靜音，確認後直接標示「無語音」。Gemini 連續空稿只再試一次。每段完成後在復原區原子更新文字檢查點。
- GCS 和 Files API 待刪清單會在啟動時補刪，可在設定查看、重試或只清除本機紀錄。背景清理失敗會記入已結束的工作。
- 改善時間標題偏移、漏稿與安全攔截同時出現、搬移原音資料夾和不完整音訊檔頭的處理。單段漏稿保留整段重送功能。
- OpenAI 採檔案上傳和分塊串流。依回傳用量結算 Astra 額度，明確拒絕會退回預扣額度，結果不明時保留預扣。
- Hydrogen 新設定預設「高」，保留使用者已選的強度。選用 Flash 備援時支援 Gemini 4，除錯資訊會遮蔽 Vertex 專案 ID。

## [0.2.2] 2026-12-25 本機開發測試版（38）

- Google 雲端轉錄提早停筆時，保留原本的時間標題，並在稿中標出「約 mm:ss 之後可能漏稿」。工作列為「完成（含缺口）」，可只重送該段；只有一段的錄音則整份重送。
- 修正 `.aac` 與缺少檔頭的變動位元率 MP3 被低估長度，後段沒有送出卻顯示完成的問題。這兩類檔案改以實際封包時間計算長度。用舊長度建立的檢查點不再續跑，需另建工作。
- 轉錄途中移動或改名原始錄音，仍會輸出逐字稿，並在工作紀錄提示。錄音內容被改過時照舊停止。
- Vertex 的 Bucket 暫存錄音在上傳前先登記，確認刪除後才移除。刪除失敗會寫入工作紀錄，下次啟動補刪，也可在設定重試。設定頁改為說明填入 Bucket 後每段音訊都會經過它。

## [0.2.2] 2026-12-15 本機開發測試版（37）

- 閱讀版另存失敗時保留檔名、位置與講者標記，可更換資料夾或採用建議檔名。修正寫入權限誤報同名、合法長檔名無法儲存，以及目的資料夾消失時意外重建的問題。
- 另存前與發布副本前都會核對原稿。校訂、覆聽或另存視窗還開著時，先處理目前操作再離開閱讀器。
- 閱讀器加入正文輔助使用動作及鍵盤切版。窄版保留待確認跳轉，講者與另存操作收進「更多」。[閱讀快捷鍵與回退](docs/astra-quality-acceptance-2026-12-15.md)。

## [0.2.2] 2026-12-15 本機開發測試版（36）

- 可驗證的 Astra 稿可切換閱讀版和核對版，定位待確認原句、回聽，另存獨立 TXT。核對講者時可逐段指定姓名，保留原稿與本地代號。
- 新增可選的會議版 v2、Low／Medium／High 推理和 5／10／15 分鐘上限。原版 v1、Low、5 分鐘仍是預設。送出前可調整單筆詞彙、檢查詞界、選用已核准詞條延續及講者候選。
- 試轉與整批分開計價。試轉使用該筆的固定詞彙和已選人名，不讀其他片段。顯示服務回報的用量及缺值，輸出量已含推理。
- 手動續跑可保留驗證通過的長段，只縮短未完成部分。舊版備份和第 36 版的升級備份各自保留。
- [試用、驗收與回退說明](docs/astra-quality-acceptance-2026-12-15.md)列出實驗範圍。新規則、推理強度與段長對真實辨識的影響待評測。

## [0.2.2] 2026-12-14 本機開發測試版（35）

- Astra 深度轉錄可在批次確認時先選 30 秒試轉。只從單一待轉範圍取樣，列出詞彙、背景、估價和限額檢查金額。每次確認最多送一次，試轉後仍須另行確認整批。
- 試轉僅在畫面上顯示已驗證的結果，可複製不含音訊、稿件及檔名的診斷。首段失敗後重試，確認畫面會提醒從頭轉錄的費用風險。
- 修正雲端轉錄在輸出驗證前提早顯示完成的問題。

## [0.2.2] 2026-12-14 本機開發測試版（34）

- Astra 深度轉錄每段上限調為 5 分鐘，確認畫面同步更新請求數及估價。舊版檢查點經驗證後沿用已完成的長段，只有未完成範圍會重新切分。
- Astra 整場轉錄及選段覆聽改用串流。收到完整結果並通過格式檢查才採用。未收到結束事件時不會把半份文字當成完成稿，也不會自行重送。
- OpenAI 連線中斷時保留錯誤碼、處理階段與結果未知狀態。工作列移除錯誤的 Google 及等待逾限提示，舊紀錄缺少原因時明確標示。

## [0.2.2] 2026-12-12 本機開發測試版（33）

- 修正同名等長換檔混稿、無正文發布、清理範圍改變、寫盤失敗提前刪除及驗證失敗草稿自動儲存五項問題。
- 統一工作區的動作優先序、分段進度、缺口與時間警告。新增當前稿件搜尋、原音回聽、校訂副本與獨立建議。編輯長稿時維持分頁與選文，校訂及另存期間停止休眠倒數。
- 新增自備 OpenAI 金鑰、授權清單、估價、GPT-Transcribe 一般稿、Astra 選段覆聽及預設關閉的深度轉錄。覆聽保護時間與講者標籤。保留既有服務選擇。
- 新版復原檔核對來源與正文。舊版缺乏證據的部分稿可取回。首次遷移有備份，回退前請依[交付說明](docs/development-0.2.2-33.md)配對資料。
- [離線驗收](docs/acceptance-0.2.2-33.md)使用合成資料與模擬服務，38 項通過，6 項待完整驗證。App 採 ad hoc 簽署，DMG 未簽署。模型實測、真實錄音、Developer ID 簽署、公證與發布待另行安排。

## [Unreleased]

### Added

- 0.2.1 build 25：主視窗工具列模型膠囊右側新增「思考強度」膠囊選單（可於開始前直接檢視與切換本次雲端任務思考強度，並同步顯示於等待佇列與底部動作列）；`gemini-4-carbon` 預設思考強度調整為中（`medium`），`gemini-4-neon` 維持預設高（`high`），並於極高（`xhigh`）選項與設定頁補上長錄音易爆上限／超時警語；修正設定頁「轉錄引擎」上方三張引擎選擇卡片垂直過度撐高並壓縮下方表單高度的版面問題。
- 0.2.1 build 24：新增 Vertex AI 遇到 HTTP 429 限流時的雙層快速備援跳轉與手動續跑解鎖。Vertex AI 單段遭遇 429 時僅重試 1 次即自動切換至 Google AI Studio（同模型）無縫接力，若未設定 API Key 或 AI Studio 發生帳單／配額異常（如 402／429）則自動改由 Vertex AI 備援模型（`gemini-4-carbon`）保底完成剩餘段落；同時支援在切換工具列雲端模型／後端後直接點擊「續跑／重送」，沿用已完成檢查點並套用新設定繼續執行。
- 0.2.1 build 22：AI Studio API 與 Vertex AI 新增並設為預設的 **Gemini 4 Neon**（`gemini-4-neon`），首次預設思考強度為高（`high`），可調低／中／高／極高，採用 65,536-token 上限與延長等待預算（Vertex 支援 `global`、`us`、`eu`）；同步移除舊版 Gemini 3.x 預設（3.8 Flash、3.7 Flash、3.6 Flash、3.1 Pro）與設定頁中已失效的 3.8／3.7→3.6 自動切換選項，既有設定（schema v1）自動遷移至 Neon，保留歷史紀錄顯示名稱與自訂模型 ID 輸入。
- 0.2.1 build 21：工作卡片與最近工作新增預設收合的「展開日誌／展開診斷」面板，展開後可直接捲動與選取檢視完整執行日誌與分段診斷（`budget created`／`budget root=` 不再佔用收合態兩句摘要）；`GeminiTransportHelper` 發生 `incompleteStream`、`NSURLErrorDomain:-1005`、POSIX 40 或上傳／輪詢 429／5xx 重試時，會依白名單格式即時寫入執行日誌（見 `docs/archive/log-visibility-retry-observability-spec-2026-11-17.md`）。
- 0.2.1 build 20：AI Studio API 與 Vertex AI 新增 Gemini 4 Hydrogen，首次預設極高（xhigh），可調低／中／高／極高。每個模型分別記住思考強度並跨後端共用；Carbon 保留低／中／高，舊設定及續跑工作保留原強度。Hydrogen 使用 65,536-token 上限與延長等待預算；思考內容不輸出至逐字稿。
- 0.2.1 build 6：完成工作保存精簡分段診斷（實際音訊範圍、前處理／雲端請求／退避耗時、固定分類的重試原因、時間標記處理結果）。最近工作重開後可複製診斷；不保存 Prompt、逐字稿、原始錯誤或雲端 URL。
- 新增完整 `TranscriptionEngine` 雲端自適應切段整合測試：父段 `MAX_TOKENS` 後切成子段重試，只有所有子段 `STOP` 才交付正式稿；子段失敗或達最大切段深度時維持 fail-closed 並保留 recovery。

### Changed

- 0.2.1 build 32：原生單欄轉錄工作區依工作狀態集中主要操作；一般等待、執行中與續跑工作的設定摘要分開。完成與封存紀錄共用輕量列及日期分組，詳細模型／詞庫／路徑收進工作資訊；保留原生 Quick Look、外部開檔及較早可用成果入口。
- 0.2.1 build 32：進度改為真實階段與「已處理 N／M 段」，移除依耗時推算的總完成率；減少持續裝飾與整列轉場，補強降低透明度、提高對比及原生操作範圍。
- 0.2.1 build 32：設定依一般、轉錄服務、輸出與詞庫、進階分組。連線驗證綁定完整設定與不透明憑證版本，設定變更或視窗關閉後不接受晚到結果；保存狀態與服務驗證分開顯示，保留失敗金鑰草稿的自動保存保護。
- 0.2.1 build 32：兩種清理確認共用各自實際刪除集合，列出暫停紀錄影響與復原資料範圍；Vertex CLI 修復指引統一為 `gcloud auth login`。新增工作區／進度／歷史／連線純邏輯測試與原生合成畫面輸出。

- 0.2.1 build 30：主視窗與設定頁絲滑微動效升級（見 `docs/archive/ui-motion-spec-2026-12-11.md`，涵蓋 UIM-01～UIM-10）：新增集中式 `AppMotion` 物理彈簧曲線、`appBlurScale` 模糊縮放轉場、`TactileSurfaceButtonStyle` 按壓回饋、`appErrorShake` 雙週期水平衰減抖動與三個 Reduce Motion 無障礙閘道；`ComposerView`／`DropZoneView` 支援 `hero`、`standard`、`compact` 三段高度平滑插值、單向拖入彈跳與全視窗拖放覆層淡變；`QueueActionBar` 加入底部滑入退場、`BarMode` 低頻狀態交叉變形與等待筆數 `.numericText()` 滾動；`JobListView` 前段佇列與最近五筆完成列改採 `matchedGeometryEffect` 跨區滑移並以 `ListStructureSignature` 隔離高頻進度更新；`ActiveJobProgressView` 補上進度條連續線性滑行、四步里程碑單向推進與倒數／耗時數字滾動；統一工作列日誌、歷史診斷與「較早紀錄」抗擠壓折疊面板（預留卡片陰影裁切邊距），將雙路徑背景磁碟檢查寫回納入停用動畫之 `Transaction` 以確保初次掛載零閃爍，並新增 `AnimatedCopyButton` 自動復位複製膠囊、設定晶片過渡與設定頁三引擎卡共用 `Namespace` 水平滑動選取框及連線驗證失敗抖動。
- 0.2.1 build 28：主視窗減噪後續修正（見 `docs/archive/ui-polish-followup-spec-2026-12-08.md`，涵蓋 UIF-01～UIF-08）：抽出中性灰 `RowOverflowMenu` 修正各列 `⋯` 誤染強調色（保留「整理」選單強調色）；`StatusBadge` 鎖定單行不擠壓換行並為輸出摘要 extras 補上完整 Tooltip；最新完成列若文字檔已移除則自動改為強調次一筆可用完成列；精簡「檔案已移除」列右側選單改為垂直置中，並移除缺口提示框內重複的警示圖示；「整理」計數僅統計已結束區未成功項目、無未成功紀錄時顯示可清暫存數，並於選單與確認對話框標明清除範圍含上方暫停雲端工作；終態列右鍵與 `⋯` 選單共用重試動作邏輯並補齊本機檢查點續跑與雲端重送一致性；完成列次要動作改採即時 VoiceOver 與 `@FocusState` 鍵盤焦點顯示；補齊執行中狀態實繪快照 seam 與單元測試。
- 0.2.1 build 27：主視窗視覺減噪與層次整理（見 `docs/archive/ui-polish-spec-2026-12-08.md`，涵蓋 UI-01～UI-12）：拖放進件區改為三段模式（空狀態 `hero`／僅有歷史紀錄 `standard` 單列橫向／排隊或執行中 `compact`）並移除框中框；新增淺色模式畫布底色（`AppColors.canvas`）與共用 `AppCardSurface` 卡片表面、統一 `AppCard`／`AppRadius`／`adaptiveGlassSurface` 設計 token；「文字檔／檔案已移除」紀錄改為灰色精簡列、僅原始錄音移除時維持綠勾並改標輸出行徽章；`InlineCallout` 移除常態邊框並將復原資料操作與除錯複製收納至 `⋯`／右鍵選單；完成列拆分為單行狀態與輸出行（顯示 Token 與詞庫摘要），非主要完成列的預覽與打開按鈕改為滑鼠移入（或 VoiceOver／全鍵盤操作開啟）時顯示且保留佔位；「已結束」標題列整合為單一「整理」選單；降低設定膠囊空值與啟用態色彩強度並移除多餘 `+` 號；修正工具列模型與思考強度膠囊圖示，移除重複自訂箭頭（思考強度膠囊開頭改為依強度變化的儀表指針圖示，極高時改為警示圖示）。

### Fixed

- 0.2.1 build 31：修正主視窗底部動作列（`MainView` 與 `QueueActionBar`）未觀察巢狀 `QueueCompletionSleepCoordinator`，導致點擊左下角「完成後讓電腦休眠」勾選框時畫面未即時重繪勾選狀態，以及全部完成後休眠倒數／結果橫幅與「取消休眠」底部列收合無法即時刷新的問題。
- 0.2.1 build 29：完成續跑復原繼承、子程序 TTY 防凍、多代續跑快照還原、Vertex 摘要備援、設定頁憑證防護與計費／隱私遮罩 6 項核心修補（見 `docs/optimization-spec-2026-12-08-build28.md`，項目 01–06）：
  - **續跑復原目錄繼承與多代設定還原（項目 01、03）**：受管 `Temp-Recovery/<UUID>` 驗證與「自身有效 manifest 優先、繼承父目錄次之」解析下沉至 `ApplicationPaths`，修補啟動重啟、冷卻取消、前置失敗與既有斷鏈紀錄的父檢查點自癒，並修正 `cancellationRecoveryFailure` 對父目錄 `metadata.jobID` 的驗證相容；多代雲端續跑點祖先列「用原工作設定重試」時透過 `withCloudContinuationSnapshot` 精確還原被點擊列引擎／模型／思考設定並自動重算配額冷卻鎖定，同時沿用末代子工作最新完成分段。
  - **子程序 `stdin` 防凍與 Vertex 摘要備援（項目 02、04）**：`ProcessRunner.run` 預設綁定 `FileHandle.nullDevice`，並為所有音訊轉檔、切片、靜音偵測與 `PipelineSelfTest` 之 `ffmpeg` 呼叫補上 `-nostdin`（保留 `LocalDecoderIdentity.capture` 原 `-version` 參數與簽章 100% 相容）；補齊 Vertex 全文摘要於 sticky `Google AI Studio` 失敗時降級至 Tier-2 `backupVertex`，並移除摘要重試 `priorRetryCount + retryCount` 雙倍累加。
  - **設定頁憑證防護、跨模型截斷計費與隱私遮罩（項目 05、06）**：追蹤已測試失敗 API Key 草稿，避免關閉視窗或執行環境檢查時自動覆寫原本可用金鑰，統一自動儲存提示文案並將 `setGoogleAIStudioAPIKey` 改為 `@MainActor` 串列排隊不丟棄；新增 `CloudDiscardedModelUsage` 與 manifest `pendingDiscardedByRoot` 持久化，修正 `MAX_TOKENS` 捨棄段跨模型降級與跨暫停續跑計費及 `RecentJobSummary` 費用徽章讀取；除錯與復原剪貼簿補齊 GCS Bucket／`gs://` URI、切半衍生檔名、2 字中文私密裸檔名與跨帳號 `/Users/<name>`／`systemTempRoot` 遮罩。
- 0.2.1 build 26：完成 15 項端對端可靠性、資安隱私與打包品質強化（見 `docs/optimization-spec-2026-12-08.md`）：
  - **雲端 Gemini Failover、路由與認證**：過濾 Google AI Studio `MAX_TOKENS`／逾時／斷網／內容安全攔截錯誤不再誤降級至備援模型，跨模型備援依目標模型預設或已記住偏好套用 `thinkingLevel`；完整保留跨後端 `requestedModelID`、`effectiveBackendType`、累計重試次數與 `MAX_TOKENS` 捨棄嘗試之已計費 Token（主視窗顯示 `Vertex AI → AI Studio` 標示）；補齊 Vertex AI 區域前置預檢、備援自動回退 `global`、摘要跟隨有效路由、`GCloudAuthService` Single-Flight 併發去重與 GCS 上傳 HTTP 401 自動刷新；解鎖第 1 段截斷草稿重試、強化自適應切段中點視窗與最短靜音門檻，並區分「用原工作設定重試」與「改用目前雲端設定續跑」及跨專案冷卻解鎖。
  - **本機 Qwen v2 斷點、詞庫防回吐與資源管理**：v2 檢查點全面納入取消保護與跨 Job `isResumeCompatible` 續跑；已驗證靜音片段回吐 Prompt 不再誤殺整份逐字稿；Swift 與 Python 對齊講者冒號與 `2–3` 詞短詞庫保護規則；取消本機工作立即回收長駐 Helper 程序並在 `--server` 每段完成後釋放 MLX 暫存快取；模型下載與佇列切半補齊受管理 Runtime `resolveComponent` 信任鏈驗證。
  - **佇列／休眠、隱私去識別化、持久化與設定頁**：修正調降 `recentJobLimit` 保留最新完成紀錄；佇列因雲端復原暫停時提供明確引導並防止一鍵清除後誤自動啟動；保護續跑使用中之復原目錄禁刪、本機續跑防重入與二代檢查點繼承、雲端續跑完成單次 flush 後自動清理祖先暫存，以及音檔切半保留休眠設定與最新快照；「複製除錯資訊」與「複製復原資訊」全面遮罩本機私密路徑與檔名；`settings.json`／`glossaries.json` 損毀改以 `.corrupt-*` 隔離並收斂正常啟動多餘寫盤；設定頁「測試連線」關閉視窗立即重置載入狀態、API Key 支援草稿保護與串列非同步 Keychain I/O。
  - **Universal 打包與授權合規閘門**：`fetch-bundled-ffmpeg.sh` 與 `build-app.sh` 支援 `arm64`／`x86_64`／`universal` 雙層 ZIP＋二進位 SHA-256 校驗、壞檔自動重抓與外部 LGPL 覆寫；`verify-release.sh` 相容 Xcode Universal CFBundle 資源層級；`sign-app.sh` 新增 `gpl-dev-only` Developer ID 發佈阻擋。
- 0.2.1 build 23：修正雲端 Gemini 繁體逐字稿經 `OpenCC s2tw.json` 後處理時，將原本正確的繁體字詞反向改壞為偽繁體錯字（如 `機械系→機械繫`、`風采→風採`、`划龍舟→劃龍舟`、`不是只有→不是隻有`、`一出問題→一齣問題`）的問題。雲端模式改採繁體感知校正（純繁體子句僅做 `t2tw.json` 台灣字形標準化，混入簡體之子句才經 `t2s→s2tw` 轉換，全程保留大陸／地區原始詞彙），並在本機與雲端同步修補 OpenCC `是只→是隻`、`一出→一齣` 等貪婪斷詞誤轉；同步強化 `GeminiTranscriptPrompt` 繁體易混字規範、英文口語回應（如 `OK`、`Yeah` 勿音譯為「呀」）與全形刪節號（`……`）一致性。

- 雲端轉錄提示提供片段起訖及五分鐘區間；校正超過片段終點的時間標記。若缺少區間或時間錯序，保留對話、改標實際片段範圍並提示段內時間待核對，不額外呼叫模型或猜測時間位置。時間提示獨立於音訊缺口，支援新舊檢查點續跑。
- 定案收尾（0.2.1 build 5）：保留原始講者標籤，停止從正文、同姓或泛稱猜測跨段姓名；舊 checkpoint 的推測別名不再覆寫稿件。
- 所有後端在啟動資料載入期間保持排隊，避免 Qwen／Vertex 因保存條件尚未就緒而誤失敗；等待時可取消開始。
- 將稿件完整性及缺口原因保存到工作與歷史紀錄；重開後保留缺口警示及可續跑工作。舊紀錄維持顯示「完成」，內部完整性仍為 unknown，不遷移為已驗證完整。
- 減少動態工作卡與復原清單的文字選取覆層；復原資訊改提供右鍵複製。畫面日誌只讀取最近兩則有效訊息、限制顯示長度，完整複製日誌不裁切。
- Vertex AI 回報 `STOP` 卻無逐字稿時，沿用同一模型與已準備音訊做有限次重試（含首次最多 4 次），共用原片段逾時預算；安全封鎖及不完整輸出不因此重試。
- 切換引擎時同步更新尚未開始的一般排隊工作；執行中與檢查點續跑保留原設定。工作卡直接顯示後端與模型，避免選單與實際執行混淆。
- 修正 adaptive segmentation XCTest 的 optional 編譯錯誤，恢復完整 Xcode CI；`9c21834` 對應的 GitHub Actions 已執行 178 項 XCTest，0 failures。

### Planned

- 自動檢查更新（PD-015）：預設約每 7 天檢查 GitHub Releases；有新版再提示；可手動檢查；細節見 `docs/NEXT_STEPS.md`。

## [0.2.1] - 2026-09-09

### Added

- 雲端片段共用總時間預算，涵蓋上傳、輪詢、generation、重試、fallback 與自適應切段。
- 工作紀錄背景保存、revision 合併、journal 復原，以及正式稿發布前後的崩潰復原紀錄。
- 靜音分析快取與切段前置檢查，減少同一工作的重複分析。

### Fixed

- 到期、取消與晚到雲端回應不再被當成一般失敗或繼續重試。
- 完成稿在工作紀錄尚未落盤時不再因清理暫存而失去復原依據。
- 本機 Qwen 的長駐與單次 helper 啟動時停用 Python bytecode 寫入，避免執行後在 App 內新增 `__pycache__` 而破壞簽章。

## [0.2.0] - 2026-08-29

### Added

- 主畫面把轉錄設定收成摺疊列；進行中工作只留左邊藍線，不再整張洗色。
- 雲端目前段用前段耗時中位數往前填進度，最多到該格 90%；已完成段才實心填滿。
- 執行日誌改為白話狀態加「複製除錯資訊」，完整 HTTP／token 紀錄不再直接攤在卡片上。
- 佇列有工作時縮小拖放區；「開始轉文字」移到進件區下方。
- 啟動後的模型快取與復原掃描改在背景盤點，復原畫面顯示掃描狀態與完成時間。
- 單一版本來源、版本 contract 檢查、repo hygiene gate 與未簽署測試 DMG／SHA-256 交付流程。
- Gemini 雲端傳輸強固化（雙層架構）：
  - 傳輸層改造：全面以工作暫存檔串流上傳 (`upload(for:fromFile:)`) 替代 in-memory `httpBody`，遞迴檢測並攔截 POSIX 40 (`EMSGSIZE`) 與 `_kCFStreamErrorCodeKey: 40`，自動以 Ephemeral TCP Session 重試 1 次。
  - 音訊上傳分離：Google AI Studio 預設啟用官方 Files API 串流傳輸音訊，Vertex AI 支援 GCS Bucket 參照（`gs://...`），大幅降低推論 API 的 Payload 體積與斷線風險。
- Google AI Studio 模式把 FFmpeg 9.0 / FFprobe（arm64 static，含 libmp3lame）打進 App `Contents/Helpers`，預設不再依賴 Homebrew 或 Developer Mode。
- Runtime 設定可選 Apple Silicon 模型：`Qwen3-ASR 1.7B 8-bit`、`1.7B BF16`、`0.6B 8-bit`（含鎖定 revision）。
- 模型選擇旁提供「下載模型／匯入本機模型」：優先從 `~/.cache/huggingface` 匯入，否則下載到 App Models 目錄。
- 預設輸出檔名後綴改為 `_逐字稿`（例如 `原檔名_逐字稿.txt`）。
- 啟動時掃描 system temp 與 Temp-Recovery，分類可復原／孤立／損壞；可確認後刪除或批次清孤立／損壞；可復原可重新加入來源音檔。
- ProcessRunner：修復 launch 前取消 race；取消時終止 process group（helper 子程序）。
- 建立 `record-to-text` SwiftPM 專案與原生 SwiftUI App。
- Apple Silicon MLX-Audio JSONL helper 與 Intel Experimental helper。
- 專有名詞、Prompt、詞庫、設定、佇列、輸出命名與原子寫入。
- ffprobe、ffmpeg、OpenCC 與 ASR coordinator。
- Core XCTest、executable self-test、mock helper 與管線整合測試。
- Runtime／模型完整性資料模型與 Release scripts。
- Helper liveness warning、慢速取消整合測試與失敗復原資料刪除 UI。
- Coordinator-level 30 分鐘預切、segment manifest、逐段獨立 ASR 與全段完整性 gate。
- 31／65／120 分鐘 planner fixture，以及中段／尾段失敗、空白、token limit、未 completed 的 fail-closed 管線測試。
- Durable Job retention policy 與 limit 0、長佇列、terminal history、日誌裁切及 JSON round-trip 測試。
- 外部程序 timeout／inactivity watchdog：ffprobe、ffmpeg、OpenCC 與 ASR helper 卡住時會自動停止並保留可診斷錯誤。
- 轉錄前檢查暫存 volume 與輸出 volume 的可用空間，包含安全餘裕。
- 輸出契約 final validation：拒收 BOM、NUL 控制字元與 Prompt echo，並在逐段、合併及繁體轉換後驗證。
- 最近工作標示來源或輸出檔案已移動／刪除；相同 runtime 的佇列工作重用 engine 與長駐 helper。
- 錄音加入佇列後，可在「開始轉文字」旁將單一錄音切成前後兩個時間範圍工作：前半先處理，後半排隊；兩段各自輸出有順序的 TXT。
- 可從前端選取多份 TXT，依分段編號排序後合併成新檔；拒絕空白／不合法輸出且不覆寫既有檔案。
- 視窗標題維持純 `record-to-text`；行銷版本與 build 改由設定頁及「複製除錯資訊」提供。

### Fixed

- 長駐 ASR helper 的 stdin 改送 compact 單行 JSON（JSONL），避免 pretty-printed JSON 造成 helper `JSONDecodeError` 與早期 `asr_failed`。
- MLX helper 輸出尾端若回吐 system prompt 開頭，以 `remove_prompt_echo()` 清除，避免污染正式逐字稿。
- 修正 MLX／Intel helper 在輸出開頭回吐完整詞庫清單或 Prompt 的問題；最終輸出契約也會拒收前置／尾端 Prompt echo。
- 修正中文詞庫以空格輸入時被當成單一詞，導致模型回吐整句詞庫仍被誤判為成功逐字稿；現在會拆分中文詞並在舊 Snapshot 上再次擋下相同污染。
- 模型只回吐詞庫而沒有實際轉錄內容時，helper 現在會回報明確的 `prompt_echo_only` 失敗，不再先寫出空白或誤導性的完成結果。
- MLX helper 任一內部 chunk 只回吐 Prompt 時改為整段 fail-closed；一般 chunk 例外也會保存已完成內容的 partial 草稿，不再讓部分結果被誤判為完整成功或直接遺失。

### Changed

- 雲端轉錄等待時改用會移動的橫向 progress bar，同時顯示目前分段與已完成段數；移除內部進度推理語句。
- CI 改為只打包一次 App，並上傳可追溯 commit 的測試 artifact；App 體積上限改為自動門檻。
- SwiftPM 資源從整個 `Resources` 目錄改為明確的 Python helper 清單，不再將本機 `__pycache__` 打包。
- 長音檔 coordinator 預切由 30 分鐘改為 **20 分鐘**；ASR 預設 `maximumTokens` 由 8192 提高到 **16384**（helper 上限）；helper 內部 generate 窗口由 1200 秒改為 **120 秒**，避免單段 20 分鐘密語仍撞 token 上限。
- MLX helper 的一般錯誤仍維持 fail-closed；不可再切的 token-limit leaf 則改以明確缺口標記處理，不保留可能截斷的文字。
- MLX helper 的最小約 30 秒片段若仍達 token 上限，會插入明確缺口標記、跳過該片段並繼續後續音訊；App 日誌會提示輸出含缺口。
- 轉錄失敗時仍保留已完成段落／chunk 的 `partial-transcript.txt` 救援草稿；正式逐字稿完整性 gate 不變，App 失敗卡片可直接打開未完成稿。
- 同一 job 內優先重用長駐 Python／MLX helper 與 model cache，減少每個 coordinator 分段整模重載。
- 最低系統由原始規格的 macOS 13 修正為 macOS 14。
- 正式產品名稱改為 `record-to-text`。
- Intel 支援由既定功能修正為 Blocked / Experimental，需實機 Spike。
- `settings.json` 成為產品設定唯一 source of truth。
- 使用 exclusive atomic rename 避免競態覆寫；拒收空白或非 UTF-8 逐字稿。
- Helper 改用最小環境變數白名單，不繼承終端機或 CI 的無關憑證。
- `recentJobLimit` 只裁切最近摘要與 terminal history，不再刪除 queued／active／interrupted ledger 工作。

### Removed

- 已完成使命的 Gemini 3.7 一次性 apply／fix patcher 與對應 workflow。

### Known limitations

- 已在本機 Apple Silicon + 真實 Qwen3-ASR（MLX）路徑驗證長音訊流程；仍非正式公證／可分發 Stable 版。
- 極密語或異常音訊可能使最短約 30 秒葉節仍達 token 上限：會以明確缺口標記處理，不保證該區間文字完整。
- 模型 cache reuse 已加入；實際耗時、記憶體與 Fetching 11 files 改善仍需在真實 Metal 長音檔上做前後測量。
- 正式 Runtime、Universal 2、Developer ID、公證與 DMG 尚需外部條件。
- 尚無 App 自動檢查更新。
