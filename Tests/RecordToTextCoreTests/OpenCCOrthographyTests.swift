import Foundation
import XCTest
@testable import RecordToTextCore

final class OpenCCOrthographyTests: XCTestCase {
    private func resolveRealOpenCC() throws -> URL {
        let candidates = [
            "/opt/homebrew/bin/opencc",
            "/usr/local/bin/opencc",
        ]
        for path in candidates where FileManager.default.isExecutableFile(atPath: path) {
            return URL(fileURLWithPath: path)
        }
        throw XCTSkip("opencc executable not installed on this machine")
    }

    func testPureTraditionalCloudTranscriptIsNotCorruptedByS2TW() async throws {
        let openccURL = try resolveRealOpenCC()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("opencc-orthography-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let input = """
        [00:00 - 05:00]

        強組長：法規不是只訂標準，政府不是只有政府，而是只是 hold 著，沒有只有方式在調整。

        Martin：成大機械系？我們進去合作不會搶你的風采。

        蔡組長：大家一起划龍舟，划右邊、划左邊要一致，不然一出問題就划出去，台積電與這個軟件的質量、裏面的着眼點。
        """

        XCTAssertFalse(OpenCCOrthographyGuard.containsSimplifiedIndicators(input))

        let src = root.appendingPathComponent("in.txt")
        let dst = root.appendingPathComponent("out.txt")
        try AtomicFileWriter.writeText(input, to: src)

        let service = OpenCCService(executableURL: openccURL, runner: ProcessRunner())
        try await service.convert(sourceURL: src, destinationURL: dst, mode: .traditionalAwareTaiwan)

        let output = try String(contentsOf: dst, encoding: .utf8)
        XCTAssertTrue(output.contains("不是只訂標準"), "Expected 只訂 preserved, got: \(output)")
        XCTAssertTrue(output.contains("不是只有政府"), "Expected 只有 preserved, got: \(output)")
        XCTAssertTrue(output.contains("而是只是 hold 著"), "Expected 只是 preserved, got: \(output)")
        XCTAssertTrue(output.contains("沒有只有方式"), "Expected 沒有只有 preserved, got: \(output)")
        XCTAssertTrue(output.contains("成大機械系"), "Expected 機械系 preserved, got: \(output)")
        XCTAssertTrue(output.contains("搶你的風采"), "Expected 風采 preserved, got: \(output)")
        XCTAssertTrue(output.contains("一起划龍舟"), "Expected 划龍舟 preserved, got: \(output)")
        XCTAssertTrue(output.contains("划右邊、划左邊"), "Expected 划右邊/划左邊 preserved, got: \(output)")
        XCTAssertTrue(output.contains("一出問題就划出去"), "Expected 一出問題 & 划出去 preserved, got: \(output)")
        XCTAssertTrue(output.contains("這個軟件的質量"), "Expected regional vocabulary preserved, got: \(output)")
        XCTAssertTrue(output.contains("裡面的著眼點"), "Expected t2tw variant normalization 裏/着 -> 裡/著, got: \(output)")
    }

    func testMixedTraditionalAndSimplifiedCloudTranscriptConvertsLeaksWithoutCorruptingNeighbors() async throws {
        let openccURL = try resolveRealOpenCC()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("opencc-mixed-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let input = """
        講者 1：他唸成大機械系，但这个软件一出问题就抢你的風采，大家一起划龍舟，不是只有这样。
        """

        XCTAssertTrue(OpenCCOrthographyGuard.containsSimplifiedIndicators(input))

        let src = root.appendingPathComponent("mixed-in.txt")
        let dst = root.appendingPathComponent("mixed-out.txt")
        try AtomicFileWriter.writeText(input, to: src)

        let service = OpenCCService(executableURL: openccURL, runner: ProcessRunner())
        try await service.convert(sourceURL: src, destinationURL: dst, mode: .traditionalAwareTaiwan)

        let output = try String(contentsOf: dst, encoding: .utf8)
        let expected = """
        講者 1：他唸成大機械系，但這個軟件一出問題就搶你的風采，大家一起划龍舟，不是只有這樣。
        """
        XCTAssertEqual(output, expected)
    }

    func testSimplifiedToTaiwanRepairsGreedyMisconversionsWhileKeepingValidMeasureWords() async throws {
        let openccURL = try resolveRealOpenCC()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("opencc-s2tw-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let input = "政府不是只有政府，而是只是过渡，然后一出问题就一起划船；但那是一只猫，上演一出好戏。"
        let src = root.appendingPathComponent("simp.txt")
        let dst = root.appendingPathComponent("trad.txt")
        try AtomicFileWriter.writeText(input, to: src)

        let service = OpenCCService(executableURL: openccURL, runner: ProcessRunner())
        try await service.convert(sourceURL: src, destinationURL: dst, mode: .simplifiedToTaiwan)

        let output = try String(contentsOf: dst, encoding: .utf8)
        XCTAssertEqual(
            output,
            "政府不是只有政府，而是只是過渡，然後一出問題就一起划船；但那是一隻貓，上演一齣好戲。"
        )
    }

    func testGeminiSystemInstructionIncludesOrthographyAndEnglishInterjectionRules() {
        let instruction = GeminiTranscriptPrompt.systemInstruction
        XCTAssertTrue(instruction.contains("只／隻、系／繫、出／齣、采／採、划／劃"))
        XCTAssertTrue(instruction.contains("Yeah"))
        XCTAssertTrue(instruction.contains("……"))
        XCTAssertTrue(instruction.contains("忠實保留講者原本使用的詞彙與地區用語"))
    }
}
