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
  dev_id="$(printf '%s\n' "$identities" | sed -n 's/.*"Developer ID Application: \([^"]*\)".*/Developer ID Application: \1/p' | head -n 1)"
  if [[ -n "$dev_id" ]]; then
    printf '%s' "$dev_id"
    return
  fi

  local apple_dev
  apple_dev="$(printf '%s\n' "$identities" | sed -n 's/.*"Apple Development: \([^"]*\)".*/Apple Development: \1/p' | head -n 1)"
  if [[ -n "$apple_dev" ]]; then
    printf '%s' "$apple_dev"
    return
  fi

  printf '%s' "-"
}

cd "$ROOT_DIR"

echo "Building ${APP_NAME} (release)..."
swift build -c release

BIN_PATH="$(swift build -c release --show-bin-path)/${APP_NAME}"
if [[ ! -x "$BIN_PATH" ]]; then
  echo "error: expected binary at $BIN_PATH" >&2
  exit 1
fi

mkdir -p "${APP_BUNDLE}/Contents/MacOS" "${APP_BUNDLE}/Contents/Resources"
cp -f "$BIN_PATH" "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"
chmod +x "${APP_BUNDLE}/Contents/MacOS/${APP_NAME}"

cat > "${APP_BUNDLE}/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleExecutable</key>
  <string>${APP_NAME}</string>
  <key>CFBundleIdentifier</key>
  <string>${BUNDLE_ID}</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>${APP_NAME}</string>
  <key>CFBundleDisplayName</key>
  <string>${APP_NAME}</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>1.0.0</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>LSMinimumSystemVersion</key>
  <string>14.0</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSMicrophoneUsageDescription</key>
  <string>VoiceNote records spoken notes directly into ~/voice-notes/ when toggled.</string>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
</dict>
</plist>
EOF

SIGN_IDENTITY="$(resolve_sign_identity)"
if [[ "$SIGN_IDENTITY" == "-" ]]; then
  echo "Signing ad-hoc (set VOICE_NOTE_SIGN_IDENTITY for stable TCC permissions across rebuilds)"
else
  echo "Signing with: $SIGN_IDENTITY"
fi

codesign --force --deep --sign "$SIGN_IDENTITY" --identifier "$BUNDLE_ID" "$APP_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"
echo "Installed and verified: $APP_BUNDLE"
