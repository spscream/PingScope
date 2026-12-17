#!/usr/bin/env bash
# Ad-hoc или Developer ID + опциональная нотаризация для PingScope.app.
set -euo pipefail

APP="${1:-PingScope.app}"
if [[ ! -d "$APP" ]]; then
  echo "Нет каталога $APP" >&2
  exit 1
fi

sign_adhoc() {
  codesign --force --deep --sign - "$APP"
  echo "Ad-hoc: $(codesign -dv "$APP" 2>&1 | sed -n '1,3p')"
}

sign_developer_id() {
  local identity
  identity="$(security find-identity -v -p codesigning | awk -F\" '/Developer ID Application/ {print $2; exit}')"
  if [[ -z "$identity" ]]; then
    echo "Developer ID Application не найден в связке ключей" >&2
    exit 1
  fi
  codesign --force --deep --options runtime --timestamp --sign "$identity" "$APP/Contents/MacOS/PingScope"
  codesign --force --deep --options runtime --timestamp --sign "$identity" "$APP"
  echo "Подписано: $identity"
  codesign --verify --deep --strict --verbose=2 "$APP"
}

if [[ -n "${MACOS_CERT_P12:-}" && -n "${MACOS_CERT_PASSWORD:-}" ]]; then
  WORK_TEMP="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/pingscope-sign"
  mkdir -p "$WORK_TEMP"
  KEYCHAIN="$WORK_TEMP/build.keychain-db"
  security create-keychain -p actions "$KEYCHAIN"
  security set-keychain-settings -lut 21600 "$KEYCHAIN"
  security unlock-keychain -p actions "$KEYCHAIN"
  echo "$MACOS_CERT_P12" | base64 --decode > "$WORK_TEMP/cert.p12"
  security import "$RUNNER_TEMP/cert.p12" -k "$KEYCHAIN" -P "$MACOS_CERT_PASSWORD" -T /usr/bin/codesign -T /usr/bin/security
  security list-keychains -d user -s "$KEYCHAIN" login.keychain
  security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k actions "$KEYCHAIN" || true
  sign_developer_id
  if [[ -n "${APPLE_ID:-}" && -n "${APPLE_TEAM_ID:-}" && -n "${APPLE_APP_PASSWORD:-}" ]]; then
    ARCHIVE="$WORK_TEMP/PingScope-notarize.zip"
    ditto -c -k --keepParent "$APP" "$ARCHIVE"
    xcrun notarytool submit "$ARCHIVE" \
      --apple-id "$APPLE_ID" \
      --team-id "$APPLE_TEAM_ID" \
      --password "$APPLE_APP_PASSWORD" \
      --wait
    xcrun stapler staple "$APP"
    echo "Нотаризация: staple готов"
  else
    echo "Секреты Apple ID не заданы — нотаризация пропущена"
  fi
else
  echo "MACOS_CERT_P12 не задан — ad-hoc подпись"
  sign_adhoc
fi

codesign --verify --deep --strict "$APP"