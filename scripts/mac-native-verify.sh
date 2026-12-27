#!/bin/bash
# Verify the actual Mac app through its in-process accessibility hierarchy.
# No arguments = draft only. --live uses local providers and leaves test sessions for inspection.
set -euo pipefail
umask 077
cd "$(dirname "$0")/.."
case "$*" in
  '') modes=(dry) ;;
  '--live codex') modes=(codex sync-codex stop) ;;
  '--live claude') modes=(claude sync-claude) ;;
  '--live all') modes=(codex sync-codex stop claude sync-claude) ;;
  *) echo 'Usage: bash scripts/mac-native-verify.sh [--live codex|claude|all]' >&2; exit 2 ;;
esac

base=$(mktemp -d /tmp/agentpulse-mac.XXXXXX)
echo "Screenshots, logs and session mappings: $base"
app="$base/AgentPulseUI.app"
bin="$app/Contents/MacOS/AgentPulse"
swift build -c debug --product AgentPulse
mkdir -p "$app/Contents/MacOS"
cp "$(swift build -c debug --show-bin-path)/AgentPulse" "$bin"
cat > "$app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>AgentPulse</string>
<key>CFBundleName</key><string>AgentPulse</string>
<key>CFBundleIdentifier</key><string>local.demo.AgentPulse.NativeLab</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$app"
unset PULSE_RECEIVER PULSE_LAB_URL CODEX_INTERNAL_ORIGINATOR_OVERRIDE CODEX_THREAD_ID CODEX_SESSION_ID

pid=''
stop_lab() {
  if [[ -n "$pid" ]]; then
    kill -TERM "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    pid=''
  fi
}
trap stop_lab EXIT

# An independent native CLI uses only the ID created in this run's new directory.
peer_turn() (
  cd "$project"
  id=$(plutil -convert xml1 -o - "$lab/native-sessions.json" | sed -nE "s|.*<key>$provider-([0-9a-fA-F-]{36})</key>.*|\\1|p")
  [[ "$id" =~ ^[0-9a-fA-F-]{36}$ ]] || { echo 'Expected exactly one native ID' >&2; exit 1; }
  nonce="PEER$(uuidgen | cut -c 1-8)"
  text="请记住第二个口令 ${nonce}。现在只输出第一轮的口令，末尾加上 -OUT。不要使用工具。"
  if [[ "$provider" == codex ]]; then
    args=()
    if [[ -n "${PULSE_NATIVE_CODEX_MODEL:-}" ]]; then args+=(-m "$PULSE_NATIVE_CODEX_MODEL"); fi
    codex exec --sandbox read-only --skip-git-repo-check ${args[@]+"${args[@]}"} \
      -c features.hooks=false -c features.apps=false -c features.plugins=false \
      --json resume "$id" "$text" </dev/null > "$lab/external.log" 2> "$lab/external.err"
  else
    claude -p --resume "$id" --output-format json --permission-mode dontAsk --tools '' \
      --strict-mcp-config --disable-slash-commands --setting-sources user --settings '{"disableAllHooks":true}' \
      "$text" </dev/null > "$lab/external.log" 2> "$lab/external.err"
  fi
  grep -qF "$id" "$lab/external.log"
  grep -qF "$(cat "$lab/$provider.marker")-OUT" "$lab/external.log"
  printf '%s' "$nonce" > "$lab/$mode.external.tmp"
  mv "$lab/$mode.external.tmp" "$lab/$mode.external"
)

for mode in "${modes[@]}"; do
  provider=${mode#sync-}
  project="$base/$provider/project"
  lab="$base/$provider/lab"
  mkdir -p "$lab" "$project"
  PULSE_LAB_DIR="$lab" PULSE_PROJECT="$project" PULSE_NATIVE_WINDOW=1 PULSE_NATIVE_UI_TEST="$mode" \
    "$bin" > "$lab/$mode.log" 2>&1 &
  pid=$!
  for ((attempt=0; attempt<240; attempt++)); do
    if [[ -s "$lab/$mode.result" ]]; then break; fi
    kill -0 "$pid" 2>/dev/null || { echo "Unexpected app exit during $mode" >&2; exit 1; }
    if [[ "$mode" == sync-* && -s "$lab/$mode.ready" && ! -e "$lab/$mode.external" ]]; then peer_turn; fi
    sleep 1
  done
  stop_lab
  [[ -f "$lab/$mode.result" ]] || { echo "Timeout during $mode" >&2; exit 1; }
  echo "$mode $(cat "$lab/$mode.result")"
  grep -qx 'PASS' "$lab/$mode.result"
done
