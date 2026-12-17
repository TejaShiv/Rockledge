#!/bin/sh
# Build the Dock panel and drop it over /Users/tejas/Applications/TejaFlix.app.
#
# The bundle keeps the old applet's identifier and icon on purpose: the Dock
# tracks pinned apps by identifier, so reusing it means the tile stays where
# it is instead of turning into a question mark.
set -eu

SRC="$(cd "$(dirname "$0")" && pwd)"
APP="${1:-$HOME/Applications/TejaFlix.app}"
WORK="$(mktemp -d)"
BUNDLE="$WORK/TejaFlix.app"

mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Resources"
swiftc -O -parse-as-library -target arm64-apple-macos14.0 \
    -o "$BUNDLE/Contents/MacOS/TejaFlixPanel" "$SRC/ControlPanel.swift"

# The icon ships with the source. It used to be copied off the app being
# replaced, which meant a build with no app already installed produced a
# bundle with an empty Resources and a blank tile in the Dock -- and the
# failure was silent, because an .app with no icon still launches.
if [ -f "$SRC/applet.icns" ]; then
    cp "$SRC/applet.icns" "$BUNDLE/Contents/Resources/applet.icns"
elif [ -f "$APP/Contents/Resources/applet.icns" ]; then
    cp "$APP/Contents/Resources/applet.icns" "$BUNDLE/Contents/Resources/applet.icns"
else
    echo "warning: no applet.icns found; the Dock tile will be blank" >&2
fi

cat > "$BUNDLE/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleExecutable</key><string>TejaFlixPanel</string>
	<key>CFBundleIconFile</key><string>applet</string>
	<key>CFBundleIdentifier</key><string>com.apple.ScriptEditor.id.TejaFlix</string>
	<key>CFBundleName</key><string>TejaFlix</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>2.0</string>
	<key>CFBundleVersion</key><string>2</string>
	<key>LSMinimumSystemVersion</key><string>14.0</string>
	<key>NSHighResolutionCapable</key><true/>
	<key>NSPrincipalClass</key><string>NSApplication</string>
</dict>
</plist>
PLIST
printf 'APPL????' > "$BUNDLE/Contents/PkgInfo"

codesign --force -s - "$BUNDLE"

pkill -f 'TejaFlixPane[l]' 2>/dev/null || true
rm -rf "$APP"
cp -R "$BUNDLE" "$APP"
touch "$APP"
rm -rf "$WORK"
echo "installed $APP"
