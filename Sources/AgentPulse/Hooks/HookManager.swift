import Foundation

@MainActor
final class HookManager: ObservableObject {
    struct AgentHookStatus: Identifiable {
        let agent: AgentKind
        let configPath: String
        let isInstalled: Bool
        let eventsSummary: String
        /// Computed, so it follows a language switch.
        var note: String {
            agent == .agy
                ? T("仅在 Stop 回复时请求 Master，ask_question 提问只读同步状态、不拦截其他工具权限", "Pulse wakes on Stop. Native ask_question prompts sync read-only; other tool permissions are untouched.")
                : T("仅在 Stop 回复时触发 Master 决策，提问等工具只读同步状态、不卡住原生交互", "Pulse wakes only when a session stops. Questions and tools never block it.")
        }

        var id: String { agent.rawValue }
    }

    @Published private(set) var statuses: [AgentHookStatus] = []
    @Published var lastFeedback: String? = nil

    private let homeDir = FileManager.default.homeDirectoryForCurrentUser
    private let marker = "agent-pulse/hook-report.py"

    var baseDir: URL {
        homeDir.appendingPathComponent(".agent-pulse", isDirectory: true)
    }

    var reporterURL: URL {
        baseDir.appendingPathComponent("hook-report.py")
    }

    var installedCount: Int {
        statuses.filter(\.isInstalled).count
    }

    init() {
        syncReporterScriptIfPresent()
        refreshStatuses()
    }

    /// Keep `~/.agent-pulse/hook-report.py` aligned with app upgrades without modifying external tool configs.
    private func syncReporterScriptIfPresent() {
        if FileManager.default.fileExists(atPath: reporterURL.path) {
            try? ensureReporterScript()
        }
    }

    func configURL(for agent: AgentKind) -> URL {
        switch agent {
        case .claude:
            return homeDir.appendingPathComponent(".claude/settings.json")
        case .codex:
            return homeDir.appendingPathComponent(".codex/hooks.json")
        case .agy:
            return homeDir.appendingPathComponent(".gemini/config/hooks.json")
        }
    }

    func refreshStatuses() {
        statuses = [
            AgentHookStatus(
                agent: .claude,
                configPath: "~/.claude/settings.json",
                isInstalled: isInstalled(for: .claude),
                eventsSummary: "UserPromptSubmit · Pre/PostToolUse · Notification · Stop"
            ),
            AgentHookStatus(
                agent: .codex,
                configPath: "~/.codex/hooks.json",
                isInstalled: isInstalled(for: .codex),
                eventsSummary: "SessionStart · UserPromptSubmit · Pre/PostToolUse · Stop"
            ),
            AgentHookStatus(
                agent: .agy,
                configPath: "~/.gemini/config/hooks.json",
                isInstalled: isInstalled(for: .agy),
                eventsSummary: "SessionStart · Pre/PostInvocation · PreToolUse(提问) · PostToolUse · Stop"
            )
        ]
    }

    func isInstalled(for agent: AgentKind) -> Bool {
        let url = configURL(for: agent)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            return false
        }
        return text.contains(marker)
    }

    func installAll() {
        do {
            try ensureReporterScript()
            for agent in AgentKind.allCases {
                try installHook(for: agent)
            }
            lastFeedback = T("已为 Claude、Codex 和 AGY 安装 Hook（原配置已备份）。", "Installed hooks for Claude, Codex & AGY (backups saved).")
        } catch {
            lastFeedback = T("安装失败：\(error.localizedDescription)", "Install failed: \(error.localizedDescription)")
        }
        refreshStatuses()
    }

    func uninstallAll() {
        do {
            for agent in AgentKind.allCases {
                try uninstallHook(for: agent)
            }
            lastFeedback = T("已移除全部 Agent Pulse Hook。", "Removed all Agent Pulse hooks.")
        } catch {
            lastFeedback = T("移除失败：\(error.localizedDescription)", "Uninstall failed: \(error.localizedDescription)")
        }
        refreshStatuses()
    }

    func toggle(agent: AgentKind) {
        do {
            if isInstalled(for: agent) {
                try uninstallHook(for: agent)
                lastFeedback = T("已移除 \(agent.displayName) Hook。", "Removed \(agent.displayName) hook.")
            } else {
                try ensureReporterScript()
                try installHook(for: agent)
                lastFeedback = T("已安装 \(agent.displayName) Hook（原配置已备份）。", "Installed \(agent.displayName) hook (backup saved).")
            }
        } catch {
            lastFeedback = "\(agent.displayName): \(error.localizedDescription)"
        }
        refreshStatuses()
    }

    // MARK: - Reporter Installation

    func ensureReporterScript() throws {
        let fm = FileManager.default
        try fm.createDirectory(at: baseDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: baseDir.appendingPathComponent("sessions", isDirectory: true), withIntermediateDirectories: true)

        try Self.reporterScriptSource.write(to: reporterURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: reporterURL.path)
    }

    // MARK: - Per-Agent Safe JSON Merge

    private func installHook(for agent: AgentKind) throws {
        let url = configURL(for: agent)
        try ensureParentAndBackup(url: url)
        var root = try readJSONObject(url: url)

        switch agent {
        case .claude:
            installClaudeOrCodex(
                into: &root,
                agent: .claude,
                events: [
                    ("UserPromptSubmit", true),
                    ("PreToolUse", true),
                    ("PostToolUse", true),
                    ("Notification", true),
                    ("Stop", true),
                    ("SessionEnd", true)
                ]
            )
        case .codex:
            installClaudeOrCodex(
                into: &root,
                agent: .codex,
                events: [
                    ("SessionStart", false),
                    ("UserPromptSubmit", false),
                    ("PreToolUse", true),
                    ("PostToolUse", true),
                    ("Stop", false)
                ]
            )
        case .agy:
            installAntigravity(into: &root)
        }

        try writeJSONObject(root, to: url)
    }

    private func uninstallHook(for agent: AgentKind) throws {
        let url = configURL(for: agent)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try ensureParentAndBackup(url: url)
        var root = try readJSONObject(url: url)

        switch agent {
        case .claude, .codex:
            if var hooksDict = root["hooks"] as? [String: Any] {
                for (event, val) in hooksDict {
                    if let groups = val as? [[String: Any]] {
                        let filtered = groups.filter { !groupContainsMarker($0) }
                        if filtered.isEmpty {
                            hooksDict.removeValue(forKey: event)
                        } else {
                            hooksDict[event] = filtered
                        }
                    }
                }
                if hooksDict.isEmpty {
                    root.removeValue(forKey: "hooks")
                } else {
                    root["hooks"] = hooksDict
                }
            }
        case .agy:
            root.removeValue(forKey: "agent-pulse")
        }

        try writeJSONObject(root, to: url)
    }

    private func installClaudeOrCodex(
        into root: inout [String: Any],
        agent: AgentKind,
        events: [(String, Bool)]
    ) {
        var hooksDict = (root["hooks"] as? [String: Any]) ?? [:]
        let scriptPath = "~/.agent-pulse/hook-report.py"

        for (event, includeMatcher) in events {
            var groups = (hooksDict[event] as? [[String: Any]]) ?? []
            // Remove any previous AgentPulse entries for idempotency
            groups.removeAll { groupContainsMarker($0) }

            var handler: [String: Any] = [
                "type": "command",
                "command": "python3 \(scriptPath) --agent \(agent.rawValue) --event \(event)"
            ]
            if event == "Stop" {
                handler["timeout"] = 600
            }
            var entry: [String: Any] = ["hooks": [handler]]
            if includeMatcher {
                entry["matcher"] = ""
            }
            groups.append(entry)
            hooksDict[event] = groups
        }

        root["hooks"] = hooksDict
    }

    private func installAntigravity(into root: inout [String: Any]) {
        let scriptPath = "~/.agent-pulse/hook-report.py"
        func cmd(_ event: String) -> [String: Any] {
            [
                "type": "command",
                "command": "python3 \(scriptPath) --agent agy --event \(event)",
                "timeout": 5
            ]
        }

        // Antigravity hooks.json uses top-level named hooks.
        // PreToolUse matches only question tools so other tool permission prompts are never altered.
        root["agent-pulse"] = [
            "SessionStart": [cmd("SessionStart")],
            "PreInvocation": [cmd("PreInvocation")],
            "PreToolUse": [
                [
                    "matcher": "ask_question|ask_user_question|request_user_input",
                    "hooks": [cmd("PreToolUse")]
                ]
            ],
            "PostToolUse": [
                [
                    "matcher": "*",
                    "hooks": [cmd("PostToolUse")]
                ]
            ],
            "PostInvocation": [cmd("PostInvocation")],
            "Stop": [
                [
                    "type": "command",
                    "command": "python3 \(scriptPath) --agent agy --event Stop",
                    "timeout": 600
                ]
            ]
        ]
    }

    private func groupContainsMarker(_ group: [String: Any]) -> Bool {
        if let handlers = group["hooks"] as? [[String: Any]] {
            for h in handlers {
                if let cmd = h["command"] as? String, cmd.contains(marker) {
                    return true
                }
            }
        }
        if let cmd = group["command"] as? String, cmd.contains(marker) {
            return true
        }
        return false
    }

    // MARK: - Safe JSON I/O

    private func ensureParentAndBackup(url: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: url.path) {
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyyMMdd-HHmmss"
            let stamp = formatter.string(from: Date())
            let backup = url.deletingLastPathComponent()
                .appendingPathComponent("\(url.lastPathComponent).agentpulse-bak-\(stamp)")
            try? fm.copyItem(at: url, to: backup)
        }
    }

    private func readJSONObject(url: URL) throws -> [String: Any] {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return [:]
        }
        let data = try Data(contentsOf: url)
        guard !data.isEmpty else { return [:] }
        let obj = try JSONSerialization.jsonObject(with: data, options: [])
        guard let dict = obj as? [String: Any] else {
            throw NSError(domain: "AgentPulse", code: 1, userInfo: [NSLocalizedDescriptionKey: "Existing config is not a JSON object"])
        }
        return dict
    }

    private func writeJSONObject(_ dict: [String: Any], to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url, options: .atomic)
    }

    // MARK: - Embedded Unified Python Hook Reporter

    static let reporterScriptSource = #"""
#!/usr/bin/env python3
"""
AgentPulse unified hook reporter for Claude Code, Codex CLI, and Antigravity (agy).
Reads hook payload JSON from stdin (or trailing argv for legacy Codex notify),
updates ~/.agent-pulse/sessions/<session>.json atomically, and always emits {}
with exit code 0 so it never blocks or interferes with any agent.
"""

import argparse
import hashlib
import json
import os
import re
import socket
import sys
import time
from pathlib import Path


def clean_text(value, limit=84):
    if not isinstance(value, str):
        return None
    text = re.sub(r"\s+", " ", value).strip()
    if not text:
        return None
    if len(text) <= limit:
        return text
    return text[: limit - 1] + "…"


def clip_text(value, limit=2400):
    if not isinstance(value, str):
        return None
    text = value.strip()
    if not text:
        return None
    if len(text) <= limit:
        return text
    return text[: limit - 1] + "…"


def _parse_questions_list(args_obj):
    if isinstance(args_obj, str):
        try:
            args_obj = json.loads(args_obj)
        except Exception:
            return None
    if isinstance(args_obj, list):
        return args_obj if args_obj else None
    if not isinstance(args_obj, dict):
        return None
    questions = args_obj.get("questions") or args_obj.get("Questions")
    if isinstance(questions, str):
        try:
            questions = json.loads(questions)
        except Exception:
            questions = None
    if isinstance(questions, list) and questions:
        return questions
    # Single top-level question dict fallback
    if any(k in args_obj for k in ("question", "Question", "options", "Options")):
        return [args_obj]
    return None


def _extract_question_args_from_transcript(transcript_path):
    if not transcript_path:
        return None
    p = Path(transcript_path)
    candidates = [p]
    if p.name == "transcript.jsonl":
        full = p.with_name("transcript_full.jsonl")
        if full.exists():
            candidates.insert(0, full)
    for path in candidates:
        try:
            if not path.exists():
                continue
            with path.open("rb") as f:
                f.seek(0, os.SEEK_END)
                size = f.tell()
                f.seek(max(0, size - 65536))
                tail = f.read().decode("utf-8", errors="ignore")
            for line in reversed(tail.splitlines()):
                line = line.strip()
                if not line.startswith("{"):
                    continue
                obj = json.loads(line)
                tool_calls = obj.get("tool_calls") or obj.get("toolCalls")
                if not isinstance(tool_calls, list):
                    continue
                for tc in reversed(tool_calls):
                    if not isinstance(tc, dict):
                        continue
                    name = str(tc.get("name") or "").lower()
                    if name in ("askuserquestion", "ask_question", "ask_user_question", "request_user_input"):
                        args = tc.get("args") or tc.get("input")
                        if args:
                            return args
        except Exception:
            continue
    return None


def extract_native_questions(args_obj):
    questions = _parse_questions_list(args_obj)
    if not questions:
        return None
    out = []
    for q in questions:
        if not isinstance(q, dict):
            continue
        q_text = clean_text(
            q.get("question") or q.get("Question") or q.get("header") or q.get("Header"),
            240,
        ) or ""
        raw_options = q.get("options") or q.get("Options")
        if isinstance(raw_options, str):
            try:
                raw_options = json.loads(raw_options)
            except Exception:
                raw_options = None
        opts = []
        if isinstance(raw_options, list):
            for opt in raw_options:
                if isinstance(opt, str):
                    label = clean_text(opt, 180)
                    if label:
                        opts.append(label)
                elif isinstance(opt, dict):
                    label = clean_text(
                        opt.get("label")
                        or opt.get("Label")
                        or opt.get("title")
                        or opt.get("Title")
                        or opt.get("value")
                        or opt.get("Value"),
                        160,
                    )
                    if label:
                        opts.append(label)
        is_multi = bool(q.get("is_multi_select") or q.get("isMultiSelect") or q.get("multiSelect"))
        if q_text or opts:
            out.append({"question": q_text, "options": opts, "isMultiSelect": is_multi})
    return out if out else None


def extract_question_excerpt(args_obj):
    questions = _parse_questions_list(args_obj)
    if not questions:
        return None
    blocks = []
    for idx, q in enumerate(questions):
        if not isinstance(q, dict):
            continue
        q_text = clean_text(
            q.get("question") or q.get("Question") or q.get("header") or q.get("Header"),
            240,
        )
        lines = []
        if q_text:
            prefix = f"{idx + 1}. " if len(questions) > 1 else ""
            lines.append(f"{prefix}{q_text}")
        options = q.get("options") or q.get("Options")
        if isinstance(options, str):
            try:
                options = json.loads(options)
            except Exception:
                options = None
        if isinstance(options, list):
            for opt in options:
                if isinstance(opt, str):
                    label = clean_text(opt, 160)
                    if label:
                        lines.append(f"- {label}")
                elif isinstance(opt, dict):
                    label = clean_text(
                        opt.get("label")
                        or opt.get("Label")
                        or opt.get("title")
                        or opt.get("Title")
                        or opt.get("value")
                        or opt.get("Value"),
                        120,
                    )
                    desc = clean_text(opt.get("description") or opt.get("Description"), 120)
                    if label and desc:
                        lines.append(f"- **{label}** — {desc}")
                    elif label:
                        lines.append(f"- {label}")
        if lines:
            blocks.append("\n".join(lines))
    if not blocks:
        return None
    return clip_text("\n\n".join(blocks), 2000)


def extract_tool_detail(args_obj):
    questions = _parse_questions_list(args_obj)
    if questions:
        first_q = questions[0]
        if isinstance(first_q, dict):
            q_text = first_q.get("question") or first_q.get("Question") or first_q.get("header") or first_q.get("Header")
            if isinstance(q_text, str) and q_text.strip():
                return clean_text(q_text, 120)
    if isinstance(args_obj, str):
        return clean_text(args_obj, 72)
    if not isinstance(args_obj, dict):
        return None
    for key in (
        "command",
        "CommandLine",
        "cmd",
        "file_path",
        "path",
        "Path",
        "TargetFile",
        "AbsolutePath",
        "pattern",
        "Query",
        "query",
        "url",
        "Url",
        "description",
        "toolSummary",
        "question",
    ):
        val = args_obj.get(key)
        if isinstance(val, str) and val.strip():
            return clean_text(val, 72)
    questions = _parse_questions_list(args_obj)
    if questions:
        first_q = questions[0]
        if isinstance(first_q, dict):
            q_text = first_q.get("question") or first_q.get("header")
            if isinstance(q_text, str) and q_text.strip():
                return clean_text(q_text, 120)
    return None


APP_GENERATED_PROMPT_PREFIX = "This is an app-generated request"


def is_app_generated_prompt(payload):
    for key in ("prompt", "lastUserInput", "user_prompt"):
        value = payload.get(key)
        if not isinstance(value, str):
            continue
        normalized = value.lstrip()
        if normalized.startswith(APP_GENERATED_PROMPT_PREFIX):
            return True
        # Claude Desktop can replay a completed child-session result as a hidden
        # <system-reminder>. It fires UserPromptSubmit without a new user turn and
        # commonly has no matching Stop, so it must not reopen the old card.
        if normalized.startswith("<system-reminder>") and "finished a turn" in normalized.lower():
            return True
    return False


def safe_filename(raw):
    return re.sub(r"[^A-Za-z0-9._-]", "_", raw)[:120]


def resolve_cli_context(agent):
    """Walk parent chain to find the real CLI PID, TTY, and terminal host hints."""
    term_program = os.environ.get("TERM_PROGRAM") or None
    if not term_program and os.environ.get("GHOSTTY_RESOURCES_DIR"):
        term_program = "ghostty"
    if not term_program and os.environ.get("WARP_IS_LOCAL_SHELL_SESSION"):
        term_program = "WarpTerminal"
    tmux_pane = os.environ.get("TMUX_PANE") or None
    tty = None
    cli_pid = None

    try:
        import subprocess
        cur = os.getppid()
        for _ in range(10):
            if cur <= 1:
                break
            out = subprocess.check_output(
                ["/bin/ps", "-o", "ppid=,tty=,comm=", "-p", str(cur)],
                stderr=subprocess.DEVNULL,
                text=True,
                timeout=0.5,
            ).strip()
            if not out:
                break
            parts = out.split(None, 2)
            if len(parts) < 3:
                break
            ppid = int(parts[0])
            t = parts[1].strip()
            comm = parts[2].strip().lower()
            if not tty and t and t not in ("??", "?"):
                tty = t if t.startswith("/dev/") else f"/dev/{t}"
            if not cli_pid and any(k in comm for k in (agent, "claude", "codex", "agy", "node", "bun")):
                if "python" not in comm and "sh" != os.path.basename(comm):
                    cli_pid = cur
            # An inherited TERM_PROGRAM describes the launching shell. Prefer the
            # actual T3 ancestor, including when we first encounter its CLI child.
            if "/t3 code (beta).app/" in comm or "/t3 code.app/" in comm:
                term_program = "T3 Code (Beta)"
                break
            if not term_program:
                for host_key, host_name in (
                    ("ghostty", "Ghostty"),
                    ("warp", "Warp"),
                    ("iterm", "iTerm2"),
                    ("terminal", "Terminal"),
                    ("cursor", "Cursor"),
                    ("antigravity", "Antigravity"),
                    ("codexcli.app", "Codex"),
                    ("codex.app", "Codex"),
                    ("claude.app", "Claude"),
                    ("visual studio code.app", "Visual Studio Code"),
                ):
                    if host_key in comm:
                        term_program = host_name
                        break
            cur = ppid
    except Exception:
        pass

    if not cli_pid and agent != "agy":
        ppid = os.getppid()
        cli_pid = ppid if ppid > 1 else None
    return cli_pid, tty, term_program, tmux_pane


def main():
    # CRITICAL loop guard: never report or recurse on Master Brain's own CLI invocations
    if os.environ.get("AGENT_PULSE_MASTER") == "1":
        return

    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--agent", default="claude")
    parser.add_argument("--event", default="")
    args, unknown = parser.parse_known_args()

    agent = (args.agent or "claude").lower()
    event = args.event or ""

    payload = {}
    try:
        if not sys.stdin.isatty():
            raw = sys.stdin.read().strip()
            if raw:
                payload = json.loads(raw)
    except Exception:
        payload = {}

    # Legacy Codex notify passes JSON as the last CLI argument
    if not payload and unknown:
        try:
            payload = json.loads(unknown[-1])
        except Exception:
            payload = {}

    if not isinstance(payload, dict):
        payload = {}

    if not event:
        event = str(
            payload.get("hookEventName")
            or payload.get("hook_event_name")
            or payload.get("type")
            or "update"
        )

    cwd = payload.get("cwd")
    if not cwd and isinstance(payload.get("workspacePaths"), list) and payload["workspacePaths"]:
        cwd = payload["workspacePaths"][0]
    if not cwd:
        cwd = os.getcwd()

    # CRITICAL loop guard: also ignore persistent Master Harness running inside ~/.agent-pulse/
    try:
        agent_pulse_root = str((Path.home() / ".agent-pulse").resolve())
        resolved_cwd = str(Path(cwd).expanduser().resolve())
        if resolved_cwd == agent_pulse_root or resolved_cwd.startswith(agent_pulse_root + os.sep):
            return
    except Exception:
        pass

    raw_id = (
        payload.get("session_id")
        or payload.get("conversationId")
        or payload.get("conversation_id")
        or payload.get("thread-id")
        or payload.get("thread_id")
        or payload.get("turn-id")
    )
    if raw_id:
        session_id = f"{agent}-{raw_id}"
    else:
        digest = hashlib.sha1(f"{agent}:{cwd}".encode("utf-8")).hexdigest()[:10]
        session_id = f"{agent}-{digest}"

    sessions_dir = Path.home() / ".agent-pulse" / "sessions"
    sessions_dir.mkdir(parents=True, exist_ok=True)
    target = sessions_dir / f"{safe_filename(session_id)}.json"

    # Host apps (e.g. ChatGPT/Codex "suggested next message") run hidden helper turns through
    # the same hooks. They never send Stop, so they would sit in "进行中" forever. Tombstone the
    # session so none of its later events create a card either.
    ignored_marker = target.with_suffix(".ignored")

    # SessionEnd cleanly removes the card
    if event == "SessionEnd":
        for path in (target, ignored_marker):
            try:
                path.unlink(missing_ok=True)
            except Exception:
                pass
        return

    if ignored_marker.exists():
        return

    if is_app_generated_prompt(payload):
        try:
            ignored_marker.touch()
            target.unlink(missing_ok=True)
            cutoff = time.time() - 86400
            for old in sessions_dir.glob("*.ignored"):
                if old.stat().st_mtime < cutoff:
                    old.unlink(missing_ok=True)
        except Exception:
            pass
        return

    existing = {}
    if target.exists():
        try:
            existing = json.loads(target.read_text(encoding="utf-8"))
        except Exception:
            existing = {}

    now = time.time()

    # Extract tool call details (supports both snake_case and AGY camelCase)
    tool_call = payload.get("toolCall") if isinstance(payload.get("toolCall"), dict) else {}
    tool_name = (
        payload.get("tool_name")
        or tool_call.get("name")
        or payload.get("tool")
    )
    tool_args = payload.get("tool_input") or tool_call.get("args") or payload.get("args")
    transcript_path = payload.get("transcriptPath") or payload.get("transcript_path")
    if (
        event.lower() == "pretooluse"
        and tool_name
        and tool_name.lower() in ("askuserquestion", "ask_question", "ask_user_question", "request_user_input")
    ):
        if not extract_question_excerpt(tool_args):
            fallback_args = _extract_question_args_from_transcript(transcript_path or existing.get("transcriptPath"))
            if fallback_args:
                tool_args = fallback_args
    tool_detail = extract_tool_detail(tool_args)
    question_excerpt = extract_question_excerpt(tool_args)
    native_questions = extract_native_questions(tool_args)

    summary = clean_text(
        payload.get("prompt")
        or payload.get("lastUserInput")
        or payload.get("user_prompt")
        or payload.get("last_assistant_message")
        or payload.get("last-assistant-message")
    )
    model = payload.get("model") or payload.get("modelName")
    error_msg = clean_text(payload.get("error"), 100)

    ev_lower = event.lower()
    term_reason = str(payload.get("terminationReason") or "").upper()
    raw_fully_idle = payload.get("fullyIdle")
    fully_idle = raw_fully_idle if isinstance(raw_fully_idle, bool) else None

    # Map lifecycle event to unified AgentPulse status
    if ev_lower in ("sessionstart",):
        status = "idle"
    elif ev_lower in ("userpromptsubmit", "preinvocation"):
        status = "thinking"
    elif ev_lower in ("pretooluse",):
        if tool_name and tool_name.lower() in ("askuserquestion", "ask_question", "ask_user_question", "request_user_input"):
            status = "waiting"
            tool_detail = tool_detail or "Waiting for your answer"
        else:
            status = "tool"
    elif ev_lower in ("posttooluse",):
        # Tool errors mid-turn are usually handled by the agent itself; keep thinking
        # instead of firing an error alert before the turn actually fails on Stop.
        status = "thinking"
    elif ev_lower in ("postinvocation",):
        status = "thinking"
    elif ev_lower in ("notification",):
        notif_type = str(payload.get("notification_type") or "").lower()
        notif_msg = clean_text(payload.get("message") or payload.get("title") or payload.get("notification_type"), 84)
        is_idle_nudge = notif_type in ("idle_prompt", "auth_success", "update_available") or (
            notif_msg and "waiting for your input" in notif_msg.lower()
        )
        if is_idle_nudge:
            # Claude's "waiting for your input" fires ~60s after a turn ends. It is not an
            # approval prompt and nothing changed, so leave the record (and its timestamps) alone.
            return
        if notif_type and not any(
            k in notif_type for k in ("permission", "approval", "elicitation", "confirm", "question")
        ):
            # Ignore non-blocking informational notification types.
            return
        status = "waiting"
        existing_tool = str(existing.get("tool") or "").lower()
        existing_detail = existing.get("toolDetail")
        if (
            existing.get("status") == "waiting"
            and existing_tool in ("askuserquestion", "ask_question", "ask_user_question", "request_user_input")
            and isinstance(existing_detail, str)
            and existing_detail.strip()
            and existing_detail != "Waiting for your answer"
        ):
            tool_detail = existing_detail
            if not question_excerpt and isinstance(existing.get("questionExcerpt"), str):
                question_excerpt = existing.get("questionExcerpt")
            if not native_questions and isinstance(existing.get("nativeQuestions"), list):
                native_questions = existing.get("nativeQuestions")
        elif notif_msg:
            tool_detail = notif_msg
    elif ev_lower in ("stop", "agent-turn-complete"):
        if error_msg or term_reason == "ERROR":
            status = "error"
        elif fully_idle is False:
            # Antigravity emits Stop with fullyIdle=False while background tasks/subagents are still running.
            status = "thinking"
        else:
            status = "done"
    else:
        status = "thinking"

    # Reset startedAt and capture latest user goal on fresh user turn
    prev_status = existing.get("status")
    raw_user_prompt = clean_text(
        payload.get("prompt")
        or payload.get("lastUserInput")
        or payload.get("user_prompt"),
        300,
    )
    if ev_lower in ("userpromptsubmit", "sessionstart") or (
        ev_lower == "preinvocation" and prev_status in (None, "done", "idle", "error")
    ):
        started_at = now
    else:
        started_at = existing.get("startedAt") or now

    last_user_prompt = raw_user_prompt or existing.get("lastUserPrompt")

    project_name = Path(cwd).name if cwd else agent.upper()

    cli_pid, cli_tty, host_app, tmux_pane = resolve_cli_context(agent)

    record = {
        "id": session_id,
        "agent": agent,
        "status": status,
        "event": event,
        "cwd": cwd,
        "projectName": project_name,
        "summary": summary or existing.get("summary"),
        "lastUserPrompt": last_user_prompt,
        "tool": tool_name if status in ("tool", "waiting", "error") else (tool_name or existing.get("tool")),
        "toolDetail": tool_detail if status in ("tool", "waiting") else None,
        "questionExcerpt": question_excerpt if status == "waiting" else None,
        "nativeQuestions": native_questions if status == "waiting" else None,
        "model": model or existing.get("model"),
        "pid": cli_pid or existing.get("pid"),
        "error": error_msg if status == "error" else None,
        "transcriptPath": transcript_path or existing.get("transcriptPath"),
        "tty": cli_tty or existing.get("tty"),
        "hostApp": host_app or existing.get("hostApp"),
        "tmuxPane": tmux_pane or existing.get("tmuxPane"),
        "startedAt": started_at,
        "updatedAt": now,
    }

    tmp = target.with_suffix(f".tmp.{os.getpid()}")
    tmp.write_text(json.dumps(record, ensure_ascii=False), encoding="utf-8")
    os.replace(tmp, target)

    # Master Decision Gate over ~/.agent-pulse/master.sock (fail-open):
    # Only engage Master on session replies (Stop / agent-turn-complete).
    # Never block PreToolUse (including AskUserQuestion / ask_question): blocking or returning
    # permissionDecision=deny stalls or aborts the host's native interactive prompt.
    is_stop_event = ev_lower in ("stop", "agent-turn-complete")

    if is_stop_event:
        if fully_idle is False and not error_msg and term_reason != "ERROR":
            return {}

        last_assistant = clip_text(
            payload.get("last_assistant_message")
            or payload.get("last-assistant-message")
            or payload.get("lastAssistantMessage")
            or payload.get("response"),
            2400,
        )

        gate_req = {
            "agent": agent,
            "event": event,
            "sessionId": session_id,
            "hostApp": host_app,
            "cwd": cwd,
            "projectName": project_name,
            "tool": tool_name,
            "toolDetail": tool_detail,
            "summary": summary or existing.get("summary"),
            "transcriptPath": transcript_path or existing.get("transcriptPath"),
            "error": error_msg,
            "errorExcerpt": clip_text(payload.get("error"), 2400),
            "terminationReason": term_reason or None,
            "fullyIdle": fully_idle,
            "lastAssistantMessage": last_assistant,
            "replyExcerpt": last_assistant,
            "userPrompt": last_user_prompt or existing.get("summary"),
            "questionJSON": None,
        }
        gate_resp = query_master_socket(gate_req, timeout_sec=590.0)
        hook_out = format_hook_decision(agent, ev_lower, gate_resp)
        if hook_out:
            return hook_out

    return {}


def query_master_socket(req_obj, timeout_sec=2.5):
    sock_path = Path.home() / ".agent-pulse" / "master.sock"
    if not sock_path.exists():
        return None
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        s.settimeout(timeout_sec)
        s.connect(str(sock_path))
        line = (json.dumps(req_obj, ensure_ascii=False) + "\n").encode("utf-8")
        s.sendall(line)
        chunks = []
        while True:
            data = s.recv(4096)
            if not data:
                break
            chunks.append(data)
            if b"\n" in data:
                break
        raw = b"".join(chunks).decode("utf-8", errors="ignore").strip()
        if not raw:
            return None
        return json.loads(raw.splitlines()[0])
    except Exception:
        return None
    finally:
        try:
            s.close()
        except Exception:
            pass


def format_hook_decision(agent, ev_lower, resp):
    if not isinstance(resp, dict):
        return None
    if resp.get("shadowOnly"):
        return None
    action = str(resp.get("action") or "noop").lower()
    reason = resp.get("reason") or "AgentPulse Master Coordinator"
    if action == "noop":
        return None

    if ev_lower in ("stop", "agent-turn-complete"):
        if action == "continue":
            if agent == "agy":
                return {"decision": "continue", "reason": reason}
            # Claude Code & Codex CLI Stop hook continuation contract
            return {"decision": "block", "reason": reason}

    return None


if __name__ == "__main__":
    output_obj = {}
    try:
        result = main()
        if isinstance(result, dict):
            output_obj = result
    except Exception:
        output_obj = {}
    sys.stdout.write(json.dumps(output_obj, ensure_ascii=False) + "\n")
    sys.exit(0)
"""#
}
