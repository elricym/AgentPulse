import XCTest
@testable import AgentPulse

final class PeekEvidenceTests: XCTestCase {
    func testLiveExcerptAndFallback() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let triage = TriageEngine(database: MasterDatabase(baseDir: root))
        triage.onLiveSessionEvent = { [weak triage] event in
            guard let triage else { return }
            let result = triage.fallbackHeuristicDecision(for: event, workstreamID: nil, level: .advisor, dryRun: true)
            XCTAssertTrue(event.sourceExcerpt.contains("改好了。要我运行测试吗？"))
            XCTAssertTrue(result.card?.options.first?.rationale?.contains("要我运行测试吗") == true)
            XCTAssertEqual(result.card?.options.first.map { $0.instruction(fallback: $0.label) }, result.card?.options.first?.label)
            _ = triage.fulfillGate(event.gateID, response: HookGateResponse(action: "noop", reason: nil, ruleSource: "test", shadowOnly: true))
        }
        let json = #"{"agent":"claude","event":"Stop","sessionId":"test","lastAssistantMessage":"改好了。要我运行测试吗？"}"#
        let request = try JSONDecoder().decode(HookGateRequest.self, from: Data(json.utf8))
        XCTAssertEqual(triage.evaluate(request: request).ruleSource, "test")
    }

    func testActionPreview() throws {
        let item = MasterAttentionItem(id: "a", workstreamID: "b", projectName: "test", title: "",
            reason: "标题", recommendation: "详情", severity: .decision, primarySessionID: nil, createdAt: Date())
        var opt = MasterActionOption(id: "1", label: "继续", kind: .reply, replyText: "  只测试  ", rationale: "未验证")
        XCTAssertTrue(item.explanation(for: opt).contains("未验证"))
        XCTAssertTrue(item.explanation(for: opt).contains("未锁定会话"))
        XCTAssertTrue(item.explanation(for: opt).contains("实时通道已过期"))
        XCTAssertTrue(item.explanation(for: opt).hasSuffix("只测试"))
        opt.replyText = " "
        XCTAssertTrue(item.explanation(for: opt).hasSuffix("继续"))
        let old = #"{"id":"2","label":"派单","kind":"dispatch","isRecommended":false,"requiredLevel":3}"#
        let dispatch = try JSONDecoder().decode(MasterActionOption.self, from: Data(old.utf8))
        XCTAssertTrue(item.explanation(for: dispatch).contains("后台派单已禁用"))
        XCTAssertTrue(item.explanation(for: dispatch).hasSuffix("详情"))
    }

    @MainActor
    func testActiveLiveGateLookupAndDispatchDisabled() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let triage = TriageEngine(database: MasterDatabase(baseDir: root))

        let dispatchOpt = MasterActionOption(id: "d1", label: "派单", kind: .dispatch, requiredLevel: 3)
        XCTAssertEqual(
            triage.effectiveRequiredLevel(for: dispatchOpt, eventKind: "stop", sessionID: "claude-s1", currentLevel: .fullAuto),
            99
        )

        final class GateCapture: @unchecked Sendable {
            var gateID: String?
        }
        let capture = GateCapture()
        triage.onLiveSessionEvent = { [weak triage] event in
            guard let triage else { return }
            let active = triage.activeLiveGateID(forSessionID: "claude-s1")
            capture.gateID = active
            XCTAssertEqual(active, event.gateID)
            _ = triage.fulfillGate(event.gateID, response: HookGateResponse(action: "continue", reason: "ok", ruleSource: "test", shadowOnly: false))
        }
        let json = #"{"agent":"claude","event":"Stop","sessionId":"claude-s1","lastAssistantMessage":"要我继续吗？"}"#
        let request = try JSONDecoder().decode(HookGateRequest.self, from: Data(json.utf8))
        let resp = triage.evaluate(request: request)
        XCTAssertEqual(resp.action, "continue")
        XCTAssertNotNil(capture.gateID)
        XCTAssertNil(triage.activeLiveGateID(forSessionID: "claude-s1"))
        let script = HookManager.reporterScriptSource
        XCTAssertTrue(script.contains("timeout_sec=590.0"))
    }

    func testPeekActionOptionsExcludeFocus() {
        var item = MasterAttentionItem(
            id: "a",
            workstreamID: "b",
            projectName: "test",
            title: "",
            reason: "标题",
            recommendation: nil,
            severity: .decision,
            primarySessionID: nil,
            createdAt: Date(),
            options: [
                MasterActionOption(id: "1", label: "继续", kind: .reply, isRecommended: true),
                MasterActionOption(id: "2", label: "去终端看", kind: .focus),
                MasterActionOption(id: "3", label: "派单", kind: .dispatch)
            ]
        )
        XCTAssertEqual(item.peekActionOptions.map(\.id), ["1", "3"])
        XCTAssertEqual(item.evidenceHeight, item.excerptHeight + 16)

        item.options = [MasterActionOption(id: "2", label: "去终端看", kind: .focus)]
        item.isAwaitingMaster = true
        XCTAssertTrue(item.peekActionOptions.isEmpty)
        XCTAssertEqual(item.evidenceHeight, item.excerptHeight + 16)
    }

    func testVisibleChatAdvisorAndSilentSafeNeverBlockStopHook() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let triage = TriageEngine(database: MasterDatabase(baseDir: root))
        triage.updateReplyDeliveryMode(.visibleChat)

        for level in [MasterAutonomyLevel.advisor, .silentSafe] {
            triage.updateAutonomyLevel(level)
            final class Capture: @unchecked Sendable {
                var event: TriageEngine.LiveSessionEvent?
            }
            let capture = Capture()
            // Callback does NOT call fulfillGate; if evaluate blocked, this test would hang!
            triage.onLiveSessionEvent = { event in
                capture.event = event
            }

            let json = #"{"agent":"claude","event":"Stop","sessionId":"claude-nonblock","lastAssistantMessage":"要我继续吗？"}"#
            let request = try JSONDecoder().decode(HookGateRequest.self, from: Data(json.utf8))
            let resp = triage.evaluate(request: request)

            XCTAssertEqual(resp.action, "noop")
            XCTAssertEqual(resp.ruleSource, "non-blocking-stop")
            XCTAssertEqual(capture.event?.holdsBlockingGate, false)
            XCTAssertNil(triage.activeLiveGateID(forSessionID: "claude-nonblock"))
        }
    }

    func testVisibleChatLoopCapSkipsBlockingStopGate() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let triage = TriageEngine(database: MasterDatabase(baseDir: root))
        triage.updateReplyDeliveryMode(.visibleChat)
        triage.updateAutonomyLevel(.simpleTasks) // loopCap = 2

        triage.bumpContinueCounter(for: "claude-cap")
        triage.bumpContinueCounter(for: "claude-cap")

        let policy = triage.stopGatePolicy(forSessionID: "claude-cap")
        XCTAssertFalse(policy.shouldHoldGate)

        let json = #"{"agent":"claude","event":"Stop","sessionId":"claude-cap","lastAssistantMessage":"还要继续吗？"}"#
        let request = try JSONDecoder().decode(HookGateRequest.self, from: Data(json.utf8))
        let resp = triage.evaluate(request: request)
        XCTAssertEqual(resp.action, "noop")
        XCTAssertEqual(resp.ruleSource, "non-blocking-stop")
    }

    func testVisibleChatPendingFallbackDoesNotParkLiveGate() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let triage = TriageEngine(database: MasterDatabase(baseDir: root))
        triage.updateReplyDeliveryMode(.visibleChat)
        triage.updateAutonomyLevel(.simpleTasks)

        let policy = triage.stopGatePolicy(forSessionID: "claude-l2")
        XCTAssertTrue(policy.shouldHoldGate)
        XCTAssertEqual(policy.waitTimeout, TriageEngine.visibleChatTriageTimeout)

        triage.onLiveSessionEvent = { [weak triage] event in
            guard let triage else { return }
            let fb = triage.fallbackHeuristicDecision(for: event, workstreamID: nil, level: .simpleTasks)
            // Question needing human confirmation must NOT carry a liveGateID in visibleChat mode
            XCTAssertEqual(fb.card?.state, .pending)
            XCTAssertNil(fb.card?.liveGateID)
            _ = triage.fulfillGate(event.gateID, response: HookGateResponse(action: "noop", reason: nil, ruleSource: "released-noop", shadowOnly: true))
        }
        let json = #"{"agent":"claude","event":"Stop","sessionId":"claude-l2","lastAssistantMessage":"你希望用方案 A 还是方案 B？"}"#
        let request = try JSONDecoder().decode(HookGateRequest.self, from: Data(json.utf8))
        let resp = triage.evaluate(request: request)
        XCTAssertEqual(resp.action, "noop")
    }

    func testSilentHookStillHoldsGateForPendingCards() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let triage = TriageEngine(database: MasterDatabase(baseDir: root))
        triage.updateReplyDeliveryMode(.silentHook)
        triage.updateAutonomyLevel(.advisor)

        let policy = triage.stopGatePolicy(forSessionID: "claude-silent")
        XCTAssertTrue(policy.shouldHoldGate)
        XCTAssertEqual(policy.waitTimeout, TriageEngine.silentHookGateTimeout)

        triage.onLiveSessionEvent = { [weak triage] event in
            guard let triage else { return }
            let fb = triage.fallbackHeuristicDecision(for: event, workstreamID: nil, level: .advisor)
            XCTAssertEqual(fb.card?.liveGateID, event.gateID)
            _ = triage.fulfillGate(event.gateID, response: HookGateResponse(action: "continue", reason: "选方案 A", ruleSource: "human-option", shadowOnly: false))
        }
        let json = #"{"agent":"claude","event":"Stop","sessionId":"claude-silent","lastAssistantMessage":"你希望用方案 A 还是方案 B？"}"#
        let request = try JSONDecoder().decode(HookGateRequest.self, from: Data(json.utf8))
        let resp = triage.evaluate(request: request)
        XCTAssertEqual(resp.action, "continue")
        XCTAssertEqual(resp.reason, "选方案 A")
    }

    func testVisibleChatDirectReplyCopyWithoutLiveGate() {
        let item = MasterAttentionItem(
            id: "a",
            workstreamID: "b",
            projectName: "test",
            title: "",
            reason: "标题",
            recommendation: "详情",
            severity: .decision,
            primarySessionID: "claude-123",
            createdAt: Date(),
            liveGateActive: false,
            directReplyViaVisibleChat: true
        )
        let opt = MasterActionOption(id: "1", label: "继续", kind: .reply, replyText: "跑一下测试")
        XCTAssertTrue(item.canDirectReply)
        XCTAssertTrue(item.actionPreview(for: opt).contains("将作为真实消息发送至原会话"))
        XCTAssertTrue(item.explanation(for: opt).contains("发送消息至原会话"))
        XCTAssertFalse(item.explanation(for: opt).contains("实时通道已过期"))
    }

    func testAntigravityStopNotFullyIdleIsIgnoredUnlessError() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let triage = TriageEngine(database: MasterDatabase(baseDir: root))
        triage.updateReplyDeliveryMode(.visibleChat)
        triage.updateAutonomyLevel(.advisor)

        final class Capture: @unchecked Sendable {
            var events: [TriageEngine.LiveSessionEvent] = []
        }
        let capture = Capture()
        triage.onLiveSessionEvent = { event in
            capture.events.append(event)
        }

        let nonIdleJSON = #"{"agent":"agy","event":"Stop","sessionId":"agy-bg","fullyIdle":false,"terminationReason":"NO_TOOL_CALL","lastAssistantMessage":"子代理还在跑，稍后汇报？"}"#
        let nonIdleReq = try JSONDecoder().decode(HookGateRequest.self, from: Data(nonIdleJSON.utf8))
        let nonIdleResp = triage.evaluate(request: nonIdleReq)
        XCTAssertEqual(nonIdleResp.action, "noop")
        XCTAssertEqual(nonIdleResp.ruleSource, "not-fully-idle")
        XCTAssertTrue(capture.events.isEmpty)

        // Errors must still surface even when fullyIdle is false.
        let errorJSON = #"{"agent":"agy","event":"Stop","sessionId":"agy-bg","fullyIdle":false,"terminationReason":"ERROR","error":"Tool crashed"}"#
        let errorReq = try JSONDecoder().decode(HookGateRequest.self, from: Data(errorJSON.utf8))
        _ = triage.evaluate(request: errorReq)
        XCTAssertEqual(capture.events.count, 1)
        XCTAssertEqual(capture.events.first?.eventKind, "error")
    }

    func testAntigravityStopExtractsCleanLatestReplyWithoutGenericNoiseAndPreservesTailQuestion() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let transcriptURL = root.appendingPathComponent("transcript_full.jsonl")
        let longBody = "## 核心分析\n\n" + String(repeating: "这是本轮详细说明，用于验证长文截断与全文升级。", count: 140) + "\n\n要我按这个方案直接开始改吗？"
        let lines: [[String: Any]] = [
            ["type": "PLANNER_RESPONSE", "content": "上一轮的旧回答，绝对不能混进这一轮？"],
            ["type": "USER_INPUT", "content": "<USER_REQUEST>\n分析一下问题\n</USER_REQUEST>"],
            ["type": "GENERIC", "content": "Created At: 2026-12-21T10:24:37+08:00 Command exited with code 0"],
            ["type": "PLANNER_RESPONSE", "thinking": "internal", "content": longBody]
        ]
        let rawJSONL = try lines.map { obj -> String in
            let data = try JSONSerialization.data(withJSONObject: obj)
            return String(decoding: data, as: UTF8.self)
        }.joined(separator: "\n") + "\n"
        try rawJSONL.write(to: transcriptURL, atomically: true, encoding: .utf8)

        let triage = TriageEngine(database: MasterDatabase(baseDir: root))
        triage.updateReplyDeliveryMode(.visibleChat)
        triage.updateAutonomyLevel(.advisor)

        final class Capture: @unchecked Sendable {
            var event: TriageEngine.LiveSessionEvent?
            var fallback: TriageEngine.FallbackDecision?
        }
        let capture = Capture()
        triage.onLiveSessionEvent = { [weak triage] event in
            guard let triage else { return }
            capture.event = event
            capture.fallback = triage.fallbackHeuristicDecision(for: event, workstreamID: nil, level: .advisor, dryRun: true)
        }

        let reqObj: [String: Any] = [
            "agent": "agy",
            "event": "Stop",
            "sessionId": "agy-clean-reply",
            "fullyIdle": true,
            "transcriptPath": transcriptURL.path
        ]
        let reqData = try JSONSerialization.data(withJSONObject: reqObj)
        let req = try JSONDecoder().decode(HookGateRequest.self, from: reqData)
        _ = triage.evaluate(request: req)

        let event = try XCTUnwrap(capture.event)
        XCTAssertTrue(event.sourceExcerpt.hasPrefix("回复原文片段\n## 核心分析"))
        XCTAssertFalse(event.sourceExcerpt.contains("[GENERIC]"))
        XCTAssertFalse(event.sourceExcerpt.contains("[USER_INPUT]"))
        XCTAssertFalse(event.sourceExcerpt.contains("上一轮的旧回答"))
        // Analysis text preserves closing question even on >2400-char replies.
        XCTAssertEqual(capture.fallback?.card?.state, .pending)

        // Side reading window upgrades the clipped 2400-char excerpt back to the full untruncated reply.
        let doc = PeekReadingDocument.resolve(
            evidence: event.sourceExcerpt,
            origin: nil,
            advice: nil,
            recommendation: nil,
            reason: "AGY 停下来向你确认",
            transcriptPath: event.transcriptPath
        )
        XCTAssertEqual(doc.badge, "回复正文")
        XCTAssertTrue(doc.isFromTranscript)
        XCTAssertEqual(doc.body, longBody)
    }

    @MainActor
    func testAntigravityAskQuestionPreToolUseRecordsWaitingAndNeverBlocks() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("agy-ask-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        let script = home.appendingPathComponent("hook-report.py")
        try HookManager.reporterScriptSource.write(to: script, atomically: true, encoding: .utf8)

        let questionText = "这是一个选项测试问题，请选择一个测试选项："
        let encodedQuestions = """
        [{"is_multi_select":false,"options":["(Recommended) 选项 A","选项 B"],"question":"\(questionText)"}]
        """
        let payload: [String: Any] = [
            "conversationId": "22222222-0000-4000-8000-000000000003",
            "cwd": "/tmp/test_options",
            "toolCall": [
                "id": "call-1",
                "name": "ask_question",
                "args": ["questions": encodedQuestions]
            ]
        ]

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = ["python3", script.path, "--agent", "agy", "--event", "PreToolUse"]
        var env = ProcessInfo.processInfo.environment
        env["HOME"] = home.path
        env.removeValue(forKey: "AGENT_PULSE_MASTER")
        proc.environment = env

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        try proc.run()
        stdinPipe.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: payload))
        try stdinPipe.fileHandleForWriting.close()
        proc.waitUntilExit()

        XCTAssertEqual(proc.terminationStatus, 0)
        let stdout = String(decoding: stdoutPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(stdout, "{}")

        let sessionFile = home.appendingPathComponent(".agent-pulse/sessions/agy-22222222-0000-4000-8000-000000000003.json")
        let record = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: sessionFile)) as? [String: Any]
        )
        XCTAssertEqual(record["status"] as? String, "waiting")
        XCTAssertEqual(record["tool"] as? String, "ask_question")
        XCTAssertEqual(record["toolDetail"] as? String, questionText)
        let decodedPayload = try JSONDecoder().decode(HookSessionPayload.self, from: Data(contentsOf: sessionFile))
        XCTAssertEqual(decodedPayload.nativeQuestions?.count, 1)
        XCTAssertEqual(decodedPayload.nativeQuestions?.first?.question, questionText)
        XCTAssertEqual(decodedPayload.nativeQuestions?.first?.options, ["(Recommended) 选项 A", "选项 B"])
        XCTAssertEqual(decodedPayload.nativeQuestions?.first?.isMultiSelect, false)
        let excerpt = try XCTUnwrap(record["questionExcerpt"] as? String)
        XCTAssertTrue(excerpt.contains(questionText))
        XCTAssertTrue(excerpt.contains("- (Recommended) 选项 A"))
        XCTAssertTrue(excerpt.contains("- 选项 B"))

        let nativeItem = MasterAttentionItem(
            id: "decision:agy-test",
            workstreamID: "ws-1",
            projectName: "test_options",
            title: questionText,
            reason: questionText,
            recommendation: nil,
            severity: .decision,
            primarySessionID: "agy-test",
            createdAt: Date(),
            agent: .agy,
            evidence: TriageEngine.formatExcerpt(label: "原生提问", text: excerpt)
        )
        XCTAssertGreaterThanOrEqual(nativeItem.excerptHeight, 72)
        let inline = try XCTUnwrap(PeekReadingDocument.inlineExcerpt(from: nativeItem.evidence))
        XCTAssertFalse(inline.hasPrefix("原生提问"))
        XCTAssertTrue(inline.contains("- (Recommended) 选项 A"))
        XCTAssertTrue(inline.contains("- 选项 B"))

        // When PreToolUse omits toolCall.args, fall back to reading ask_question from sibling transcript_full.jsonl.
        let fullTranscript = home.appendingPathComponent("transcript_full.jsonl")
        let compactTranscript = home.appendingPathComponent("transcript.jsonl")
        let transcriptLine: [String: Any] = [
            "type": "PLANNER_RESPONSE",
            "tool_calls": [[
                "name": "ask_question",
                "args": [
                    "questions": [[
                        "question": questionText,
                        "options": ["(Recommended) 选项 A", "选项 B", "选项 C"]
                    ]]
                ]
            ]]
        ]
        try (try JSONSerialization.data(withJSONObject: transcriptLine) + Data("\n".utf8)).write(to: fullTranscript)
        let sparsePayload: [String: Any] = [
            "conversationId": "22222222-0000-4000-8000-000000000004",
            "cwd": "/tmp/test_options",
            "transcriptPath": compactTranscript.path,
            "toolCall": ["id": "call-2", "name": "ask_question"]
        ]
        let p2 = Process()
        p2.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        p2.arguments = ["python3", script.path, "--agent", "agy", "--event", "PreToolUse"]
        p2.environment = env
        let in2 = Pipe(), out2 = Pipe()
        p2.standardInput = in2; p2.standardOutput = out2
        try p2.run()
        in2.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject: sparsePayload))
        try in2.fileHandleForWriting.close()
        p2.waitUntilExit()
        XCTAssertEqual(p2.terminationStatus, 0)
        let sessionFile2 = home.appendingPathComponent(".agent-pulse/sessions/agy-22222222-0000-4000-8000-000000000004.json")
        let rec2 = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: sessionFile2)) as? [String: Any])
        XCTAssertEqual(rec2["status"] as? String, "waiting")
        let excerpt2 = try XCTUnwrap(rec2["questionExcerpt"] as? String)
        XCTAssertTrue(excerpt2.contains("- 选项 C"))
    }
}
