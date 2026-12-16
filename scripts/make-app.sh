#!/usr/bin/env bash
# Собирает PingScope.app и подписывает его ad-hoc.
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

echo "Сборка release…"
swift build -c release --product PingScope
BIN_DIR="$(swift build -c release --product PingScope --show-bin-path)"
BIN="${BIN_DIR}/PingScope"
if [[ ! -x "$BIN" ]]; then
  echo "Не найден бинарник: $BIN" >&2
  exit 1
fi

APP="PingScope.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/PingScope"
cp "App/Info.plist" "$APP/Contents/Info.plist"
printf 'APPL????' > "$APP/Contents/PkgInfo"
chmod +x "$APP/Contents/MacOS/PingScope"

if command -v codesign >/dev/null 2>&1; then
  codesign --force --sign - "$APP/Contents/MacOS/PingScope"
  codesign --force --sign - "$APP"
  echo "Ad-hoc подпись: $(codesign -dv "$APP" 2>&1 | sed -n '1,4p')"
else
  echo "codesign не найден, приложение собрано без подписи." >&2
fi

echo "Готово: $(pwd)/$APP"
echo "Запуск: open PingScope.app"
echo "Демо без сети: open PingScope.app --args --demo"
