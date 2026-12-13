# record-to-text 優化改善驗收紀錄 v1.1

本輪完成 R01、R19 和相關回歸，另依開發包交付條件提前驗收 R26。模擬請求與合成資料的結果不代表真實服務或正式發行驗收。

## 本輪範圍與接續

| 項目 | 記錄 |
| --- | --- |
| 日期、範圍、工作樹、分支 | 2026-12-13 · R01、R19、R26 · `record-to-text-optimization-v11` · `codex/optimization-v11-r01-r19` |
| 起始提交 | `c14614f8618892048ccfe8ebe5c48c9f268b032a`。舊 main `cc51ca8` 為 0.2.1（31），未使用。 |
| App 版本、硬體、系統與工具鏈 | 0.2.2（33）· arm64 · macOS 26.6.2（25G83）· Swift 6.3.3 · Xcode 26.6（17F113） |
| 隔離方式、替身及可用的測試環境 | `scripts/test-isolated.sh` 清空繼承環境，隔離 HOME、系統暫存與 App 資料，禁止對外連線。假憑證、假 gcloud、URLProtocol、替身推論與合成 WAV。 |
| 已完成、受阻、尚未執行 | R01 與 R19 核心反例及正常對照已通過。首輪及交付前的回歸結果分列於下方。 |
| 下一個編號、檔案與可執行命令 | 核對工作樹後依下方指令複驗。本次未啟動 R08、R09。 |

## 逐項結果

結果限「通過／失敗／無法判定／未執行」。每列附證據或原因。實機、外部服務及實際發行產物與模擬結果分開記錄。

| 批次 | 編號 | 規格章節 | 核對重點 | 結果 | 證據或原因 |
| --- | --- | --- | --- | --- | --- |
| 一 | R01 | 02 | 只重送 A 時 B、C 零外送。原已開始的 B 可續跑。 | 通過 | 見下列啟動與請求清單 |
| 一 | R19 | 03 | V1、V2 進度保留，真正孤立項清除，驗雜湊。 | 通過 | 見下列清理與回退比對 |
| 一 | R08 | 03 | V1 同長換檔不混稿，相容 V2 只補缺段。 | 未執行 | 本輪範圍外 |
| 一 | R09 | 03 | 未證實空段不算完整，靜音與缺段分開。 | 未執行 | 本輪範圍外 |
| 二 | R14 | 04 | 同路徑切帳後新工作用已確認身分，既有工作不換帳。 | 未執行 | 本輪範圍外 |
| 二 | R15 | 04 | 兩次 429 後逐段核對服務、區域及摘要請求。 | 未執行 | 本輪範圍外 |
| 二 | R16 | 05 | Bucket 有無設定時，預覽符合實際傳輸。 | 未執行 | 本輪範圍外 |
| 二 | R17 | 05 | 兩種遠端暫存清理失敗重開可見，安全補刪不重送。 | 未執行 | 本輪範圍外 |
| 三 | R13 | 06 | 五句保留、兩句校正，雙模式二次結果一致。 | 未執行 | 本輪範圍外 |
| 三 | R12 | 06 | 略過詞庫不刪 OA、KA，真正模板回吐仍攔截。 | 未執行 | 本輪範圍外 |
| 三 | R11 | 07 | 2 秒變 0.5 秒零上傳，尾段與容差有實測依據。 | 未執行 | 本輪範圍外 |
| 四 | R02 | 08 | 本機續跑重開不誤擋，雲端仍需原有確認。 | 通過 | 相關回歸限定於本機子項連續重載與明確開始 |
| 四 | R03 | 08 | 取消或保存失敗不改原項，成功只新增一筆待轉。 | 未執行 | 本輪範圍外 |
| 四 | R04 | 08 | 續跑項不切半，普通切片連續無重疊。 | 未執行 | 本輪範圍外 |
| 四 | R05 | 08 | 歷史上限 2，重開保留 12 筆待轉，零自動啟動。 | 未執行 | 本輪範圍外 |
| 四 | R06 | 09 | 切分中捷徑不誤啟動，連按三次只取消一次。 | 通過 | 相關回歸限定於切半阻擋、等待取消、連按紀錄 |
| 四 | R18 | 09 | 畫面、保留數與實際套用設定相符。 | 通過 | 相關回歸限定於單筆差異、同模型不同專案、鎖定數 |
| 五 | R21 | 10 | 重複 ID 穩定呈現，原始紀錄不改。 | 未執行 | 本輪範圍外 |
| 五 | R23 | 10 | 空報告零路徑解析，非空計數與失效條件有證據。 | 未執行 | 本輪範圍外 |
| 五 | R28 | 10 | 已知未知單價正反排序均保留用量，不猜總額。 | 未執行 | 本輪範圍外 |
| 五 | R26 | 11 | 兩條產製路徑共用檔名校驗步驟。 | 通過 | 含空白檔名的隔離樣本與實際開發 DMG 副本（0／1／1）均通過 |
| 回歸 | R07 | 07 | 同長換檔拒絕復用，未換檔只補缺段。 | 未執行 | 本輪範圍外 |
| 回歸 | R10 | 07 | 全空零摘要零新稿，短答與數字仍保留。 | 未執行 | 本輪範圍外 |
| 回歸 | R20 | 09 | 確認後新增或換身分的目標不刪。 | 通過 | 相關回歸限定於清理確認範圍、寫入失敗與重播 |
| 回歸 | R22 | 10 | 只有合格完整稿可當主推薦。 | 未執行 | 本輪範圍外 |
| 另驗 | R24 | 11 | 分列前景與背景、兩種資料量及各項指標證據。 | 未執行 | 本輪範圍外 |
| 另驗 | R25 | 11 | 三輪動效測試、前景鍵盤、VoiceOver 及對比各列結果。 | 未執行 | 本輪範圍外 |
| 另驗 | R27 | 11 | 實際產物、公開發行條件、系統與長錄音支援各列證據。 | 未執行 | 本輪範圍外 |

## 2026-12-13 首輪獨立驗收

同上版本。工作樹根目錄執行 `scripts/test-isolated.sh swift test --disable-sandbox --filter 'testR19|AppServiceRecoveryTests'`。AppServiceRecoveryTests 13、CheckpointCleanupTests 7、LocalV2IntegrationTests 1，共 21 項通過，零失敗、零略過。修正前行為依原交班與 v1.1 複核紀錄，未還原舊程式。以下為此次重跑的輸出。

### R01

原本只重送 A 會生成 A 子項、B、C。AppViewModel.swift 以啟動當下的 ID 和工作版本限制排程，保存成功才交給子工作。原批餘項綁定暫停父項。OpenAI 預覽確認時只保留仍有效的原項目。RecordToTextApp、QueueActionBar、JobRowView、WorkspacePresentation 共用入口和設定判斷。

單段模擬 AI Studio，關閉重試和摘要，在首次生成被攔住時加入 C。下表按啟動 ID 對應請求，Files 指另行上傳，生成含內嵌音訊。批次列從 A 暫停後開始計數。

| AppServiceRecoveryTests 案例 | 啟動順序 | Files | 生成順序 | 保存退出再開仍待轉 |
| --- | --- | --- | --- | --- |
| testFailedResendOnlySendsChild | A 子項 | 0 | A 子項 | B、C |
| testPausedResendOnlySendsChild | A 子項 | 0 | A 子項 | B、C |
| testBatchPauseResumesOriginalRemainderOnly | A 子項、B | 0 | A 子項、B | C |

各列未列出的 ID 零啟動、零請求。均無睡眠倒數，重開無自動啟動。另驗跨批重送、來源錯配、切半保存失敗與只跑兩片。普通待轉全面退出保留仍屬 R05。

### R19

原本 V1 與取消後的 V2 都會被清掉。RecoveryScanner、CleanupIntent、AppViewModel 在掃描與清理時排除有進度、身分不明或受引用目錄。LocalCheckpointValidator、LocalChunkCheckpoint、RecoveryScanView 提供部分稿讀取，未授予新的續跑資格。

testR19V1OnlyAndOldJournal 建立純 JSON 的 V1。testR19CancelledSecondRootSurvivesBulkCleanupAlongsideV1 另加實際引擎配替身推論，第一段保存、第二段取消。掃描預覽、確認實刪、重開重播舊意圖，兩輪各移除真正孤立對照，保留部分稿。以下每列 SHA-256 在清理前、清理後及舊意圖重播後三次相同。V2 測試資料重建可能改變雜湊，應在同次比較。

- 單版 V1 `ff3d38bdef69e858e1eed231e7c9240b10a240dc3610729c4219569946c17994`
- 單版 原音 `38723a2e5e8a17aa7950dc008209944e898f69a7bd10a23c839d341e935fd5ca`
- 單版 正式稿 `0fcb9ad45d29512b001ea9b57e80d59f43404c90d9708c96b675a6990066b2cc`
- 混合 V1 `ff3d38bdef69e858e1eed231e7c9240b10a240dc3610729c4219569946c17994`
- 混合 V2 `a4edcf7b1a0c54f955947ae0bfb72b97d6e74b765b9539fec5d3aa68416f4b7c`
- 混合 原音 `b4b0f26180373cebd0aab9fa5da9bd5f25531a3e9e8f1954a3a5386e79c11693`
- 混合 正式稿 `0fcb9ad45d29512b001ea9b57e80d59f43404c90d9708c96b675a6990066b2cc`

CheckpointCleanupTests 另驗確認後換目錄、加入進度、工作鏈、別名、租約、無法判讀與敏感欄位遮蔽。保守保留可能需要人工檢查的目錄。

### 相容與回退

UpgradeGuard 先前重新編碼無敏感欄位的分段，造成回退後雜湊改變。現在保留原位元組，含敏感欄位仍清理。隔離副本連跑兩次 prepare，索引未變。以 scripts/restore-reader-backup.py 還原隔離副本後帳本版本由 32 回到 31，兩版檢查點可讀且雜湊一致。未重寫既有備份。回退前停止新工作，另存新版資料、分段及待清理紀錄，先在副本驗證，舊版不可覆蓋新版原件。未驗真實使用者資料。

## 首輪整合檢查

執行 `scripts/test-isolated.sh`，退出碼 0。版本、倉庫衛生、Swift 建置、自測、10 種模擬流程、git diff --check 通過。Python chunking 45、checkpoint 86、runner 20 共 151 通過。XCTest 821 項，818 通過、0 失敗、3 略過。首輪 21 項與完整套件重疊，不加總。

- AppNetworkRecoveryTests 9、AppCancellationRecoveryTests 4、AppTerminationTests 7、FinalizationReviewProbeTests 8、OpenAIIntegrationTests 5、QueueCompletionSleepTests 11、LocalV2IntegrationTests 15、RecoveryScannerTests 13、WorkspacePresentationTests 13 均通過。含 testFailedContinuationSaveNeverStartsAndRepeatedClicksReuseOneJob、testLateCredentialsCannotStartAddedJobsOrBlockNextStart、testConfirmOnlyOriginalPreviewAfterInsertionAndRepeatedConfirmation、testChangedKeyBudgetModeOrRecipientRevokesPendingPreview。
- R02 的 testQueuedLocalChildReloadsAndStartsOnlyOnExplicitRequest、R06 三次取消只記一次、R18 設定摘要、R20 的 testR3FrozenPreview、testR4RequiresCommittedJournal、testReconcileAfterRemovalSkipsReplacedAndChangedDirectories 通過。未執行真人快捷鍵、獨立取消回呼計數與所有設定組合逐列對照。其餘編號未執行專項驗收。
- 未執行 LocalLiveModelSmokeTests 真實模型、MainWindowPolishTests 快照匯出、WorkspacePerformanceTests 選用效能量測。未配置真實推論環境、匯出目錄或量測開關。首輪略過打包，交付前另行執行。

## 交付前追加複驗

| 項目與測試 | 修正前 | 修正後 |
| --- | --- | --- |
| R01 · `testResendCannotStartWithKeyChangedDuringChildSave` | 用閘門暫停子項寫盤，換假金鑰再放行，觀察到 1 次啟動和 1 次模擬請求 | AppViewModel 在準備及保存完成時核對憑證版本，換金鑰後 0 啟動、0 請求。再次按重送後只跑原先建立的子工作 1 次，旁邊的待轉項未啟動 |
| R01 · `testSplitKeepsBothSlicesQueuedWhenKeyChangesBeforeProbeReturns` | 切分和儲存期間尚未取得啟動資格，需檢查是否仍為同一次授權 | 變更金鑰後兩片均待轉，0 啟動、0 外送。正常對照只執行新切片，前段在先 |
| R19 · `testR19KnownRecoveryMetadataCannotAuthorizeUnknownProgress` | 有效 recovery.json、WAV 與未知進度檔並存時，清除未成功項目會刪掉整個目錄 | RecoveryScanner 保留已辨識的取回功能，註明未知項目。即使勾選包含部分稿也未列入預覽，實刪 0 個目錄，未知進度檔仍在 |
| R26 · `Tests/dmg_checksum_test.py` | 開發與正式腳本均寫入原路徑。用原指令重現副本被改動或移走時仍回傳 0 | 兩個腳本改呼叫 `scripts/write-dmg-checksum.sh`，僅寫 SHA-256 及檔名。兩種含空白檔名的樣本各複製到含空白的新目錄，原件保持可讀。原樣、改一個位元、移走的退出碼依序為 0、1、1。未執行發布腳本 |

抽查淺色工作佇列快照時發現，執行中仍顯示可按的切分按鈕，執行端卻不受理。JobRowView、QueueActionBar 和 AppViewModel 已共用忙碌條件。AppServiceRecoveryTests 在探測、重送寫盤及工作執行期間檢查操作狀態，並驗證批次結束後恢復可用。雲端工作暫停時仍能單筆重送，禁止切分後立即啟動其他工作。

### 最終候選版完整回歸與開發包驗收

- **隔離完整檢查（含快照匯出）**　退出碼 `0`。版本契約 `0.2.2 (33)`、倉庫衛生檢查、`git diff --check` 通過。Python 單元測試 151 項（chunking 45、checkpoint 86、runner 20）加 `dmg_checksum_test.py` 兩組樣本全數通過；執行檔自測 72 項、模擬轉錄管線 10 種情境通過。Swift XCTest 執行 **824 項（822 通過、0 失敗、2 略過）**，`MainWindowPolishTests` 匯出 **57 張原生畫面快照**（含 `queued-active-light.png` 確認轉錄進行中待轉列的「切分」已停用且設定差異文案正確）。僅略過需真實推論環境的 `LocalLiveModelSmokeTests` 與選用效能測試 `WorkspacePerformanceTests`。
- **本機開發包 DMG 與 R26 實物驗收**　執行 `scripts/package-development.sh` 產出 `dist/record-to-text-0.2.2-development.dmg`（arm64 Release，0.2.2 build 33，App 為 ad-hoc 簽章、DMG 未簽署未公證，僅供本機開發測試）。
  - DMG SHA-256：`f496333a7c8bbd7f5e1382891c910a4c6dafbdea8366d869f126f3e5dc415b10`
  - App 主執行檔 SHA-256：`e0f5fe48847b4b92c79aad473e3542ba4f35fbbe1f6cd6a45120f37251b9d090`
  - 校驗檔內容僅含雜湊與檔名：`f496333a7c8bbd7f5e1382891c910a4c6dafbdea8366d869f126f3e5dc415b10  record-to-text-0.2.2-development.dmg`。複製到含空白的新暫存目錄（保留原件可讀）後，原樣、改動 1 位元、移走副本之 `shasum -a 256 -c` 退出碼依序為 `0`、`1`、`1`。`hdiutil verify` 通過；唯讀掛載驗證 `record-to-text.app` 結構、`Info.plist` 版號與 `codesign --verify --deep --strict` 均通過。
- **三項交付判定**
  - **合併程式**：可進入合併審查（`codex/optimization-v11-r01-r19` 基於 `c14614f`，25 個追蹤檔修改、5 個新增檔）。
  - **開放功能**：R01、R19 已驗證路徑可開放；R08、R09 與後續批次尚未實作，仍維持原有限制。
  - **交付安裝檔**：本機開發包 DMG 已通過 R26 實物校驗，可做本機離線／小額試用；公開正式發行仍缺 Developer ID 簽章、公證、Gatekeeper 與 R27 實機長錄音證據，不得對外發布。

### 可重跑的命令

從本工作樹根目錄執行。完整檢查使用合成資料並匯出畫面快照。最後三條命令需有本次開發包。

```sh
git status --short --branch
git diff --check
scripts/test-isolated.sh swift test --disable-sandbox --filter 'testR19|AppServiceRecoveryTests'
scripts/test-isolated.sh /usr/bin/env RECORD_TO_TEXT_UI_SNAPSHOT_DIR="$PWD/.build/review-ui" scripts/run-checks.sh
scripts/test-isolated.sh python3 -B Tests/dmg_checksum_test.py dist/record-to-text-0.2.2-development.dmg
(cd dist && shasum -a 256 -c record-to-text-0.2.2-development.dmg.sha256)
hdiutil verify dist/record-to-text-0.2.2-development.dmg
```
