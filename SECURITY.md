# Security and privacy

## Privacy boundary

- 本機 Qwen 轉錄不外送使用者音訊或文字。Runtime、模型下載和更新會用網路。閱讀、搜尋、回聽和另存校訂稿可離線使用。從本機稿選用 Astra 覆聽屬額外的雲端操作。
- OpenAI 一般稿使用 `/v1/audio/transcriptions`，送出編號 MP3、語言提示、詞彙與背景。Astra 整場模式及覆聽使用 `/v1/responses` 的內嵌音訊。深度稿附本批確認的詞彙和背景。覆聽只包含確認的區間、選文與主動加入的詞彙或背景。整場授權綁定已列出的工作、來源和設定，取消或重開後需要重新確認。切換公司不會自動將未完成音訊交給另一家公司。
- 2026-12-12 核對的[資料政策](https://developers.openai.com/api/docs/guides/your-data)將轉錄端點的濫用監控與應用狀態留存皆列為無。Responses 設定 `store:false`，濫用監控資料預設最長保留 30 天，組織控管及例外條件另計。測試金鑰的模型查詢只送憑證和模型 ID。
- **Google AI Studio／Vertex AI**：壓縮或分段音訊、提示、詞彙與選填的錄音背景會送往 Google 以執行轉錄。使用者在切換後端時必須視為隱私邊界變更。
- 來源的完整本機路徑不得加入雲端 Prompt／HTTP payload。
- 診斷資訊預設不得包含音訊、逐字稿正文或完整詞庫。
- Astra 試轉需要單獨確認，只傳送預覽所列的 30 秒音訊、詞彙、背景及勾選的人名索引。暫存音訊在本機清除，試轉內容不寫入工作紀錄、復原檔或正式稿。複製試轉診斷只含版本、模型、狀態、統計及固定錯誤資訊。
- 會議版的詞彙延續和講者候選分別預設關閉。開啟詞彙延續後，整場轉錄只從同一工作的相鄰兩個已核驗片段挑選最多 24 項，附上既有詞表索引。詞表本身仍會送出。人物提示只標記使用者勾選的至多 8 名。兩項功能都不附前段正文、額外錄音或事後填寫的姓名。
- 閱讀時手動指定的姓名只保留在目前視窗和使用者明確另存的副本中。原稿中的自我介紹屬於正文。候選索引只記錄位置和摘要。工作設定保存詞條與選取的索引，復原資料包含相鄰片段的範圍和雜湊，請當作私人資料保護。

## 檔案與復原

- 工作設定、來源與輸出路徑、詞彙及背景可能在本機工作日誌內。逐字稿寫入畫面所示的輸出資料夾。使用者可將校訂稿和獨立建議另存於原稿旁。未另存的建議與修改僅在記憶體中，當機時可能遺失。
- 私有音訊和請求檔使用受限目錄及檔案權限。處理結束時清除，意外退出後於啟動時核對租約並清理可辨識的暫存檔。完整原音不寫進復原備份。部分稿及續跑資料可留在 Temp-Recovery，預設排除於未成功清理。清除紀錄不會移除正式稿或使用者原音。確認清理的項目若已換檔或被占用會略過。
- 第 36 版第一次遇到已有資料時在 App 資料夾建立 Before-Astra-v2，保留舊有 Before-Reader-v1。備份只含移除已知憑證欄位的 JSON 和復原文字，可能含背景、部分稿和檔案路徑。一般清理不會刪除這份備份。[回退流程](docs/astra-quality-acceptance-2026-12-15.md#rollback)會保留新版資料目錄。

## Credential boundary

- OpenAI 使用獨立的 Keychain 帳戶 `openai-api-key`，必須點選儲存。「僅本次使用」不更新鑰匙圈。兩個服務的清除和驗證各自獨立。OpenAI 診斷只保留受控欄位，禁止把 API 自由文字、授權標頭、原音、選文或建議放進診斷剪貼資料。

- Google AI Studio API Key 必須放在 macOS Keychain 或等效的系統憑證儲存，不得寫入 `settings.json`、`job-ledger.json`、Prompt 或 log。
- 舊版 JSON 中的 API Key 只能用於單次遷移；成功移入憑證儲存後，必須重寫去除明文的 JSON。
- Vertex AI 使用 `gcloud` 取得短效 access token；token 不得持久化或出現在 log。

## Process boundary

- 外部程序一律使用 executable URL 與 arguments，不經 shell 字串拼接。
- Prompt 寫入權限為 0600 的 request JSON，不放在 argv。
- Helper stdout 專供 JSONL；第三方輸出與技術日誌走 stderr。
- Helper 子程序只接收必要環境變數白名單，不繼承 GitHub、雲端或資料庫憑證。
- Helper 必須同時符合 exit code 0、唯一 completed event、預期路徑，以及非空白 UTF-8 輸出，才視為成功。
- 使用者正式輸出採 `RENAME_EXCL` 原子提交；競態下改用下一個檔名，不覆寫既有檔案。
- 工作暫存與復原目錄權限為 0700；request JSON 為 0600。成功後清除工作暫存；失敗時只能把復原所需的最小資料移到 App 管理的 `Temp-Recovery`。
- 雲端工作取消時，若已有完成片段，復原區只保留文字、分段清單和必要中繼資料，不保留分段 MP3。若無完成片段，復原掃描不得顯示有部分稿。
- 單獨的部分 TXT 可供人工整理。手動續跑必須另有可驗證的檢查點，且通過來源內容、切片、工作關係、分段文字與輸出契約核對。重新加入原始錄音會從頭轉錄。舊核准不會自動延續到新的一批 OpenAI 請求。

## Runtime trust

目前 Developer Mode 只供使用者明確選擇的本機開發環境。未開啟 Developer Mode 時，本機 Qwen Runtime 必須 fail-closed；不得只因檔案存在就視為可信。正式 Runtime 必須：

- 由 App 內建 trust anchor 驗證 signed manifest。
- 鎖定 HTTPS host、架構、版本、SHA-256、檔案清單與 Team Identifier。
- 驗證所有 Mach-O、dylib 與 Python native extension 的 code signature。
- 下載至 staging，驗證後才原子切換，更新失敗時保留上一版。
- 不以移除 quarantine 或關閉 Gatekeeper 規避驗證。

## Reporting

請不要在公開 issue 附上音訊、逐字稿、詞庫、完整路徑、憑證或 token。先提供不含內容的版本、架構、錯誤碼與最小重現步驟。
