#!/bin/zsh
# Builds XrealSpaces.app into ./build and signs it with a stable identity so macOS
# keeps the Screen Recording / Local Network grants across rebuilds.
set -euo pipefail
cd "${0:A:h}/.."
CONFIG=${CONFIG:-release}
swift build -c "$CONFIG" --product XrealSpaces
BIN=$(swift build -c "$CONFIG" --show-bin-path)/XrealSpaces
APP=build/XrealSpaces.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/XrealSpaces"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>app.xrealspaces.XrealSpaces</string>
  <key>CFBundleName</key><string>XREAL Spaces</string>
  <key>CFBundleDisplayName</key><string>XREAL Spaces</string>
  <key>CFBundleExecutable</key><string>XrealSpaces</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>LSUIElement</key><true/>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSLocalNetworkUsageDescription</key><string>XREAL Spaces reads head-tracking data from your XREAL glasses over their USB network connection.</string>
  <key>NSScreenCaptureUsageDescription</key><string>XREAL Spaces captures its virtual displays to show them inside your glasses.</string>
</dict></plist>
PLIST
IDENTITY=${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk -F'"' '/Apple Development/ {print $2; exit}')}
if [[ -n "$IDENTITY" ]]; then
  codesign --force --options runtime --timestamp=none --sign "$IDENTITY" "$APP"
else
  echo "warning: no Apple Development identity; ad-hoc signing (permissions reset on each build)" >&2
  codesign --force --sign - "$APP"
fi
echo "built $APP"
