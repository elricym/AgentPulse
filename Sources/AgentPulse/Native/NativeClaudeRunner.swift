import Darwin
import Foundation

extension NativeRunner {
    // Claude may persist input well before it replays the user frame on stdout.
    static func claudeRecordedInput(after file: NativeFile, sessionID: String, messageID: String, prompt: String) -> Bool {
        guard let current = NativeFile(file.path), current.inode == file.inode, current.size > file.size,
              let handle = FileHandle(forReadingAtPath: file.path) else { return false }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: UInt64(file.size))
            guard let data = try handle.read(upToCount: 1_048_576) else { return false }
            for line in data.split(separator: 10) {
                guard let row = try? JSONSerialization.jsonObject(with: line) as? JSON,
                      row["type"] as? String == "user", row["isSidechain"] as? Bool != true,
                      row["sessionId"] as? String == sessionID, row["uuid"] as? String == messageID,
                      let message = row["message"] as? JSON,
                      NativeTranscript.text(message["content"]) == prompt else { continue }
                return true
            }
        } catch { return false }
        return false
    }

    /// Claude's session registry is advisory. Never try to kill or take over a foreign process.
    static func hasClaudeWriter(_ id: String, root: URL, besidesT3: Bool = false) -> Bool {
        let files = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? []
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let info = try? JSONSerialization.jsonObject(with: data) as? JSON,
                  let session = (info["sessionId"] ?? info["session_id"]) as? String,
                  session.lowercased() == id.lowercased(), !(besidesT3 && info["entrypoint"] as? String == "t3-code"),
                  let pid = info["pid"] as? Int32 ?? Int32(file.deletingPathExtension().lastPathComponent), pid > 0 else { continue }
            if kill(pid, 0) == 0 || errno == EPERM { return true }
        }
        return false
    }

    /// Interactive Claude clients (desktop app, terminal) register here and stay alive between turns.
    static var claudeSessionsRoot: URL {
        let root = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".claude")
        return root.appendingPathComponent("sessions")
    }

    static func claude(_ child: NativeChild, _ executable: String, _ directory: URL, _ sessionID: String?,
                       _ prompt: String, _ model: String?, _ expectedFile: NativeFile?, _ emit: Handler) throws -> String {
        let id = sessionID ?? UUID().uuidString.lowercased()
        if sessionID != nil, hasClaudeWriter(id, root: claudeSessionsRoot) { throw Failure.busy }
        var args = ["-p", sessionID == nil ? "--session-id" : "--resume", id,
                    "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                    "--include-partial-messages", "--replay-user-messages", "--tools", "", "--strict-mcp-config",
                    "--disable-slash-commands", "--permission-mode", "dontAsk", "--setting-sources", "user",
                    "--settings", #"{"disableAllHooks":true}"#]
        if let model, !model.isEmpty { args += ["--model", model] }
        try child.start(executable, directory, args, codex: false)
        let messageID = UUID().uuidString.lowercased()
        try validateSelection(expectedFile, nativeID: id, codex: false)
        try child.write(["type": "user", "session_id": id, "uuid": messageID, "parent_tool_use_id": NSNull(),
                         "message": ["role": "user", "content": prompt]], submitting: true)
        try child.closeInput()
        var opened = false, accepted = false, delivered = false, partial = ""
        var nextCheck = ProcessInfo.processInfo.systemUptime + 0.5
        var lastSize = expectedFile?.size
        while true {
            let frame = try child.read {
                if child.isCancelled { throw Failure.unknown(T("已请求停止 Claude，未收到中断确认", "Claude was asked to stop but did not confirm")) }
                guard !delivered, let file = expectedFile, ProcessInfo.processInfo.systemUptime >= nextCheck else { return }
                nextCheck = ProcessInfo.processInfo.systemUptime + 0.5
                guard let current = NativeFile(file.path), current.size != lastSize else { return }
                lastSize = current.size
                guard claudeRecordedInput(after: file, sessionID: id, messageID: messageID, prompt: prompt) else { return }
                if !opened { emit(.opened(id)); opened = true }
                if !accepted { emit(.accepted(messageID)); accepted = true }
                delivered = true
                emit(.delivered(messageID))
            }
            if let returned = frame["session_id"] as? String, returned != id { throw child.failure(T("Claude 返回了其他会话 ID", "Claude returned another session’s ID")) }
            guard frame["session_id"] as? String == id, frame["parent_tool_use_id"] as? String == nil else { continue }
            if !opened { emit(.opened(id)); opened = true }
            let type = frame["type"] as? String
            // Resume may replay previous turns. Only the user UUID supplied with this request confirms delivery.
            if type == "user" && (frame["uuid"] as? String != messageID || frame["isReplay"] as? Bool != true) { continue }
            if !accepted && (type == "user" || type == "assistant" || type == "stream_event") {
                emit(.accepted(messageID))
                accepted = true
            }
            switch type {
            case "user" where !delivered:
                delivered = true
                emit(.delivered(messageID))
            case "stream_event":
                if let delta = (frame["event"] as? JSON)?["delta"] as? JSON,
                   delta["type"] as? String == "text_delta", let text = delta["text"] as? String {
                    partial += text
                    emit(.text(partial))
                }
            case "assistant":
                if let blocks = (frame["message"] as? JSON)?["content"] as? [JSON] {
                    let text = blocks.filter { $0["type"] as? String == "text" }.compactMap { $0["text"] as? String }.joined()
                    if !text.isEmpty && text != partial { partial = text; emit(.text(text)) }
                }
            case "result":
                guard frame["subtype"] as? String == "success", frame["is_error"] as? Bool == false else {
                    let error = (frame["errors"] as? [String])?.first ?? frame["result"] as? String ?? T("本轮执行失败", "This turn failed")
                    if error.contains("already in use") { throw Failure.busy }
                    throw Failure.failed("Claude · \(error.prefix(240))")
                }
                guard let result = frame["result"] as? String, !result.isEmpty else { throw child.failure(T("Claude 缺少最终回复", "Claude gave no final reply")) }
                return result
            default: break
            }
        }
    }
}
