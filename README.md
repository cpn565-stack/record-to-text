# record-to-text

會議錄音 → 台灣繁體逐字稿。

0.2.2（重構分支開發 build 40）支援 Apple Silicon。詳見 [本版更新](CHANGELOG.md)、[第 39 版補充修正](docs/review-fixes-2026-12-27.md)、[第 38 版修正與驗收](docs/review-fixes-2026-12-25.md)、[第 37 版試用與回退](docs/astra-quality-acceptance-2026-12-15.md) 及 [OpenAI 服務與費用](docs/openai-contracts-2026-12-12.md)。

匯入 M4A、MP3、WAV、AAC 或 FLAC，確認引擎、詞彙、輸出位置後手動開始。輸出為 UTF-8 TXT。歷史列可用「閱讀逐字稿」搜尋、核對原音、編輯並另存校訂副本。原稿和原音保留。

> **傳送對象由工作設定決定。** 本機 Qwen 轉錄及閱讀器的搜尋、回聽、校訂在本機完成。Google AI Studio 與 Vertex AI 會把分段音訊、提示、詞彙及選填的錄音背景傳給 Google。選用 OpenAI 整場轉錄時，確認清單後才會送出音訊、詞彙與背景。即使原稿來自本機 Qwen，Astra 覆聽也要另行確認，僅送選段、選文與勾選資料給 OpenAI。

| | |
| --- | --- |
| **現況** | 多後端開發版（尚非 Stable 發行） |
| **目標平台** | Apple Silicon（macOS 14+） |
| **Intel** | 不做正式支援（僅保留 Experimental 骨架，未驗證） |
| **不是** | v1.0 Stable、已公證 DMG、或已驗證的真實長會議產品 |

適合：開發者本機試用、雲端／本機管線驗證、後續加 Runtime／簽署前的工程基底。
不適合：直接發給一般使用者當正式軟體（**乾淨 Mac 雙擊 DMG 還不能轉錄**）。

## 使用前需要的環境（必讀）

請依選用的服務準備執行環境。

- **OpenAI** 使用獨立 API 金鑰。一般稿提供分段時間，Astra 深度轉錄需在進階設定開啟。兩者透過內附的音訊工具準備片段，整場轉錄需要本機 OpenCC。首次付費測試前請確認服務權限和費用上限。
- **Google AI Studio**：在設定中儲存 Gemini API Key。`.app` 已內建 `ffmpeg`／`ffprobe`，但最終稿繁體字形統一仍需本機安裝 `opencc`（`brew install opencc`）。
- **Vertex AI**：需可用的 `gcloud` 登入狀態、GCP 專案、有權限的 Vertex AI 區域，以及本機 `opencc`（`.app` 已內建 `ffmpeg`／`ffprobe`）。
- **本機 Qwen**：目前需開啟 Developer Mode，並準備 Python／MLX-Audio、OpenCC 與 helper。App 管理的完整 Runtime installer 尚未完成。

下方的 Python、MLX-Audio 和模型下載只供本機 Qwen 使用。整場轉錄的字形轉換需要 `opencc`。本機閱讀與選段覆聽都不需要 `opencc`。

### 硬體與系統

| 項目 | 要求 |
| --- | --- |
| CPU | **Apple Silicon**（M1／M2／M3…） |
| 系統 | **macOS 14** 或更新 |
| 記憶體 | 建議 **16 GB+**（1.7B 8-bit）；BF16 需要更多 |
| 磁碟 | 模型約 **2.3 GB**（8-bit）或 **3.8 GB**（BF16），另留暫存空間 |
| Intel Mac | **不支援正式使用**（僅 Experimental 骨架，未驗證） |

### 整場轉錄需要的工具

開發版 App 內附 `ffmpeg` 和 `ffprobe`。要做整場轉錄，可用 [Homebrew](https://brew.sh) 安裝 OpenCC。

```bash
brew install opencc
```

直接從 SwiftPM 執行時，還需在本機安裝 FFmpeg，再確認三項工具的路徑。

```bash
brew install ffmpeg
command -v ffmpeg ffprobe opencc
```

### Python 與 MLX-Audio（ASR）

App Developer Mode 預設使用：

```text
~/mlx-audio-env/bin/python
```

請自行建立虛擬環境並安裝 **mlx-audio**（含 MLX、可跑 Qwen3-ASR 的依賴）。版本需與本機 Metal／mlx 相容；安裝完成後確認：

```bash
~/mlx-audio-env/bin/python -c "import mlx_audio; print('ok')"
```

選擇本機 Qwen 後，可在「設定 → 進階 → 本機 Runtime 環境」指定 Python 與 Helper 路徑。

### 模型（首次轉錄會下載）

| 模型（設定可選） | 約略大小 | 說明 |
| --- | --- | --- |
| `mlx-community/Qwen3-ASR-1.7B-8bit` | ~2.3 GB | 預設，較省空間 |
| `mlx-community/Qwen3-ASR-1.7B-bf16` | ~3.8 GB | 較吃記憶體 |
| `mlx-community/Qwen3-ASR-0.6B-8bit` | 較小 | 較快、品質通常較差 |

- 下載來源：Hugging Face；權重存於  
  `~/Library/Application Support/record-to-text/Models/`  
  （與預設 `~/.cache/huggingface` **不是同一個目錄**，App 可能會再下一份）
- 建議設定環境變數加速／提高額度（可選）：

```bash
export HF_TOKEN="你的_Hugging_Face_Read_Token"
# 若用終端機開 App，可：
open /path/to/record-to-text.app
```

從 Dock 雙擊開啟時，有時吃不到 shell 的 `HF_TOKEN`；可先 `huggingface-cli login` 或從已 export 的終端 `open` App。

### 磁碟空間估算

| 項目 | 約略大小 |
| --- | --- |
| 0.2.2（33）開發用 `.app` | 含 ffmpeg 與 ffprobe，檔案內容約 143 MiB，這次在 APFS 上實占約 66 MiB |
| 本機 Python + mlx-audio 環境 | 約 **0.5 GB** |
| ffmpeg + OpenCC（Homebrew） | 約 **數十 MB** |
| 預設 8-bit 模型 | 約 **2.3 GB** |
| **首次使用本機 Qwen 合計** | 多半要準備 **約 3 GB+** 磁碟 |

### 快速自檢清單

從右上角工具選單開啟「環境檢查」，依所選轉錄服務核對元件。請確認輸出資料夾可寫入。

- **本機讀稿** 需要可讀的逐字稿。回聽另需對應原音，另存需能寫入原稿所在目錄。
- **Astra 選段覆聽** 使用 App 內附的音訊工具。確認送出前要有 OpenAI 金鑰。
- **雲端整場轉錄** 另需本機 OpenCC 和對應服務的憑證。Vertex AI 需可用的 `gcloud`。
- **本機 Qwen** 在「設定 → 進階」開啟「使用這台 Mac 的開發 Runtime」，核對 OpenCC、Python、`mlx_audio` 與 helper。首次下載需能連線至 Hugging Face，已有模型時先核對 App 的 Models 目錄。

## 現在已經有什麼

- 原生 SwiftUI macOS App。
- 專有名詞解析、去重、Prompt 預覽與工作 Snapshot。
- 專有名詞可用逗號、頓號、分號、換行分隔；連續的中文詞彙也可用空格分隔，英文多詞名稱會保留為一個詞。
- 拖放、多選、單工佇列、取消、錯誤與最近工作。
- 先加入錄音，再在「開始轉文字」旁選「切分再依序轉」：前半段先處理，後半段排隊，兩段各自輸出有順序的文字稿；App 不自動合併。
- 可用「合併文字稿」選取多份 TXT，依分段編號排序產生新檔；原始 TXT 不會被覆寫。
- 本機管線：`ffprobe → ffmpeg → Qwen ASR helper → OpenCC → 原子寫入 TXT`。
- Google 管線使用 `ffprobe → ffmpeg 壓縮／分段 → Gemini API → OpenCC → 原子寫入 TXT`。
- Google 模型選單提供 Gemini 4 系列：**Gemini 4 Neon**（`gemini-4-neon`，預設，思考強度預設高 `high`）、**Gemini 4 Hydrogen**（`gemini-4-hydrogen`，預設高 `high`）、**Gemini 4 Carbon**（`gemini-4-carbon`）與 **Gemini 4 Argon**（`gemini-4-argon`），AI Studio 與 Vertex AI 皆可選用，設定頁仍保留自訂模型 ID 輸入。Neon 與 Hydrogen 支援低／中／高／極高，Carbon 與 Argon 支援低／中／高；各模型分別記住強度並跨後端共用，重開 App 後保留。Neon 與 Hydrogen 的 Vertex Location 支援 `global`、`us`、`eu`。既有設定使用舊版 Gemini 3.x 預設時會自動遷移至 Neon。詳見 [Hydrogen 支援說明](docs/gemini-4-hydrogen-support-2026-11-13.md)。
- Google 與 GPT-Transcribe 每段最多 20 分鐘。Astra 深度預設每段最多 5 分鐘，另可試驗 10 或 15 分鐘。實際長度依切點調整。一般稿的時間來自切段，深度稿的講者代號只在該段有效。
- **直接讀既有 Astra 稿**　在「最近完成」開啟「閱讀逐字稿」。核驗過的原稿預設顯示閱讀版，可切回核對版、跳到待確認的位置或逐段確認講者。要保留排版和姓名，請「另存閱讀版…」。閱讀、跳轉和另存不會送出請求。
- 點入正文後，按 ⌥⌘R 切換檢視，按 ⌥⌘↑／↓ 前往上一處或下一處待確認，按 ⌥⌘S 核對講者，按 ⇧⌘E 開啟另存閱讀版。另存失敗時請保留視窗，依提示更換檔名或位置後再試。
- **只改一筆錄音**　在批次預覽選「詞彙與設定…」。可核對詞界及來源，改用會議版 v2，分別選擇推理強度、分段上限、延續已核准詞彙或提示講者候選。「只套用這筆」更新預覽。共用詞庫與其他工作保持原設定。若要讓之後的新錄音沿用規則、強度和分段，請在設定的 OpenAI 轉錄模式下調整。
- Astra 深度轉錄及選段覆聽採串流接收。選段覆聽仍限 1 至 900 秒。連線中斷且結果未知時，請先核對用量，再決定是否手動重試。已核對的舊版長段可沿用，重試只切分未完成的範圍。
- **先試轉 30 秒**　選用 Astra 深度轉錄後，按「開始」或「重試」，在錄音旁按「預覽 30 秒試轉…」。選擇待轉範圍並調整起點，核對時間、詞彙、背景和費用。只有按「只送出這 30 秒」才會傳送，最多一次。至少要有一段連續 30 秒的待轉音訊。
- 試轉結果僅顯示在視窗中。只想測試時按「關閉」，工作仍待轉。若要正式轉錄，按「返回批次確認」並重新核對整批。試轉和正式轉錄各自計算限額，正式轉錄會重送試轉過的音訊，可能再次計費。
- 雲端中斷時，已完成的部分稿可在復原掃描取回。選擇重送時，只有通過原音、段落文字、工作關係與輸出格式核對的片段才會沿用。舊資料缺少證據時可取回部分稿或另建工作。重新加入原音會從頭轉錄，可能再次計費。
- Apple Silicon：MLX-Audio helper；Prompt 走 `system_prompt`，不支援則 fail closed。
- 設定與詞庫存為 JSON。中斷時，`Temp-Recovery` 可保留本機處理所需的復原資料或雲端部分稿。原音不會被修改。
- 工作日誌保留等待、執行中及中斷的工作，不受「最近工作」上限裁切。
- App 圖示（`Config/AppIcon.icns`）與 `scripts/build-app.sh` 開發用 `.app` 封裝。
- XCTest（需完整 Xcode）、executable self-test、mock 管線（成功／失敗復原／取消／長音檔 fail-closed）。
- 簽署、公證、DMG scripts；缺憑證時會停，不假裝正式發佈。
- 啟動後的模型快取與復原盤點在 utility-priority 背景任務執行，不占用首個畫面的主執行緒。
- CI 會建置經過驗證的未簽署測試 DMG 與 SHA-256，作為 14 天的可下載 artifact。

## 重要修正

原始規格的兩個前提不能直接成立：

1. 第一版最低系統由 macOS 13 修正為 **macOS 14**。目前 MLX runtime 與候選 Swift backend 都以 macOS 14 為基線。
2. Intel 不是「只要換成 Transformers CPU」就成立。PyTorch 已停止現行 macOS x86_64 binary；Intel 只保留精確舊版堆疊的 Experimental spike，在 Intel 真機通過前不宣稱可用。

完整決策與證據邊界見：

- [Phase 0 技術 Spike](docs/technical-spike.md)
- [產品與技術決策](docs/product-decisions.md)
- [需求追蹤](docs/product-spec.md)
- [本版交班與驗收進度](docs/astra-handoff-2026-12-12.md)
- [先前開發計畫](docs/NEXT_STEPS.md)
- [Qwen 地端強化規格：身分與區間 → 靜音切點 → 續跑 → 補缺口](docs/qwen-local-roadmap-spec-2026-09-27.md)
- [測試版交付與安裝](docs/development-delivery.md)
- [0.2.1 build 26 最佳化規格](docs/optimization-spec-2026-12-08.md)
- [歷史規格歸檔](docs/archive/)

## 開發環境

### Apple Silicon Developer Mode

- macOS 14+
- SwiftPM 工具版本 5.10，本版使用 Xcode 26.6 與 Swift 6.3.3 驗證
- SwiftPM App bundle 可用 Command Line Tools 建置；完整 XCTest／Archive 仍需要 Xcode
- Phase 0 可使用：
  - `~/mlx-audio-env/bin/python`
  - `/opt/homebrew/bin/ffmpeg`
  - `/opt/homebrew/bin/ffprobe`
  - `/opt/homebrew/bin/opencc`

本機 Qwen 須開啟 Developer Mode 才會使用自行安裝的 Python 與 OpenCC。雲端整場轉錄可直接使用本機 OpenCC。正式發佈的 Qwen Runtime 須由 App 管理並完成簽署、公證及版本鎖定。

### 建置

一般環境：

```bash
swift build --product record-to-text
```

Codex sandbox／受限環境可使用：

```bash
SWIFTPM_MODULECACHE_OVERRIDE="$PWD/.build/ModuleCache" \
CLANG_MODULE_CACHE_PATH="$PWD/.build/ModuleCache" \
swift build --disable-sandbox --scratch-path .build --product record-to-text
```

產生開發用 `.app`：

```bash
scripts/build-app.sh
```

輸出：

```text
dist/record-to-text.app
```

建立開發用 DMG 後，請在 DMG 和校驗檔所在目錄核對下載的副本。搬移時兩個檔案都要保留原檔名。

```bash
scripts/package-development.sh
source Config/version.env
(cd dist && shasum -a 256 -c "record-to-text-${MARKETING_VERSION}-development.dmg.sha256")
```

同版號的開發包可用雜湊區分。最新的重送、復原清理與打包結果見[優化改善驗收紀錄](docs/optimization-acceptance-v1.1.md)。

打包預設使用 macOS 透明檔案壓縮，保留全部編解碼器、資源與執行檔內容；磁碟占用取決於目的地檔案系統。可用 `COMPACT_APP=0 scripts/build-app.sh` 關閉。正式簽章流程若重寫檔案，可在完成簽章後對暫存 App 執行 `scripts/compact-app.sh dist/record-to-text.app`。

開發目錄清理先預覽，再移至垃圾桶：

```bash
python3 -B scripts/clean-development.py
python3 -B scripts/clean-development.py --apply
```

範圍只有 `.build`、音訊工具下載壓縮包，以及同版本較舊 build 的 DMG／App 備份；保留目前產物、原始碼、測試、文件、歷史轉錄成果、模型與工作復原資料。下次編譯會重建快取；清空垃圾桶後才釋放這部分磁碟空間。

### 不依賴 Xcode 的檢查

```bash
scripts/run-checks.sh
```

這會執行：

- Core 與 App 編譯。
- 20 項 executable self-test。
- Swift mock helper 編譯。
- 真實 ffprobe／ffmpeg／OpenCC 成功管線。
- Mock ASR 失敗時的 `Temp-Recovery`、正確失敗階段與暫存清除。
- 慢速 Mock ASR 取消與取消後工作暫存清除；雲端已完成片段另以最小文字復原資料保留。
- 可控短音檔模擬長錄音切分，驗證逐段順序合併與尾端唯一驗證句。
- 模擬中段／尾段失敗、空白、token limit 與缺少 completed；皆不得產生部分正式 TXT。

完整 Xcode 可用後再執行：

```bash
swift test
```

## 執行

**先保護現有資料。** 同一 macOS 帳號的開發版和日用版共用工作紀錄，首次啟動可能寫回資料。先退出其他版本，保留舊版與備份，詳見[試用與回退](docs/astra-quality-acceptance-2026-12-15.md)。

1. 在測試帳號開啟已核對的開發版 `dist/record-to-text.app`。
2. 在「設定 → 一般」確認版本，完成輸出資料夾等首次設定。
3. 到「設定 → 轉錄服務」選引擎。只有使用本機 Qwen 才需在進階頁確認 Developer Mode 與 Python／helper。
4. 整理詞庫、確認輸出位置並檢查環境。
5. 拖入音檔 → 檔案會進佇列 → 按 **「開始轉文字」**（不會一丟就跑）。
6. 本機 Qwen 首次使用可能需下載模型。OpenAI 整場轉錄會另列錄音、詞彙、背景和估價，確認後才傳送。

## 資料位置

```text
~/Library/Application Support/record-to-text/
├── settings.json
├── glossaries.json
├── recent-jobs.json
├── job-journal.json
├── job-journal.previous.json
├── job-ledger.json
├── Publication-Receipts/
├── Before-Reader-v1/
├── Before-Astra-v2/
├── Models/
├── Runtimes/
├── Logs/
└── Temp-Recovery/
```

本機 Qwen 在本機辨識。Google 和 OpenAI 的傳送範圍見 [隱私說明](SECURITY.md)。日用版與本機開發包共用資料根目錄。第一次讀取已有資料時，會先備份設定、工作紀錄與可辨認的復原文字。降版前請看 [回退程序](docs/development-0.2.2-33.md#rollback)。

工作以 `job-journal.json` 為準。`job-ledger.json` 和 `recent-jobs.json` 可由日誌重建，後者只保存摘要。工作日誌、上一版日誌、完整工作清單及遷移備份可能包含來源路徑、背景、詞彙或復原文字，請妥善保管。

自 0.2.1 build 6 起，新完成的雲端工作另保存精簡分段診斷：音訊範圍、前處理與各類請求耗時、重試原因分類及時間標記處理結果；在最近工作按右鍵「複製除錯資訊」即可取得，重開後仍可用。診斷不含 Prompt、詞庫、逐字稿或原始錯誤內容。生成請求耗時包含傳輸及伺服器處理；沿用檢查點的耗時標為前次執行。舊工作無法事後補回未保存的診斷。

Google 時間標記會依每段實際音訊起訖檢查。可確定的外側邊界誤差直接校正；缺少五分鐘區間、錯序或重疊時，該段保留轉錄文字，改顯示實際片段範圍及「段內時間待核對」，完成列也會提示。這不代表音訊缺口，也不會按字數猜測時間或額外呼叫模型。

最後一個時間標題比段尾早 30 秒以上時，另外視為可能漏稿：保留原本的時間標題，在該段末尾標出「約 mm:ss 之後可能漏稿」，工作列為「完成（含缺口）」，可只重送該段。這是依時間標題推測，該處若本來就沒有人說話，可以忽略。標記通過結構檢查仍不等同逐句聲音對齊。

## 目前未完成

本版尚缺[六項完整情境與前景效能驗證](docs/acceptance-0.2.2-33.md)。Astra 已有先前版本的使用者成稿可離線驗證。第 36／37 版均未進行付費測試，辨識效果及實際帳單待驗。其他開發計畫見 [NEXT_STEPS](docs/NEXT_STEPS.md)。

- **免安裝 Homebrew／自架 Python 的 App 管理 Runtime**（乾淨 Mac 一鍵可用）。
- 系統性 MLX soak（31／65／120 分鐘）與正式「任意長度會議」產品承諾。
- 模型 digest 完整性與正式 installer。
- Intel 實機、Universal 2。
- Developer ID 簽署、公證、Stable DMG、乾淨帳號首次啟動。
- 自動檢查更新（PD-015，規劃中，約每週一次）。

本機 Apple Silicon + Developer Mode 真實轉錄路徑已可用；上述為正式分發與後續工程，不是「完全不能轉錄」。

## 發佈

正式發佈順序：

```bash
scripts/build-release.sh
scripts/sign-app.sh dist/record-to-text.app
scripts/notarize.sh dist/record-to-text.app
scripts/create-dmg.sh dist/record-to-text.app
scripts/notarize.sh dist/record-to-text.dmg
scripts/verify-release.sh dist/record-to-text.app dist/record-to-text.dmg
scripts/publish-release.sh <version> dist/record-to-text.dmg
```

所需憑證與環境變數見各 script 的 `--help`。沒有 Developer ID 或 notarytool profile 時，script 會停止並清楚指出缺少的條件。

## 名稱與授權

專案與 repository 名稱固定為 `record-to-text`；這避免把 Qwen backend 誤當成產品品牌或官方背書。第三方元件與發佈注意事項見 [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md)。
