# OpenAI 介接與費用核對

2026-12-12 依下列官方文件核對，適用 0.2.2（33）。報文由本機假服務捕捉，無帳號、模型可用性、實際回應品質或帳單證據。日後首輪試用前應再核對模型、計費與組織政策。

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

`OpenAIServiceTests.testCostAndBudgets` 用 Decimal 核對這組數字。畫面按各段重複輸入及輸出假設計算，若一小時切四段且每段都估 1,000 輸入和 5,000 輸出，會顯示 1.4080。實際切點、文字長度和重送次數會改變總額。送出前用輸入長度及最大輸出做較保守的檢查，每次送出均占用額度。取消、失敗或重新確認時，先前已送出的成本可能仍在帳單上。App 的限額按單批或單次覆聽計算，無法限制整個帳號。

## 待使用者指定後的首輪

建議用同一份可公開使用的 30–60 秒語音，各試一次。以一分鐘計，覆聽假設 1,000 輸入及 2,000 輸出，約 0.0976。一般稿約 0.0045。深度稿假設 1,000 輸入及 5,000 輸出，約 0.2176。三次合計約 **0.3197 美元**。若採用保守的單次送出限額，可先討論覆聽 0.50、一般稿 0.01、深度稿 1.50 美元，共 2.01 美元的試驗配置。App 只有一個「送出限額 USD」欄位。每換一組，都要重新輸入該組限額並按「套用限額」，再核對確認畫面。超限先停止，核對帳單、輸出與 API 契約後再決定。此建議不構成任何傳送授權。
