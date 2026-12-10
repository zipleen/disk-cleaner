#!/bin/bash
# Builds DiskCleaner.app (ad-hoc signed by default).
#   DC_OUT=<folder>   where DiskCleaner.app is made (default: this folder)
#   SIGN_IDENTITY=... signing identity (default: ad-hoc "-")
#   RELEASE=1         sign with the hardened runtime and a secure timestamp (needed for notarization)
set -euo pipefail
cd "$(dirname "$0")"
OUTDIR=${DC_OUT:-.}
SIGN_IDENTITY=${SIGN_IDENTITY:--}
swift build -c release
BIN="$(swift build -c release --show-bin-path)/DiskCleaner"
APP="$OUTDIR/DiskCleaner.app"
mkdir -p "$OUTDIR"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/DiskCleaner"
cp Scripts/dedup.py "$APP/Contents/Resources/dedup.py"
cp Scripts/scan_users.py "$APP/Contents/Resources/scan_users.py"
cat > "$APP/Contents/Info.plist" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>DiskCleaner</string>
<key>CFBundleDisplayName</key><string>Disk Cleaner</string>
<key>CFBundleExecutable</key><string>DiskCleaner</string>
<key>CFBundleIdentifier</key><string>local.luisf.DiskCleaner</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSPrincipalClass</key><string>NSApplication</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PL
if [ "${RELEASE:-}" = 1 ]; then
  codesign --force --sign "$SIGN_IDENTITY" --timestamp --options runtime "$APP"
else
  codesign --force --sign "$SIGN_IDENTITY" "$APP"
fi
codesign --verify --deep --strict "$APP"
echo "Built $APP"
