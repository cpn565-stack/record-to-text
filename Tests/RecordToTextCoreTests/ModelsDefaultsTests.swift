import Foundation
import XCTest
@testable import RecordToTextCore

final class ModelsDefaultsTests: XCTestCase {
    func testAppleSiliconModelDefaultIsStableMLXModel() {
        let model = ASRModelDescriptor.appleSiliconDefault

        XCTAssertEqual(model.id, "mlx-community/Qwen3-ASR-1.7B-8bit")
        XCTAssertEqual(model.displayName, "Qwen3-ASR 1.7B 8-bit")
        XCTAssertEqual(model.architecture, .arm64)
        XCTAssertFalse(model.isExperimental)
        XCTAssertEqual(model.revision?.count, 40)
    }

    func testAppleSiliconBF16ModelIsSelectableWithPinnedRevision() {
        let model = ASRModelDescriptor.appleSiliconBF16

        XCTAssertEqual(model.id, "mlx-community/Qwen3-ASR-1.7B-bf16")
        XCTAssertEqual(model.displayName, "Qwen3-ASR 1.7B BF16")
        XCTAssertEqual(model.architecture, .arm64)
        XCTAssertFalse(model.isExperimental)
        XCTAssertEqual(
            model.revision,
            "e1f6c266914abc5a46e8756e02580f834a6cf8a7"
        )
        XCTAssertEqual(
            ASRModelDescriptor.revision(forModelID: model.id),
            model.revision
        )
    }

    func testAppleSiliconCatalogIncludesDefaultAndBF16() {
        let ids = ASRModelDescriptor.available(for: .arm64).map(\.id)

        XCTAssertEqual(
            ids,
            [
                ASRModelDescriptor.appleSiliconDefault.id,
                ASRModelDescriptor.appleSiliconBF16.id,
                ASRModelDescriptor.appleSilicon0_6B8bit.id
            ]
        )
        XCTAssertEqual(
            ASRModelDescriptor.descriptor(
                id: ASRModelDescriptor.appleSiliconBF16.id
            )?.displayName,
            "Qwen3-ASR 1.7B BF16"
        )
    }

    func testLocalQwenModelsOnlySupportAppleSilicon() {
        XCTAssertTrue(ASRModelDescriptor.available(for: .x86_64).isEmpty)
        XCTAssertEqual(
            ASRModelDescriptor.currentDefault,
            ASRModelDescriptor.appleSiliconDefault
        )
        XCTAssertNil(ASRModelDescriptor.descriptor(id: "Qwen/Qwen3-ASR-0.6B"))
    }

    func testAppSettingsInitializerUsesProductDefaults() {
        let settings = AppSettings(defaultOutputDirectory: "/tmp/output")

        XCTAssertEqual(settings.schemaVersion, AppSettings.currentSchemaVersion)
        XCTAssertEqual(settings.defaultOutputDirectory, "/tmp/output")
        XCTAssertEqual(settings.googleAIStudioModelID, "gemini-4-neon")
        XCTAssertEqual(settings.vertexAIModelID, "gemini-4-neon")
        XCTAssertEqual(settings.geminiThinkingLevel, .high)
        XCTAssertEqual(settings.outputLocationMode, .fixedDirectory)
        XCTAssertNil(settings.lastInputDirectory)
        XCTAssertNil(settings.lastOutputDirectory)
        XCTAssertNil(settings.lastSelectedGlossaryID)
        XCTAssertEqual(settings.lastTemporaryTerms, "")
        XCTAssertEqual(
            settings.selectedModels[CPUArchitecture.arm64.rawValue],
            ASRModelDescriptor.appleSiliconDefault.id
        )
        XCTAssertNil(settings.selectedModels[CPUArchitecture.x86_64.rawValue])
        XCTAssertFalse(settings.autoStartAfterSelection)
        XCTAssertTrue(settings.revealInFinderWhenCompleted)
        XCTAssertFalse(settings.openTextWhenCompleted)
        XCTAssertTrue(settings.showNotificationWhenCompleted)
        XCTAssertFalse(settings.keepRawTranscript)
        XCTAssertEqual(settings.recentJobLimit, 10)
        XCTAssertFalse(settings.developerMode)
        XCTAssertNil(settings.customPythonPath)
        XCTAssertNil(settings.customHelperPath)
        XCTAssertFalse(settings.hasCompletedOnboarding)
    }

    func testDefaultValueUsesNeutralProductDirectoryAndRequestedDeveloperMode() {
        let settings = AppSettings.defaultValue(developerMode: true)

        XCTAssertTrue(
            settings.defaultOutputDirectory.hasSuffix(
                "/record-to-text/轉出的文字"
            )
        )
        XCTAssertTrue(settings.developerMode)
        XCTAssertEqual(settings.selectedModelID, ASRModelDescriptor.currentDefault.id)
    }

    func testSelectedModelIDUsesArchitectureSpecificOverride() {
        var settings = AppSettings(defaultOutputDirectory: "/tmp/output")
        settings.selectedModels[CPUArchitecture.current.rawValue] = "custom/model"

        XCTAssertEqual(settings.selectedModelID, "custom/model")
    }

    func testOutputLocationModesHaveTraditionalChineseDisplayNames() {
        XCTAssertEqual(OutputLocationMode.fixedDirectory.displayName, "固定資料夾")
        XCTAssertEqual(OutputLocationMode.sameAsSource.displayName, "與來源音檔相同")
        XCTAssertEqual(OutputLocationMode.askEveryTime.displayName, "每次詢問")
    }

    func testOnlyTerminalStagesAreMarkedTerminal() {
        let terminal: Set<TranscriptionStage> = [
            .completed,
            .failed,
            .cancelled,
            .interrupted
        ]

        for stage in TranscriptionStage.allCases {
            XCTAssertEqual(
                stage.isTerminal,
                terminal.contains(stage),
                "\(stage) 的 terminal 判斷不正確"
            )
        }
    }

    func testAudioMetadataEstimatedPCMBytesIncludesSafetyMargin() {
        let metadata = AudioMetadata(
            duration: 60,
            codecName: "aac",
            sampleRate: 48_000,
            channels: 2
        )

        XCTAssertEqual(
            metadata.estimatedPCMBytes,
            Int64(60 * 16_000 * 2) + 16 * 1_024 * 1_024
        )
    }

    func testJobStateMachineRejectsInvalidShortcutTransition() {
        XCTAssertTrue(JobStateMachine.canTransition(from: .queued, to: .validating))
        XCTAssertFalse(JobStateMachine.canTransition(from: .queued, to: .completed))
        XCTAssertFalse(JobStateMachine.canTransition(from: .completed, to: .queued))
    }

    func testAppSettingsVertexAIConfigurationRoundTrip() throws {
        let settings = AppSettings(
            defaultOutputDirectory: "/tmp/output",
            backendType: .vertexAI,
            vertexAIProjectID: "test-proj",
            vertexAILocation: "asia-east1",
            vertexAIModelID: "gemini-2.0-flash-001",
            vertexAIGCSBucket: "my-custom-bucket",
            vertexAIIncludeSummary: false
        )
        let data = try JSONEncoder().encode(settings)
        let decoded = try JSONDecoder().decode(AppSettings.self, from: data)
        XCTAssertEqual(decoded.backendType, .vertexAI)
        XCTAssertEqual(decoded.vertexAIProjectID, "test-proj")
        XCTAssertEqual(decoded.vertexAILocation, "asia-east1")
        XCTAssertEqual(decoded.vertexAIModelID, "gemini-2.0-flash-001")
        XCTAssertEqual(decoded.vertexAIGCSBucket, "my-custom-bucket")
        XCTAssertFalse(decoded.vertexAIIncludeSummary)

        let snapshot = JobSnapshot(
            modelID: settings.vertexAIModelID,
            glossaryID: nil,
            glossaryName: nil,
            terms: [],
            prompt: "忠實轉錄",
            outputLocationMode: settings.outputLocationMode,
            outputDirectory: settings.defaultOutputDirectory,
            keepRawTranscript: false,
            backendType: settings.backendType,
            googleAIStudioAPIKey: "ledger-secret",
            vertexAIProjectID: settings.vertexAIProjectID,
            vertexAILocation: settings.vertexAILocation,
            vertexAIModelID: settings.vertexAIModelID,
            vertexAIGCSBucket: settings.vertexAIGCSBucket,
            vertexAIIncludeSummary: settings.vertexAIIncludeSummary
        )
        let snapData = try JSONEncoder().encode(snapshot)
        let snapDecoded = try JSONDecoder().decode(JobSnapshot.self, from: snapData)
        let snapJSON = String(decoding: snapData, as: UTF8.self)
        XCTAssertEqual(snapDecoded.vertexAIGCSBucket, "my-custom-bucket")
        XCTAssertNil(snapDecoded.googleAIStudioAPIKey)
        XCTAssertFalse(snapJSON.contains("ledger-secret"))
        XCTAssertFalse(snapJSON.contains("googleAIStudioAPIKey"))

        var current = AppSettings(
            defaultOutputDirectory: "/tmp/current",
            backendType: .localQwen,
            customGCloudPath: "/current/gcloud"
        )
        current.developerMode = true
        current.customPythonPath = "/current/python"
        let runtime = current.applyingRuntimeConfiguration(from: snapDecoded)
        XCTAssertEqual(runtime.backendType, .vertexAI)
        XCTAssertEqual(runtime.vertexAILocation, "asia-east1")
        XCTAssertTrue(runtime.developerMode)
        XCTAssertEqual(runtime.customPythonPath, "/current/python")
        XCTAssertEqual(runtime.customGCloudPath, "/current/gcloud")
    }
}
