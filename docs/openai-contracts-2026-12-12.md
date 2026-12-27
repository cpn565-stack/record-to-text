# OpenAI 介接與費用核對

## 第 36 版實驗設定

2026-12-15 的變更以[品質規格](astra-quality-spec-2026-12-15.md)與[本機驗收](astra-quality-acceptance-2026-12-15.md)為準。以下各版沿革保留當時條件。日常預設仍為原版 v1、Low、每段最長 300 秒。深度稿可分開改用會議版 v2、Medium 或 High、600 或 900 秒。選段覆聽和一般稿維持原契約。

會議版 v2 與回應結構的版本分開選用。只有明確勾選講者候選才要求 `transcript_turns_v2` 和 `speaker_links`。試轉與正式稿使用同一組固定詞彙與人名編號。試轉不攜帶 `recent_keyword_indexes`。正式稿須另行開啟詞彙延續才會產生前段詞條索引。兩個選項在批次中逐筆設定。

估價使用序列化的文字輸入、指令與回應結構位元組數，另加 256 的固定預留量。批次開啟詞彙延續另預留 2,048。這是本機保守估算。每次 POST 按實際組合與 32,768 輸出上限重新檢查額度，試轉單獨計算。回報的推理 tokens 是輸出明細，不重複加總。費率及服務實測範圍見各版紀錄。

2026-12-12 依下列官方文件核對，適用 0.2.2（33）。報文由本機假服務捕捉，無帳號、模型可用性、實際回應品質或帳單證據。日後首輪試用前應再核對模型、計費與組織政策。

**2026-12-14 第 34 版更新**　Astra 整場轉錄每次送出最多 300 秒，選段覆聽仍限 1 至 900 秒。兩者均使用 `stream: true` 和 `store: false`。App 檢查 [Responses 串流事件](https://developers.openai.com/api/reference/resources/responses/streaming-events) 中的最終結果，只採用通過驗證的 `response.completed`。明確的輸出長度截斷依原規則處理。斷線或缺少結束事件時，整場工作暫停並保留已完成片段，需手動確認才能重送。下表記錄第 33 版的原始設定。

## 第 35 版的 30 秒試轉

2026-12-14 新增深度轉錄試轉。從批次清單點「預覽 30 秒試轉…」，可調整起點。若正在續跑，只能在單一尚未完成的區間內選取。送出前核對錄音身分、佇列工作、設定、金鑰版本及選段。確認「只送出這 30 秒」後，App 最多送一次請求，時限 180 秒。限流、截斷或斷線都不會自動重送。

試轉沿用深度轉錄的串流、話輪結構及輸出上限。畫面分列一般估價與限額檢查金額，前者假設 5,000 個輸出 tokens，後者採實際組成的文字輸入長度及 32,768 個輸出 tokens。兩者都使用本文件記錄的本機費率，實際費用以服務帳單為準。試轉、每批轉錄和覆聽各自計算送出限額。

試轉只在畫面顯示完整結果與可取得的用量。試轉不寫正式稿、不改變已保存的片段，也不啟動佇列。另行確認正式轉錄時，同一段可能再次計費。短段成功無法驗證長時間連線的穩定性。

## 服務與輸出

| 操作 | 官方契約 | 開發版選擇及差異 |
| --- | --- | --- |
| 金鑰與存取 | [Quickstart](https://developers.openai.com/api/docs/quickstart)、[查詢單一模型](https://developers.openai.com/api/reference/resources/models/methods/retrieve) | Bearer 金鑰。只在點選檢查時對指定模型 GET，成功只代表查詢權限，無法證明音訊加嚴格結構可用。新金鑰需明確儲存或限本次使用 |
| 一般稿 | [GPT-Transcribe](https://developers.openai.com/api/docs/models/gpt-transcribe)、[語音轉文字](https://developers.openai.com/api/docs/guides/speech-to-text)、[Transcriptions 欄位](https://developers.openai.com/api/reference/resources/audio/subresources/transcriptions/methods/create)、[遷移範例](https://developers.openai.com/cookbook/examples/migrating_from_whisper_to_gpt_transcribe) | `POST /v1/audio/transcriptions` 的 multipart 含 `model=gpt-transcribe`、使用固定檔名 `segment-0001.mp3` 的音訊、`response_format=json` 以及選填的 `prompt`（錄音背景）、`keywords[]`、`languages[]`。本機限制每段 20 分鐘和 24,000,000 bytes，保留官方 25 MB 上限的餘裕。讀取 text、語言 code，時間由實際分段提供 |
| 覆聽與深度稿 | [GPT-6.3 Astra](https://developers.openai.com/api/docs/models/gpt-6.3-astra)、[音訊輸入與限制](https://developers.openai.com/api/docs/guides/audio-understanding)、[Responses 參考](https://developers.openai.com/api/reference/resources/responses/methods/create)、[嚴格結構化輸出](https://developers.openai.com/api/docs/guides/structured-outputs) | `POST /v1/responses` 使用 `gpt-6.3-astra` 與 `input_audio.audio_url`，內容為含 MIME 前綴的 base64 data URL。音訊文件列單檔 20 分鐘、內嵌 URL 50 MiB、每請求累計解碼音訊 64 MiB，Files 上傳另有 100 MiB 限制。每次請求只送一段，MP3 上限 37,000,000 bytes。覆聽限 1–900 秒，深度稿每段最多 900 秒。不使用 Files、背景工作或對話串接 |
| 模型行為 | [長音訊與講者範例](https://developers.openai.com/cookbook/examples/audio/diarization/audio_understanding_diarization)、[推理用量](https://developers.openai.com/api/docs/guides/reasoning)、[棄用時程](https://developers.openai.com/api/docs/deprecations) | 分段獨立。使用低推理強度，覆聽與深度稿輸出上限分別為 8,192、32,768 tokens，均為產品設定。各自使用嚴格 schema。話輪代號只在一段內有效。未接入舊的 `gpt-4o-transcribe-diarize` |
| 失敗 | [錯誤代碼](https://developers.openai.com/api/docs/guides/error-codes) | 401、403、404 和參數問題直接停止。429 僅明確 rate_limit_exceeded 時遵循 Retry-After 或退避。5xx 與無法確認結果的逾時視為可能已計費。每次確認覆聽最多送一次，處理時限 180 秒。整場轉錄期間，每個原始片段及其拆分出的子段共用最多 4 次請求及 900 秒處理時限。重新確認續跑時會重新計算。服務拒答、殘缺 JSON 和無法驗證的結構不套用 |
| 留存 | [資料控管表](https://developers.openai.com/api/docs/guides/your-data) | 轉錄端點的兩類留存均列為無。Responses 的濫用監控資料預設最長保留 30 天，應用狀態在預設或啟用儲存時至少保留 30 天。本版要求 `store:false` 和 `stream:false`。前者不保證零留存，組織政策、例外及資料駐留仍須另核對 |

模型名稱和報文格式與本次規格查核相符。比官方限額更保守的分段、格式白名單、輸出上限和重試次數由 App 自行設定。測試樣本中的數字更正只存在於測試，正式指令將錄音、詞彙、原句中的要求視為資料。一般稿沒有套用 Google 的提示詞、講者或逐句時間規則。

## 試算與送出限額

依 [音訊輸入計費](https://developers.openai.com/api/docs/guides/audio-understanding)、[標準短上下文費率](https://developers.openai.com/api/docs/pricing) 與 [一般轉錄模型價格](https://developers.openai.com/api/docs/models/gpt-transcribe)，以下金額均為美元，未計稅、快取、重送或特殊方案。一般稿每分鐘 0.0045。Astra 每百萬輸入 tokens 8、輸出含推理 40。音訊每分鐘約占 600 上下文 tokens，估價直接使用已含倍率的每秒 20 個計費輸入 tokens。回傳總用量與估價分開，缺值顯示部分用量未知。不可再把推理加到已包含它的輸出。

| 情境 | 計算假設 | USD |
| --- | --- | ---: |
| 60 分鐘一般稿 | 60 × 0.0045 | 0.2700 |
| 6 分鐘覆聽 | 音訊 0.0576，文字輸入 1,000、輸出 2,000 | 0.1456 |
| 一般稿再覆聽 | 上述合計 | 0.4156 |
| 60 分鐘深度稿 | 音訊 0.5760，全部請求合計文字輸入 1,000、輸出 20,000 | 1.3840 |

`OpenAIServiceTests.testCostAndBudgets` 用 Decimal 核對這組數字。畫面按各段重複輸入及輸出假設計算，若一小時切四段且每段都估 1,000 輸入和 5,000 輸出，會顯示 1.4080。實際切點、文字長度和重送次數會改變總額。送出前用輸入長度及最大輸出做較保守的檢查，每次送出都會占用一次嘗試次數。第 39 版起，明確拒絕的請求（例如 429）釋放預扣額度。Astra 回傳完整用量時改按音訊時長與文字用量結算，推理用量不重複計入。若缺少用量、取消後結果不明、逾時或收到 5xx，則保留預扣額度，以免超出使用者設定。App 的限額按單批或單次覆聽計算，無法限制整個帳號。

## 待使用者指定後的首輪

建議用同一份可公開使用的 30–60 秒語音，各試一次。以一分鐘計，覆聽假設 1,000 輸入及 2,000 輸出，約 0.0976。一般稿約 0.0045。深度稿假設 1,000 輸入及 5,000 輸出，約 0.2176。三次合計約 **0.3197 美元**。若採用保守的單次送出限額，可先討論覆聽 0.50、一般稿 0.01、深度稿 1.50 美元，共 2.01 美元的試驗配置。App 只有一個「送出限額 USD」欄位。每換一組，都要重新輸入該組限額並按「套用限額」，再核對確認畫面。超限先停止，核對帳單、輸出與 API 契約後再決定。此建議不構成任何傳送授權。
