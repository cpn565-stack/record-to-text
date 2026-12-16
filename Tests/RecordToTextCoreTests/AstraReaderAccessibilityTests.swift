import AppKit
import SwiftUI
import XCTest
@testable import RecordToTextApp
@testable import RecordToTextCore

@MainActor
final class AstraReaderAccessibilityTests: XCTestCase {
    func testX05ReaderKeyboardAndAccessibility() async throws {
        try await checkControls(width: 724)
        try await checkControls(width: 452)
    }

    private func checkControls(width: CGFloat) async throws {
        let root = try TestSupport.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try AstraReadingFixture(root)
        let session = ReaderSession(job: f.job, document: f.doc, index: f.index)
        defer { session.close() }
        let edition = try XCTUnwrap(session.edition)
        let size = NSSize(width: width, height: 470)
        let window = NSWindow(contentRect: NSRect(origin: NSPoint(x: -16_000, y: -16_000), size: size),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.ignoresMouseEvents = true
        window.animationBehavior = .none
        window.collectionBehavior = [.transient, .ignoresCycle]
        defer { window.orderOut(nil); window.contentView = nil; window.close() }
        let host = NSHostingView(rootView: VStack {
            AstraReadingControls(session: session, edition: edition)
            ReadingText(session: session)
        }.frame(width: size.width, height: size.height))
        window.contentView = host
        window.orderBack(nil)
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        func findText(in view: NSView) -> TranscriptTextView? {
            if let view = view as? TranscriptTextView { return view }
            for child in view.subviews {
                if let text = findText(in: child) { return text }
            }
            return nil
        }
        let text = try XCTUnwrap(findText(in: host))
        XCTAssertTrue(window.makeFirstResponder(text))
        XCTAssertEqual(text.accessibilityLabel(), "逐字稿正文")
        func buttons(_ element: Any, depth: Int = 0) -> [String] {
            guard depth < 6, let ax = element as? NSAccessibilityProtocol else { return [] }
            if ax.accessibilityRole() == .button, let name = ax.accessibilityLabel() { return [name] }
            return (ax.accessibilityChildren() ?? []).flatMap { buttons($0, depth: depth + 1) }
        }
        let buttonLabels = buttons(host) + host.subviews.flatMap { buttons($0) }
        XCTAssertTrue(buttonLabels.contains("上一處待確認"), "\(buttonLabels)")
        XCTAssertTrue(buttonLabels.contains("下一處待確認"), "\(buttonLabels)")

        let actions = try XCTUnwrap(text.accessibilityCustomActions())
        let names = actions.map(\.name)
        for name in ["上一處待確認", "下一處待確認", "核對講者", "另存閱讀版", "切換至核對版"] {
            XCTAssertTrue(names.contains(name), "Missing accessibility name: \(name)")
            let first = try XCTUnwrap(actions.first { $0.name == name })
            let queriedAgain = text.accessibilityCustomActions()?.first { $0.name == name }
            XCTAssertTrue(first === queriedAgain, "Action changed between accessibility queries: \(name)")
        }
        func press(_ name: String) throws {
            let action = try XCTUnwrap(text.accessibilityCustomActions()?.first { $0.name == name })
            XCTAssertTrue(action.handler?() == true)
        }
        func key(_ code: UInt16, _ symbol: String, _ flags: NSEvent.ModifierFlags = [.command, .option]) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero,
                modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: symbol,
                charactersIgnoringModifiers: symbol, isARepeat: false, keyCode: code))
            XCTAssertTrue(window.performKeyEquivalent(with: event), "Key code \(code)")
        }
        try key(125, "\u{F701}", [.command, .option, .function, .numericPad])
        XCTAssertEqual(session.selection, edition.questions[0].display)
        try key(126, "\u{F700}", [.command, .option, .function, .numericPad])
        XCTAssertEqual(session.selection, edition.questions[1].display)
        try key(15, "r")
        XCTAssertFalse(session.isReading)
        XCTAssertEqual(session.selection, edition.questions[1].source)
        try key(15, "r")
        XCTAssertTrue(session.isReading)
        try press("下一處待確認")
        XCTAssertEqual(session.selection, edition.questions[0].display)
        try press("切換至核對版")
        XCTAssertEqual(session.selection, edition.questions[0].source)
        try await TestSupport.eventually {
            text.accessibilityCustomActions()?.contains { $0.name == "切換至閱讀版" } == true
        }
        try press("上一處待確認")
        XCTAssertEqual(session.selection, edition.questions[1].source)
        try press("切換至閱讀版")
        XCTAssertEqual(session.selection, edition.questions[1].display)
        let previous = try XCTUnwrap(text.accessibilityCustomActions()?.first { $0.name == "上一處待確認" })
        session.editing = true
        XCTAssertFalse(previous.handler?() == true)
        XCTAssertEqual(session.selection, edition.questions[1].display)
        session.editing = false
        try key(1, "s")
        XCTAssertTrue(session.showingSpeakers)
        session.showingSpeakers = false
        try key(14, "E", [.command, .shift])
        XCTAssertTrue(session.showingExport)
        session.showingExport = false
        XCTAssertFalse(session.playing)
        XCTAssertFalse(session.reviewing)
        try f.doc.verify()
    }
}
