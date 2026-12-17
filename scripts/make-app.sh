#!/usr/bin/env bash
# Собирает PingScope.app и подписывает его (ad-hoc или через scripts/codesign-app.sh).
set -euo pipefail

cd "$(dirname "$0")/.."

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "PingScope.app собирается только на macOS: нужны SwiftUI, Swift Charts и SDK." >&2
  echo "Логику без интерфейса можно проверить так: swift test" >&2
  exit 1
fi

if ! command -v swift >/dev/null 2>&1; then
  echo "Не найден swift. Поставьте Xcode 15 или новее и откройте его один раз." >&2
  exit 1
fi

default_version() {
  if git describe --tags --always 2>/dev/null | grep -Eq '^v[0-9]'; then
    git describe --tags --always | sed 's/^v//;s/-g[0-9a-f]*$//'
  else
    echo "0.0.0-dev"
  fi
}

VERSION="${VERSION:-$(default_version)}"
BUILD="${BUILD:-$(git rev-list --count HEAD 2>/dev/null || echo 0)}"
export VERSION BUILD

echo "Сборка release (VERSION=$VERSION BUILD=$BUILD)…"
ARCH_FLAGS=()
if [[ "${UNIVERSAL:-0}" == "1" ]]; then
  ARCH_FLAGS=(--arch arm64 --arch x86_64)
fi
swift build -c release "${ARCH_FLAGS[@]}" --product PingScope
BIN_DIR="$(swift build -c release "${ARCH_FLAGS[@]}" --product PingScope --show-bin-path)"
BIN="${BIN_DIR}/PingScope"
if [[ ! -x "$BIN" ]]; then
  echo "Не найден бинарник: $BIN" >&2
  exit 1
fi

if command -v lipo >/dev/null 2>&1; then
  echo "Архитектуры: $(lipo -info "$BIN")"
fi

APP="PingScope.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/PingScope"
cp "App/Info.plist" "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"
chmod +x "$APP/Contents/MacOS/PingScope"

/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD" "$APP/Contents/Info.plist"

if [[ -n "${MACOS_CERT_P12:-}" ]]; then
  bash scripts/codesign-app.sh "$APP"
elif command -v codesign >/dev/null 2>&1; then
  codesign --force --deep --sign - "$APP"
  echo "Ad-hoc подпись: $(codesign -dv "$APP" 2>&1 | sed -n '1,4p')"
else
  echo "codesign не найден, приложение собрано без подписи." >&2
fi

echo "Готово: $(pwd)/$APP"
echo "Запуск: open PingScope.app"
echo "Демо без сети: open PingScope.app --args --demo"