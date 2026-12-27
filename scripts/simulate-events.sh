#!/usr/bin/env bash
set -euo pipefail

# Simulates real Hook JSON payloads from Claude Code, Codex CLI, and Antigravity (agy)
# into ~/.agent-pulse/hook-report.py so you can verify live HUD updates end-to-end.

REPORTER="${HOME}/.agent-pulse/hook-report.py"
if [[ ! -f "$REPORTER" ]]; then
  echo "Reporter not installed at $REPORTER yet — open AgentPulse -> Hooks -> Install, or run with --local"
  exit 1
fi

echo "1/4 -> Firing AGY PreInvocation + Codex UserPromptSubmit + Claude PreToolUse..."
echo '{"conversationId":"sim-agy-01","cwd":"/Users/demo/workspace/demo-apps/agent-pulse","modelName":"gemini-4-neon","lastUserInput":"Build macOS cyber HUD for agent tracking"}' \
  | python3 "$REPORTER" --agent agy --event PreInvocation >/dev/null

echo '{"session_id":"sim-codex-01","cwd":"/Users/demo/workspace/demo-apps/sample-docs","prompt":"Add incremental markdown indexer","model":"gpt-5.4-codex"}' \
  | python3 "$REPORTER" --agent codex --event UserPromptSubmit >/dev/null

echo '{"session_id":"sim-claude-01","cwd":"/Users/demo/workspace/demo-apps/sample-lib","tool_name":"Bash","tool_input":{"command":"cargo test --workspace"},"model":"claude-opus-4-6"}' \
  | python3 "$REPORTER" --agent claude --event PreToolUse >/dev/null

sleep 2

echo "2/4 -> Claude requests approval (Notification) & AGY executes tool..."
echo '{"session_id":"sim-claude-01","cwd":"/Users/demo/workspace/demo-apps/sample-lib","message":"Approve command: rm -rf target/tmp && cargo build"}' \
  | python3 "$REPORTER" --agent claude --event Notification >/dev/null

echo '{"conversationId":"sim-agy-01","cwd":"/Users/demo/workspace/demo-apps/agent-pulse","toolCall":{"name":"run_command","args":{"CommandLine":"swift build -c release"}}}' \
  | python3 "$REPORTER" --agent agy --event PostToolUse >/dev/null

sleep 2

echo "3/4 -> Codex runs apply_patch..."
echo '{"session_id":"sim-codex-01","cwd":"/Users/demo/workspace/demo-apps/sample-docs","tool_name":"apply_patch","tool_input":{"file_path":"src/indexer.ts"}}' \
  | python3 "$REPORTER" --agent codex --event PreToolUse >/dev/null

sleep 2

echo "4/4 -> Finishing simulated turns (Stop)..."
echo '{"session_id":"sim-claude-01","cwd":"/Users/demo/workspace/demo-apps/sample-lib"}' \
  | python3 "$REPORTER" --agent claude --event Stop >/dev/null
echo '{"session_id":"sim-codex-01","cwd":"/Users/demo/workspace/demo-apps/sample-docs"}' \
  | python3 "$REPORTER" --agent codex --event Stop >/dev/null
echo '{"conversationId":"sim-agy-01","cwd":"/Users/demo/workspace/demo-apps/agent-pulse","terminationReason":"NO_TOOL_CALL"}' \
  | python3 "$REPORTER" --agent agy --event Stop >/dev/null

echo "Simulation complete! Check AgentPulse menu bar / HUD."
