#!/bin/sh
# Makes the release disk image: builds Disk Cleaner, signs it with your Developer ID, has Apple notarize the app and
# then the disk image, and staples both tickets (so the app also opens on a Mac that is offline).
#
# Needs, on the Mac that runs it, a "Developer ID Application" certificate and a stored notary login. Once (you type
# the app-specific password; it goes to your Keychain, never into this repository):
#   xcrun notarytool store-credentials disk-cleaner --apple-id <your Apple ID> --team-id <your team id>
# Then:
#   ./notarize.sh
# SIGN_IDENTITY chooses a certificate (default: the first Developer ID Application one). NOTARY_PROFILE names another
# stored login. Result: dist/DiskCleaner-<version>.dmg
set -eu
HERE=$(cd "$(dirname "$0")" && pwd)
# Not the folder of build.sh: a release must not replace a development build that runs.
OUT=${DC_OUT:-$HOME/Library/Caches/disk-cleaner-release}
PROFILE=${NOTARY_PROFILE:-disk-cleaner}
if [ -z "${SIGN_IDENTITY:-}" ]; then
  SIGN_IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null |
    sed -n 's/.*"\(Developer ID Application: [^"]*\)".*/\1/p' | head -1)
fi
case $SIGN_IDENTITY in
  "Developer ID Application:"*) ;;
  *) echo "No \"Developer ID Application\" certificate. Notarization needs one. This Mac has:" >&2
     security find-identity -v -p codesigning >&2
     exit 2 ;;
esac
if ! xcrun notarytool history --keychain-profile "$PROFILE" >/dev/null; then
  echo "The notary login \"$PROFILE\" does not work. Store it (see the first lines of this script)." >&2
  exit 2
fi
export SIGN_IDENTITY DC_OUT="$OUT"
mkdir -p "$OUT"

# Sends $1 to Apple and waits. Stops the script unless Apple accepts it.
notarize() {
  xcrun notarytool submit "$1" --keychain-profile "$PROFILE" --wait | tee "$OUT/notary.log"
  if ! grep -q "status: Accepted" "$OUT/notary.log"; then
    echo "Apple did not accept $1. Why: xcrun notarytool log <id above> --keychain-profile $PROFILE" >&2
    exit 1
  fi
}

RELEASE=1 "$HERE/build.sh"
APP="$OUT/DiskCleaner.app"
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP/Contents/Info.plist")

echo "== notarize the app"
ditto -c -k --keepParent "$APP" "$OUT/notarize.zip"
notarize "$OUT/notarize.zip"
rm -f "$OUT/notarize.zip"
xcrun stapler staple "$APP"

echo "== disk image"
DMG="$OUT/DiskCleaner-$VERSION.dmg"
"$HERE/make-dmg.sh" "$APP" "$DMG"
notarize "$DMG"
xcrun stapler staple "$DMG"

echo "== check"
xcrun stapler validate "$DMG"
spctl --assess --type execute --verbose "$APP"
spctl --assess --type open --context context:primary-signature --verbose "$DMG"
mkdir -p "$HERE/dist"
cp -f "$DMG" "$HERE/dist/"
echo "release: $HERE/dist/$(basename "$DMG")"
