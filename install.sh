#!/bin/sh
# Install (or update) SonyXM, the menu bar app:
#   curl -fsSL https://raw.githubusercontent.com/jagvaandanzan/sonyxmctl/main/install.sh | sh
# Downloads the latest release into /Applications (or ~/Applications) and opens it.
set -eu

URL="${SONYXM_URL:-https://github.com/jagvaandanzan/sonyxmctl/releases/latest/download/SonyXM.zip}"

[ "$(uname -s)" = Darwin ] || { echo "SonyXM is for macOS." >&2; exit 1; }

dest="${SONYXM_DEST:-/Applications}"
[ -w "$dest" ] || dest="$HOME/Applications"
mkdir -p "$dest"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

echo "Downloading SonyXM..."
case "$URL" in
    file://*) cp "${URL#file://}" "$tmp/SonyXM.zip" ;;
    *) curl -fL --progress-bar "$URL" -o "$tmp/SonyXM.zip" ;;
esac
ditto -x -k "$tmp/SonyXM.zip" "$tmp"
[ -d "$tmp/SonyXM.app" ] || { echo "error: download did not contain SonyXM.app" >&2; exit 1; }

# Quit a running copy (and its background helper) before replacing it.
if pkill -x SonyXM 2>/dev/null; then sleep 1; fi
"$tmp/SonyXM.app/Contents/Helpers/sonyxmctl.app/Contents/MacOS/sonyxmctl" client stop >/dev/null 2>&1 || true

rm -rf "$dest/SonyXM.app"
ditto "$tmp/SonyXM.app" "$dest/SonyXM.app"
# Not notarized: make sure macOS doesn't treat it as a quarantined download.
xattr -dr com.apple.quarantine "$dest/SonyXM.app" 2>/dev/null || true

open "$dest/SonyXM.app"
echo "Installed $dest/SonyXM.app - look for the headphones icon in the menu bar."
echo "First time: pick your headphones in Settings, and allow Bluetooth when asked."
