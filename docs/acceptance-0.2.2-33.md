# 0.2.2（33）離線驗收紀錄

2026-12-12 · macOS 26.6.2 arm64 · Xcode 26.6（17F113）· Swift 6.3.3

**適用範圍**　程式及開發包為 `edd4806`，完整回歸使用 `903aaa4`。兩者的 Sources、Config、Package.swift、runtime、scripts 內容相同。後者另補合成驗收測試。測試僅使用隔離資料、假的憑證與服務、產生的音訊和測試子程序。尚無實際 API、真實會議、真人聽校、系統休眠或正式安裝證據。

[開發版與回退](development-0.2.2-33.md) · [完整規格](transcription-reliability-ui-openai-astra-spec-2026-12-12.md#acceptance) · [本機畫面和驗收導覽](../dist/acceptance-0.2.2-33/index.html) · [測試清單](../dist/acceptance-0.2.2-33/checks.txt) · [分批異動](../dist/acceptance-0.2.2-33/changes.txt)

## 結果怎麼讀

- Q01–Q44 按規格的離線目標計算。**38 項通過，6 項未執行完整情境**。標示「未執行」的列仍附上已做的部分檢查。44 列共引用 88 個不同的 XCTest 方法，均能在原始執行紀錄中對到相同的測試類別與通過結果。畫面連結指向此工作樹的本機證據，未跟隨 Git 發布。
- 仍缺 Q02 的同步磁碟與讀取競態、Q15 的 Finder 操作、Q20 的系統外部開啟、Q22 的連續縮放與焦點、Q25 的副本磁碟滿和關窗，以及 Q26 的前景鍵盤和輔助使用。[逐項補驗方式](development-0.2.2-33.md#manual)列出所需環境與判定標準。請用獨立 macOS 測試帳號、測試同步空間與限容量磁碟映像檔，避免在日用資料上做故障試驗。
- XCTest 802 項，800 通過，2 跳過，0 失敗。Python 151 項、自測 72 項、模擬管線 10 個情境通過。兩個跳過項目為需明確指定模型和音檔的本機實測，以及獨立執行的效能套件。效能套件本次已另跑 20 輪。
- 每份合成長稿含 40,000 行加上識別字，交替讀取兩份文件共 5 次，每次以英文、emoji、繁中各搜尋一次，每個字串命中 40,000 次。15 次搜尋中位數 61.04 ms，合成靜音 WAV 最大播放位置偏差 81.95 ms。測量來自 Debug XCTest，不能推斷真實語音對齊誤差。
- 匯出 57 張 PNG，其中 49 張附帶視窗狀態 JSON。後者有 0 張為 key window、0 張的應用程式在前景。快照不含正式標題列、工具列或完整系統合成畫面。

## 分批結果

基準為 PR #2 的 `267ffb3`。各批次承接前一列的完成提交。[最初失敗紀錄](../dist/checkpoints/392e7f9/red.txt)是在加入回歸測試的 `7f6e5a1` 上取得。下表與 Q01–Q44 採用最終回歸結果，並附[每批異動檔案](../dist/acceptance-0.2.2-33/changes.txt)與[開發包核對結果](../dist/acceptance-0.2.2-33/release.txt)。

| 階段 | 提交 | 交付內容與查驗入口 |
| --- | --- | --- |
| A | `7f6e5a1` → `2c9e58b` | R1–R5 原有 5 個失敗案例、13 個失敗斷言。來源身分、正文、凍結清單、journal 提交順序和失敗草稿保護見 Q01–Q14 |
| B | `8a8b0f8` | 合併進度資訊、收斂取消按鈕、暫停優先及完整稿捷徑，見 Q15–Q21 |
| C | `7409ede` | 目前稿件搜尋、本機原音、選段、撤銷與副本，見 Q20–Q26 |
| D | `2832ed7` | 憑證、服務授權、傳輸與費用、資料版本保護，見 Q27、Q36、Q39–Q42 |
| E | `b5725db` | 原句覆聽、差異與重播、單次確認和另存，見 Q28–Q32 |
| F | `5df06ae` | 一般文字稿、附帶內容、批次核對與分段，見 Q27–Q29、Q33、Q38 |
| G | `925a00d` | 預設關閉的獨立話輪轉錄、縮段與重送，見 Q34–Q38、Q44 |
| H | `392e7f9` 至 `903aaa4` | 重啟和回退、工作授權、標籤保護、長稿編輯、睡眠與清理競態、原生捲動、收據和選段內容測試 |

H 階段另重現三組問題。含空格的講者與話輪時間可能被採用為一般更正，編輯中仍可能休眠，已由 `c9108a3` 修正。搜尋晚到可移走選文，組合字改寫後 UTF-16 範圍過長，長稿校訂失去分頁，深度稿定位只到段落起點，已由 `d39e150` 修正。復原單筆取消後可被舊批次確認誤刪，已由 `ffafbe6` 修正。以上均先在隔離測試觀察到失敗。

## Q01–Q44

### 可靠性與資料安全

| 編號 | 結果 | 測項及觀察 | 對應測試或畫面 |
| --- | --- | --- | --- |
| Q01 | 通過 | **同名等長換檔**　換檔後沒有新上傳，原兩段逐位元組相同。未換檔時只送第 3 段。 | [`testR1ReplacementBeforeAndAfterPreflight`](../Tests/RecordToTextCoreTests/CloudAdaptiveSegmentationTests.swift)<br>[`testThirdSegmentNetworkPauseResumesWithoutReuploadingFirstTwo`](../Tests/RecordToTextCoreTests/CloudAdaptiveSegmentationTests.swift) |
| Q02 | 未執行 | **換檔、切片與離線**　已驗證預檢後換檔、送出後改檔、切片起點改變及原音消失。仍缺同步磁碟離線占位檔與讀取途中覆寫的實機組合。 | [`testCloudSourceChangesAfterSendKeepsRecoveryButDoesNotPublish`](../Tests/RecordToTextCoreTests/DevelopmentAcceptanceTests.swift)<br>[`testRejectChangedSliceMissingSourceAndCrossContractResume`](../Tests/RecordToTextCoreTests/CloudResumeCheckpointTests.swift)<br>[`testSourceSubstitutionAndInvalidKeywords`](../Tests/RecordToTextCoreTests/OpenAIPipelineTests.swift) |
| Q03 | 通過 | **檢查點來源與正文**　驗證證據不足、文字被改或遺失時拒絕沿用，保留取回路徑。 | [`testLegacyUnknownOwnerAndEditedCheckpointAreRetrievalOnly`](../Tests/RecordToTextCoreTests/CloudResumeCheckpointTests.swift)<br>[`testManualResendNeverDiscardsCompletedEvidenceWithoutManifest`](../Tests/RecordToTextCoreTests/CloudResumeCheckpointTests.swift)<br>[`testManualResendPreservesSnapshotAndRejectsDamagedCompletedCheckpoint`](../Tests/RecordToTextCoreTests/CloudResumeCheckpointTests.swift) |
| Q04 | 通過 | **只有標題或提示**　回傳 STOP 但只有標題的片段到達上限後仍算失敗，未發布正式稿。人工重送可沿用較早的有效片段。 | [`testR2BodyRequired`](../Tests/RecordToTextCoreTests/SettingsConnectionContextTests.swift)<br>[`testHeadingOnlyStopExhaustionCannotPublishOrMarkSegmentCompleted`](../Tests/RecordToTextCoreTests/CloudAdaptiveSegmentationTests.swift)<br>[`testBlankCompletedSegmentIsNotReusable`](../Tests/RecordToTextCoreTests/CloudResumeCheckpointTests.swift) |
| Q05 | 通過 | **合法短句**　嗯、不、OK、3、口述時間、日期及標題後的短句保留，檢查副本不改正文。 | [`testR2BodyRequired`](../Tests/RecordToTextCoreTests/SettingsConnectionContextTests.swift)<br>[`testTimeHeadingsDoNotHidePromptEchoOrChangeValidTranscript`](../Tests/RecordToTextCoreTests/OutputContractValidatorTests.swift) |
| Q06 | 通過 | **靜音與缺口**　全靜音與只剩缺口標記不算完成。有效文字加合法缺口會保留警示，重開仍可識別。 | [`testAllSilentWorkKeepsEvidenceButDoesNotPublishEmptyTranscript`](../Tests/RecordToTextCoreTests/LocalV2IntegrationTests.swift)<br>[`testOutputWithNoRecognizedSpeechIsRefused`](../Tests/RecordToTextCoreTests/LocalV2PipelineTests.swift)<br>[`testManifestAllowsOnlyExplicitSafetyGapForPartialCloudOutput`](../Tests/RecordToTextCoreTests/AudioSegmentationTests.swift)<br>[`testCompletionPersistsNormalLocalGapAndCloudGapAcrossAppRestart`](../Tests/RecordToTextCoreTests/OutputCompletenessTests.swift) |
| Q07 | 通過 | **兩處清理預覽**　分別執行主視窗和復原視窗的準備回呼。明確納入第一份部分稿，確認後新增的目錄仍保留。 | [`testR3FrozenPreview`](../Tests/RecordToTextCoreTests/WorkspacePresentationTests.swift)<br>[`testRecoverySheetFreezesAndConsumesItsOwnPreview`](../Tests/RecordToTextCoreTests/WorkspacePresentationTests.swift) |
| Q08 | 通過 | **目錄換身分與保護**　替換、改內容、已消失或用於續跑的目錄不承接舊刪除授權。 | [`testReconcileAfterRemovalSkipsReplacedAndChangedDirectories`](../Tests/RecordToTextCoreTests/WorkspacePresentationTests.swift)<br>[`testAC13_RecoveryDirectoryProtectedWhileContinuationActiveAndCleanedAfterCompleteFlush`](../Tests/RecordToTextCoreTests/OptimizationSpec20261208Batch3Tests.swift) |
| Q09 | 通過 | **單筆、批次和重複確認**　部分稿預設保留。取消單筆後觸發舊批次確認不刪檔。明確重選批次時只有合格孤立目錄被移除。 | [`testStaleBulkConfirmationCannotDeleteSinglePartialOrCancelledSelection`](../Tests/RecordToTextCoreTests/WorkspacePresentationTests.swift)<br>[`testCleanupCountsProtectedHistoryCopiesAndUnstartedContinuationPlaceholders`](../Tests/RecordToTextCoreTests/WorkspacePresentationTests.swift)<br>[`testCleanupPreviewsMatchDeletionAndKeepTheirDifferentRecoveryContracts`](../Tests/RecordToTextCoreTests/WorkspacePresentationTests.swift) |
| Q10 | 通過 | **寫盤失敗或遲到**　模擬空間不足和超過 5 秒的延遲。放行舊寫入後再讀 journal，原工作和目錄仍在，沒有殘存刪除授權。 | [`testR4RequiresCommittedJournal`](../Tests/RecordToTextCoreTests/WorkspacePresentationTests.swift)<br>[`testCleanupTimeoutNeverDeletesOnLateWriterSuccess`](../Tests/RecordToTextCoreTests/WorkspacePresentationTests.swift) |
| Q11 | 通過 | **清理中斷重開**　用已提交意圖、先移除第一個目錄的磁碟狀態模擬中斷。重開只清理未變的餘項。相容檔修復另測。 | [`testJournalRepairsBothOutputsAfterCrash`](../Tests/RecordToTextCoreTests/JobPersistenceCoordinatorTests.swift)<br>[`testReconcileAfterRemovalSkipsReplacedAndChangedDirectories`](../Tests/RecordToTextCoreTests/WorkspacePresentationTests.swift)<br>[`testCrashMatrixNeverResurrectsDeletedJob`](../Tests/RecordToTextCoreTests/JobPersistenceCoordinatorTests.swift) |
| Q12 | 通過 | **失敗金鑰草稿**　透過共用儲存入口和假儲存器計數。Return、關窗、環境檢查共 0 次自動寫入，明確儲存 1 次。實際鍵盤操作另見 Q26。 | [`testR5EntrypointsWriteOnlyExplicitSaveToCredentialStore`](../Tests/RecordToTextCoreTests/SettingsConnectionContextTests.swift)<br>[`testR5FailedDraftEntrypoints`](../Tests/RecordToTextCoreTests/SettingsConnectionContextTests.swift) |
| Q13 | 通過 | **憑證狀態隔離**　換草稿或模型後過期結果失效，儲存失敗可重試。OpenAI 與 Google 使用獨立測試儲存器。 | [`testCredentialBackendAndModelEditsRejectLateStudioResult`](../Tests/RecordToTextCoreTests/SettingsConnectionContextTests.swift)<br>[`testFailedCredentialDoesNotAutoSaveAfterModelEditOrPendingRetest`](../Tests/RecordToTextCoreTests/SettingsConnectionContextTests.swift)<br>[`testSaveAndDeleteFailuresRemainVisibleAndRetryable`](../Tests/RecordToTextCoreTests/AppCredentialMigrationTests.swift)<br>[`testExplicitKeysAndRouteScope`](../Tests/RecordToTextCoreTests/OpenAIServiceTests.swift) |
| Q14 | 通過 | **同名發布與收據**　兩筆同源同名各一份正式稿，重讀收據後仍只有兩份。另以子程序在六個發布、寫盤與清理時點中止。 | [`testTwoJobsWithSameOutputStemRecoverExactlyTheirOwnPublishedCopies`](../Tests/RecordToTextCoreTests/DevelopmentAcceptanceTests.swift)<br>[`testProcessCrashAcrossPublicationJournalAndCleanup`](../Tests/RecordToTextCoreTests/OutputPublicationTests.swift)<br>[`testAtomicWriteNewNeverReplacesExistingDestination`](../Tests/RecordToTextCoreTests/PersistenceTests.swift) |

### 工作區、閱讀和操作

| 編號 | 結果 | 測項及觀察 | 對應測試或畫面 |
| --- | --- | --- | --- |
| Q15 | 未執行 | **匯入與主操作**　合成佇列與主操作規則已驗。待前景 Finder 多檔拖放、實體快捷鍵與焦點逐步操作。 | [`testDropZoneResolveModeCoversAllFourCombinations`](../Tests/RecordToTextCoreTests/MainWindowPolishTests.swift)<br>[`testPrimaryActionPrecedenceAndPausedStartGuidance`](../Tests/RecordToTextCoreTests/WorkspacePresentationTests.swift)<br>[`testDuplicateConfirmationKeepsOriginalBatchContextAndNewDraft`](../Tests/RecordToTextCoreTests/AppRecordingContextTests.swift)<br>[合成畫面](../dist/acceptance-0.2.2-33/shots/empty-760x680-light.png) |
| Q16 | 通過 | **活動和已處理段數**　快照可見第 3／5 段、已處理 2 段及底欄一個取消入口。寫檔、取消和休眠狀態另有自動測試。 | [`testCloudSegmentEventsDescribeObservedProcessedQuantity`](../Tests/RecordToTextCoreTests/WorkspaceProgressPresentationTests.swift)<br>[`testPostprocessingUsesActualStageEvenIfLastSegmentEventIsStale`](../Tests/RecordToTextCoreTests/WorkspaceProgressPresentationTests.swift)<br>[`testCancellationDeletionAndUserUncheckingConsumeArming`](../Tests/RecordToTextCoreTests/QueueCompletionSleepTests.swift)<br>[合成畫面](../dist/acceptance-0.2.2-33/shots/active-queued-760x680-light.png) |
| Q17 | 通過 | **暫停與結果未知**　先處理暫停工作，顯示重新計費風險。冷卻或取消不會啟動下一筆。實際焦點另見 Q26。 | [`testRealPipelinePausesFirstJobAndKeepsSecondQueuedThenResumesOnce`](../Tests/RecordToTextCoreTests/AppNetworkRecoveryTests.swift)<br>[`testServerNotBeforeSurvivesRestartAndCancellationDoesNotSend`](../Tests/RecordToTextCoreTests/AppServiceRecoveryTests.swift)<br>[`testRecoveryCountdownDoesNotAnnounceButUnknownResultDoes`](../Tests/RecordToTextCoreTests/WorkspaceProgressPresentationTests.swift)<br>[合成畫面](../dist/acceptance-0.2.2-33/shots/paused-760x680-dark.png) |
| Q18 | 通過 | **啟動復原提醒**　相同 ID 的兩個目錄計一次，完成首次設定無彈窗，手動掃描仍可開啟。 | [`testStartupCountsDuplicateRecoveryOnceAndOnlyManualScanOpensSheet`](../Tests/RecordToTextCoreTests/WorkspacePresentationTests.swift)<br>[`testRecoveryInventoryExcludesActiveRecoveryDirectoryOnly`](../Tests/RecordToTextCoreTests/StartupInventoryTests.swift) |
| Q19 | 通過 | **較早完整稿捷徑**　分別核對第六筆可用檔、警告與未知狀態的資格以及次要操作。收合和展開共用判定。 | [`testAvailabilityLookupFindsSixthResultOffMainThreadAndStopsThere`](../Tests/RecordToTextCoreTests/HistoryPresentationTests.swift)<br>[`testWarningsAndUnknownNeverPromoteAnOlderShortcut`](../Tests/RecordToTextCoreTests/HistoryPresentationTests.swift)<br>[`testAvailableWarningOutputsKeepSecondaryActionsVisibleWithoutHover`](../Tests/RecordToTextCoreTests/HistoryPresentationTests.swift)<br>[合成畫面](../dist/acceptance-0.2.2-33/shots/warning-760x680-light.png) |
| Q20 | 未執行 | **缺檔及外部開啟**　缺檔、外改與舊稿狀態已驗。尚未在前景連動 Quick Look、Finder 和使用者預設文字編輯器。 | [`testAvailabilityLookupTreatsMissingPathsAndDirectoriesAsUnavailable`](../Tests/RecordToTextCoreTests/HistoryPresentationTests.swift)<br>[`testLegacyArchiveDoesNotInventActualEngineOrTimestamp`](../Tests/RecordToTextCoreTests/HistoryPresentationTests.swift)<br>[`testLongSearchDraftHistoryAndExclusiveCopies`](../Tests/RecordToTextCoreTests/ReadingDocumentTests.swift)<br>[合成畫面](../dist/acceptance-0.2.2-33/shots/reader-legacy.png) |
| Q21 | 通過 | **視窗、捲動與底欄**　三種尺寸、兩種外觀、長檔名、頂端、中段和 AppKit 實際底端。最後一列與操作可見。範圍為原生內容區。 | [`testNativeWorkspaceStateAndSizeMatrix`](../Tests/RecordToTextCoreTests/WorkspaceNativeVisualTests.swift)<br>[合成畫面](../dist/acceptance-0.2.2-33/shots/scroll-bottom-760x680-light.png) |
| Q22 | 未執行 | **切換閱讀器和返回**　快速換稿、舊播放器停止、遲到結果和窄寬版面已驗。仍待前景拖曳視窗跨過 1,080 pt，核對焦點及實際返回原列。 | [`testLongReaderSwitchSearchAndSilentPlayback`](../Tests/RecordToTextCoreTests/DevelopmentAcceptanceTests.swift)<br>[`testReaderSingleFlightAndLateResponse`](../Tests/RecordToTextCoreTests/DevelopmentAcceptanceTests.swift)<br>[合成畫面](../dist/acceptance-0.2.2-33/shots/reader-1200x900-dark.png) |
| Q23 | 通過 | **搜尋、選文與分頁**　長稿、重複句、emoji、組合字及中英文大小寫。晚到搜尋不移走正在校訂的選文，編輯後仍分頁。 | [`testTimeCoordinatesAndUnicode`](../Tests/RecordToTextCoreTests/ReadingDocumentTests.swift)<br>[`testEditingPinsSelectionAndUsesExactUnicodePageOffsets`](../Tests/RecordToTextCoreTests/ReadingDocumentTests.swift)<br>[`testLongSearchDraftHistoryAndExclusiveCopies`](../Tests/RecordToTextCoreTests/ReadingDocumentTests.swift)<br>[合成畫面](../dist/acceptance-0.2.2-33/shots/reader-760x680-light.png) |
| Q24 | 通過 | **時間定位與偏移**　45:12.500 解析為原音 2,712.5 秒。逾一小時格式與片段偏移另測。靜音 WAV 跳轉以播放時鐘估算，非語音辨識對齊精度。 | [`testReaderJumpsToAbsoluteAstraTurnWithoutReapplyingSliceOffset`](../Tests/RecordToTextCoreTests/ReadingDocumentTests.swift)<br>[`testTimeCoordinatesAndUnicode`](../Tests/RecordToTextCoreTests/ReadingDocumentTests.swift)<br>[`testLongReaderSwitchSearchAndSilentPlayback`](../Tests/RecordToTextCoreTests/DevelopmentAcceptanceTests.swift) |
| Q25 | 未執行 | **另存、寫入與關閉**　已驗證重名副本、撤銷與原稿外改。尚缺校訂副本專用的磁碟滿注入和未存關窗三選項實際操作。 | [`testLongSearchDraftHistoryAndExclusiveCopies`](../Tests/RecordToTextCoreTests/ReadingDocumentTests.swift)<br>[`testAtomicWriteNewNeverReplacesExistingDestination`](../Tests/RecordToTextCoreTests/PersistenceTests.swift) |
| Q26 | 未執行 | **鍵盤和輔助使用**　只測偏好判定、公告規則及高對比外觀。仍需前景鍵盤、VoiceOver、系統高對比、減少動態效果與降低透明度實機驗收。 | [`testMaterialFallsBackForEitherAccessibilityPreference`](../Tests/RecordToTextCoreTests/WorkspaceProgressPresentationTests.swift)<br>[`testAnnouncementChangesForMilestonesAndObservedQuantityNotClockTicks`](../Tests/RecordToTextCoreTests/WorkspaceProgressPresentationTests.swift)<br>[合成畫面](../dist/acceptance-0.2.2-33/shots/warning-760x680-high-contrast-appearance-attempt.png) |

### OpenAI、費用和遷移

| 編號 | 結果 | 測項及觀察 | 對應測試或畫面 |
| --- | --- | --- | --- |
| Q27 | 通過 | **更換服務範圍**　取消、只供新錄音、套用核准工作及重開後的設定一致，單改設定未送音。 | [`testRecipientChangeOnlyAppliesToConfirmedJobsAndSurvivesRelaunch`](../Tests/RecordToTextCoreTests/OpenAIIntegrationTests.swift)<br>[`testEngineChangesExcludeRunningAndCheckpointJobs`](../Tests/RecordToTextCoreTests/AppCredentialMigrationTests.swift) |
| Q28 | 通過 | **單次與批次授權**　本機稿取消 5 秒範圍後改選 1.5 秒。解碼模擬請求驗證時長，確認只附選文。批次新增工作仍要另行確認。 | [`testLocalDraftReviewRequiresActiveSelectionAndSendsOnlyFinalClip`](../Tests/RecordToTextCoreTests/DevelopmentAcceptanceTests.swift)<br>[`testQueueRequiresFreshConsentAndKeepsNewJob`](../Tests/RecordToTextCoreTests/OpenAIPipelineTests.swift)<br>[合成畫面](../dist/acceptance-0.2.2-33/shots/batch-confirm.png) |
| Q29 | 通過 | **音訊報文和附帶資料**　核對端點、MIME、編號檔名、語言、提示、去重及範圍。多行詞彙、過長選段參數在傳送前拒絕。未自行假設供應商未公開的詞彙數量上限。 | [`testScopedRequestAndOffset`](../Tests/RecordToTextCoreTests/AstraReviewTests.swift)<br>[`testSyntheticStandardWireAndPublication`](../Tests/RecordToTextCoreTests/OpenAIPipelineTests.swift)<br>[`testSourceSubstitutionAndInvalidKeywords`](../Tests/RecordToTextCoreTests/OpenAIPipelineTests.swift)<br>[`testBlockedRedirectAndOversizeReviewNeverReachTransport`](../Tests/RecordToTextCoreTests/OpenAIServiceTests.swift)<br>[合成畫面](../dist/acceptance-0.2.2-33/shots/review-confirm-light.png) |
| Q30 | 通過 | **回應與拒答**　允許推理項目，僅採完整助理文字。拒答、截斷、半份 JSON、錯誤型別、額外欄位及不合法空陣列被攔下。 | [`testRejectPartialAndRefusals`](../Tests/RecordToTextCoreTests/AstraReviewTests.swift)<br>[`testAmbiguousOverlappingAndOutOfBounds`](../Tests/RecordToTextCoreTests/AstraReviewTests.swift)<br>[`testBoundaryNestedSchemaAndInvalidTimes`](../Tests/RecordToTextCoreTests/AstraTurnsTests.swift) |
| Q31 | 通過 | **差異採用範圍**　重複、重疊、未知區塊和講者標籤不能直接套用。時間越界停用精確重播。採用和保留分開，另存前驗原稿。 | [`testScopedRequestAndOffset`](../Tests/RecordToTextCoreTests/AstraReviewTests.swift)<br>[`testReviewProtectsSpacedSpeakerLabelsAndTurnTimesEvenForPartialSelections`](../Tests/RecordToTextCoreTests/AstraReviewTests.swift)<br>[`testAmbiguousOverlappingAndOutOfBounds`](../Tests/RecordToTextCoreTests/AstraReviewTests.swift)<br>[`testLongSearchDraftHistoryAndExclusiveCopies`](../Tests/RecordToTextCoreTests/ReadingDocumentTests.swift)<br>[合成畫面](../dist/acceptance-0.2.2-33/shots/review-changes-light.png) |
| Q32 | 通過 | **覆聽單工與取消**　連點及並行啟動被阻擋，取消後晚到的服務回覆未改稿。 | [`testReaderSingleFlightAndLateResponse`](../Tests/RecordToTextCoreTests/DevelopmentAcceptanceTests.swift)<br>[`testLocalDraftReviewRequiresActiveSelectionAndSendsOnlyFinalClip`](../Tests/RecordToTextCoreTests/DevelopmentAcceptanceTests.swift)<br>[合成畫面](../dist/acceptance-0.2.2-33/shots/review-cancel-dark.png) |
| Q33 | 通過 | **一般文字稿**　中英內容與未說出的專名分開，時間來自切段，無自動講者。詞庫回吐另由輸出驗證器拒絕。 | [`testSyntheticStandardWireAndPublication`](../Tests/RecordToTextCoreTests/OpenAIPipelineTests.swift)<br>[`testRejectsLeadingCompleteGlossaryEcho`](../Tests/RecordToTextCoreTests/OutputContractValidatorTests.swift) |
| Q34 | 通過 | **音訊大小界線**　測 899／900／901 秒、內嵌長度超限和 413、audio_too_large。900 秒單聲道 16 kHz 16-bit 解碼估計為 28,800,000 bytes，服務實際解碼待驗。 | [`testBoundaryNestedSchemaAndInvalidTimes`](../Tests/RecordToTextCoreTests/AstraTurnsTests.swift)<br>[`testPrepaidLimitTimeoutAndAudioSizeDoNotLoop`](../Tests/RecordToTextCoreTests/OpenAIIntegrationTests.swift)<br>[`testLongRecordingAndOverlaps`](../Tests/RecordToTextCoreTests/AstraTurnsTests.swift) |
| Q35 | 通過 | **整場話輪與漏時**　合成 3,602 秒，5 次獨立請求。保留插話和跨五分鐘排版邊界的長句，分段標記講者。漏時間降為待核對。 | [`testLongRecordingAndOverlaps`](../Tests/RecordToTextCoreTests/AstraTurnsTests.swift)<br>[`testBoundaryNestedSchemaAndInvalidTimes`](../Tests/RecordToTextCoreTests/AstraTurnsTests.swift) |
| Q36 | 通過 | **錯誤、退避和結果未知**　401、403、404、配額與參數錯誤不自動重送。明確限速按 Retry-After 退避，5xx 和已送逾時不擅自重試。 | [`testRateLimitUnknownAndRedirect`](../Tests/RecordToTextCoreTests/OpenAIServiceTests.swift)<br>[`testPrepaidLimitTimeoutAndAudioSizeDoNotLoop`](../Tests/RecordToTextCoreTests/OpenAIIntegrationTests.swift) |
| Q37 | 通過 | **縮段後續跑**　第 2 段截斷後二分，右段失敗。編解碼重開後只重送右段，各段只合併一次。強制中止與預算另測。 | [`testSplitRightFailureOnlyResendsRight`](../Tests/RecordToTextCoreTests/AstraTurnsTests.swift)<br>[`testProcessExitDuringOpenAIWork`](../Tests/RecordToTextCoreTests/DevelopmentAcceptanceTests.swift)<br>[`testCostAndBudgets`](../Tests/RecordToTextCoreTests/OpenAIServiceTests.swift) |
| Q38 | 通過 | **不相容服務與格式**　拒絕 Google 與 OpenAI 互用檢查點或一般與深度稿混用。保留已核對的 Google 內部續跑。 | [`testRejectChangedSliceMissingSourceAndCrossContractResume`](../Tests/RecordToTextCoreTests/CloudResumeCheckpointTests.swift)<br>[`testManualContinuationAppliesUpdatedCloudBackendAndReusesCompletedVertexCheckpoint`](../Tests/RecordToTextCoreTests/VertexFailoverAndContinuationTests.swift) |
| Q39 | 通過 | **估價和上限**　Decimal 重算一般稿、覆聽、組合和深度稿。輸出用量不重加推理。金額不足零次傳送。實際帳單未知。 | [`testCostAndBudgets`](../Tests/RecordToTextCoreTests/OpenAIServiceTests.swift)<br>[`testPrepaidLimitTimeoutAndAudioSizeDoNotLoop`](../Tests/RecordToTextCoreTests/OpenAIIntegrationTests.swift)<br>[`testScopedRequestAndOffset`](../Tests/RecordToTextCoreTests/AstraReviewTests.swift)<br>[`testAC06_2_CrossPauseResumePreservesPendingDiscardedUsageExactlyOnce`](../Tests/RecordToTextCoreTests/OptimizationSpec20261208Build28Tests.swift)<br>[合成畫面](../dist/acceptance-0.2.2-33/shots/review-budget-light.png) |
| Q40 | 通過 | **隱私與重新導向**　用未啟動的網路工作測試 307 導向被拒。假金鑰、私密測試字串、位置與未選背景分別檢查。工作日誌仍可能含本機路徑和背景。 | [`testBlockedRedirectAndOversizeReviewNeverReachTransport`](../Tests/RecordToTextCoreTests/OpenAIServiceTests.swift)<br>[`testRateLimitUnknownAndRedirect`](../Tests/RecordToTextCoreTests/OpenAIServiceTests.swift)<br>[`testReaderSingleFlightAndLateResponse`](../Tests/RecordToTextCoreTests/DevelopmentAcceptanceTests.swift)<br>[`testExplicitKeysAndRouteScope`](../Tests/RecordToTextCoreTests/OpenAIServiceTests.swift)<br>[`testRecentDiagnosticCopyIsAvailableWithoutLogOrPrivateContent`](../Tests/RecordToTextCoreTests/JobDebugClipboardTests.swift) |
| Q41 | 通過 | **休眠和未存變更**　開啟編輯、寫入副本、覆聽、未存草稿與等待工作寫盤時中止倒數。解除後假服務只收到一次要求，重開不沿用。 | [`testManualDeepQueueConsentSleepAndDisabledHistory`](../Tests/RecordToTextCoreTests/OpenAIIntegrationTests.swift)<br>[`testDelayedJournalAndInteractiveWorkBlockCountdownUntilDurable`](../Tests/RecordToTextCoreTests/AppServiceRecoveryTests.swift)<br>[`testNewJobDuringFinalFlushInvalidatesStaleCallback`](../Tests/RecordToTextCoreTests/QueueCompletionSleepTests.swift) |
| Q42 | 通過 | **舊版資料與回退**　舊結構合成工作和同 ID 摘要、未知服務混入損壞列、較新版本、備份遭改及原子回退。核對工作 ID、狀態、設定與輸出，保留新版目錄。 | [`testUpgradeAcceptsVersionTwoViewsAndRejectsFutureJournal`](../Tests/RecordToTextCoreTests/OpenAIServiceTests.swift)<br>[`testUnknownBackendAndSafeBackup`](../Tests/RecordToTextCoreTests/OpenAIServiceTests.swift)<br>[`testAtomicRollbackPreservesNewerFilesAndRejectsTampering`](../Tests/RecordToTextCoreTests/OpenAIServiceTests.swift) |
| Q43 | 通過 | **執行中強制退出**　三個隔離子程序分別在一般稿、深度稿及選段回覆前退出。重開後零次自動送出，私有音訊清除，已完成部分稿可取回。 | [`testProcessExitDuringOpenAIWork`](../Tests/RecordToTextCoreTests/DevelopmentAcceptanceTests.swift) |
| Q44 | 通過 | **關閉實驗功能**　預設關閉。停用後既有深度工作被攔下，啟用、確認並完成後再停用，成果可讀，重開保留工作 ID。 | [`testManualDeepQueueConsentSleepAndDisabledHistory`](../Tests/RecordToTextCoreTests/OpenAIIntegrationTests.swift) |

<a id="performance"></a>

## 同機效能

比較 `267ffb3` 與 `edd4806`。Apple Silicon，macOS 26.6.2，32 GiB，Release 最佳化並加上測試用 DEBUG 入口。每組各 5 個新 XCTest 程序，兩版交錯，共 20 輪。每輪在 900 × 780 pt 的原生背景視窗預先展開合成歷史，送出 10 次進度更新及 30 次捲動。下表為各組中位數，左為 PR #2，右為這次開發版。

| 指標 | 100 筆歷史 | 500 筆歷史 |
| --- | ---: | ---: |
| 首次可見內容，ms | 496.956 → 404.974（−18.5%） | 639.794 → 525.124（−17.9%） |
| 進度更新到版面完成，ms | 51.178 → 43.658（−14.7%） | 193.609 → 161.894（−16.4%） |
| 捲動同步排版，ms | 107.796 → 105.919（−1.7%） | 290.661 → 226.076（−22.2%） |
| 程序峰值 RSS，MiB | 219.5 → 230.7（+5.1%） | 421.8 → 403.5（−4.3%） |
| 各輪最慢一次進度發布，ms | 0.135 → 0.154（+14.0%） | 0.319 → 0.353（+10.5%） |

**仍有卡頓風險。** 100 筆時單輪最慢進度發布的中位數增加 0.019 ms，量測工具標為可能退步。500 筆的同項數值和兩組的部分指標波動過大。兩版都出現超過 100 ms 的同步區段。500 筆下，各輪記錄的最長同步區段在基準為 1,277–1,292 ms，新版為 1,138–1,155 ms。主要操作與記憶體的中位數在建議增幅範圍內，仍不能據此宣告完整效能驗收通過。

上述首次呈現含建立測試視窗、等待可見內容與繪製點陣圖，無法推斷正式 App 的首次互動時間。更新到排版包含排程等待，RSS 包含 XCTest 及合成資料。[完整彙整](../dist/acceptance-0.2.2-33/perf/summary.md)、[環境與版本](../dist/acceptance-0.2.2-33/perf/manifest.json)及 [20 輪原始數值](../dist/acceptance-0.2.2-33/perf/raw/) 均保留於本機。從原始資料副本執行量測工具的 `--summarize`，重建的 JSON 和 Markdown 均與保存的彙整逐位元組相同。

## 報告核對

2026-12-12 以 WebKit 讀取本機 HTML。1180 與 390 px 寬度均列出 44 筆驗收和 57 張畫面，頁面無水平溢出。只看待驗可篩出 6 筆，搜尋 Q28 命中 1 筆，能跳到 `batch-confirm.png` 並開啟及關閉放大圖。這項檢查只涵蓋報告本身，App 的前景鍵盤及輔助使用仍列在 Q26。

## 可重跑的離線流程

在含上述程式與測試的工作樹執行。若只取得 Git 原始碼，`dist/` 的交付檔案與原始量測需另行取得或重建。使用完整 Xcode、Apple Silicon、Python 3、FFmpeg、ffprobe、OpenCC 及可顯示原生視窗的登入階段。CLI 的 `rg` 須可用。測試中的金鑰儲存與傳輸使用測試替身。這些環境變數只給測試程序，單純更改 HOME 無法隔離正式 App 的 Keychain。

```sh
git status --short --branch
git rev-parse HEAD
git diff --check
git diff --exit-code edd4806 903aaa4 -- Sources Config Package.swift runtime scripts
(
  set -eu
  umask 077
  work=$(mktemp -d /private/tmp/rtt-check.XXXXXXXX)
  mkdir "$work/home" "$work/tmp" "$work/shots"
  export HOME="$work/home" CFFIXED_USER_HOME="$work/home" TMPDIR="$work/tmp/"
  unset OPENAI_API_KEY GEMINI_API_KEY GOOGLE_API_KEY GOOGLE_APPLICATION_CREDENTIALS
  unset R2T_SMOKE_MODELS R2T_SMOKE_AUDIO R2T_SMOKE_PYTHON
  export RECORD_TO_TEXT_UI_SNAPSHOT_DIR="$work/shots"
  printf '測試目錄 %s\n' "$work"
  SKIP_APP_BUNDLE=1 REQUIRE_XCTEST=1 scripts/run-checks.sh
)
```

首次失敗時請先核對版本、工具鏈與測試名稱，不要以跳過 XCTest 代替驗證。打包前另存現有 App、DMG、校驗碼與授權標記，因為打包腳本沿用同名路徑。打包及唯讀檢查見[開發版交付](development-0.2.2-33.md)。

效能使用 PR #2 比較基準，覆寫舊版工具預設的 main 提交。依[量測說明](performance-measurement.md)準備兩個分別位於 `267ffb3` 及 `edd4806` 的乾淨獨立工作樹，以下變數分別指向兩個工作樹的絕對路徑。

```sh
python3 scripts/measure-workspace-performance.py \
  --baseline "$baseline" --baseline-revision 267ffb31c57e096750e8939e05db0fa60c277a36 \
  --candidate "$candidate" --output "$(mktemp -d /private/tmp/rtt-perf.XXXXXXXX)"
```

正式版冷啟動、前景首次可互動時間、全程主執行緒停頓與 App 單獨記憶體仍待實機量測。真實服務的試驗規劃和成本假設見 [服務說明](openai-contracts-2026-12-12.md)。
