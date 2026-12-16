# Astra 品質改善交班筆記　2026-12-15

## 最新進度　0.2.2（37）

**第 37 版最終封裝已通過隔離啟動、合成舊稿閱讀、另存與正常退出。** 22:11 的暫停點已依使用者明確續作指示解除。日用第 34 版維持原狀。不要自行試轉、付費送件、修改日用資料、重裝、復原、提交或推送。

### 最終封裝隔離驗收　2026-12-15 台北時間

直接核對並啟動 `dist/Astra-0.2.2-37/record-to-text.app`。每輪使用獨立暫存 HOME，封鎖網路、Keychain 與日用資料，核對父程序和 App 執行路徑後只操作該子程序。以下四輪的 App、隔離啟動器及介面檢查都以 0 結束，均寫入隔離退出紀錄。日誌以 `dist/acceptance-0.2.2-37/` 為起點。

| 驗收範圍 | 結果 | 通過紀錄 |
| --- | --- | --- |
| 合成舊稿、RD01、X05 | 核對 `Before-Astra-v2` 設定快照。鍵盤和正文輔助使用各切版 10 次，每次核對全文和所選句子。前後跳轉、核對講者、取消、預設檔名另存、⌘Q 均通過。原稿逐位元組未變，副本符合獨立預期的 UTF-8 內容 | `reader-37-release-222755.log`、`release-check/reader-ax-222755.log` |
| 首次設定流程 | 在新 HOME 預先放入未完成設定、關閉通知的合成偏好，走完三步。退出後確認設定已完成，輸出位置仍在隔離目錄。未要求帳號授權通知 | `release-check/onboarding-{release,ax}-222915.log` |
| RD06 空間不足 | 獨立 32 MiB HFS+ 測試映像實際回報 ENOSPC，剩餘 0 位元組。另存提示空間不足並保留位置和檔名，未留下暫存檔或半份成品。釋放空間後原地重試成功，原稿及既有同名檔逐位元組未變 | `release-check/full-run-223120.log` |
| RD06 同名與取消 | 僅用輔助使用操作，交替快速和延遲輸入同名檔。六次都停用「另存」，「使用建議檔名」只更新欄位。取消後仍只有原稿與既有副本。重開並按「另存」才新增正確的 `_2.txt` | `release-check/collision-run-223335.log` |

**探索過程與限制**　早期鍵盤操作曾失效。正文有焦點時 App 仍可能在背景，加入前景檢查後整輪通過。另有一次前景試驗在檢查建議檔名時已出現副本，後續一次檔名欄出現未預期輸入而取消。未能確定原因，也無法在上述六次獨立檢查中重現提前寫檔。未觀察到覆寫。失敗與調查日誌留在 `release-check/attempts/`，不計入通過結果。測試映像已卸載移除，沒有填滿日用磁碟。

本輪未修改產品程式或重新封裝，僅補驗最終成品、整理驗收紀錄和更新交班筆記。已重核 264 筆建置來源雜湊、嚴格深層簽章、成品與日用第 34 版主程式雜湊。下方 863 項通過、3 項略過、0 項失敗是前輪完整回歸結果，本輪未重跑。網路封鎖可防止送出，這輪沒有量測傳輸層請求次數。未實測完整 VoiceOver 朗讀、實體磁碟或其他檔案系統耗盡、真實辨識品質與費用。

### 任務與範圍

改善 Astra 會議逐字稿的閱讀、核對與另存，讓舊稿可以離線使用。保留既有成稿及原音，將排版、實際辨識品質和費用分開驗證。前一輪依品質規格完成 P0／P1 初版。第 37 版集中修正 RD06 和 X05，最終封裝的實測結果見上表。

### 工作位置與實作

- 實作仍在 `/Users/mike/Projects/AI工作區域/record-to-text-optimization-v11`，`codex/optimization-v11-r01-r19`，基準 `27a4a9a8b567c41a57037344c3822378b3832717`。起始目錄 `/Users/mike/Projects/AI工作區域/record-to-text` 只同步這份筆記。既有未提交工作完整保留，不要 reset、clean 或重套 patch。
- 第 37 版位於 `dist/Astra-0.2.2-37/record-to-text.app`，同層含試用說明、合成 WAV 與比對 CSV。Apple Silicon 本機測試版，ad hoc 簽署，未公證。第 35、36 版測試包保留。未重裝、未更動日用工作資料、未呼叫付費服務、未 commit 或 push。
- 使用者自行試用。退出其他版本後，從「最近完成」選「閱讀逐字稿」。不需按重試或重新上傳。各版在同一帳號共用設定和工作資料。第 36、37 版都用 `Before-Astra-v2`，既有快照不會更新。回退工具平時僅唯讀核對，不要加 `--restore`。
- 第 37 版維持使用者的服務選擇與 Astra 原版 v1、Low、5 分鐘、兩項參照關閉。這輪只處理本機讀稿、視窗及存檔保護，不能據此判定辨識成效。
- RD06 修正無權限時誤報同名、合法長檔名無法寫入及選定目錄消失後意外重建。改用同目錄短暫存檔和排他開啟的描述符寫入，發布前再查原稿雜湊。另存失敗保留位置、檔名、講者，編輯和覆聽期間禁止直接離開。測試含真實唯讀目錄、注入空間不足、取消、同名競爭與寫入期間原稿異動。
- X05 新增正文輔助使用動作。點入正文可按 ⌥⌘R 切版、⌥⌘↑／↓ 跳轉、⌥⌘S 核對講者、⇧⌘E 開啟另存。原生視窗測試含 724 與 452 點寬，另有深淺色及放大工具列截圖。完整 VoiceOver 聽讀仍待驗。

### 封裝前的驗證與限制

- 第 36 版交接時的 HEAD、SHA-256、原始差異檔反向檢查和簽章均通過。首次自動退出逾時時只結束該隔離子程序。後續用合成舊稿重驗，關閉 Keychain 封鎖提示後已能正常退出，結束碼 0。升級快照、原稿保真和閱讀副本內容比對均通過。
- 第 37 版中間測試包完成首次設定、合成舊稿開啟、切版、同名防覆蓋、建議檔名、另存及正常退出。沒有使用私人檔案。最初在單元測試有效的快捷鍵，在完整 App 未生效。正文輔助使用動作曾成功切版卻回報失敗。
- 已將 ⌥⌘R 註冊在「轉錄」主選單，改用 AppKit 的 `setAccessibilityCustomActions` 註冊動作，消除檢視名稱重複。更新後 19 項重點測試通過，見 `reading-menu.log`。除錯版也以獨立程序確認鍵盤切版、輔助使用切版、下一處待確認與另存成功，原稿未變、副本逐位元組符合預期、正常退出，見 `preview-menu/reader.log`。最終封裝另有獨立驗收紀錄，見上表。
- 第一次完整回歸 `all.log` 有 3 個回退案例失敗（11 個失敗紀錄）。當時隔離 App 同時執行，回退工具偵測到同名程序便停止。未放寬保護，已關閉所有測試 App 後重跑。切勿在完整回歸途中開啟任何版本。
- **最終完整離線回歸通過**。2026-12-15 22:10:51 台北時間，`scripts/test-isolated.sh` 結束碼 0。XCTest 866 項，863 通過、3 略過、0 失敗，三個回退案例都已通過。略過本機實機模型、選用的全工作區截圖與效能量測。另有 Python 151 項、執行檔自我測試 72 項、10 個模擬流程通過。重點測試與完整回歸不加總。
- 最終 release 已通過嚴格深層簽章檢查與建置來源雜湊核驗。安裝版第 34 版主程式及前版封裝、差異檔校驗值未變。22:11 台北時間確認本輪建置、測試與隔離 App 全部結束，沒有待處理的轉錄。
- 驗收資料位於實際開發目錄 `dist/acceptance-0.2.2-37/`。詳見 `test-notes.md`、`reading-menu.log`、`astra-*.png`、`reader-36.log`、`release.log`。first、pre-menu、preview-menu 子目錄均為先前試驗，不是最新交付位置。

### 接手順序

1. 最終封裝的隔離啟動已通過。若繼續做本機驗收，優先在可獨占操作的測試環境，用 VoiceOver 實際聽讀正文、待確認、講者和另存錯誤，並覆核使用建議檔名與取消。在共用桌面上不要搶走使用者的輸入焦點。沒有合成檔或無法確認隔離程序時就停止操作。
2. 從實作目錄核對目前狀態。原始 `astra-37.patch` 及 `patch.sha256` 完整保留，已在更新交班單前通過反向檢查。交班單本身也在 66 檔差異內，更新後請以 `release-check/astra-37-verified.patch` 核對現況。兩份都是累計備份，勿套用至目前工作樹。

```sh
cd "/Users/mike/Projects/AI工作區域/record-to-text-optimization-v11"
git status --short --branch
git rev-parse HEAD
git diff --check
d=dist/acceptance-0.2.2-37
v="$d/release-check"
cat "$d/all-final.exit"
grep -E 'All tests|Executed 866 tests|全部驗證通過' "$d/all-final.log"
shasum -a 256 -c "$d/before.txt" "$d/app.sha256" "$d/patch.sha256"
shasum -a 256 -c "$v/patch.sha256" "$v/evidence.sha256"
git apply --reverse --check "$v/astra-37-verified.patch"
codesign --verify --strict --deep dist/Astra-0.2.2-37/record-to-text.app
```

3. 若需複驗，先確認沒有任何版本、回歸或轉錄程序。從工作樹根目錄核閱 `$d/launch-isolated.sh` 與 `$v/verify-release.zsh`，後者會透過 `CheckReader` 及 `ReaderAX` 對同一份封裝操作合成舊稿。另有 `verify-onboarding.zsh`、`verify-full.zsh`、`verify-collision.zsh`。每次只能啟動一個，須能立即看管該視窗。不要直接從日用環境啟動驗收。
4. 如改程式，先關閉所有測試 App，再單獨執行 `scripts/test-isolated.sh` 並另存日誌。真實付費驗證由使用者執行，用原音或人工標註判定準確率。排版、疑義數和單次試轉都不足以判定優於 Gemini。試用和回退說明在實作目錄的 `docs/astra-quality-acceptance-2026-12-15.md`。

---

## 第 36 版歷史紀錄

下文保留當時的驗收範圍。上方最新進度已取代舊暫停點，舊版差異檔不用再對目前工作樹反向檢查。

### 前一輪任務

使用者已用舊版 Astra 轉出一份會議稿，感覺同樣詞庫下不如 Gemini。先前已核對兩份成稿源自同一錄音。Astra 的話輪較碎，原稿反覆顯示時間與段內講者代號。兩份輸出本身不能證明哪一句聽錯，正確率須比對原音或人工標註。本文不收錄原文、私人檔名或金鑰。

目標依[改善規格書](astra-quality-spec-2026-12-15.md)執行 P0／P1。先讓已有 Astra 稿可直接閱讀和回聽，再用相同選段分別測規則、詞界、延續、推理及段長。使用者最後要求因用量將盡，安全暫停並交班。本次不再加功能。

| 項目 | 位置或狀態 |
| --- | --- |
| 開始對話的目錄 | `/Users/mike/Projects/AI工作區域/record-to-text`。只同步交班筆記到這裡。前次交班在 `docs/handoff-astra-2026-12-14.md` |
| **實際開發目錄** | `/Users/mike/Projects/AI工作區域/record-to-text-optimization-v11`。以下相對路徑都從這裡起算 |
| 分支與基準 | `codex/optimization-v11-r01-r19`，HEAD `27a4a9a8b567c41a57037344c3822378b3832717` |
| 正在使用的安裝版 | `/Applications/record-to-text.app` 第 34 版。主程式 SHA-256 已與開工前比對一致 |
| 先前試轉版 | `dist/Astra-0.2.2-35/`。舊差異檔 `dist/acceptance-0.2.2-35/astra-35.patch` 雜湊未變 |
| 本次成品 | `dist/Astra-0.2.2-36/record-to-text.app`，同層有試用說明、36 秒合成 WAV、單變因比對 CSV、FFmpeg 授權標記 |
| 驗收資料 | `dist/acceptance-0.2.2-36/`。完整差異檔 `astra-36.patch`、檔案清單 `files.txt`、校驗檔 `patch.sha256` 和 `app.sha256`。這些本機產物不納入版本庫 |

### 前一輪進度

#### 已實作

| 規格 | 目前行為 | 主要程式 |
| --- | --- | --- |
| P0-03 | 可驗證舊稿預設進閱讀版，保留核對版、原句映射、疑義跳轉、搜尋、回聽及另存獨立副本。不能還原時退回原文 | `AstraReadingEdition.swift`、`ReadingDocument.swift`、`ReaderSession.swift`、`TranscriptReader.swift`、`AstraReadingControls.swift` |
| P0-01 | 會議版 v2 可選，強調原語、專名、否定、數字、更正及話輪。一般稿與選段覆聽維持原契約 | `AstraProfile.swift`、`AstraResponses.swift`、`AstraTurns.swift` |
| P0-02 | 兩項參照各自預設關閉。延續使用前兩個已保存段中至多 24 個核准詞條索引。人物限逐項勾選的 8 名，需本段自我介紹佐證。手動姓名依段確認，只在這次閱讀及另存副本使用 | `AstraReferences.swift`、`AstraSpeakerSheet.swift`、`TranscriptTimestampValidator.swift`、`CloudResumeCheckpoint.swift`、`PrivateJobLease.swift` |
| P1-02 | 共用、指定、暫用詞保留來源，混合詞界提示、拆分與復原、搜尋、去重及單筆修訂，重新核對來源及估價 | `TermParser.swift`、`AstraJobOptions.swift`、`GlossaryManagerView.swift`、`AppViewModel.swift` |
| P1-01 | Low／Medium／High 按工作保存。試轉和正式稿各自呈現預估與限額，推理用量屬輸出明細。重試前再驗金鑰版本及額度 | `OpenAISettings.swift`、`OpenAIService.swift`、`AstraTrial.swift`、`CloudTranscriptionModels.swift` |
| P1-03 | 5／10／15 分鐘上限。續跑可保留驗證成功的長段，只重排未完成區間。內容指紋、依賴和區間另行核驗 | `OpenAITranscription.swift`、`OpenAIAudio.swift`、`TranscriptEvidence.swift`、`TranscriptionEngine.swift` |
| 升級保護 | 新版首次遇既有資料時另建 `Before-Astra-v2`。不覆蓋 `Before-Reader-v1`。回退工具新增 `--before-astra`，已在合成目錄演練 | `UpgradeGuard.swift`、`scripts/restore-reader-backup.py` |

**目前預設**　保留使用者的服務選擇。Astra 深度稿採原版 v1、Low、每段最多 5 分鐘，兩項延續都關閉。第 35 版已有的 30 秒試轉每次確認最多一個 POST，正式轉錄須再確認，可能再次計費。第 36 版 App 檔案獨立，但同一帳號會共用設定及工作資料。

#### 當時的驗證範圍

- 既有 Astra 成稿在禁止網路和寫入的程序內唯讀檢查，6 段、609 個話輪、98 處待確認，排為 581 個對話段落。609 個原文範圍與顯示範圍雙向一致，內容逐位元組相同，順序、原檔雜湊不變。未讀原音或產出私人副本。只證明閱讀投影保真。
- 最後一輪原生介面與重點測試 20 項通過，見 `visual-final.log` 和 `astra-*.png`。合成測試涵蓋姓名只綁該段、錯誤自我介紹不採用、單筆設定與實際假請求一致，以及續跑只重送右子段。這些測試與完整測試有重疊，不加總。
- 完整回歸首輪 `all.log` 有一項 Gemini 假服務清理時序失敗。原測試在背景刪除完成前就檢查 3 份檔案，只看到 2 份。已把該測試改成有時限地等候，再逐一比對檔名，未改 Gemini 清理程式。重跑同一案例已通過。**以 `all-final.log` 結尾為準。**
- **最終完整離線回歸通過**　`scripts/test-isolated.sh` 結束碼 0。XCTest 共 860 項，857 通過、3 略過、0 失敗。略過本機實機模型、選用的全工作區截圖和效能量測。另有 Python 151 項、執行檔自我測試 72 項及 10 個模擬流程通過。2026-12-15 21:35 台北時間確認，沒有本輪測試、建置或轉錄程序仍在執行。
- 發行組態已用隔離暫存副本及內附音訊工具建置，arm64、0.2.2（36）、ad hoc、未公證。交付目錄通過 `codesign --verify --strict --deep`，見 `release.log` 和 `packaged-check.txt`。未做封裝後實際開啟、完整鍵盤／VoiceOver、所有磁碟錯誤或真實 API 品質驗收。
- 以上為離線實作進度。尚無證據顯示 v2、提高推理或延長分段能超越 Gemini。不得以排版改善、疑義數或單次試轉推論準確率。
