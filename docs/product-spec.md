# record-to-text v1.0 需求追蹤

> 本版請看 [0.2.2（33）交付說明](development-0.2.2-33.md)、[需求與驗收條件](transcription-reliability-ui-openai-astra-spec-2026-12-12.md) 及 [離線證據](acceptance-0.2.2-33.md)。[0.2.1 build 6](archive/product-system-spec-2026-09-11.md) 保留供歷史比對。

本文件是 2026-07-30《Qwen 會議轉錄器 App 產品需求與技術規格書 v1.0》的實作追蹤摘要，不取代原始規格。已確認的規格修正以 [product-decisions.md](product-decisions.md) 為準。

## 產品定位

將錄音轉為可核對、可另存的繁體逐字稿。Google AI Studio、Vertex AI、本機 Qwen 既有選擇沿用。OpenAI 一般稿僅提供可驗證的分段時間，Astra 整場深度轉錄預設關閉，模型推定的話輪時間及分段內講者需人工核對。有可讀的 TXT 即可在本機搜尋、選文和另存，回聽另需原音。Astra 選段覆聽須獨立確認，不能自動變更原稿。

## P0 使用者旅程

1. 開啟 App，保留上次詞庫與本次補充。
2. 準備共用詞彙、專案詞庫與本次詞彙。
3. 拖入或選擇 M4A、MP3、WAV、AAC、FLAC。
4. 加入時保存服務、模型、語言、詞庫、背景與輸出設定。切換接收方或 OpenAI 模式時，核對受影響的等待工作，選擇「僅供新錄音」、一併套用或取消。執行中和續跑工作保留原設定。
5. 手動開始，若為 OpenAI 整場轉錄，先確認本批資料及估價。依各工作的設定處理音訊、分段及轉錄，驗證正文後以原子操作寫入 TXT。
6. 成功後清除暫存。雲端中斷若有已完成片段，可取回部分稿，手動續跑需核對來源與檢查點。重新加入原音會從頭轉錄。保留原始音檔。

## P0 追蹤

| 範圍 | 實作狀態 | 證據／限制 |
| --- | --- | --- |
| 五種格式與特殊路徑 | Implemented | ffprobe／ffmpeg service；mock E2E 已通過 M4A 特殊路徑，其餘格式待 fixture matrix |
| 詞彙解析與 Snapshot | Implemented | Core tests / self-test |
| Prompt 確實傳入 | Implemented, real inference pending | MLX helper 對 `system_prompt` 反射；mock capability；真實 Metal 實測待辦 |
| 工作區與閱讀器 | 已實作 | 分段進度、缺口和時間警告分流。搜尋只查當前稿件，另存前核對內容版本。無原音證據的舊稿可手選音檔 |
| OpenAI | 已實作，服務端待驗 | 一般稿、Astra 選段覆聽、實驗深度稿。每批確認範圍，服務憑證分開，取消及重開不沿用授權 |
| 續跑、清理和遷移 | 已實作 | 來源及分段正文核對，先提交日誌再刪除已核准目錄。舊資料可取回，未知版本停止寫入 |
| Google AI Studio／Vertex AI | Implemented, live matrix pending | 雲端壓縮分段、後端 snapshot 與 fail-closed 輸出契約；各 finish reason／區域／長檔 live matrix 仍需實測 |
| 多檔單工佇列 | Implemented, build verified | SwiftPM debug／release build 通過；互動仍待完整 App 驗收 |
| 取消、liveness 與錯誤 | Implemented | SIGINT → SIGTERM → SIGKILL；30 秒無活動警告；雲端取消若已有完成片段，可取回最小文字資料，但不會自動續跑；mock failure／slow cancellation 通過 |
| OpenCC 台灣繁體 | Implemented | 字形校正使用本機 OpenCC，覆聽只做選段比對 |
| UTF-8 / LF / 無 BOM | Implemented | self-test 通過 |
| 原子輸出與不覆蓋 | Implemented | `renamex_np(RENAME_EXCL)`；self-test / XCTest |
| 設定／詞庫／最近工作 | Implemented | JSON repository 與 App wiring；durable ledger 不受 recentJobLimit 裁切，含 limit 0／長佇列 round-trip 測試；互動仍待驗收 |
| Runtime／模型下載管理 | Partial | schema 與安全決策已完成；正式 artifact、下載 UI、簽章未完成 |
| Apple Silicon 真實工作 | Pending | 需可用 Metal 的 App 執行環境與測試音檔 |
| 超過 30 分鐘長錄音 | Implemented, real soak pending | Coordinator-level 30 分鐘預切、逐段獨立 ASR、manifest gate、LF 順序合併與 fail-closed mock E2E 已完成；真實 Metal 31／65／120 分鐘仍待驗證 |
| Intel | Blocked / Experimental | 無 Intel 真機，且現行 PyTorch x86_64 發佈鏈中斷 |
| Universal 2 | Pending | 需完整 Xcode 與兩種實機 |
| 簽署／公證／DMG | 開發包已驗證 | arm64，ad hoc 簽署。正式公證仍需 Developer ID 與 notarytool profile |
| 乾淨帳號 | Pending | 需正式 Runtime artifact |
| 自動檢查更新 | Planned | 約每週一次；啟動後若逾間隔則安靜檢查 GitHub Releases；有新版再提示；可手動檢查；見 [NEXT_STEPS.md](NEXT_STEPS.md) |

## 規劃中（非 P0 阻塞，但要做）

### 自動檢查更新

- **間隔**：預設約每 **7 天** 一次（設定可調或關閉）。
- **行為**：檢查遠端是否有新 App 版本；有則提示下載／Release 頁，不強制中斷使用。
- **不做（第一階段）**：未簽署前不強制自動替換本機 `.app`；不與模型下載混成同一個「更新」按鈕語意。
- **證據完成條件**：settings 記錄上次檢查時間；mock／fixture 可測「有更新／無更新／離線」；正式發佈通道就緒後對真實 Release 驗一次。

## 第一版明確不做

- 預設不做 LLM 摘要、改寫或會議記錄；僅當使用者明確開啟 Vertex AI「附加內容摘要」時，才在完整逐字稿後附加摘要。
- 專用 diarization、精準逐字時間戳、字幕與 forced alignment。Google 提供約略時間與講者輪替，GPT-Transcribe 只標分段時間，Astra 深度稿的講者和話輪時間需核對。
- 錄音、剪輯、降噪。
- Mac App Store、手機、Windows。
- 多工作平行 ASR。

## 驗收層級

- **Core verified**：可在目前 Command Line Tools 執行。
- **App build verified**：SwiftUI source 已接線，SwiftPM debug／release 與 `.app` 封裝通過；互動仍需人工驗證。
- **Developer Mode verified**：可依賴本機 Homebrew／Python，只能供開發。
- **Release verified**：必須在乾淨帳號、簽署 Runtime、Developer ID App、notarized DMG 下通過。

只有最後一級才可標記 v1.0 Stable。
