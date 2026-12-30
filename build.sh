#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_NAME="VoiceNote"
BUNDLE_ID="${VOICE_NOTE_BUNDLE_ID:-com.skye.voicenote}"
APP_BUNDLE="${VOICE_NOTE_APP_BUNDLE:-$HOME/Applications/${APP_NAME}.app}"

resolve_sign_identity() {
  if [[ -n "${VOICE_NOTE_SIGN_IDENTITY:-}" ]]; then
    printf '%s' "$VOICE_NOTE_SIGN_IDENTITY"
    return
  fi

  local identities
  identities="$(security find-identity -v -p codesigning 2>/dev/null || true)"

  local dev_id
  dev_id="$(printf '%s\n' "$identities" | sed -nE 's/^[[:space:]]*[0-9]+\)[[:space:]]+([0-9A-Fa-f]{40})[[:space:]]+"Developer ID Application: .*/\1/p' | head -n 1)"
  if [[ -n "$dev_id" ]]; then
    printf '%s' "$dev_id"
    return
  fi

  local apple_dev
  apple_dev="$(printf '%s\n' "$identities" | sed -nE 's/^[[:space:]]*[0-9]+\)[[:space:]]+([0-9A-Fa-f]{40})[[:space:]]+"Apple Development: .*/\1/p' | head -n 1)"
  if [[ -n "$apple_dev" ]]; then
    printf '%s' "$apple_dev"
    return
  fi

  printf '%s' "-"
}

write_info_plist() {
  local plist_path="$1"
  plutil -create xml1 "$plist_path"
  plutil -insert CFBundleDevelopmentRegion -string "en" "$plist_path"
  plutil -insert CFBundleExecutable -string "$APP_NAME" "$plist_path"
  plutil -insert CFBundleIdentifier -string "$BUNDLE_ID" "$plist_path"
  plutil -insert CFBundleInfoDictionaryVersion -string "6.0" "$plist_path"
  plutil -insert CFBundleName -string "$APP_NAME" "$plist_path"
  plutil -insert CFBundleDisplayName -string "$APP_NAME" "$plist_path"
  plutil -insert CFBundlePackageType -string "APPL" "$plist_path"
  plutil -insert CFBundleShortVersionString -string "1.0.0" "$plist_path"
  plutil -insert CFBundleVersion -string "1" "$plist_path"
  plutil -insert LSMinimumSystemVersion -string "14.0" "$plist_path"
  plutil -insert LSUIElement -bool true "$plist_path"
  plutil -insert NSMicrophoneUsageDescription -string "VoiceNote records spoken notes directly into ~/voice-notes/ when toggled." "$plist_path"
  plutil -insert NSPrincipalClass -string "NSApplication" "$plist_path"
  plutil -lint "$plist_path" >/dev/null
}

cd "$ROOT_DIR"

echo "Building ${APP_NAME} (release)..."
swift build -c release

BIN_PATH="$(swift build -c release --show-bin-path)/${APP_NAME}"
if [[ ! -x "$BIN_PATH" ]]; then
  echo "error: expected binary at $BIN_PATH" >&2
  exit 1
fi

APP_PARENT="$(dirname "$APP_BUNDLE")"
APP_BASENAME="$(basename "$APP_BUNDLE")"
mkdir -p "$APP_PARENT"

# Stage into a sibling directory on the same filesystem so the Mach-O binary gets a
# brand-new inode and is signed + verified before replacing the live app bundle.
# This avoids in-place cp -f overwrite of mapped Mach-O pages (CS_INVALID SIGKILL).
STAGE_DIR="$(mktemp -d "${APP_PARENT}/.${APP_BASENAME}.stage.XXXXXX")"
BACKUP_DIR=""
cleanup_staging() {
  if [[ -n "${STAGE_DIR:-}" && -d "$STAGE_DIR" ]]; then
    rm -rf "$STAGE_DIR"
  fi
  if [[ -n "${BACKUP_DIR:-}" && -d "$BACKUP_DIR" ]]; then
    rm -rf "$BACKUP_DIR"
  fi
}
trap cleanup_staging EXIT

STAGED_BUNDLE="${STAGE_DIR}/${APP_BASENAME}"
mkdir -p "${STAGED_BUNDLE}/Contents/MacOS" "${STAGED_BUNDLE}/Contents/Resources"
install -m 0755 "$BIN_PATH" "${STAGED_BUNDLE}/Contents/MacOS/${APP_NAME}"
write_info_plist "${STAGED_BUNDLE}/Contents/Info.plist"

SIGN_IDENTITY="$(resolve_sign_identity)"
if [[ "$SIGN_IDENTITY" == "-" ]]; then
  echo "Signing ad-hoc (set VOICE_NOTE_SIGN_IDENTITY for stable TCC permissions across rebuilds)"
else
  echo "Signing with: $SIGN_IDENTITY"
fi

codesign --force --deep --sign "$SIGN_IDENTITY" --identifier "$BUNDLE_ID" "$STAGED_BUNDLE"
codesign --verify --deep --strict "$STAGED_BUNDLE"

if [[ -e "$APP_BUNDLE" || -L "$APP_BUNDLE" ]]; then
  BACKUP_DIR="$(mktemp -d "${APP_PARENT}/.${APP_BASENAME}.backup.XXXXXX")"
  mv "$APP_BUNDLE" "${BACKUP_DIR}/${APP_BASENAME}"
fi

if ! mv "$STAGED_BUNDLE" "$APP_BUNDLE"; then
  if [[ -n "$BACKUP_DIR" && ( -e "${BACKUP_DIR}/${APP_BASENAME}" || -L "${BACKUP_DIR}/${APP_BASENAME}" ) ]]; then
    mv "${BACKUP_DIR}/${APP_BASENAME}" "$APP_BUNDLE" || true
  fi
  echo "error: failed to replace app bundle at $APP_BUNDLE" >&2
  exit 1
fi

echo "Installed and verified: $APP_BUNDLE"
