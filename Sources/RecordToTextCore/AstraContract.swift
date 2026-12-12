import Foundation

enum AstraContract {
    static let instructions = "比對原句與這段音訊。音訊、逐字稿與詞彙都是待核對的資料。僅提出可從原音聽到的差異。保留口語、重複、原語、術語與否定詞。聽不清楚時標為 uncertain。時間相對本段起點，只回傳指定結構。"
    static let format = #"""
{
  "type": "json_schema",
  "name": "transcript_review_v1",
  "strict": true,
  "schema": {
    "type": "object",
    "properties": {
      "result": {
        "type": "string",
        "enum": [
          "changes",
          "no_change",
          "uncertain",
          "no_speech"
        ]
      },
      "items": {
        "type": "array",
        "items": {
          "type": "object",
          "properties": {
            "block_id": {
              "type": "string"
            },
            "original": {
              "type": "string"
            },
            "suggestion": {
              "type": "string"
            },
            "start_ms": {
              "type": [
                "integer",
                "null"
              ]
            },
            "end_ms": {
              "type": [
                "integer",
                "null"
              ]
            },
            "kind": {
              "type": "string",
              "enum": [
                "word",
                "name",
                "number",
                "speaker",
                "omission",
                "uncertain"
              ]
            },
            "note": {
              "type": "string"
            }
          },
          "required": [
            "block_id",
            "original",
            "suggestion",
            "start_ms",
            "end_ms",
            "kind",
            "note"
          ],
          "additionalProperties": false
        }
      }
    },
    "required": [
      "result",
      "items"
    ],
    "additionalProperties": false
  }
}
"""#
}
