#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_BUNDLE="${VOICE_NOTE_APP_BUNDLE:-$HOME/Applications/VoiceNote.app}"
PLIST_LABEL="${VOICE_NOTE_LAUNCH_LABEL:-com.skye.voice-note}"
PLIST_PATH="$HOME/Library/LaunchAgents/${PLIST_LABEL}.plist"
CLI_LINK="$HOME/.local/bin/voice-note"
LAUNCH_DOMAIN="gui/$(id -u)"

stop_running_daemon() {
  launchctl bootout "${LAUNCH_DOMAIN}/${PLIST_LABEL}" 2>/dev/null || true

  if pgrep -x VoiceNote >/dev/null 2>&1; then
    pkill -TERM -x VoiceNote 2>/dev/null || true
  fi

  local waited=0
  while (( waited < 50 )); do
    local proc_alive=0
    local job_loaded=0
    if pgrep -x VoiceNote >/dev/null 2>&1; then
      proc_alive=1
    fi
    if launchctl print "${LAUNCH_DOMAIN}/${PLIST_LABEL}" >/dev/null 2>&1; then
      job_loaded=1
    fi
    if (( proc_alive == 0 && job_loaded == 0 )); then
      return 0
    fi
    sleep 0.1
    waited=$((waited + 1))
  done

  if pgrep -x VoiceNote >/dev/null 2>&1; then
    echo "warning: VoiceNote did not exit cleanly within 5s; forcing stop" >&2
    pkill -KILL -x VoiceNote 2>/dev/null || true
    sleep 0.2
  fi
}

write_launch_agent_plist() {
  local tmp_plist
  tmp_plist="$(mktemp "${PLIST_PATH}.tmp.XXXXXX")"
  if ! (
    plutil -create xml1 "$tmp_plist" &&
    plutil -insert Label -string "$PLIST_LABEL" "$tmp_plist" &&
    plutil -insert ProgramArguments -array "$tmp_plist" &&
    plutil -insert ProgramArguments.0 -string "${APP_BUNDLE}/Contents/MacOS/VoiceNote" "$tmp_plist" &&
    plutil -insert RunAtLoad -bool true "$tmp_plist" &&
    plutil -insert KeepAlive -bool false "$tmp_plist" &&
    plutil -insert LimitLoadToSessionType -string "Aqua" "$tmp_plist" &&
    plutil -insert ProcessType -string "Interactive" "$tmp_plist" &&
    plutil -insert StandardOutPath -string "${HOME}/voice-notes/.voicenote.out.log" "$tmp_plist" &&
    plutil -insert StandardErrorPath -string "${HOME}/voice-notes/.voicenote.err.log" "$tmp_plist" &&
    plutil -lint "$tmp_plist" >/dev/null
  ); then
    rm -f "$tmp_plist"
    return 1
  fi
  mv -f "$tmp_plist" "$PLIST_PATH"
}

# Stop the running LaunchAgent and let VoiceNote flush active recordings BEFORE replacing the app bundle.
stop_running_daemon

"$ROOT_DIR/build.sh"

mkdir -p "$HOME/.local/bin" "$HOME/Library/LaunchAgents" "$HOME/voice-notes/scripts"
chmod +x "$ROOT_DIR/bin/voice-note"
ln -sfn "$ROOT_DIR/bin/voice-note" "$CLI_LINK"

write_launch_agent_plist

launchctl bootstrap "$LAUNCH_DOMAIN" "$PLIST_PATH"

echo "CLI linked: $CLI_LINK -> $ROOT_DIR/bin/voice-note"
echo "LaunchAgent loaded: $PLIST_PATH"
