#!/usr/bin/env bash
# Builds Nanyin for Lody X and packs it the way Lody X's App Store wants it:
# dist/desktop/NanyinDesktop-<version>.zip, and desktop.json, which describes it.
#
# usage: script/package_desktop.sh [--notarize]
#
# Without --notarize, desktop.json points at the archive on this Mac. Start a
# Debug build of Lody X with LODY_OSX_PACKAGE_FEED set to the file URL printed at
# the end to install from it. Nothing leaves this Mac.
#
# With --notarize, Apple notarizes the bundle, and desktop.json points at the
# GitHub release v<version>. script/make_release.sh does this for every release.
#
#   NANYIN_CONFIGURATION   Release (default), or Debug for the demo
set -euo pipefail

NOTARIZE=false
case "${1:-}" in
    "") ;;
    --notarize) NOTARIZE=true ;;
    *) echo "usage: $0 [--notarize]" >&2; exit 2 ;;
esac

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export NANYIN_CONFIGURATION="${NANYIN_CONFIGURATION:-Release}" NANYIN_SCHEME=NanyinDesktop
BUNDLE="$ROOT_DIR/build/DerivedData/Build/Products/$NANYIN_CONFIGURATION/NanyinDesktop.bundle"
OUT="$ROOT_DIR/dist/desktop"
REPO_URL="https://github.com/natsustan/nanyin"
source "$ROOT_DIR/script/notarize.sh"

if $NOTARIZE && [[ "$NANYIN_CONFIGURATION" != Release ]]; then
    echo "Only Release is for others." >&2
    exit 2
fi

"$ROOT_DIR/script/generate_project.sh"
"$ROOT_DIR/script/build.sh"

# Lody X loads nothing that another team has signed.
source "$ROOT_DIR/script/signing.sh"
codesign --verify --strict \
    -R="anchor apple generic and certificate leaf[subject.OU] = \"$NANYIN_DEVELOPMENT_TEAM\"" "$BUNDLE"
if $NOTARIZE; then
    SIGNATURE="$(codesign -dvv "$BUNDLE" 2>&1)"
    [[ "$SIGNATURE" == *"Authority=Developer ID Application"* ]] || {
        echo "NanyinDesktop.bundle is not signed with Developer ID." >&2
        exit 1
    }
fi

info() { /usr/libexec/PlistBuddy -c "Print :$1" "$BUNDLE/Contents/Info.plist"; }
VERSION="$(info CFBundleShortVersionString)"
ARCHIVE="$OUT/NanyinDesktop-$VERSION.zip"
mkdir -p "$OUT"
rm -f "$ARCHIVE" "$OUT/desktop.json"
ditto -c -k --norsrc --noextattr --keepParent "$BUNDLE" "$ARCHIVE"

URL="file://$ARCHIVE"
if $NOTARIZE; then
    # No ticket is stapled: macOS asks for one only when it opens a download of
    # its own, and Lody X checks the signature itself.
    notarize "$ARCHIVE"
    URL="$REPO_URL/releases/download/v$VERSION/$(basename "$ARCHIVE")"
fi

cat > "$OUT/desktop.json" <<JSON
{
  "version": "$VERSION",
  "interface": $(info LodyDesktopInterface),
  "url": "$URL",
  "size": $(stat -f %z "$ARCHIVE"),
  "sha256": "$(shasum -a 256 "$ARCHIVE" | cut -d ' ' -f 1)"
}
JSON
plutil -convert json -o /dev/null "$OUT/desktop.json"

echo "$ARCHIVE"
echo "file://$OUT/desktop.json"
