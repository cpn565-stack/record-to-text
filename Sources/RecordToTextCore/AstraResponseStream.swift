import Foundation

/// Responses sends a full response object with its terminal event. Deltas can
/// contain incomplete JSON or unverified text and never enter a checkpoint.
final class AstraResponseStream {
    private(set) var terminal: Data?
    private(set) var receivedBytes: Int = 0
    private var responseID: String?
    private let limits: GeminiStreamingLimits
    private lazy var framing = GeminiSSEParser(limits: limits) { [weak self] data in
        try self?.consume(data)
    }
    var eventCount: Int { framing.dispatchedEventCount }

    init(limits: GeminiStreamingLimits = .default) {
        self.limits = limits
    }

    func append(_ chunk: Data) throws {
        do {
            try framing.append(chunk)
        } catch is GeminiSSEError {
            throw failure(.invalidResponse)
        }
    }

    /// Splits a raw `Data` chunk at CR/LF boundaries and feeds lines to the SSE
    /// parser, stopping immediately once a terminal event arrives so trailing
    /// `[DONE]` markers are not dispatched as extra events.
    func appendChunk(_ chunk: Data) throws -> Data? {
        var cursor = chunk.startIndex
        while cursor < chunk.endIndex {
            let sliceEnd: Data.Index
            if let newlineIndex = chunk[cursor...].firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
                sliceEnd = chunk.index(after: newlineIndex)
            } else {
                sliceEnd = chunk.endIndex
            }
            let slice = chunk[cursor..<sliceEnd]
            receivedBytes += slice.count
            try append(slice)
            cursor = sliceEnd
            if let body = terminal {
                return body
            }
        }
        return terminal
    }

    func finish() throws -> Data {
        do {
            try framing.finish()
        } catch GeminiSSEError.incompleteEventAtEOF {
            throw failure(.incompleteStream)
        } catch {
            throw failure(.invalidResponse)
        }
        guard let terminal else {
            throw failure(.incompleteStream)
        }
        return terminal
    }

    private func failure(_ category: CloudFailureDiagnostic.Category) -> OpenAIResultUnknown {
        .init(diagnostic: .init(category: category, stage: .generation))
    }

    private func consume(_ payload: String) throws {
        if payload == "[DONE]" {
            guard terminal != nil else {
                throw failure(.incompleteStream)
            }
            return
        }
        guard terminal == nil,
              let event = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
              let type = event["type"] as? String else {
            throw failure(.invalidResponse)
        }
        switch type {
        case "response.failed", "error":
            // Server diagnostics can echo input. Do not copy a raw message.
            throw failure(.serverError)
        case "response.created", "response.completed", "response.incomplete":
            guard let response = event["response"] as? [String: Any] else {
                throw failure(.invalidResponse)
            }
            let id = response["id"] as? String
            if let responseID, id != responseID {
                throw failure(.invalidResponse)
            }
            if type == "response.created" {
                responseID = id
                return
            }
            // Only an explicit incomplete response can trigger the existing
            // output-limit split. A lost connection must never auto-resend.
            guard let status = response["status"] as? String,
                  type == "response." + status,
                  let body = try? JSONSerialization.data(withJSONObject: response),
                  body.count <= limits.maxPublishableTextBytes else {
                throw failure(.invalidResponse)
            }
            terminal = body
        default:
            break
        }
    }
}
