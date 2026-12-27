import Foundation

/// Reads incremental byte-offset deltas from Claude / Codex / AGY JSONL transcripts.
final class TranscriptTailReader: @unchecked Sendable {
    struct DeltaResult {
        let excerpt: String
        let newOffset: UInt64
        let bytesRead: UInt64
    }

    private struct CachedActivity {
        let fileSize: UInt64
        let modifiedAt: Date
        let text: String?
    }

    private let cacheLock = NSLock()
    private var activityCache: [String: CachedActivity] = [:]
    private var fullMessageCache: [String: CachedActivity] = [:]

    /// Reads a bounded excerpt of appended JSONL. A split final record stays pending for the next read.
    func readDelta(path: String, previousOffset: UInt64) -> DeltaResult? {
        let url = URL(fileURLWithPath: path)
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        guard let fileSize = try? handle.seekToEnd(), fileSize > 0 else { return nil }
        let previous = previousOffset <= fileSize ? previousOffset : 0
        guard previous < fileSize else {
            return DeltaResult(excerpt: "", newOffset: fileSize, bytesRead: 0)
        }

        let start = fileSize - min(fileSize - previous, 65_536)
        // Only a window cut through a record needs resynchronizing. An ordinary cursor
        // points directly at the next message, which might be the only update.
        let prefix: UInt64 = start > previous ? 1 : 0
        do { try handle.seek(toOffset: start - prefix) } catch { return nil }
        guard let data = try? handle.read(upToCount: Int(fileSize - start + prefix)),
              data.count == Int(fileSize - start + prefix) else { return nil }
        let window = data.dropFirst(Int(prefix))
        var lines = window.split(separator: 10, omittingEmptySubsequences: false)[...]
        if prefix == 1 && data.first != 10 { lines = lines.dropFirst() }

        var next = fileSize
        var snippets: [String] = []
        for line in lines.suffix(60) where !line.isEmpty {
            guard let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                // Keep complete JSON even without a trailing newline, but retry partial UTF-8/JSON.
                if line.endIndex == data.endIndex { next -= UInt64(line.count) }
                continue
            }
            if let snippet = extractReadableLine(from: json), snippets.last != snippet {
                snippets.append(snippet)
            }
        }

        // Keep the most informative last ~2200 chars for the Master Brain prompt
        let joined = snippets.suffix(14).joined(separator: "\n")
        let bounded = joined.count > 2200 ? String(joined.suffix(2200)) : joined

        return DeltaResult(excerpt: bounded, newOffset: next, bytesRead: next - previous)
    }

    /// Reads the latest intermediate assistant output (visible text, progress focus, or thinking)
    /// from the current turn of a Claude / Codex / AGY JSONL transcript.
    /// Cached by `(fileSize, modifiedAt)` so repeated UI ticks do no disk reads when unchanged.
    func readLatestAssistantActivity(path: String) -> String? {
        guard !path.isEmpty else { return nil }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let fileSize = attrs[.size] as? UInt64,
              let modifiedAt = attrs[.modificationDate] as? Date,
              fileSize > 0 else {
            return nil
        }

        cacheLock.lock()
        if let cached = activityCache[path],
           cached.fileSize == fileSize,
           cached.modifiedAt == modifiedAt {
            cacheLock.unlock()
            return cached.text
        }
        cacheLock.unlock()

        let url = URL(fileURLWithPath: path)
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        let maxWindow: UInt64 = 65_536
        let startOffset: UInt64 = fileSize > maxWindow ? fileSize - maxWindow : 0
        handle.seek(toFileOffset: startOffset)
        let data = handle.readDataToEndOfFile()
        let extracted = Self.extractLatestAssistantActivity(
            data: data,
            droppedFirstLine: startOffset > 0
        )

        cacheLock.lock()
        if activityCache.count > 64 {
            activityCache.removeAll()
        }
        activityCache[path] = CachedActivity(fileSize: fileSize, modifiedAt: modifiedAt, text: extracted)
        cacheLock.unlock()

        return extracted
    }

    /// Reads the latest full, unclipped visible assistant message (preserving Markdown formatting)
    /// from the current turn of a Claude / Codex / AGY JSONL transcript.
    /// Cached by `(fileSize, modifiedAt)` so repeated UI updates do no disk reads when unchanged.
    func readLatestAssistantMessage(path: String) -> String? {
        guard !path.isEmpty else { return nil }
        let effectivePath = Self.resolveFullTranscriptPath(path)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: effectivePath),
              let fileSize = attrs[.size] as? UInt64,
              let modifiedAt = attrs[.modificationDate] as? Date,
              fileSize > 0 else {
            return nil
        }

        cacheLock.lock()
        if let cached = fullMessageCache[effectivePath],
           cached.fileSize == fileSize,
           cached.modifiedAt == modifiedAt {
            cacheLock.unlock()
            return cached.text
        }
        cacheLock.unlock()

        let url = URL(fileURLWithPath: effectivePath)
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }

        let maxWindow: UInt64 = 262_144
        let startOffset: UInt64 = fileSize > maxWindow ? fileSize - maxWindow : 0
        handle.seek(toFileOffset: startOffset)
        let data = handle.readDataToEndOfFile()
        let extracted = Self.extractLatestAssistantMessage(
            data: data,
            droppedFirstLine: startOffset > 0
        )

        cacheLock.lock()
        if fullMessageCache.count > 64 {
            fullMessageCache.removeAll()
        }
        fullMessageCache[effectivePath] = CachedActivity(fileSize: fileSize, modifiedAt: modifiedAt, text: extracted)
        cacheLock.unlock()

        return extracted
    }

    /// Antigravity writes compact `transcript.jsonl` alongside untruncated `transcript_full.jsonl`.
    /// Prefer the sibling full log when reading complete assistant replies.
    static func resolveFullTranscriptPath(_ path: String) -> String {
        let url = URL(fileURLWithPath: path)
        guard url.lastPathComponent == "transcript.jsonl" else { return path }
        let fullURL = url.deletingLastPathComponent().appendingPathComponent("transcript_full.jsonl")
        if FileManager.default.fileExists(atPath: fullURL.path) {
            return fullURL.path
        }
        return path
    }

    /// Parses a JSONL tail backwards to find the newest full visible assistant message
    /// in the current turn, preserving full Markdown (skipping internal thinking blocks).
    static func extractLatestAssistantMessage(from raw: String, droppedFirstLine: Bool = false) -> String? {
        extractLatestAssistantMessage(data: Data(raw.utf8), droppedFirstLine: droppedFirstLine)
    }

    private static func extractLatestAssistantMessage(data: Data, droppedFirstLine: Bool) -> String? {
        var end = data.endIndex
        while end > data.startIndex {
            let newline = data[..<end].lastIndex { $0 == 10 || $0 == 13 }
            if newline == nil && droppedFirstLine { break }
            let start = newline.map { $0 + 1 } ?? data.startIndex
            let line = data[start..<end]
            end = newline ?? data.startIndex
            guard !line.isEmpty,
                  let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                continue
            }

            if isUserTurnBoundary(json) {
                return nil
            }
            if let text = extractFullAssistantMessageText(from: json) {
                return text
            }
        }
        return nil
    }

    private static func extractFullAssistantMessageText(from obj: [String: Any]) -> String? {
        let rawType = (obj["type"] as? String ?? obj["role"] as? String ?? "").lowercased()

        // 1. Claude assistant message (`message.content`: join visible `text` blocks, ignore `thinking`)
        if let msg = obj["message"] as? [String: Any] {
            let role = (msg["role"] as? String ?? rawType).lowercased()
            if role == "assistant" {
                if let str = msg["content"] as? String {
                    let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { return trimmed }
                }
                if let arr = msg["content"] as? [[String: Any]] {
                    var parts: [String] = []
                    for item in arr {
                        let itemType = (item["type"] as? String ?? "").lowercased()
                        if itemType == "text", let text = item["text"] as? String {
                            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                            if !trimmed.isEmpty { parts.append(trimmed) }
                        }
                    }
                    if !parts.isEmpty {
                        return parts.joined(separator: "\n\n")
                    }
                }
            }
        }

        // 2. Codex response_item / event_msg
        if let payload = obj["payload"] as? [String: Any] {
            let pType = (payload["type"] as? String ?? "").lowercased()
            let pRole = (payload["role"] as? String ?? "").lowercased()
            if rawType == "response_item", pType == "message", pRole == "assistant",
               let arr = payload["content"] as? [[String: Any]] {
                var parts: [String] = []
                for item in arr {
                    let itemType = (item["type"] as? String ?? "").lowercased()
                    if (itemType == "output_text" || itemType == "text"),
                       let text = item["text"] as? String {
                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty { parts.append(trimmed) }
                    }
                }
                if !parts.isEmpty {
                    return parts.joined(separator: "\n\n")
                }
            }
            if rawType == "event_msg", pType == "task_complete",
               let msg = payload["last_agent_message"] as? String {
                let trimmed = msg.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
            if rawType == "event_msg", pType == "agent_message",
               let msg = payload["message"] as? String {
                let trimmed = msg.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
            if rawType == "event_msg", pType == "item_completed",
               let item = payload["item"] as? [String: Any],
               (item["type"] as? String ?? "").lowercased() == "agentmessage",
               let arr = item["content"] as? [[String: Any]] {
                var parts: [String] = []
                for part in arr {
                    if let text = part["text"] as? String {
                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty { parts.append(trimmed) }
                    }
                }
                if !parts.isEmpty {
                    return parts.joined(separator: "\n\n")
                }
            }
        }

        // 3. Antigravity PLANNER_RESPONSE (uses `content` in transcript_full.jsonl, or `response`/`assistantMessage`)
        if rawType == "planner_response" || obj["response"] != nil || obj["assistantMessage"] != nil {
            let candidate = (obj["response"] as? String)
                ?? (obj["assistantMessage"] as? String)
                ?? (rawType == "planner_response" ? (obj["content"] as? String) : nil)
            if let response = candidate {
                let trimmed = response.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }

        return nil
    }

    /// Parses a JSONL tail backwards to find the newest intermediate assistant output
    /// in the current turn (stopping at the latest real user prompt).
    static func extractLatestAssistantActivity(from raw: String, droppedFirstLine: Bool = false) -> String? {
        extractLatestAssistantActivity(data: Data(raw.utf8), droppedFirstLine: droppedFirstLine)
    }

    // Scan only as far back as needed. A truncated UTF-8 scalar in the first
    // record must not invalidate the complete records that follow it.
    private static func extractLatestAssistantActivity(data: Data, droppedFirstLine: Bool) -> String? {
        var end = data.endIndex
        while end > data.startIndex {
            let newline = data[..<end].lastIndex { $0 == 10 || $0 == 13 }
            if newline == nil && droppedFirstLine { break }
            let start = newline.map { $0 + 1 } ?? data.startIndex
            let line = data[start..<end]
            end = newline ?? data.startIndex
            guard !line.isEmpty,
                  let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                continue
            }

            if isUserTurnBoundary(json) {
                return nil
            }
            if let rawText = extractAssistantActivityText(from: json),
               let cleaned = cleanCompactActivity(rawText) {
                return cleaned
            }
        }
        return nil
    }

    private static func isUserTurnBoundary(_ obj: [String: Any]) -> Bool {
        let rawType = (obj["type"] as? String ?? obj["role"] as? String ?? "").lowercased()

        // Antigravity
        if rawType == "user_input" || obj["userInput"] != nil || obj["user_input"] != nil {
            return true
        }

        // Codex
        if let payload = obj["payload"] as? [String: Any] {
            let pType = (payload["type"] as? String ?? "").lowercased()
            let pRole = (payload["role"] as? String ?? "").lowercased()
            if rawType == "event_msg" && pType == "user_message" {
                return true
            }
            if rawType == "event_msg", pType == "item_completed",
               let item = payload["item"] as? [String: Any],
               (item["type"] as? String ?? "").lowercased() == "usermessage" {
                return true
            }
            if rawType == "response_item" && pType == "message" && pRole == "user" {
                if let content = payload["content"] as? [[String: Any]] {
                    let hasRealUserText = content.contains { item in
                        guard let text = item["text"] as? String else { return false }
                        return SessionMetadataResolver.cleanCodexUserPrompt(text) != nil
                    }
                    return hasRealUserText
                }
                return true
            }
        }

        // Claude: `type == "user"` with non-tool_result content marks a new user turn.
        if rawType == "user", (obj["isMeta"] as? Bool) != true,
           let msg = obj["message"] as? [String: Any] {
            if let str = msg["content"] as? String {
                return !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            if let arr = msg["content"] as? [[String: Any]] {
                let hasToolResult = arr.contains { ($0["type"] as? String ?? "").lowercased() == "tool_result" }
                if hasToolResult { return false }
                let hasText = arr.contains { item in
                    let t = (item["type"] as? String ?? "").lowercased()
                    let text = (item["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    return t == "text" && !text.isEmpty
                }
                return hasText
            }
        }

        return false
    }

    private static func extractAssistantActivityText(from obj: [String: Any]) -> String? {
        let rawType = (obj["type"] as? String ?? obj["role"] as? String ?? "").lowercased()

        // 1. Claude assistant message (`message.content`: prefer visible `text` over `thinking`)
        if let msg = obj["message"] as? [String: Any] {
            let role = (msg["role"] as? String ?? rawType).lowercased()
            if role == "assistant" {
                if let str = msg["content"] as? String, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return str
                }
                if let arr = msg["content"] as? [[String: Any]] {
                    var lastText: String?
                    var lastThinking: String?
                    for item in arr {
                        let itemType = (item["type"] as? String ?? "").lowercased()
                        if itemType == "text", let text = item["text"] as? String,
                           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            lastText = text
                        } else if itemType == "thinking", let thought = item["thinking"] as? String,
                                  !thought.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            lastThinking = thought
                        }
                    }
                    if let lastText { return lastText }
                    if let lastThinking { return lastThinking }
                }
            }
        }

        // 2. Codex response_item / event_msg
        if let payload = obj["payload"] as? [String: Any] {
            let pType = (payload["type"] as? String ?? "").lowercased()
            let pRole = (payload["role"] as? String ?? "").lowercased()
            if rawType == "response_item", pType == "message", pRole == "assistant",
               let arr = payload["content"] as? [[String: Any]] {
                var lastText: String?
                for item in arr {
                    let itemType = (item["type"] as? String ?? "").lowercased()
                    if (itemType == "output_text" || itemType == "text"),
                       let text = item["text"] as? String,
                       !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        lastText = text
                    }
                }
                if let lastText { return lastText }
            }
            if rawType == "event_msg", pType == "agent_message",
               let msg = payload["message"] as? String,
               !msg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return msg
            }
            if rawType == "event_msg", pType == "task_complete",
               let msg = payload["last_agent_message"] as? String,
               !msg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return msg
            }
            if rawType == "event_msg", pType == "item_completed",
               let item = payload["item"] as? [String: Any] {
                let itemType = (item["type"] as? String ?? "").lowercased()
                if itemType == "agentmessage", let arr = item["content"] as? [[String: Any]] {
                    var lastText: String?
                    for part in arr {
                        if let text = part["text"] as? String,
                           !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            lastText = text
                        }
                    }
                    if let lastText { return lastText }
                } else if itemType == "reasoning", let summaries = item["summary_text"] as? [String] {
                    for text in summaries.reversed() {
                        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            return text
                        }
                    }
                }
            }
            if rawType == "event_msg", pType == "agent_reasoning",
               let text = payload["text"] as? String,
               !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return text
            }
            if rawType == "response_item", pType == "reasoning",
               let summaries = payload["summary"] as? [[String: Any]] {
                for item in summaries.reversed() {
                    if let text = item["text"] as? String,
                       !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        return text
                    }
                }
            }
        }

        // 3. Antigravity PLANNER_RESPONSE: prefer response/content > update_focus > thinking
        if rawType == "planner_response" || obj["response"] != nil || obj["assistantMessage"] != nil {
            let candidate = (obj["response"] as? String)
                ?? (obj["assistantMessage"] as? String)
                ?? (rawType == "planner_response" ? (obj["content"] as? String) : nil)
            if let response = candidate,
               !response.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return response
            }
            if let toolCalls = obj["tool_calls"] as? [[String: Any]] {
                for call in toolCalls.reversed() {
                    let name = (call["name"] as? String ?? "").lowercased()
                    if name == "update_focus",
                       let args = call["args"] as? [String: Any],
                       let focus = args["focus"] as? String,
                       !focus.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        return focus
                    }
                }
            }
            if let thinking = obj["thinking"] as? String ?? obj["thought"] as? String,
               !thinking.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return thinking
            }
        }

        return nil
    }

    /// Cleans multi-line markdown / prose into a crisp single-line label for the collapsed island.
    static func cleanCompactActivity(_ raw: String, limit: Int = 80) -> String? {
        var inCodeBlock = false
        var chosen: String?

        for rawLine in raw.components(separatedBy: .newlines) {
            var line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.hasPrefix("```") {
                inCodeBlock.toggle()
                continue
            }
            if inCodeBlock || line.isEmpty { continue }
            // Skip pure XML/system wrapper tags
            if line.hasPrefix("<") && line.hasSuffix(">") { continue }

            // Strip leading markdown heading / quote / bullet markers
            while line.hasPrefix("#") || line.hasPrefix(">") {
                line.removeFirst()
                line = line.trimmingCharacters(in: .whitespaces)
            }
            if line.hasPrefix("- ") || line.hasPrefix("* ") || line.hasPrefix("• ") {
                line = String(line.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            } else if let range = line.range(of: #"^\d+\.\s+"#, options: .regularExpression) {
                line.removeSubrange(range)
                line = line.trimmingCharacters(in: .whitespaces)
            }

            // Strip inline markdown formatting characters
            line = line
                .replacingOccurrences(of: "**", with: "")
                .replacingOccurrences(of: "__", with: "")
                .replacingOccurrences(of: "`", with: "")
                .split(whereSeparator: { $0.isWhitespace })
                .joined(separator: " ")

            // Trim trailing colon often used to introduce the next tool call
            while line.hasSuffix(":") || line.hasSuffix("：") {
                line.removeLast()
                line = line.trimmingCharacters(in: .whitespaces)
            }

            if !line.isEmpty {
                chosen = line
                break
            }
        }

        guard let text = chosen, !text.isEmpty else { return nil }
        if text.count <= limit {
            return text
        }
        return String(text.prefix(limit - 1)) + "…"
    }

    private func extractReadableLine(from obj: [String: Any]) -> String? {
        let rawType = (obj["type"] as? String ?? obj["role"] as? String ?? "").lowercased()

        // 1. Direct message/content (Claude / AGY / Codex)
        if let msg = obj["message"] as? [String: Any] {
            let role = (msg["role"] as? String ?? rawType).uppercased()
            if let text = extractText(from: msg["content"]) {
                let limit = (role == "ASSISTANT") ? 1200 : 280
                return "[\(role)] \(clean(text, limit: limit))"
            }
        }

        // 2. Codex response_item / event_msg payload
        if let payload = obj["payload"] as? [String: Any] {
            if rawType == "session_meta" || rawType == "world_state" || rawType == "turn_context" || rawType == "token_usage_record" {
                return nil
            }
            let pType = (payload["type"] as? String ?? "").lowercased()
            if pType == "token_count" || pType == "task_started" || pType == "thread_settings_applied" || pType == "additional_tools" {
                return nil
            }
            if pType == "function_call" || pType == "custom_tool_call" {
                let name = payload["name"] as? String ?? "tool"
                return "[TOOL] \(name)"
            }
            if rawType == "event_msg", pType == "task_complete",
               let msg = payload["last_agent_message"] as? String,
               !msg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "[ASSISTANT] \(clean(msg, limit: 1200))"
            }
            if rawType == "event_msg", pType == "agent_message",
               let msg = payload["message"] as? String,
               !msg.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "[ASSISTANT] \(clean(msg, limit: 1200))"
            }
            if rawType == "event_msg", pType == "user_message",
               let msg = payload["message"] as? String,
               let cleanedPrompt = SessionMetadataResolver.cleanCodexUserPrompt(msg, limit: 280) {
                return "[USER] \(cleanedPrompt)"
            }
            if rawType == "event_msg", pType == "item_completed",
               let item = payload["item"] as? [String: Any] {
                let itemType = (item["type"] as? String ?? "").lowercased()
                if itemType == "agentmessage", let text = extractText(from: item["content"]) {
                    return "[ASSISTANT] \(clean(text, limit: 1200))"
                }
                if itemType == "usermessage", let text = extractText(from: item["content"]),
                   let cleanedPrompt = SessionMetadataResolver.cleanCodexUserPrompt(text, limit: 280) {
                    return "[USER] \(cleanedPrompt)"
                }
                if itemType == "commandexecution" {
                    let cmd: String?
                    if let arr = item["command"] as? [String] {
                        cmd = arr.joined(separator: " ")
                    } else {
                        cmd = item["command"] as? String
                    }
                    if let cmd, !cmd.isEmpty {
                        return "[TOOL] exec: \(clean(cmd, limit: 160))"
                    }
                }
                if itemType == "mcptoolcall" {
                    let tool = item["tool"] as? String ?? item["server"] as? String ?? "mcp"
                    return "[TOOL] \(tool)"
                }
                return nil
            }
            if rawType == "response_item", pType == "message" {
                let role = (payload["role"] as? String ?? "").lowercased()
                if role == "developer" || role == "system" {
                    return nil
                }
                if let text = extractText(from: payload["content"]) {
                    if role == "assistant" {
                        return "[ASSISTANT] \(clean(text, limit: 1200))"
                    }
                    if role == "user" {
                        guard let cleanedPrompt = SessionMetadataResolver.cleanCodexUserPrompt(text, limit: 280) else {
                            return nil
                        }
                        return "[USER] \(cleanedPrompt)"
                    }
                    return "[\(role.isEmpty ? "EVENT" : role.uppercased())] \(clean(text, limit: 220))"
                }
                return nil
            }
            if let msg = payload["message"] as? String {
                return "[MSG] \(clean(msg, limit: 220))"
            }
            if let text = extractText(from: payload["content"]) {
                let role = (payload["role"] as? String ?? "EVENT").uppercased()
                if role == "DEVELOPER" || role == "SYSTEM" {
                    return nil
                }
                let limit = (role == "ASSISTANT") ? 1200 : 220
                return "[\(role)] \(clean(text, limit: limit))"
            }
        }

        // 3. Antigravity transcript entries
        if let userInput = obj["userInput"] as? String ?? obj["user_input"] as? String {
            return "[USER] \(clean(userInput, limit: 220))"
        }
        if rawType == "user_input", let content = extractText(from: obj["content"]) {
            return "[USER] \(clean(content, limit: 220))"
        }
        if let assistant = (obj["response"] as? String)
            ?? (obj["assistantMessage"] as? String)
            ?? (rawType == "planner_response" ? extractText(from: obj["content"]) : nil) {
            return "[ASSISTANT] \(clean(assistant, limit: 1200))"
        }
        if let content = extractText(from: obj["content"]) {
            let label = rawType.isEmpty ? "LOG" : rawType.uppercased()
            return "[\(label)] \(clean(content, limit: 220))"
        }

        return nil
    }

    private func extractText(from value: Any?) -> String? {
        if let s = value as? String {
            return s.isEmpty ? nil : s
        }
        if let arr = value as? [[String: Any]] {
            var pieces: [String] = []
            for item in arr {
                let itemType = (item["type"] as? String ?? "").lowercased()
                if itemType == "tool_use" || itemType == "tool_call", let name = item["name"] as? String {
                    pieces.append("tool:\(name)")
                } else if let text = item["text"] as? String, !text.isEmpty {
                    pieces.append(text)
                }
            }
            let combined = pieces.joined(separator: " ")
            return combined.isEmpty ? nil : combined
        }
        return nil
    }

    private func clean(_ text: String, limit: Int) -> String {
        let collapsed = text
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        if collapsed.count <= limit {
            return collapsed
        }
        return String(collapsed.prefix(limit - 1)) + "…"
    }
}
