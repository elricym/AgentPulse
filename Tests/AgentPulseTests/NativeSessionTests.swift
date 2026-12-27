import Foundation
import XCTest
@testable import AgentPulse

final class NativeSessionTests: XCTestCase {
    func testExternalAppendKeepsFirstMessageAndRetriesSplitUTF8() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let first = Data("{\"type\":\"system\"}\n".utf8)
        try first.write(to: file)
        let reader = TranscriptTailReader()
        let initial = try XCTUnwrap(reader.readDelta(path: file.path, previousOffset: 0))
        let message = Data(#"{"type":"user","message":{"role":"user","content":"继续"}}"#.utf8)
        let split = try XCTUnwrap(message.firstIndex(of: 0xe7)) + 1
        let writer = try FileHandle(forWritingTo: file)
        defer { try? writer.close() }
        try writer.seekToEnd()
        try writer.write(contentsOf: message.prefix(split))
        let pending = try XCTUnwrap(reader.readDelta(path: file.path, previousOffset: initial.newOffset))
        XCTAssertEqual(pending.newOffset, initial.newOffset)
        XCTAssertEqual(pending.bytesRead, 0)
        try writer.write(contentsOf: message.dropFirst(split))
        let external = try XCTUnwrap(reader.readDelta(path: file.path, previousOffset: pending.newOffset))
        XCTAssertEqual(external.excerpt, "[USER] 继续")
        XCTAssertEqual(external.bytesRead, UInt64(message.count))
        XCTAssertEqual(reader.readDelta(path: file.path, previousOffset: external.newOffset)?.excerpt, "")
    }

    func testCodexAppendAfterWindowCutAndTruncation() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let reader = TranscriptTailReader()
        let message = #"{"type":"event_msg","payload":{"type":"task_complete","last_agent_message":"ready"}}"#
        let padding = String(repeating: "x", count: 70_000)
        try (padding + "\n" + message + "\n").write(to: file, atomically: true, encoding: .utf8)
        let first = try XCTUnwrap(reader.readDelta(path: file.path, previousOffset: 0))
        XCTAssertEqual(first.excerpt, "[ASSISTANT] ready")
        try message.write(to: file, atomically: true, encoding: .utf8)
        let reset = try XCTUnwrap(reader.readDelta(path: file.path, previousOffset: first.newOffset))
        XCTAssertEqual(reset.excerpt, first.excerpt)
        XCTAssertEqual(reset.newOffset, UInt64(message.utf8.count))
    }
}
