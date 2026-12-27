import Foundation

/// Installs and maintains the zero-dependency local stdio MCP server (`~/.agent-pulse/master-mcp.py`).
/// The MCP server holds ONLY the ephemeral `AGENT_PULSE_CONTROL_TOKEN` injected into its own process env,
/// forwarding strongly-typed tool calls to `~/.agent-pulse/master.sock` so the Master Harness needs
/// no arbitrary shell execution rights.
enum MasterMCPServer {
    static var scriptURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".agent-pulse", isDirectory: true)
            .appendingPathComponent("master-mcp.py")
    }

    /// The script goes beside the database it serves, so a test with its own folder leaves the user's copy alone.
    @discardableResult
    static func ensureInstalled(in folder: URL) -> String {
        let fm = FileManager.default
        let url = folder.appendingPathComponent(scriptURL.lastPathComponent)
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? scriptSource.write(to: url, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    static let scriptSource = #"""
#!/usr/bin/env python3
"""
AgentPulse Minimal-Privilege Local Stdio MCP Server.
Translates MCP JSON-RPC 2.0 tool calls into token-authenticated NDJSON control requests
over ~/.agent-pulse/master.sock. Supports both newline-delimited JSON and Content-Length framing.
"""

import json
import os
import socket
import sys
from pathlib import Path

PROTOCOL_VERSION = "2024-11-05"
SERVER_INFO = {"name": "agent-pulse", "version": "1.0.0"}


def text(description=None):
    return {"type": "string", **({"description": description} if description else {})}


def choice(values):
    return {"type": "string", "enum": values}


def record(properties, required=()):
    return {"type": "object", "properties": properties, "required": list(required), "additionalProperties": False}


def items(description, properties, required=()):
    return {"type": "array", "description": description, "items": record(properties, required)}


def tool(name, description, properties, required=(), read_only=False):
    return {
        "name": name,
        "description": description,
        "annotations": {"readOnlyHint": read_only, "destructiveHint": False, "openWorldHint": False},
        "inputSchema": record(properties, required),
    }


\#(MasterPrompts.toolDefinitions)

# Judging a session and talking to the user are separate, and each only has the tools it needs. The app checks this as well.
CHANNEL = os.environ.get("AGENT_PULSE_CHANNEL")
if CHANNEL == "events":
    TOOLS = [t for t in TOOLS if t["name"] in ("handle_session_event", "get_pulse_state")]
elif CHANNEL == "chat":
    TOOLS = [t for t in TOOLS if t["name"] != "handle_session_event"]


def normalize_option(opt):
    if not isinstance(opt, dict):
        return None
    label = opt.get("label")
    kind = opt.get("kind")
    if not label or not kind:
        return None
    return {
        "label": str(label),
        "kind": str(kind),
        "rationale": opt.get("rationale"),
        "effect": opt.get("effect"),
        "isRecommended": opt.get("is_recommended") if "is_recommended" in opt else opt.get("isRecommended"),
        "requiredLevel": opt.get("required_level") if "required_level" in opt else opt.get("requiredLevel"),
        "replyText": opt.get("reply_text") or opt.get("replyText"),
        "targetAgent": opt.get("target_agent") or opt.get("targetAgent"),
        "targetCwd": opt.get("target_cwd") or opt.get("targetCwd"),
        "targetSessionId": opt.get("target_session_id") or opt.get("targetSessionId"),
        "taskTitle": opt.get("task_title") or opt.get("taskTitle"),
        "policyDirective": opt.get("policy_directive") or opt.get("policyDirective"),
        "policyPattern": opt.get("policy_pattern") or opt.get("policyPattern"),
    }


def send_control(command: str, args: dict) -> dict:
    token = os.environ.get("AGENT_PULSE_CONTROL_TOKEN", "")
    sock_path = os.environ.get(
        "AGENT_PULSE_SOCKET",
        str(Path.home() / ".agent-pulse" / "master.sock"),
    )
    if not token:
        return {
            "ok": False,
            "status": "denied",
            "message": "Missing AGENT_PULSE_CONTROL_TOKEN in MCP server environment.",
        }
    if not Path(sock_path).exists():
        return {
            "ok": False,
            "status": "error",
            "message": f"AgentPulse socket not available at {sock_path}. Is AgentPulse running?",
        }

    raw_opts = args.get("options")
    norm_opts = None
    if isinstance(raw_opts, list):
        norm_opts = [o for o in (normalize_option(x) for x in raw_opts) if o is not None]

    raw_facts = args.get("facts")
    norm_facts = None
    if isinstance(raw_facts, list):
        norm_facts = [
            {"label": str(f["label"]), "value": str(f["value"])}
            for f in raw_facts
            if isinstance(f, dict) and f.get("label") and f.get("value")
        ]

    req = {
        "kind": "control",
        "token": token,
        "command": command,
        "workstreamId": args.get("workstream_id") or args.get("workstreamId"),
        "sessionId": args.get("session_id") or args.get("sessionId") or args.get("id"),
        "agent": args.get("agent"),
        "cwd": args.get("cwd"),
        "title": args.get("title"),
        "prompt": args.get("prompt"),
        "directive": args.get("directive"),
        "pattern": args.get("pattern"),
        "action": args.get("action"),
        "reason": args.get("reason"),
        "recommendation": args.get("recommendation"),
        "memoryNote": args.get("note") or args.get("memoryNote"),
        "gateId": args.get("gate_id") or args.get("gateId"),
        "decision": args.get("decision"),
        "headline": args.get("headline"),
        "detail": args.get("detail"),
        "recommendedIndex": args.get("recommended_index") if "recommended_index" in args else args.get("recommendedIndex"),
        "options": norm_opts,
        "factsTitle": args.get("facts_title") or args.get("factsTitle"),
        "facts": norm_facts,
        "query": args.get("query"),
        "project": args.get("project"),
        "status": args.get("status"),
        "before": args.get("before"),
        "around": args.get("around"),
        "include": args.get("include"),
        "replaces": args.get("replaces"),
    }

    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    try:
        s.settimeout(10.0)
        s.connect(sock_path)
        s.sendall((json.dumps(req, ensure_ascii=False) + "\n").encode("utf-8"))
        chunks = []
        while True:
            data = s.recv(8192)
            if not data:
                break
            chunks.append(data)
            if b"\n" in data:
                break
        raw = b"".join(chunks).decode("utf-8", errors="ignore").strip()
        if not raw:
            return {"ok": False, "status": "error", "message": "Empty response from AgentPulse socket."}
        return json.loads(raw.splitlines()[0])
    except Exception as exc:
        return {"ok": False, "status": "error", "message": f"Socket error: {exc}"}
    finally:
        try:
            s.close()
        except Exception:
            pass


def read_message():
    """Reads one JSON-RPC message from stdin, auto-detecting Content-Length vs NDJSON framing."""
    stdin = sys.stdin.buffer
    while True:
        line = stdin.readline()
        if not line:
            return None, "ndjson"
        stripped = line.strip()
        if not stripped:
            continue
        if stripped.startswith(b"{"):
            return json.loads(stripped.decode("utf-8")), "ndjson"
        # Header-framed (Content-Length: N)
        headers = {}
        while True:
            decoded = line.decode("utf-8", errors="ignore").strip()
            if not decoded:
                break
            if ":" in decoded:
                k, v = decoded.split(":", 1)
                headers[k.strip().lower()] = v.strip()
            line = stdin.readline()
            if not line:
                return None, "content-length"
        length = int(headers.get("content-length", "0"))
        if length <= 0:
            continue
        body = stdin.read(length)
        if not body:
            return None, "content-length"
        return json.loads(body.decode("utf-8")), "content-length"


def write_message(obj: dict, framing: str):
    data = json.dumps(obj, ensure_ascii=False).encode("utf-8")
    stdout = sys.stdout.buffer
    if framing == "content-length":
        header = f"Content-Length: {len(data)}\r\n\r\n".encode("ascii")
        stdout.write(header + data)
    else:
        stdout.write(data + b"\n")
    stdout.flush()


def handle_request(msg: dict):
    method = msg.get("method")
    msg_id = msg.get("id")
    params = msg.get("params") or {}

    # Notifications have no id -> no response required
    if msg_id is None:
        return None

    if method == "initialize":
        client_ver = params.get("protocolVersion") or PROTOCOL_VERSION
        return {
            "jsonrpc": "2.0",
            "id": msg_id,
            "result": {
                "protocolVersion": client_ver,
                "capabilities": {"tools": {"listChanged": False}},
                "serverInfo": SERVER_INFO,
            },
        }

    if method == "ping":
        return {"jsonrpc": "2.0", "id": msg_id, "result": {}}

    if method == "tools/list":
        return {"jsonrpc": "2.0", "id": msg_id, "result": {"tools": TOOLS}}

    if method == "tools/call":
        name = params.get("name", "")
        arguments = params.get("arguments") or {}
        cmd_map = {
            "find_sessions": "find_sessions",
            "read_session": "read_session",
            "get_pulse_state": "get_state",
            "handle_session_event": "handle_session_event",
            "reply_session": "reply_session",
            "spawn_task": "spawn_task",
            "focus_session": "focus_session",
            "update_policy": "update_policy",
            "update_workstream": "update_workstream",
            "save_memory": "save_memory",
        }
        command = cmd_map.get(name) if any(t["name"] == name for t in TOOLS) else None
        if not command:
            return {
                "jsonrpc": "2.0",
                "id": msg_id,
                "result": {
                    "content": [{"type": "text", "text": f"Unknown tool: {name}"}],
                    "isError": True,
                },
            }

        resp = send_control(command, arguments)
        if resp.get("payloadJSON"):
            text_out = resp["payloadJSON"]
        else:
            text_out = json.dumps(resp, ensure_ascii=False, indent=2)
        return {
            "jsonrpc": "2.0",
            "id": msg_id,
            "result": {
                "content": [{"type": "text", "text": text_out}],
                "isError": not bool(resp.get("ok")),
            },
        }

    return {
        "jsonrpc": "2.0",
        "id": msg_id,
        "error": {"code": -32601, "message": f"Method not found: {method}"},
    }


def main():
    while True:
        try:
            msg, framing = read_message()
        except Exception:
            break
        if msg is None:
            break
        resp = handle_request(msg)
        if resp is not None:
            write_message(resp, framing)


if __name__ == "__main__":
    main()
"""#
}
