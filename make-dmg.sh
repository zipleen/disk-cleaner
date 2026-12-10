#!/bin/sh
# Puts Disk Cleaner.app and a link to Applications into a disk image.
#   ./make-dmg.sh [app] [image]
# Defaults: the app built by build.sh; <build folder>/DiskCleaner-<version>.dmg. Build the app first.
# SIGN_IDENTITY, if set, also signs the image. This script does not notarize (notarize.sh does).
set -eu
OUT=${DC_OUT:-$HOME/Library/Caches/disk-cleaner-build}
APP=${1:-$OUT/DiskCleaner.app}
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")
DMG=${2:-$OUT/DiskCleaner-$VERSION.dmg}
codesign --verify --deep --strict "$APP"
mkdir -p "$OUT" "$(dirname "$DMG")"
STAGE=$(mktemp -d "$OUT/dmg.XXXXXX")
trap 'rm -rf "$STAGE"' EXIT
mkdir "$STAGE/root"
ditto "$APP" "$STAGE/root/Disk Cleaner.app"
ln -s /Applications "$STAGE/root/Applications"
# Made in the build folder first: an image cannot always be written on a shared folder.
hdiutil create -quiet -volname "Disk Cleaner" -fs HFS+ -format UDZO -srcfolder "$STAGE/root" "$STAGE/image.dmg"
if [ -n "${SIGN_IDENTITY:-}" ]; then
  codesign --force --sign "$SIGN_IDENTITY" --timestamp "$STAGE/image.dmg"
fi
hdiutil verify -quiet "$STAGE/image.dmg"
cp -f "$STAGE/image.dmg" "$DMG"
echo "disk image: $DMG"
