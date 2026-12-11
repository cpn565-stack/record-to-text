import XCTest
@testable import RecordToTextApp
@testable import RecordToTextCore

final class JobFailurePresentationTests: XCTestCase {
    func testHTTPAuthenticationAndAccessFailuresHaveDifferentGuidance() {
        let unauthorized = JobFailurePresentation.resolve(
            diagnostic: .init(category: .authentication, stage: .auth, httpStatus: 401),
            fallbackMessage: "original 401"
        )
        let forbidden = JobFailurePresentation.resolve(
            diagnostic: .init(category: .authentication, stage: .generation, httpStatus: 403),
            fallbackMessage: "original 403"
        )
        XCTAssertTrue(unauthorized.title.contains("需要更新"))
        XCTAssertEqual(unauthorized.action, .settings)
        XCTAssertNotEqual(unauthorized.title, forbidden.title)
        XCTAssertEqual(forbidden.action, .settings)
        XCTAssertTrue(forbidden.guidance?.contains("詳細原因需依 Google 回應確認") == true)
        XCTAssertFalse(forbidden.guidance?.contains("roles/") == true, "A 403 must not assert a specific IAM role is missing")
    }

    func testRateLimitGuidanceDoesNotOfferNewAutomaticRetry() {
        let presentation = JobFailurePresentation.resolve(
            diagnostic: .init(category: .rateLimited, stage: .generation, httpStatus: 429),
            fallbackMessage: "original"
        )
        XCTAssertTrue(presentation.title.contains("服務忙碌或配額"))
        XCTAssertNil(presentation.action)
        XCTAssertFalse(presentation.guidance?.contains("自動重試") == true)
    }

    func testUnknownLegacyFailureKeepsOriginalMessageWithoutTextGuessing() {
        let failure = JobFailure(stage: .transcribing,
                                 userMessage: "自訂訊息提到 401 與 permission，但沒有分類",
                                 technicalDetails: "original detail", recoverable: false)
        let presentation = JobFailurePresentation.resolve(failure: failure, backend: .googleAIStudio)
        XCTAssertEqual(presentation.title, failure.userMessage)
        XCTAssertNil(presentation.guidance)
        XCTAssertNil(presentation.action)
    }

    func testLocalRuntimeStageProvidesEnvironmentCheckWithoutChangingFailure() {
        let failure = JobFailure(stage: .preparingRuntime, userMessage: "缺少必要工具",
                                 technicalDetails: "original detail", recoverable: true)
        let presentation = JobFailurePresentation.resolve(failure: failure, backend: .localQwen)
        XCTAssertEqual(presentation.action, .environmentCheck)
        XCTAssertEqual(failure.technicalDetails, "original detail")
        XCTAssertTrue(failure.recoverable)
        let cloudPresentation = JobFailurePresentation.resolve(failure: failure, backend: .vertexAI)
        XCTAssertEqual(cloudPresentation.title, failure.userMessage)
        XCTAssertNil(cloudPresentation.action)
    }
}
