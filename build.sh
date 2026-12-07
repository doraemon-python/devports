#!/bin/bash
# DevPorts をビルドして ~/Applications/DevPorts.app にインストールし、起動します。
set -euo pipefail
cd "$(dirname "$0")"

if ! xcrun --find swiftc >/dev/null 2>&1; then
  echo "swiftc が見つかりません。'xcode-select --install' で Command Line Tools を入れてください。" >&2
  exit 1
fi

APP="build/DevPorts.app"
ARCH="$(uname -m)"

rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

echo "▶ コンパイル中…"
xcrun swiftc -O -swift-version 5 -parse-as-library \
  -target "${ARCH}-apple-macos13.0" \
  Sources/*.swift \
  -o "$APP/Contents/MacOS/DevPorts"

cp Info.plist "$APP/Contents/Info.plist"
codesign --force --sign - "$APP" >/dev/null 2>&1 || true

DEST="$HOME/Applications"
mkdir -p "$DEST"
pkill -x DevPorts 2>/dev/null || true
sleep 0.5
rm -rf "$DEST/DevPorts.app"
cp -R "$APP" "$DEST/"

echo "✅ $DEST/DevPorts.app にインストールしました。起動します（メニューバーに表示されます）"
open "$DEST/DevPorts.app"
