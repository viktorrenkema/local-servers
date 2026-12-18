#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
app="$HOME/Applications/Local Servers.app"
id=nl.viktorrenkema.LocalServers
if [[ -e "$app" ]] && [[ "$(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Contents/Info.plist")" != "$id" ]]; then
    echo "Different app already installed at $app" >&2
    exit 1
fi
if pgrep -x LocalServers >/dev/null; then
    echo "Quit Local Servers before installing." >&2
    exit 1
fi
swift build -c release
mkdir -p "$app/Contents/MacOS"
cp .build/release/LocalServers "$app/Contents/MacOS/"
ditto .build/release/LocalServers_LocalServers.bundle "$app/Contents/Resources/LocalServers_LocalServers.bundle"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Local Servers</string>
<key>CFBundleIdentifier</key><string>$id</string>
<key>CFBundleExecutable</key><string>LocalServers</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundleVersion</key><string>1</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>LSUIElement</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$app"
codesign --verify --strict "$app"
