#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_BUNDLE="${VOICE_NOTE_APP_BUNDLE:-$HOME/Applications/VoiceNote.app}"
PLIST_LABEL="${VOICE_NOTE_LAUNCH_LABEL:-com.skye.voice-note}"
PLIST_PATH="$HOME/Library/LaunchAgents/${PLIST_LABEL}.plist"
CLI_LINK="$HOME/.local/bin/voice-note"

"$ROOT_DIR/build.sh"

mkdir -p "$HOME/.local/bin" "$HOME/Library/LaunchAgents" "$HOME/voice-notes/scripts"
chmod +x "$ROOT_DIR/bin/voice-note"
ln -sfn "$ROOT_DIR/bin/voice-note" "$CLI_LINK"

cat > "$PLIST_PATH" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>
  <string>${PLIST_LABEL}</string>
  <key>ProgramArguments</key>
  <array>
    <string>${APP_BUNDLE}/Contents/MacOS/VoiceNote</string>
  </array>
  <key>RunAtLoad</key>
  <true/>
  <key>KeepAlive</key>
  <false/>
  <key>LimitLoadToSessionType</key>
  <string>Aqua</string>
  <key>ProcessType</key>
  <string>Interactive</string>
  <key>StandardOutPath</key>
  <string>${HOME}/voice-notes/.voicenote.out.log</string>
  <key>StandardErrorPath</key>
  <string>${HOME}/voice-notes/.voicenote.err.log</string>
</dict>
</plist>
EOF

launchctl bootout "gui/$(id -u)/${PLIST_LABEL}" 2>/dev/null || true
pkill -x VoiceNote 2>/dev/null || true
sleep 0.5
launchctl bootstrap "gui/$(id -u)" "$PLIST_PATH"

echo "CLI linked: $CLI_LINK -> $ROOT_DIR/bin/voice-note"
echo "LaunchAgent loaded: $PLIST_PATH"
