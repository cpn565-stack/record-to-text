import AppKit
import SwiftUI
import XCTest
@testable import RecordToTextApp
@testable import RecordToTextCore

private final class TransitionHarnessState: ObservableObject {
    @Published var isVisible: Bool = false
    @Published var step: Int = 0
}

private final class TransactionAnimationRecorder {
    var animations: [Animation?] = []
}

private struct TransactionProbeView: View {
    @ObservedObject var state: TransitionHarnessState
    let recorder: TransactionAnimationRecorder

    var body: some View {
        Text("step-\(state.step)")
            .transaction { transaction in
                recorder.animations.append(transaction.animation)
            }
    }
}

private struct TransitionHarnessView: View {
    @ObservedObject var state: TransitionHarnessState
    let reduceMotion: Bool

    var body: some View {
        VStack {
            if state.isVisible {
                Text("interview-a.m4a")
                    .padding(8)
                    .transition(
                        AppMotion.transition(
                            .appBlurScale(radius: 5, scale: 0.98, yOffset: 4),
                            reduceMotion: reduceMotion
                        )
                    )
            }
        }
        .frame(width: 240)
    }
}

@MainActor
final class MainWindowMotionTests: XCTestCase {
    // MARK: - AC-UIM-01: AppMotion Accessibility Gateways

    func testAppMotionResolvedReturnsNilOnlyWhenReduceMotionIsEnabled() {
        let tokens: [Animation] = [
            AppMotion.snappy,
            AppMotion.layout,
            AppMotion.celebrate,
            AppMotion.highlightSettle,
            AppMotion.progressGlide,
            AppMotion.press
        ]

        for token in tokens {
            XCTAssertNil(AppMotion.resolved(token, reduceMotion: true))
            XCTAssertEqual(AppMotion.resolved(token, reduceMotion: false), token)
        }
    }

    func testAppMotionPerformExecutesUpdatesSynchronouslyOnceInBothModes() {
        let state = TransitionHarnessState()
        let recorder = TransactionAnimationRecorder()
        let hosting = NSHostingView(rootView: TransactionProbeView(state: state, recorder: recorder))
        hosting.frame = NSRect(x: 0, y: 0, width: 120, height: 40)
        hosting.layoutSubtreeIfNeeded()
        recorder.animations.removeAll()

        var reducedCounter = 0
        AppMotion.perform(AppMotion.snappy, reduceMotion: true) {
            reducedCounter += 1
            state.step += 1
        }
        XCTAssertEqual(reducedCounter, 1)
        XCTAssertEqual(state.step, 1)
        hosting.layoutSubtreeIfNeeded()
        XCTAssertFalse(recorder.animations.isEmpty)
        XCTAssertTrue(recorder.animations.allSatisfy { $0 == nil })

        recorder.animations.removeAll()
        var animatedCounter = 0
        AppMotion.perform(AppMotion.layout, reduceMotion: false) {
            animatedCounter += 1
            state.step += 1
        }
        XCTAssertEqual(animatedCounter, 1)
        XCTAssertEqual(state.step, 2)
        hosting.layoutSubtreeIfNeeded()
        XCTAssertTrue(recorder.animations.contains(AppMotion.layout))
    }

    func testAppMotionTransitionSelectsOpacityFallbackUnderReduceMotionAndRendersBothPaths() {
        XCTAssertEqual(AppMotion.transitionDisposition(reduceMotion: true), .opacityOnly)
        XCTAssertEqual(AppMotion.transitionDisposition(reduceMotion: false), .spatial)

        let activeModifier = AppBlurScaleModifier.active(radius: 5, scale: 0.98, yOffset: -4)
        XCTAssertEqual(activeModifier.blurRadius, 5)
        XCTAssertEqual(activeModifier.scale, 0.98)
        XCTAssertEqual(activeModifier.opacity, 0)
        XCTAssertEqual(activeModifier.yOffset, -4)
        XCTAssertEqual(
            AppBlurScaleModifier.identity,
            AppBlurScaleModifier(blurRadius: 0, scale: 1, opacity: 1, yOffset: 0)
        )

        for reduceMotion in [false, true] {
            let state = TransitionHarnessState()
            let hosting = NSHostingView(
                rootView: TransitionHarnessView(state: state, reduceMotion: reduceMotion)
            )
            hosting.frame = NSRect(x: 0, y: 0, width: 240, height: 80)
            hosting.layoutSubtreeIfNeeded()
            let collapsedHeight = hosting.fittingSize.height

            AppMotion.perform(AppMotion.snappy, reduceMotion: reduceMotion) {
                state.isVisible = true
            }
            hosting.layoutSubtreeIfNeeded()
            let expandedHeight = hosting.fittingSize.height
            XCTAssertGreaterThan(expandedHeight, collapsedHeight)

            AppMotion.perform(AppMotion.snappy, reduceMotion: reduceMotion) {
                state.isVisible = false
            }
            hosting.layoutSubtreeIfNeeded()
            XCTAssertLessThanOrEqual(hosting.fittingSize.height, expandedHeight)
        }
    }
}
