#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
APP_NAME="AgentPulse"
DIST_DIR="$PROJECT_DIR/dist"
APP_BUNDLE="$DIST_DIR/$APP_NAME.app"
BUILD_CONFIG="${1:-release}"

echo "Building $APP_NAME ($BUILD_CONFIG)..."
cd "$PROJECT_DIR"
mkdir -p /tmp/agentpulse-cache /tmp/agentpulse-tmp
CLANG_MODULE_CACHE_PATH=/tmp/agentpulse-cache \
TMPDIR=/tmp/agentpulse-tmp \
swift build -c "$BUILD_CONFIG" \
  --cache-path /tmp/agentpulse-cache \
  --config-path /tmp/agentpulse-cache \
  --security-path /tmp/agentpulse-cache \
  --disable-sandbox

BIN_PATH="$PROJECT_DIR/.build/$BUILD_CONFIG/$APP_NAME"
if [[ ! -f "$BIN_PATH" ]]; then
  BIN_PATH="$(CLANG_MODULE_CACHE_PATH=/tmp/agentpulse-cache TMPDIR=/tmp/agentpulse-tmp swift build -c "$BUILD_CONFIG" --show-bin-path)/$APP_NAME"
fi

rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS" "$APP_BUNDLE/Contents/Resources"

cp "$BIN_PATH" "$APP_BUNDLE/Contents/MacOS/$APP_NAME"
chmod +x "$APP_BUNDLE/Contents/MacOS/$APP_NAME"

# Local voice input engine. Optional: without it the app still works and Settings says it is missing.
if TRANSCRIBE_CLI="$("$SCRIPT_DIR/build-transcribe-cli.sh")"; then
  cp "$TRANSCRIBE_CLI" "$APP_BUNDLE/Contents/MacOS/transcribe-cli"
  chmod +x "$APP_BUNDLE/Contents/MacOS/transcribe-cli"
else
  echo "warning: transcribe-cli not built; local voice input will be unavailable" >&2
fi

# Phone connection. Optional: without it the app still works and the connection window says it is missing.
if command -v go >/dev/null && go -C "$PROJECT_DIR/Mobile/Network" build -trimpath -o "$APP_BUNDLE/Contents/MacOS/pulsed" ./daemon; then
  chmod +x "$APP_BUNDLE/Contents/MacOS/pulsed"
else
  echo "warning: pulsed not built (needs Go); connecting a phone will be unavailable" >&2
fi

cat > "$APP_BUNDLE/Contents/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleExecutable</key>
    <string>AgentPulse</string>
    <key>CFBundleIdentifier</key>
    <string>local.demo.AgentPulse</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleDisplayName</key>
    <string>Agent Pulse</string>
    <key>CFBundleName</key>
    <string>AgentPulse</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>0.1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>AgentPulse 用麦克风录下你的语音，转成文字填进回复与指令输入框。</string>
</dict>
</plist>
EOF

# Prefer a stable Apple Development / Developer ID certificate so macOS TCC
# (Accessibility, Microphone, Notifications) survives rebuilds without re-granting.
SIGN_IDENTITY="${AGENTPULSE_CODESIGN_IDENTITY:-}"
if [[ -z "$SIGN_IDENTITY" ]]; then
  SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
    | sed -n 's/.*"\(Apple Development: [^"]*\)".*/\1/p' | head -n 1 || true)"
fi
if [[ -z "$SIGN_IDENTITY" ]]; then
  SIGN_IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
    | sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | head -n 1 || true)"
fi
if [[ -n "$SIGN_IDENTITY" ]]; then
  echo "Signing $APP_BUNDLE with: $SIGN_IDENTITY"
  codesign --force --deep --sign "$SIGN_IDENTITY" "$APP_BUNDLE"
else
  echo "No developer signing identity found; using ad-hoc signature"
  codesign --force --deep --sign - "$APP_BUNDLE" 2>/dev/null || true
fi

echo "Built bundle: $APP_BUNDLE"
echo "Run with: open \"$APP_BUNDLE\""
