#!/bin/zsh
# Builds ~/Applications/Claude Voice.app. Usage: ./build.sh [--no-open]
set -e
cd "$(dirname "$0")"
unset -m "CLAUDE_CODE_*"
APP="$HOME/Applications/Claude Voice.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" build
swiftc -O -swift-version 5 -target arm64-apple-macos14.0 Sources/*.swift -o build/ClaudeVoice 2> >(grep -v "warning:" >&2)
cat > "$APP/Contents/Info.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>local.claudevoice</string>
<key>CFBundleName</key><string>Claude Voice</string>
<key>CFBundleDisplayName</key><string>Claude Voice</string>
<key>CFBundleExecutable</key><string>ClaudeVoice</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSUIElement</key><true/>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSCameraUsageDescription</key><string>Claude Voice uses the camera only while it is on, to see you and take photos you ask for. The camera is never used while it is off.</string>
<key>NSMicrophoneUsageDescription</key><string>Claude Voice listens while it is on (you clicked the icon) so you can talk to Claude. Nothing is heard while it is off.</string>
<key>NSAppleEventsUsageDescription</key><string>Claude Voice lets Claude control apps you ask it to use.</string>
</dict></plist>
PL
pkill -x ClaudeVoice 2>/dev/null || true
sleep 0.3
cp build/ClaudeVoice "$APP/Contents/MacOS/ClaudeVoice"
if security find-identity -p codesigning | grep -q "Claude Voice Local"; then
  codesign --force -s "Claude Voice Local" --identifier local.claudevoice "$APP"
  echo "signed with Claude Voice Local (permissions survive rebuilds)"
else
  codesign --force -s - --identifier local.claudevoice "$APP"
  echo "WARNING: ad-hoc signed. Run ./make-cert.sh once, or macOS forgets Accessibility/Screen Recording after every rebuild."
fi
[[ "$1" == "--no-open" ]] || open -g "$APP"
echo "built $APP"
