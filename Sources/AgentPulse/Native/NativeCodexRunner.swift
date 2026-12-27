import Foundation

extension NativeRunner {
    static func codex(_ child: NativeChild, _ executable: String, _ directory: URL, _ sessionID: String?,
                      _ prompt: String, _ model: String?, _ expectedFile: NativeFile?, _ emit: Handler) throws -> String {
        let args = ["app-server", "--stdio", "-c", "thread_unload_delay_secs=0", "-c", "features.hooks=false",
                    "-c", "features.apps=false", "-c", "features.plugins=false", "-c", "features.multi_agent=false",
                    "-c", "web_search=\"disabled\""]
        try child.start(executable, directory, args, codex: true)
        var nextID = 0
        var early: [JSON] = []
        func receive(_ tick: () throws -> Void) throws -> JSON {
            let frame = try child.read(tick: tick)
            if let requestID = frame["id"], frame["method"] != nil {
                // Never grant an approval or answer an elicitation on the user's behalf.
                try? child.write(["id": requestID, "error": ["code": -32601, "message": "Unsupported request"]])
                throw child.failure(T("该轮次需要在原客户端处理交互请求", "This turn needs an answer in its own app"))
            }
            return frame
        }
        func rpc(_ method: String, _ params: JSON) throws -> JSON {
            try child.checkBeforeSend()
            nextID += 1
            let sending = method == "turn/start"
            try child.write(["id": nextID, "method": method, "params": params], submitting: sending)
            while true {
                let frame = try receive {
                    if !sending { try child.checkBeforeSend() }
                    else if child.isCancelled { child.limitRemainingTime(3) }
                }
                guard frame["id"] as? Int == nextID else {
                    // Some runtimes emit item/turn notifications before replying to turn/start.
                    if sending {
                        guard early.count < 1024 else { throw child.failure(T("等待轮次确认时收到过多通知", "Too many notices while waiting for the turn")) }
                        early.append(frame)
                    }
                    continue
                }
                if let error = frame["error"] as? JSON {
                    let message = error["message"] as? String ?? T("请求未通过", "The request was refused")
                    if message.contains("already has an active writer") { throw Failure.busy }
                    throw Failure.failed("Codex \(method) · \(message.prefix(240))")
                }
                guard let result = frame["result"] as? JSON else { throw child.failure(T("Codex 响应格式不正确", "Codex sent an unexpected response")) }
                return result
            }
        }

        _ = try rpc("initialize", ["clientInfo": ["name": "agentpulse", "title": "AgentPulse", "version": "1.0"]])
        try child.write(["method": "initialized", "params": JSON()])
        // A blank mcp_servers table still inherits the user's tools. Disable each effective entry.
        guard let config = try rpc("config/read", ["cwd": directory.path, "includeLayers": false])["config"] as? JSON else {
            throw Failure.failed(T("无法读取 Codex 项目配置", "The Codex project settings could not be read"))
        }
        let servers = config["mcp_servers"] as? JSON ?? [:]
        var params: JSON = ["cwd": directory.path, "approvalPolicy": "never", "sandbox": "read-only",
                            "config": ["mcp_servers": servers.mapValues { _ in ["enabled": false] }]]
        if let model, !model.isEmpty { params["model"] = model }
        func validate(_ result: JSON) throws -> String {
            guard let thread = result["thread"] as? JSON, let id = thread["id"] as? String,
                  UUID(uuidString: id) != nil, sessionID == nil || id == sessionID,
                  thread["ephemeral"] as? Bool == false, let cwd = thread["cwd"] as? String,
                  nativePath(cwd) == directory.path else {
                throw Failure.failed(T("Codex 会话或项目目录不匹配，已停止发送。", "The Codex session or project folder does not match, so nothing was sent."))
            }
            if (thread["status"] as? JSON)?["type"] as? String == "active" { throw Failure.busy }
            return id
        }
        if let sessionID {
            _ = try validate(rpc("thread/read", ["threadId": sessionID, "includeTurns": false]))
            // Acquiring the writer can itself append thread settings. Check the snapshot just before resume.
            try validateSelection(expectedFile, nativeID: sessionID, codex: true)
            params["threadId"] = sessionID
            params["excludeTurns"] = true
        } else {
            params["threadSource"] = "user"
            params["ephemeral"] = false
        }
        let opened = try rpc(sessionID == nil ? "thread/start" : "thread/resume", params)
        let id = try validate(opened)
        defer {
            // The final close also releases the writer if unsubscribe is unsupported or races shutdown.
            try? child.write(["id": -2, "method": "thread/unsubscribe", "params": ["threadId": id]])
        }
        guard let sandbox = opened["sandbox"] as? JSON, sandbox["type"] as? String == "readOnly",
              sandbox["networkAccess"] as? Bool != true, opened["approvalPolicy"] as? String == "never" else {
            throw Failure.failed(T("Codex 未确认只读权限，已停止发送。", "Codex did not confirm read-only access, so nothing was sent."))
        }
        emit(.opened(id))
        let response = try rpc("turn/start", ["threadId": id, "input": [["type": "text", "text": prompt]]])
        guard let turnID = (response["turn"] as? JSON)?["id"] as? String, !turnID.isEmpty else {
            throw child.failure(T("Codex 未返回轮次 ID", "Codex did not return a turn ID"))
        }
        emit(.accepted(turnID))
        var delivered = false, interruptSent = false
        var itemID: String?, partial = "", final = ""
        func tick() throws {
            guard child.isCancelled else { return }
            child.limitRemainingTime(4)
            // turn/start can be acknowledged before an active turn exists.
            if delivered && !interruptSent {
                interruptSent = true
                try child.write(["id": -1, "method": "turn/interrupt", "params": ["threadId": id, "turnId": turnID]])
            }
        }
        var queued = early.makeIterator()
        while true {
            let frame = try queued.next() ?? receive(tick)
            guard let p = frame["params"] as? JSON, p["threadId"] as? String == id else { continue }
            let turn = p["turn"] as? JSON
            guard (p["turnId"] as? String ?? turn?["id"] as? String) == turnID else { continue }
            switch frame["method"] as? String {
            case "item/agentMessage/delta":
                if let delta = p["delta"] as? String, let current = p["itemId"] as? String {
                    if itemID != current { partial = ""; itemID = current }
                    partial += delta
                    emit(.text(partial))
                }
            case "item/completed":
                guard let item = p["item"] as? JSON else { continue }
                if item["type"] as? String == "userMessage" && !delivered {
                    delivered = true
                    emit(.delivered(turnID))
                }
                if item["type"] as? String == "agentMessage", let text = item["text"] as? String {
                    if item["phase"] as? String != "commentary" { final = text }
                    if partial != text { emit(.text(text)) }
                }
            case "turn/completed":
                switch turn?["status"] as? String {
                case "completed":
                    if let items = turn?["items"] as? [JSON], let item = items.last(where: {
                        $0["type"] as? String == "agentMessage" && $0["phase"] as? String != "commentary"
                    }), let text = item["text"] as? String { final = text }
                    guard !final.isEmpty else { throw child.failure(T("Codex 缺少最终回复", "Codex gave no final reply")) }
                    return final
                case "interrupted": throw Failure.stopped
                case "failed":
                    let message = (turn?["error"] as? JSON)?["message"] as? String ?? T("本轮执行失败", "This turn failed")
                    throw Failure.failed("Codex · \(message.prefix(240))")
                default: throw child.failure(T("Codex 未确认本轮执行状态", "Codex did not confirm how this turn ended"))
                }
            default: break
            }
        }
    }
}
