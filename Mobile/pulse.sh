#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
root=$PWD
receiver=$root/Mobile/Network/pulsed
mode=${1:-prepare}
shift || true
export PULSE_TEAM_ID="${PULSE_TEAM_ID:-}"
export PULSE_BUNDLE_ID="${PULSE_BUNDLE_ID:-org.example.agentpulse}"

case "$mode" in
  server|desktop|verify|readback)
    go -C Mobile/Network build -o pulsed ./daemon
    ;;
esac
case "$mode" in
  server) exec "$receiver" -project "${1:-$root}" "${@:2}" ;;
  desktop)
    swift build -c release
    export PULSE_RECEIVER="$receiver" PULSE_PROJECT="${1:-$root}"
    exec .build/release/AgentPulse ;;
  testflight)
    if [[ ! $PULSE_TEAM_ID =~ ^[A-Z0-9]{10}$ || $PULSE_BUNDLE_ID == org.example.agentpulse || ! $PULSE_BUNDLE_ID =~ ^[a-zA-Z0-9-]+(\.[a-zA-Z0-9-]+)+$ ]]; then
      echo "Set PULSE_TEAM_ID and PULSE_BUNDLE_ID before uploading." >&2
      exit 2
    fi
    out=$root/Mobile/DerivedData/TestFlight
    rm -rf "$out"
    PLATFORM_NAME=iphoneos bash Mobile/Network/build.sh
    xcodegen generate --spec Mobile/project.yml
    xcodebuild archive -project Mobile/Pulse.xcodeproj -scheme Pulse -configuration Release \
      -destination 'generic/platform=iOS' -derivedDataPath Mobile/DerivedData \
      -archivePath "$out/Pulse.xcarchive" -allowProvisioningUpdates
    cp Mobile/TestFlight.plist "$out/ExportOptions.plist"
    plutil -insert teamID -string "$PULSE_TEAM_ID" "$out/ExportOptions.plist"
    exec xcodebuild -exportArchive -archivePath "$out/Pulse.xcarchive" -exportPath "$out" \
      -exportOptionsPlist "$out/ExportOptions.plist" -allowProvisioningUpdates ;;
  prepare|verify|readback)
    bash Mobile/Network/build.sh
    xcodegen generate --spec Mobile/project.yml
    if [[ $mode == prepare ]]; then
      PLATFORM_NAME=iphoneos bash Mobile/Network/build.sh
      exit 0
    fi ;;
  *) echo 'Usage: bash Mobile/pulse.sh prepare|verify|testflight|server|desktop [project] or readback <absolute-lab-project> <newest|older|...>' >&2; exit 2 ;;
esac

swift build
lab=$(mktemp -d /tmp/agentpulse-check.XXXXXX)
echo "Test results in $lab"
project="$lab/project"
expected=''
if [[ $mode == readback ]]; then
  [[ ${1:-} == /* && -d $1 && ${2:-} == *'|'* ]] || { echo 'Expected an absolute lab project and at least two reply markers' >&2; exit 2; }
  project=$1
  expected=$2
  testFilter=-only-testing:PulseUITests/Flow/testExternalReadback
elif [[ -n ${PULSE_ONLY_TEST:-} ]]; then
  mkdir "$project"
  testFilter="-only-testing:PulseUITests/Flow/$PULSE_ONLY_TEST"
  if [[ $PULSE_ONLY_TEST == testBackgroundOption ]]; then
    marker="PULSE-$(uuidgen | cut -c 1-8)"
    export PULSE_CARD_CHECK=1 PULSE_MOBILE_CARD="$marker" PULSE_TEST_PROVIDER=codex
    export PULSE_TEST_TEXT="Repeat the marker from the first message. Output the marker only. No tools."
    expected=$marker
  elif [[ $PULSE_ONLY_TEST == testProjectStaysWhileWriting ]]; then
    expected=projects
  elif [[ $PULSE_ONLY_TEST == testOutcomes ]]; then
    expected=outcomes
  elif [[ $PULSE_ONLY_TEST == testAsk ]]; then
    expected=ask
  elif [[ $PULSE_ONLY_TEST == testInbox ]]; then
    expected=inbox
  elif [[ $PULSE_ONLY_TEST == testPulse ]]; then
    expected=pulse
  elif [[ $PULSE_ONLY_TEST == testReconnect ]]; then
    expected=reconnect
  elif [[ $PULSE_ONLY_TEST == testVoice || $PULSE_ONLY_TEST == testVoiceWithoutMac ]]; then
    # Speech made here stands in for the microphone. testVoice also needs the model from the Mac app's settings.
    expected="$lab/speech.m4a"
    if [[ $PULSE_ONLY_TEST == testVoiceWithoutMac ]]; then expected="$lab/refused.m4a"; fi
    say -v Tingting -o "$lab/speech.aiff" '让 Codex review 一下刚才的改动'
    afconvert -f m4af -d aac@16000 -c 1 -b 32000 "$lab/speech.aiff" "$expected"
  fi
else
  mkdir "$project"
  testFilter=-skip-testing:PulseUITests/Flow/testExternalReadback
fi
# Package the actual debug executable separately so the lab never replaces a user's running app.
bundle="$lab/AgentPulse.app"
mkdir -p "$bundle/Contents/MacOS"
cp .build/debug/AgentPulse "$bundle/Contents/MacOS/AgentPulse"
if [[ ${PULSE_ONLY_TEST:-} == testVoice ]]; then
  cp "$(bash scripts/build-transcribe-cli.sh | tail -1)" "$bundle/Contents/MacOS/transcribe-cli"
fi
plist="$bundle/Contents/Info.plist"
plutil -create xml1 "$plist"
plutil -insert CFBundleIdentifier -string local.demo.AgentPulse.MobileLab "$plist"
plutil -insert CFBundleExecutable -string AgentPulse "$plist"
plutil -insert CFBundleName -string AgentPulse "$plist"
plutil -insert CFBundlePackageType -string APPL "$plist"
plutil -insert LSUIElement -bool true "$plist"
codesign --force --sign - "$bundle"
codesign --verify "$bundle"
go -C Mobile/Network test -c -o "$lab/control" ./lab
PULSE_LAB=1 "$lab/control" -test.v > "$lab/control.log" 2>&1 &
control=$!
cleanup() {
  if [[ -n ${app:-} ]]; then
    pkill -TERM -P "$app" -x pulsed || true
    kill "$app" 2>/dev/null || true
  fi
  kill "$control" 2>/dev/null || true
}
trap cleanup EXIT
for i in {1..50}; do
  url=$(awk '/http:\/\/127.0.0.1:/{print $NF;exit}' "$lab/control.log")
  if [[ -n $url ]]; then break; fi
  sleep .2
done
[[ -n $url ]]
phone=$url
if [[ $expected == projects || $expected == outcomes || $expected == ask || $expected == inbox || $expected == pulse || $expected == reconnect ]]; then
  python3 -I Mobile/UITests/desktop.py "$receiver" "$lab" "$url" "$expected" > "$lab/desktop.log" 2>&1 &
elif [[ $expected == "$lab/refused.m4a" ]]; then
  python3 -I Mobile/UITests/desktop.py "$receiver" "$lab" "$url" voice > "$lab/desktop.log" 2>&1 &
else
  PULSE_LAB_DIR="$lab/desktop" PULSE_LAB_URL="$url" PULSE_PROJECT="$project" PULSE_RECEIVER="$receiver" \
    "$bundle/Contents/MacOS/AgentPulse" > "$lab/desktop.log" 2>&1 &
fi
app=$!
if [[ $expected == reconnect ]]; then
  # Only the phone goes through the gate, and the test works the gate itself.
  read -r expected phone < <(awk '/http:\/\/127.0.0.1:/{print $(NF-2), $(NF-1);exit}' "$lab/control.log")
fi
xcodebuild -project Mobile/Pulse.xcodeproj -scheme Pulse \
  -destination "${DESTINATION:-platform=iOS Simulator,name=iPhone 18 Pro}" \
  -derivedDataPath Mobile/DerivedData -parallel-testing-enabled NO PULSE_LAB_URL="$phone" \
  -resultBundlePath "$lab/Flow.xcresult" "$testFilter" PULSE_LAB_EXPECTED="$expected" test 2>&1 \
  | tee "$lab/ios.log" | grep -E '(Test Case|Test Suite|error:|TEST (SUCCEEDED|FAILED)|Executed [0-9]+ tests)' || failed=$?
# A failed run needs its screenshots most.
xcrun xcresulttool export attachments --path "$lab/Flow.xcresult" --output-path "$lab/screens"
exit "${failed:-0}"
