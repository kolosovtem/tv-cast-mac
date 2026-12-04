#!/bin/bash
# Сборка и установка «На телевизор».
# Нужны только Command Line Tools: xcode-select --install
set -e
cd "$(dirname "$0")"

APP_NAME="На телевизор"
BIN="TVCastMac"
BUILD="build"
APP="$BUILD/$APP_NAME.app"

if ! command -v swiftc >/dev/null 2>&1; then
  echo "Нет компилятора Swift. Установите инструменты командой: xcode-select --install"
  exit 1
fi

echo "1/4 Компиляция..."
rm -rf "$BUILD"; mkdir -p "$BUILD"
FLAGS=(-O -parse-as-library -swift-version 5
       -framework AppKit -framework SwiftUI -framework Network -framework Security
       -framework ImageIO -framework Combine -framework ServiceManagement
       -framework UniformTypeIdentifiers)
swiftc "${FLAGS[@]}" -target arm64-apple-macos13.0 main.swift -o "$BUILD/$BIN-arm64"
if swiftc "${FLAGS[@]}" -target x86_64-apple-macos13.0 main.swift -o "$BUILD/$BIN-x86_64" 2>/dev/null; then
  lipo -create "$BUILD/$BIN-arm64" "$BUILD/$BIN-x86_64" -output "$BUILD/$BIN"
else
  cp "$BUILD/$BIN-arm64" "$BUILD/$BIN"
fi

echo "2/4 Сборка приложения..."
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BUILD/$BIN" "$APP/Contents/MacOS/$BIN"
cp Info.plist "$APP/Contents/Info.plist"

ICONSET="$BUILD/AppIcon.iconset"; mkdir -p "$ICONSET"
for s in 16 32 128 256 512; do
  sips -z $s $s icon-1024.png --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
  d=$((s*2)); sips -z $d $d icon-1024.png --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

echo "3/4 Подпись..."
codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || true

echo "4/4 Установка..."
DEST="/Applications"
[ -w "$DEST" ] || { DEST="$HOME/Applications"; mkdir -p "$DEST"; }
pkill -x "$BIN" 2>/dev/null || true
for i in $(seq 1 20); do pgrep -x "$BIN" >/dev/null || break; sleep 0.3; done
pkill -9 -x "$BIN" 2>/dev/null || true
rm -rf "$DEST/$APP_NAME.app"
cp -R "$APP" "$DEST/"
xattr -dr com.apple.quarantine "$DEST/$APP_NAME.app" 2>/dev/null || true
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$DEST/$APP_NAME.app" >/dev/null 2>&1 || true
sleep 1
STARTED=0
for i in 1 2 3; do
  if open "$DEST/$APP_NAME.app" 2>/dev/null; then STARTED=1; break; fi
  sleep 2
done
if [ "$STARTED" = 0 ]; then
  nohup "$DEST/$APP_NAME.app/Contents/MacOS/$BIN" >/dev/null 2>&1 &
fi

echo ""
echo "Готово: $DEST/$APP_NAME.app"
echo "Значок телевизора появился в строке меню. Если macOS спросит про доступ к локальной сети, нажмите «Разрешить»."
echo "Реклама: Агентство Добрых Дел - https://dobroe.agency/"
