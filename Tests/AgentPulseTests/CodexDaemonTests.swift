import Darwin
import Foundation
import XCTest
@testable import AgentPulse

/// Runs against an in-process WebSocket server on a real Unix socket. No Codex, model or user session.
final class CodexDaemonTests: XCTestCase {
    private static let id = "22222222-0000-4000-8000-000000000002"
    private typealias JSON = NativeRunner.JSON
    private var lockRoot: URL!
    private var lockFile: FileHandle?

    /// The fake server runs in this process, so this process must hold the thread's writer lock file.
    override func setUpWithError() throws {
        lockRoot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let locks = lockRoot.appendingPathComponent("thread-writer-locks")
        try FileManager.default.createDirectory(at: locks, withIntermediateDirectories: true)
        let file = locks.appendingPathComponent("\(Self.id).lock")
        try Data().write(to: file)
        lockFile = try FileHandle(forReadingFrom: file)
    }
    override func tearDownWithError() throws {
        try lockFile?.close()
        try FileManager.default.removeItem(at: lockRoot)
    }

    private final class Server: @unchecked Sendable {
        let path = "/tmp/ap-\(UUID().uuidString.prefix(8)).sock"
        private let listener: Int32
        private let lock = NSLock()
        private var log = [JSON]()
        var received: [JSON] { lock.withLock { log } }
        /// Returns the reply frames for one request, without the request ID.
        let handler: @Sendable (String, JSON) -> [JSON]

        init(_ handler: @escaping @Sendable (String, JSON) -> [JSON]) {
            self.handler = handler
            listener = socket(AF_UNIX, SOCK_STREAM, 0)
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(path.utf8)) }
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
            }
            precondition(bound == 0 && listen(listener, 8) == 0)
            Thread.detachNewThread { [self] in
                while true {
                    let client = accept(listener, nil, nil)
                    guard client >= 0 else { return }
                    Thread.detachNewThread { self.serve(client) }
                }
            }
        }
        func stop() { shutdown(listener, SHUT_RDWR); close(listener); unlink(path) }

        private func serve(_ fd: Int32) {
            defer { close(fd) }
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
            func take(_ count: Int) -> [UInt8]? {
                var out = [UInt8](repeating: 0, count: count), offset = 0
                while offset < count {
                    let got = out.withUnsafeMutableBytes { read(fd, $0.baseAddress! + offset, count - offset) }
                    guard got > 0 else { return nil }
                    offset += got
                }
                return out
            }
            func put(_ bytes: [UInt8]) { _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress!, bytes.count) } }
            var head = [UInt8]()
            while !head.suffix(4).elementsEqual([13, 10, 13, 10]) { guard let b = take(1) else { return }; head += b }
            put(Array("HTTP/1.1 101 Switching Protocols\r\n\r\n".utf8))
            while let start = take(2) {
                var length = Int(start[1] & 0x7f)
                if length == 126 { guard let wide = take(2) else { return }; length = Int(wide[0]) << 8 | Int(wide[1]) }
                guard length != 127, let mask = take(4), let body = take(length) else { return }
                let data = Data(body.enumerated().map { $1 ^ mask[$0 & 3] })
                guard let frame = try? JSONSerialization.jsonObject(with: data) as? JSON else { return }
                lock.withLock { log.append(frame) }
                guard let method = frame["method"] as? String, let id = frame["id"] else { continue }
                for var reply in method == "initialize" ? [["result": JSON()]] : handler(method, frame["params"] as? JSON ?? [:]) {
                    if reply["close"] != nil { return }
                    if reply["method"] == nil { reply["id"] = id }
                    let bytes = Array(try! JSONSerialization.data(withJSONObject: reply))
                    // Split every message in two fragments to cover continuation frames.
                    let half = bytes.count / 2
                    for (opcode, part) in [(UInt8(1), bytes[..<half]), (0x80, bytes[half...])] {
                        put([opcode, 126, UInt8(part.count >> 8), UInt8(part.count & 0xff)] + part)
                    }
                }
            }
        }
    }

    /// Mutable thread state shared with the server's handler.
    private final class Scene: @unchecked Sendable {
        private let lock = NSLock()
        private var status: JSON, turns: [JSON]
        private let cwd: String
        /// What the owner does with accepted input: message ID → turns afterwards.
        private let accept: @Sendable (String) -> [JSON]
        init(status: JSON, turns: [JSON] = [], cwd: String = "/private/tmp", accept: @escaping @Sendable (String) -> [JSON] = { _ in [] }) {
            self.status = status; self.turns = turns; self.cwd = cwd; self.accept = accept
        }
        func reply(_ method: String, _ params: JSON) -> [JSON] {
            lock.withLock {
                let approval: JSON = ["id": 77, "method": "item/commandExecution/requestApproval", "params": ["threadId": CodexDaemonTests.id]]
                switch method {
                case "thread/loaded/list": return [["result": ["data": [CodexDaemonTests.id]]]]
                case "thread/read":
                    return [approval, ["result": ["thread": ["id": CodexDaemonTests.id, "cwd": cwd, "ephemeral": false, "status": status] as JSON]]]
                case "thread/turns/list": return [["result": ["data": turns]]]
                case "turn/start", "turn/steer":
                    if method == "turn/steer", params["expectedTurnId"] as? String != "t1" {
                        return [["error": ["code": -32600, "message": "expected active turn id `x` but found `t1`"]]]
                    }
                    turns = accept(params["clientUserMessageId"] as? String ?? "")
                    return [["result": method == "turn/steer" ? ["turnId": "t1"] : ["turn": ["id": "t1"]]]]
                default: return [["error": ["message": "unexpected \(method)"]]]
                }
            }
        }
    }

    private static func turn(_ status: String, _ messages: [String]) -> JSON {
        ["id": "t1", "status": status, "items": messages.map { ["type": "userMessage", "clientId": $0] as JSON }]
    }
    private static func isUnknown(_ error: Error) -> Bool {
        if case NativeRunner.Failure.unknown? = error as? NativeRunner.Failure { return true }
        return false
    }
    private static let active: JSON = ["type": "active", "activeFlags": [String]()]

    private func send(_ scene: Scene, turn: String? = nil, file: NativeFile? = nil,
                      check: (Server, Result<CodexDaemon.Receipt, Error>, [NativeRunner.Event]) throws -> Void) {
        let server = Server { scene.reply($0, $1) }
        defer { server.stop() }
        final class Box: @unchecked Sendable { var items = [NativeRunner.Event]() }
        let events = Box()
        let daemon = CodexDaemon(socket: server.path, startTimeout: 1, steerTimeout: 1)
        let result = Result { try daemon.send("你好\n" + String(repeating: "长", count: 100), thread: Self.id, cwd: "/private/tmp",
                                              expectedTurn: turn, expectedFile: file) { events.items.append($0) } }
        XCTAssertNoThrow(try check(server, result, events.items))
        // Subscribing or answering would settle an approval that belongs to the original client.
        XCTAssertFalse(server.received.contains { $0["method"] as? String == "thread/resume" })
        XCTAssertFalse(server.received.contains { $0["method"] == nil })
    }

    private func submissions(_ server: Server) -> [JSON] {
        server.received.filter { ["turn/start", "turn/steer"].contains($0["method"] as? String) }
    }

    private func assertNotSent(_ server: Server, _ result: Result<CodexDaemon.Receipt, Error>, _ message: String, line: UInt = #line) {
        XCTAssertTrue(submissions(server).isEmpty, line: line)
        XCTAssertThrowsError(try result.get(), line: line) { XCTAssertTrue($0.localizedDescription.contains(message), "\($0)", line: line) }
    }

    func testIdleThreadStartsATurnWithoutTouchingPermissions() throws {
        send(Scene(status: ["type": "idle"], accept: { [Self.turn("inProgress", [$0])] })) { server, result, events in
            XCTAssertEqual(try? result.get(), .started)
            XCTAssertEqual(events, [.opened(Self.id), .accepted("t1"), .delivered("t1")])
            let sent = submissions(server)
            XCTAssertEqual(sent.count, 1)
            XCTAssertEqual(Set((sent[0]["params"] as? JSON ?? [:]).keys), ["threadId", "clientUserMessageId", "input"])
        }
    }

    func testStartThatMeetsARunningTurnReportsJoining() {
        send(Scene(status: ["type": "idle"], accept: { [Self.turn("inProgress", ["typed-in-terminal", $0])] })) { _, result, _ in
            XCTAssertEqual(try? result.get(), .joined)
        }
    }

    func testRunningTurnNeedsAnExplicitMatchingChoice() {
        let turns = [Self.turn("inProgress", ["first"])]
        send(Scene(status: Self.active, turns: turns, accept: { [Self.turn("inProgress", ["first", $0])] }), turn: "t1") { server, result, _ in
            XCTAssertEqual(try? result.get(), .joined)
            XCTAssertEqual((submissions(server).first?["params"] as? JSON)?["expectedTurnId"] as? String, "t1")
        }
        send(Scene(status: Self.active, turns: turns), turn: "old") { server, result, _ in self.assertNotSent(server, result, "已经结束或变化") }
        send(Scene(status: Self.active, turns: turns)) { server, result, _ in
            XCTAssertTrue(self.submissions(server).isEmpty)
            XCTAssertThrowsError(try result.get()) { XCTAssertEqual($0 as? NativeRunner.Failure, .busy) }
        }
        send(Scene(status: ["type": "idle"]), turn: "t1") { server, result, _ in self.assertNotSent(server, result, "已经结束或变化") }
    }

    func testPendingApprovalUnloadedAndForeignThreadsAreNeverSentTo() {
        for flag in ["waitingOnApproval", "waitingOnUserInput"] {
            send(Scene(status: ["type": "active", "activeFlags": [flag]]), turn: "t1") { server, result, _ in self.assertNotSent(server, result, "等你确认") }
        }
        for type in ["notLoaded", "systemError", "future"] {
            send(Scene(status: ["type": type])) { server, result, _ in self.assertNotSent(server, result, "没有发出") }
        }
        send(Scene(status: ["type": "idle"], cwd: "/private/var")) { server, result, _ in self.assertNotSent(server, result, "不匹配") }
    }

    func testChangedTranscriptStopsBeforeSending() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("rollout-\(Self.id).jsonl")
        try Data("a\n".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let seen = try XCTUnwrap(NativeFile(file.path))
        try Data("a\nb\n".utf8).write(to: file)
        send(Scene(status: ["type": "idle"]), file: seen) { server, result, _ in self.assertNotSent(server, result, "已变化") }
    }

    func testAcceptedButDroppedInputIsNotReportedAsDelivered() {
        let turns = [Self.turn("inProgress", ["first"])]
        send(Scene(status: Self.active, turns: turns, accept: { _ in [Self.turn("interrupted", ["first"])] }), turn: "t1") { server, result, events in
            XCTAssertEqual(events.last, .accepted("t1"))
            XCTAssertEqual(self.submissions(server).count, 1)
            XCTAssertThrowsError(try result.get()) {
                XCTAssertTrue($0.localizedDescription.contains("没有送达"), "\($0)")
            }
        }
        // Still running without our message: the outcome stays unknown and nothing is sent again.
        send(Scene(status: Self.active, turns: turns, accept: { _ in turns }), turn: "t1") { server, result, _ in
            XCTAssertEqual(self.submissions(server).count, 1)
            XCTAssertThrowsError(try result.get()) { XCTAssertTrue(Self.isUnknown($0), "\($0)") }
        }
    }

    func testDisconnectAfterSendingIsUnknown() {
        let scene = Scene(status: ["type": "idle"])
        let server = Server { $0 == "turn/start" ? [["close": true]] : scene.reply($0, $1) }
        defer { server.stop() }
        XCTAssertThrowsError(try CodexDaemon(socket: server.path).send("hi", thread: Self.id, cwd: "/private/tmp") { _ in }) {
            XCTAssertTrue(Self.isUnknown($0), "\($0)")
        }
    }

    func testStatusesReportOnlyLoadedThreads() {
        let scene = Scene(status: Self.active, turns: [Self.turn("inProgress", ["first"])])
        let server = Server { scene.reply($0, $1) }
        defer { server.stop() }
        XCTAssertEqual(CodexDaemon(socket: server.path).statuses(of: [Self.id, UUID().uuidString]), [Self.id: .active(turn: "t1")])
        XCTAssertEqual(CodexDaemon(socket: "/tmp/missing-\(UUID().uuidString).sock").statuses(of: [Self.id]), [:])
    }

    func testNeverIntroducesItselfBeforeAnotherClientLoadedTheThread() throws {
        try lockFile?.close()
        lockFile = nil
        let scene = Scene(status: ["type": "idle"])
        let server = Server { scene.reply($0, $1) }
        defer { server.stop() }
        XCTAssertEqual(CodexDaemon(socket: server.path).statuses(of: [Self.id]), [:])
        XCTAssertThrowsError(try CodexDaemon(socket: server.path).send("hi", thread: Self.id, cwd: "/private/tmp") { _ in })
        XCTAssertTrue(server.received.isEmpty, "The first initialize would rename the user's later sessions")
    }

    func testLostMessageStaysVisibleUntilNewerInput() {
        let sent = Date()
        var old = NativeSession(id: "a", provider: "codex", cwd: "/tmp", title: "", updatedAt: sent)
        old.error = "没有送达"
        var fresh = NativeSession(id: "a", provider: "codex", cwd: "/tmp", title: "", updatedAt: sent)
        fresh.messages = [.init(id: "1", role: "user", text: "earlier", date: sent.addingTimeInterval(-5)),
                          .init(id: "2", role: "assistant", text: "later", date: sent.addingTimeInterval(1))]
        var row = fresh
        row.keepFailure(of: old)
        XCTAssertNil(row.error, "A refusal before acceptance ends with the next transcript change")
        old.acceptedAt = sent
        row.keepFailure(of: old)
        XCTAssertEqual(row.error, "没有送达")
        var again = fresh
        again.keepFailure(of: row)
        XCTAssertEqual(again.error, "没有送达", "Survives every later refresh")
        fresh.messages.append(.init(id: "3", role: "user", text: "next", date: sent.addingTimeInterval(2)))
        fresh.keepFailure(of: row)
        XCTAssertNil(fresh.error)
    }

    func testSessionShowsInheritedAccessAndJoinsOnlyARunningTurn() {
        var row = NativeSession(id: "a", provider: "codex", cwd: "/tmp", title: "", updatedAt: .distantPast, state: NativeSession.working)
        XCTAssertNil(row.inheritedAccess)
        XCTAssertNil(row.openTurn)
        row.sandbox = "danger-full-access"
        XCTAssertNil(row.inheritedAccess, "AgentPulse's own process stays read-only")
        row.daemon = .active(turn: "t1")
        XCTAssertEqual(row.openTurn, "t1")
        XCTAssertEqual(row.progress(live: nil), NativeSession.working)
        XCTAssertEqual(row.inheritedAccess?.contains("任何文件"), true)
        row.daemon = .waiting
        XCTAssertNil(row.openTurn)
        XCTAssertEqual(row.progress(live: .thinking), NativeSession.needsMac)
        row.daemon = .active(turn: "t2"); row.state = "已完成"
        XCTAssertNil(row.openTurn, "A turn the user has not seen must not receive the reply")
    }
}
