#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ "$(uname -s)" != Darwin || "$(uname -m)" != arm64 ]]; then
  echo '本安装包要求在 Apple Silicon Mac 上构建。' >&2
  exit 1
fi
OUT="$PWD/desktop/dist"
BUN_PATH="${BUN_PATH:-bun}"
if [[ ! -x node_modules/.bin/tsc ]]; then
  npm ci --ignore-scripts --no-audit --no-fund
fi
node_modules/.bin/tsc -p desktop/tsconfig.json --noEmit
mkdir -p "$OUT"
STAGE="$(mktemp -d "$OUT/.build.XXXXXX")"
trap 'rm -rf -- "$STAGE"' EXIT
APP="$STAGE/TradingAgents.app"
mkdir -p "$APP/Contents/"{MacOS,Resources}
cp desktop/macOS/Info.plist "$APP/Contents/"
cp LICENSE "$APP/Contents/Resources/TradingAgents-LICENSE.txt"
cp -R licenses "$APP/Contents/Resources/Third-party Licenses"
"$BUN_PATH" build desktop/bridge/main.ts --compile --no-compile-autoload-dotenv --no-compile-autoload-bunfig --outfile "$APP/Contents/Resources/TradingAgentsBridge"
xcrun swiftc -module-cache-path "$STAGE/swift-cache" -j 1 -swift-version 5 -parse-as-library -O -target arm64-apple-macos13.0 desktop/macOS/TradingAgents.swift -o "$APP/Contents/MacOS/TradingAgents"
xcrun swift -module-cache-path "$STAGE/swift-cache" desktop/macOS/Icon.swift "$STAGE"
cp "$STAGE/Research.icns" "$APP/Contents/Resources/Research.icns"
codesign --force --sign - "$APP/Contents/Resources/TradingAgentsBridge"
codesign --force --sign - "$APP"
codesign --verify --deep --strict "$APP"
if [[ -e "$OUT/TradingAgents.app" ]]; then
  old="$STAGE/previous.app"
  mv "$OUT/TradingAgents.app" "$old"
  if ! mv "$APP" "$OUT/TradingAgents.app"; then
    mv "$old" "$OUT/TradingAgents.app"
    exit 1
  fi
else
  mv "$APP" "$OUT/TradingAgents.app"
fi
echo "$OUT/TradingAgents.app"
