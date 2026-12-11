#!/bin/sh
# Install (or update) XMControl, the menu bar app:
#   curl -fsSL https://raw.githubusercontent.com/jagvaandanzan/sonyxmctl/main/install.sh | sh
# Downloads the latest release into /Applications (or ~/Applications) and opens it.
set -eu

URL="${XMCONTROL_URL:-https://github.com/jagvaandanzan/sonyxmctl/releases/latest/download/XMControl.zip}"

[ "$(uname -s)" = Darwin ] || { echo "XMControl is for macOS." >&2; exit 1; }

dest="${XMCONTROL_DEST:-/Applications}"
[ -w "$dest" ] || dest="$HOME/Applications"
mkdir -p "$dest"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

echo "Downloading XMControl..."
case "$URL" in
    file://*) cp "${URL#file://}" "$tmp/XMControl.zip" ;;
    *) curl -fL --progress-bar "$URL" -o "$tmp/XMControl.zip" ;;
esac
ditto -x -k "$tmp/XMControl.zip" "$tmp"
[ -d "$tmp/XMControl.app" ] || { echo "error: download did not contain XMControl.app" >&2; exit 1; }

# Quit a running copy (and its background helper) before replacing it.
# (SonyXM is this app's name before 1.1; same app, so it goes too.)
killed=$( (pkill -x XMControl && echo 1; pkill -x SonyXM && echo 1) 2>/dev/null || true)
[ -n "$killed" ] && sleep 1
"$tmp/XMControl.app/Contents/Helpers/sonyxmctl.app/Contents/MacOS/sonyxmctl" client stop >/dev/null 2>&1 || true

rm -rf "$dest/XMControl.app" "$dest/SonyXM.app"
ditto "$tmp/XMControl.app" "$dest/XMControl.app"
# Not notarized: make sure macOS doesn't treat it as a quarantined download.
xattr -dr com.apple.quarantine "$dest/XMControl.app" 2>/dev/null || true

open "$dest/XMControl.app"
echo "Installed $dest/XMControl.app - look for the headphones icon in the menu bar."
echo "First time: pick your headphones in Settings, and allow Bluetooth when asked."
