#!/usr/bin/env python3
"""Checks replies into a real Codex terminal UI through a real app-server.

Everything is isolated: a temporary CODEX_HOME, a fake local model and a private tmux server.
No account, quota or existing session is used. Requires codex and tmux.
"""
import glob
import json
import os
import pathlib
import shutil
import subprocess
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

REPO = pathlib.Path(__file__).resolve().parent.parent


class Model(BaseHTTPRequestHandler):
    """WORK runs a long command: Codex reads added messages only after it. TOOL needs approval.

    A message added while the model itself is answering is read at once, so that case cannot be dropped.
    """
    marker = ""

    def log_message(self, *_):
        pass

    def do_GET(self):
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b'{"data":[],"models":[]}')

    def do_POST(self):
        items = json.loads(self.rfile.read(int(self.headers["content-length"]))).get("input", [])
        users = [c.get("text", "") for i in items if i.get("type") == "message" and i.get("role") == "user"
                 for c in i["content"]]
        last, fresh = users[-1] if users else "", items[-1].get("type") == "message"
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.end_headers()

        def event(kind, **body):
            self.wfile.write(f"event: {kind}\ndata: {json.dumps({'type': kind, **body})}\n\n".encode())
            self.wfile.flush()
        try:
            event("response.created", response={"id": "r"})
            if last.startswith(("WORK", "TOOL")) and fresh:
                call = ({"cmd": f"sleep {last.split()[1]}", "yield_time_ms": 25_000} if last.startswith("WORK") else
                        {"cmd": f"touch {self.marker}", "justification": "test", "sandbox_permissions": "require_escalated"})
                item = {"type": "function_call", "id": "f", "call_id": f"c{time.time_ns()}", "name": "exec_command",
                        "arguments": json.dumps(call)}
            else:
                item = {"type": "message", "role": "assistant", "id": f"m{time.time_ns()}",
                        "content": [{"type": "output_text", "text": f"ANSWER[{last[:40]}]"}]}
            event("response.output_item.done", output_index=0, item=item)
            event("response.completed", response={"id": "r", "usage": {
                "input_tokens": 1, "output_tokens": 1, "total_tokens": 2,
                "input_tokens_details": None, "output_tokens_details": None}})
        except OSError:
            pass  # The turn was interrupted.


def main():
    lab = pathlib.Path(tempfile.mkdtemp(prefix="apd", dir="/private/tmp"))
    home, work, tmux = lab / "home", lab / "work", f"apd-{os.getpid()}"
    work.mkdir()
    (home / "app-server-control").mkdir(parents=True)
    Model.marker = str(lab / "approved")
    model = ThreadingHTTPServer(("127.0.0.1", 0), Model)
    threading.Thread(target=model.serve_forever, daemon=True).start()
    (home / "config.toml").write_text(f"""model = "mock"
model_provider = "mock"
approval_policy = "on-request"
sandbox_mode = "workspace-write"
[model_providers.mock]
name = "mock"
base_url = "http://127.0.0.1:{model.server_port}/v1"
wire_api = "responses"
[projects."{work}"]
trust_level = "trusted"
""")
    env = {**os.environ, "CODEX_HOME": str(home)}
    socket = home / "app-server-control/app-server-control.sock"
    server = subprocess.Popen([shutil.which("codex"), "app-server", "--listen", f"unix://{socket}"], cwd=work, env=env,
                              stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def ui(*args):
        return subprocess.run(["tmux", "-L", tmux, *args], capture_output=True, text=True, check=True).stdout

    def screen():
        return ui("capture-pane", "-p", "-S", "-200")

    def until(check, what, seconds=30):
        end = time.time() + seconds
        while time.time() < end:
            if check():
                return
            time.sleep(0.2)
        raise AssertionError(f"timed out: {what}\n{screen()}")

    def type_in(text):
        ui("send-keys", "-l", text)
        time.sleep(0.5)
        ui("send-keys", "Enter")

    def reply(text, expect, after_submit=None, **extra):
        submitted = home / "submitted"  # swift test buffers its output
        submitted.unlink(missing_ok=True)
        process = subprocess.Popen(["swift", "test", "--skip-build", "--filter", "CodexDaemonLiveTests"], cwd=REPO, text=True,
                                   stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                   env={**env, "PULSE_DAEMON_LAB": str(home), "PULSE_DAEMON_THREAD": thread,
                                        "PULSE_DAEMON_TEXT": text, "PULSE_DAEMON_EXPECT": expect, **extra})
        if after_submit:
            until(submitted.exists, "submission")
            time.sleep(2)
            after_submit()
        log = process.communicate()[0]
        print("".join(f"    {line}\n" for line in log.splitlines() if line.startswith("LAB")), end="")
        assert process.returncode == 0, log

    def rollout():
        return [json.loads(x) for x in open(glob.glob(f"{home}/sessions/**/*{thread}.jsonl", recursive=True)[0])]

    try:
        subprocess.run(["swift", "build", "--build-tests"], cwd=REPO, check=True, stdout=subprocess.DEVNULL)
        until(lambda: socket.exists(), "server socket")
        ui("new-session", "-d", "-x", "120", "-y", "50", "-c", str(work),
           f"CODEX_HOME={home} codex --remote unix://{socket}")
        until(lambda: "Ask Codex" in screen(), "terminal UI")
        type_in("hello")
        until(lambda: "ANSWER[hello]" in screen(), "first answer")
        path = glob.glob(f"{home}/sessions/**/*.jsonl", recursive=True)[0]
        thread = path.removesuffix(".jsonl")[-36:]

        print("1. idle session, unsent draft in the terminal")
        ui("send-keys", "-l", "my unsent draft")
        reply("IDLE-REPLY", "sent", PULSE_DAEMON_OLD_PATH="1")
        until(lambda: "ANSWER[IDLE-REPLY]" in screen(), "answer in terminal")
        assert "my unsent draft" in screen(), screen()
        ui("send-keys", "C-u")

        print("2. running command, read after it ends")
        type_in("WORK 8")
        until(lambda: "sleep 8" in screen(), "command")
        reply("JOIN-REPLY", "sent")
        until(lambda: "ANSWER[JOIN-REPLY]" in screen(), "joined answer")

        print("3. turn interrupted before it reads the message")
        type_in("WORK 20")
        until(lambda: "sleep 20" in screen(), "command")
        reply("DROPPED-REPLY", "没有送达", after_submit=lambda: ui("send-keys", "Escape"))
        until(lambda: "interrupted" in screen().lower(), "interrupted")
        ui("send-keys", "C-u")

        print("4. approval pending")
        type_in("TOOL run")
        until(lambda: "touch" in screen() and "Yes" in screen(), "approval prompt")
        reply("APPROVAL-REPLY", "没有发出")
        assert "Yes" in screen() and not os.path.exists(Model.marker), screen()
        ui("send-keys", "y")
        until(lambda: os.path.exists(Model.marker), "approved command")

        time.sleep(1)
        rows = rollout()
        text = json.dumps(rows)
        counts = {m: sum(r["type"] == "event_msg" and r["payload"].get("type") in ("user_message", "item_completed")
                         and m in json.dumps(r) and "Agent" not in json.dumps(r["payload"].get("item", {}).get("type", ""))
                         for r in rows) for m in ("IDLE-REPLY", "JOIN-REPLY", "DROPPED-REPLY", "APPROVAL-REPLY")}
        print("   user records:", counts)
        assert "DROPPED-REPLY" not in text and "APPROVAL-REPLY" not in text
        assert counts["IDLE-REPLY"] and counts["JOIN-REPLY"]
        policies = {(r["payload"]["approval_policy"], r["payload"]["sandbox_policy"]["type"])
                    for r in rows if r["type"] == "turn_context"}
        print("   permissions in every turn:", policies)
        assert policies == {("on-request", "workspace-write")}
        origin = next(r["payload"]["originator"] for r in rows if r["type"] == "session_meta")
        print("   session originator:", origin)
        assert origin == "codex-tui"
        print("PASS")
    finally:
        subprocess.run(["tmux", "-L", tmux, "kill-server"], capture_output=True)
        server.terminate()
        try:
            server.wait(5)
        except subprocess.TimeoutExpired:
            server.kill()
            server.wait()
        real = os.path.realpath(socket)
        for leftover in (real, real + ".lock"):
            if "/codex-daemon-" in leftover and os.path.exists(leftover):
                os.unlink(leftover)
        shutil.rmtree(lab, ignore_errors=True)


if __name__ == "__main__":
    main()
