# record-to-text 架構瘦身重構進度紀錄

- **工作樹**：`/Users/mike/Projects/AI工作區域/record-to-text-optimization-v11`
- **重構分支**：`refactor/architecture-slim-v1`
- **凍結基準**：`archive/0.2.2-build37`（`eb289b55ed6a5da2b96e17341d91c558a4700e3f`，App 版本 `0.2.2 (37)`）
- **統計口徑**：對齊 `docs/code-review-2026-12-16.md`，統計 `Sources/RecordToTextApp`、`Sources/RecordToTextCore`、`Tests`、`Tools`、`scripts` 五大目錄內 `.swift`、`.py`、`.sh`、`.zsh` 檔案數與行數（基準：**257 檔 ／ 94,647 行**；另 `Package.swift` 1 檔 74 行）。

---

## Batch 1｜雲端傳輸整併、OpenAI 效能止血與崩潰點清理（規格第 04 節 / 2.3）

- **狀態**：✅ 已完成實作、離線沙盒全套驗證與獨立唯讀稽核（PASS）
- **關鍵實測數據**：
  - Gemini 後端三檔：`GeminiCoreClient.swift`（**412 行**）＋`GoogleAIStudioBackend.swift`（**507 行**）＋`VertexAIGeminiBackend.swift`（**581 行**）＝ **1,500 行**（較原 2,649 行淨減 **-1,149 行**，達標 `< 1,650` 行；三檔與所有重構函式均 `< 600` 行／`< 100` 行）。
  - `rg 'try!|as!' Sources/`：**0 命中**；`rg 'for try await byte' Sources/`：**0 命中**。
  - 覆聽重複雜湊驗證：`Tests/RecordToTextCoreTests/AstraReviewTests.swift` 新增 `testRepeatedReviewsSkipFullFileSHA256AndRejectInPlaceTamper`（載入跑 1 次全檔 SHA-256、連做 3 次 15 秒覆聽跑 0 次、原地改 1 byte 立即拒絕且 POST 新增 0 次）與 `testReaderSessionUndoDepthCapAndCloseCleanup`（`maxUndoDepth = 30` 上限與 `close()` 清空）。
  - 專案規模（五大目錄）：`Sources/RecordToTextApp` 49 檔 22,411 行、`Sources/RecordToTextCore` 85 檔 29,904 行、`Tests` 103 檔 38,460 行、`Tools` 3 檔 2,775 行、`scripts` 18 檔 2,029 行，合計 **258 檔 ／ 95,579 行**（+ `Package.swift` 74 行 = 259 檔 ／ 95,653 行；因展開 6.3 Astra 多檔單行壓縮語法為標準多行可讀排版，總行數暫增，後續三批刪舊碼後整體大幅淨減）。
- **離線沙盒驗證實測**：
  - `check-version.sh`：`Version contract OK: 0.2.2 (37)`（exit 0）
  - `repo-hygiene.sh`：`Repository hygiene OK`（exit 0）
  - `git --no-pager diff --check`：無違規（exit 0；並已於 `scripts/run-checks.sh` 第 73 行補上 `--no-pager` 避免 `env -i` 偽終端啟動 `less` 阻塞）
  - Python 測試：`dmg_checksum_test.py` 6 情境 OK、`qwen_asr_chunking_test.py` 45 OK、`qwen_asr_local_checkpoint_test.py` 86 OK、`qwen_asr_mlx_runner_test.py` 20 OK
  - `record-to-text-self-test`：**72 passed, 0 failed**
  - `record-to-text-pipeline-self-test`：**10/10 情境 PASS**
  - `swift test`（XCTest）：**868 executed, 865 passed, 3 skipped, 0 failures**
