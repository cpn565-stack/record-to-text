import Foundation
import XCTest
@testable import RecordToTextCore

final class GeminiBackendObservabilityTests: XCTestCase {
    func testRemovedLegacyModelsMigrateToNeonWhilePreservingV2CustomIDsAndHistoricalSnapshots() throws {
        for retired in ["gemini-3.5-transcribe", "gemini-3.8-flash", "gemini-3.7-flash", "gemini-3.6-flash", "gemini-3.1-pro-preview"] {
            let legacySettingsJSON = Data(
                #"{"schemaVersion":1,"defaultOutputDirectory":"/tmp/output","googleAIStudioModelID":"\#(retired)","vertexAIModelID":"\#(retired)","cloudFallbackPolicy":"flashOnly"}"#.utf8
            )
            let restoredSettings = try JSONDecoder().decode(AppSettings.self, from: legacySettingsJSON)
            XCTAssertEqual(restoredSettings.schemaVersion, AppSettings.currentSchemaVersion)
            XCTAssertEqual(restoredSettings.googleAIStudioModelID, "gemini-4-neon")
            XCTAssertEqual(restoredSettings.vertexAIModelID, "gemini-4-neon")
            XCTAssertEqual(restoredSettings.cloudFallbackPolicy, .disabled)
        }

        // Schema v2 preserves explicit custom model IDs entered after migration.
        let v2CustomJSON = Data(
            #"{"schemaVersion":2,"defaultOutputDirectory":"/tmp/output","googleAIStudioModelID":"gemini-3.8-flash","vertexAIModelID":"gemini-4-hydrogen"}"#.utf8
        )
        let restoredV2 = try JSONDecoder().decode(AppSettings.self, from: v2CustomJSON)
        XCTAssertEqual(restoredV2.googleAIStudioModelID, "gemini-3.8-flash")
        XCTAssertEqual(restoredV2.vertexAIModelID, "gemini-4-hydrogen")

        // Transcribe has no backend transport anymore so it always migrates,
        // whereas historical 3.x snapshots keep their original provenance.
        let transcribeSnapshot = JobSnapshot(
            modelID: "unused",
            glossaryID: nil,
            glossaryName: nil,
            terms: [],
            prompt: "",
            outputLocationMode: .fixedDirectory,
            outputDirectory: "/tmp",
            keepRawTranscript: false,
            backendType: .vertexAI,
            googleAIStudioModelID: "gemini-3.5-transcribe",
            vertexAIModelID: "gemini-3.5-transcribe"
        )
        XCTAssertEqual(transcribeSnapshot.googleAIStudioModelID, "gemini-4-neon")
        XCTAssertEqual(transcribeSnapshot.vertexAIModelID, "gemini-4-neon")

        let historicalSnapshot = JobSnapshot(
            modelID: "unused",
            glossaryID: nil,
            glossaryName: nil,
            terms: [],
            prompt: "",
            outputLocationMode: .fixedDirectory,
            outputDirectory: "/tmp",
            keepRawTranscript: false,
            backendType: .googleAIStudio,
            googleAIStudioModelID: "gemini-3.8-flash",
            vertexAIModelID: "gemini-3.7-flash"
        )
        XCTAssertEqual(historicalSnapshot.googleAIStudioModelID, "gemini-3.8-flash")
        XCTAssertEqual(historicalSnapshot.vertexAIModelID, "gemini-3.7-flash")
    }

    func testCloudSegmentLimitUsesStandardTwentyMinuteWindow() throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = ApplicationPaths(root: root)
        let runtime = RuntimeEnvironment.candidate(paths: paths,
            settings: AppSettings.defaultValue(developerMode: true), bundledHelperURL: nil)
        let engine = TranscriptionEngine(runtime: runtime, paths: paths)
        for (backend, model) in [(ASRBackendType.googleAIStudio, "gemini-4-hydrogen"),
                                 (.vertexAI, "gemini-3.8-flash")] {
            let snapshot = JobSnapshot(modelID: "unused", glossaryID: nil, glossaryName: nil,
                terms: [], prompt: "", outputLocationMode: .fixedDirectory, outputDirectory: root.path,
                keepRawTranscript: false, backendType: backend, googleAIStudioModelID: model, vertexAIModelID: model)
            let job = TranscriptionJob(sourcePath: "/tmp/source.wav", snapshot: snapshot)
            XCTAssertEqual(engine.cloudSegmentLimit(for: job), 1_200.0)
        }
    }

    func testQuickArgonSelectionPersistsWithoutChangingTranscriptPreferences() throws {
        var original = AppSettings(defaultOutputDirectory: "/tmp/output")
        original.googleAIStudioModelID = "gemini-4-argon"
        original.geminiThinkingLevel = .medium
        original.keepRawTranscript = true
        for choice in [QuickTranscriptionChoice.aiStudioGemini4Argon, .vertexGemini4Argon] {
            let selected = choice.applying(to: original)
            let restored = try JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(selected))
            XCTAssertTrue(choice.matches(restored))
            XCTAssertEqual(restored.geminiThinkingLevel, .medium)
            XCTAssertEqual(restored.keepRawTranscript, original.keepRawTranscript)
            XCTAssertEqual(restored.outputLocationMode, original.outputLocationMode)
            XCTAssertEqual(restored.defaultOutputDirectory, original.defaultOutputDirectory)
            XCTAssertEqual(restored.vertexAIIncludeSummary, original.vertexAIIncludeSummary)
            XCTAssertFalse(QuickTranscriptionChoice.qwen3ASR1_7BBF16.matches(restored))
        }
    }

    func testNetworkRetryClassificationDoesNotRetryPermanentErrorsOrCancellation() {
        for code in [URLError.timedOut, .networkConnectionLost, .notConnectedToInternet,
                     .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed] {
            XCTAssertTrue(GeminiTransportHelper.isTransientNetworkFailure(URLError(code)))
        }
        for code in [URLError.cancelled, .badURL, .secureConnectionFailed, .userAuthenticationRequired] {
            XCTAssertFalse(GeminiTransportHelper.isTransientNetworkFailure(URLError(code)))
        }
        XCTAssertFalse(GeminiTransportHelper.isTransientNetworkFailure(NSError(domain: "other", code: -1001)))
        XCTAssertTrue(GeminiTransportHelper.isNetworkCancellation(URLError(.cancelled)))
    }

    func testTranscriptionOutputBudgetKeepsUnknownModelsConservative() {
        for model in ["gemini-3.6-flash", "gemini-3.7-flash", "gemini-3.8-flash"] {
            XCTAssertEqual(GeminiGenerationConfig.transcriptionOutputTokens(modelID: model), 65_536)
        }
        XCTAssertEqual(GeminiGenerationConfig.transcriptionOutputTokens(modelID: "custom-model"), 16_384)
        XCTAssertEqual(GeminiGenerationConfig.transcriptionOutputTokens(modelID: "gemini-4-argon"), 32_768)
        XCTAssertEqual(GeminiGenerationConfig.transcriptionOutputTokens(modelID: "gemini-4-carbon"), 32_768)
    }

    func testArgonSupportKeepsOtherModelTimeoutsAndUnknownCapabilities() {
        for model in ["gemini-3.8-flash", "custom-model"] {
            XCTAssertEqual(GeminiGenerationConfig.requestTimeout(modelID: model), 300)
            XCTAssertEqual(GeminiGenerationConfig.segmentBudget(modelID: model), .seconds(900))
        }
        XCTAssertEqual(GeminiGenerationConfig.segmentBudget(modelID: "gemini-4-argon"), .seconds(1_800))
        XCTAssertEqual(GeminiGenerationConfig.segmentBudget(modelID: "gemini-4-carbon"), .seconds(1_800))
        XCTAssertNil(GeminiGenerationConfig.make(maxOutputTokens: 16_384,
            modelID: "custom-model", thinkingLevel: .high)["thinkingConfig"])
        let usage = CloudUsageMetadata(promptTokenCount: 1_000, candidatesTokenCount: 100,
            thoughtsTokenCount: 200, totalTokenCount: 1_300)
        XCTAssertNil(usage.estimatedCostUSD(modelID: "gemini-4-argon"))
        XCTAssertNil(usage.estimatedCostUSD(modelID: "gemini-4-carbon"))
        XCTAssertEqual(usage.summaryDisplay(modelID: "gemini-4-argon"), "1.3k tokens (思考 200)")
        XCTAssertEqual(usage.summaryDisplay(modelID: "gemini-4-carbon"), "1.3k tokens (思考 200)")
    }

    func testMetadataParserCapturesModelVersionResponseAndUsage() throws {
        let data = Data(
            #"{"modelVersion":"gemini-3.7-flash-202608","responseId":"resp-123","usageMetadata":{"promptTokenCount":120,"cachedContentTokenCount":20,"candidatesTokenCount":50,"thoughtsTokenCount":12,"totalTokenCount":182,"trafficType":"ON_DEMAND"}}"#.utf8
        )
        let metadata = GeminiResponseMetadataParser.makeMetadata(
            from: data,
            requestedModelID: "gemini-3.7-flash",
            effectiveModelID: "gemini-3.6-flash",
            retryCount: 4,
            fallbackReason: "HTTP 503",
            thinkingLevel: .low,
            latencySeconds: 3.5
        )

        XCTAssertEqual(metadata.modelVersion, "gemini-3.7-flash-202608")
        XCTAssertEqual(metadata.responseID, "resp-123")
        XCTAssertEqual(metadata.retryCount, 4)
        XCTAssertEqual(metadata.thinkingLevel, .low)
        XCTAssertEqual(metadata.usage?.thoughtsTokenCount, 12)
        XCTAssertEqual(metadata.usage?.totalTokenCount, 182)
        XCTAssertTrue(metadata.usedFallback)
    }

    func testRetryPolicyUsesExponentialBackoffJitterAndRetryInfo() {
        XCTAssertEqual(
            GeminiTransportHelper.RetryPolicy.backoffSeconds(
                forAttempt: 1,
                jitterFraction: 0
            ),
            1
        )
        XCTAssertEqual(
            GeminiTransportHelper.RetryPolicy.backoffSeconds(
                forAttempt: 3,
                jitterFraction: 0
            ),
            4
        )
        XCTAssertEqual(
            GeminiTransportHelper.RetryPolicy.backoffSeconds(
                forAttempt: 2,
                retryAfterSeconds: 9,
                jitterFraction: 0
            ),
            9
        )
        for status in [408, 429, 500, 502, 503, 504] {
            XCTAssertTrue(
                GeminiTransportHelper.RetryPolicy
                    .isRetryableStatusCode(status)
            )
        }
        XCTAssertFalse(
            GeminiTransportHelper.RetryPolicy.isRetryableStatusCode(403)
        )
    }

    func testRetryInfoAndDailyQuotaClassification() throws {
        let url = try XCTUnwrap(URL(string: "https://example.test"))
        let response = HTTPURLResponse(
            url: url,
            statusCode: 429,
            httpVersion: nil,
            headerFields: nil
        )!
        let retryData = Data(
            #"{"error":{"details":[{"@type":"type.googleapis.com/google.rpc.RetryInfo","retryDelay":"7.5s"}]}}"#.utf8
        )
        XCTAssertEqual(
            GeminiTransportHelper.retryAfterSeconds(
                response: response,
                data: retryData
            ),
            7.5
        )
        XCTAssertTrue(
            GeminiTransportHelper.isDailyQuotaExceeded(
                data: Data(#"{"quotaId":"GenerateRequestsPerDay"}"#.utf8),
                message: "quota exhausted"
            )
        )
        XCTAssertFalse(
            GeminiTransportHelper.isDailyQuotaExceeded(
                data: Data(),
                message: "rate limit exceeded per minute"
            )
        )
    }

    func testFallbackDefaultsOffAndMayBeExplicitlyEnabled() {
        XCTAssertEqual(
            GoogleAIStudioBackend.Configuration.default.fallbackPolicy,
            .disabled
        )
        XCTAssertEqual(
            VertexAIGeminiBackend.Configuration.default.fallbackPolicy,
            .disabled
        )
        XCTAssertEqual(
            GoogleAIStudioBackend.Configuration(
                fallbackPolicy: .flashOnly
            ).fallbackPolicy,
            .flashOnly
        )
    }

    func testGeminiTransportHelperDetectsPOSIX40AndNestedUnderlyingErrors() {
        let directPOSIX40 = NSError(
            domain: NSPOSIXErrorDomain,
            code: 40,
            userInfo: [NSLocalizedDescriptionKey: "Message too long"]
        )
        let directPOSIX2 = NSError(domain: NSPOSIXErrorDomain, code: 2, userInfo: [:])
        let cfStream40 = NSError(
            domain: "kCFErrorDomainCFNetwork",
            code: -1005,
            userInfo: [
                "_kCFStreamErrorCodeKey": 40,
                "_kCFStreamErrorDomainKey": 1
            ]
        )
        let wrappedPOSIX40 = NSError(
            domain: NSURLErrorDomain,
            code: NSURLErrorCannotConnectToHost,
            userInfo: [NSUnderlyingErrorKey: directPOSIX40]
        )
        let nestedWrapped = NSError(
            domain: "CustomDomain",
            code: 999,
            userInfo: [NSUnderlyingErrorKey: wrappedPOSIX40]
        )

        XCTAssertTrue(GeminiTransportHelper.isPOSIXMessageTooLarge(directPOSIX40))
        XCTAssertFalse(GeminiTransportHelper.isPOSIXMessageTooLarge(directPOSIX2))
        XCTAssertTrue(GeminiTransportHelper.isPOSIXMessageTooLarge(cfStream40))
        XCTAssertTrue(GeminiTransportHelper.isPOSIXMessageTooLarge(wrappedPOSIX40))
        XCTAssertTrue(GeminiTransportHelper.isPOSIXMessageTooLarge(nestedWrapped))
    }

    func testGeminiTransportHelperTemporaryRequestFileUsesTightPermissions() throws {
        let testData = Data("{\"test\":\"gemini_transport_payload\"}".utf8)
        let tempURL = try GeminiTransportHelper.writeTemporaryRequestFile(
            data: testData,
            prefix: "xctest_req"
        )
        defer { try? FileManager.default.removeItem(at: tempURL) }

        XCTAssertTrue(FileManager.default.fileExists(atPath: tempURL.path))
        XCTAssertEqual(try Data(contentsOf: tempURL), testData)
        let fileAttrs = try FileManager.default.attributesOfItem(atPath: tempURL.path)
        let dirAttrs = try FileManager.default.attributesOfItem(
            atPath: tempURL.deletingLastPathComponent().path
        )
        XCTAssertEqual((fileAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual((dirAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o700)
    }

    func testTransportMessageTooLargeProvidesExplicitChannelDiagnosticText() {
        let vertexError = VertexAIError.transportMessageTooLarge.localizedDescription
        let aiStudioError = GoogleAIStudioError.transportMessageTooLarge.localizedDescription

        XCTAssertTrue(vertexError.contains("傳輸通道"))
        XCTAssertTrue(vertexError.contains("不是音檔超過 Gemini 時長上限"))
        XCTAssertFalse(vertexError.contains("無法完成作業。訊息太長"))
        XCTAssertTrue(aiStudioError.contains("傳輸通道"))
        XCTAssertTrue(aiStudioError.contains("不是音檔超過 Gemini 時長上限"))
    }
}
