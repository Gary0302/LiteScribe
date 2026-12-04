#!/bin/zsh
# One-line installer (Apple Silicon, macOS 14+):
#   curl -fsSL https://raw.githubusercontent.com/Gary0302/LiteScribe/main/install.sh | zsh
set -e
URL=https://github.com/Gary0302/LiteScribe/releases/latest/download/LiteScribe.zip
[[ $(uname -m) == arm64 ]] || { echo "LiteScribe needs an Apple Silicon Mac."; exit 1; }
DEST=/Applications
[[ -w $DEST ]] || DEST=~/Applications
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
echo "Downloading LiteScribe…"
curl -fsSL "$URL" -o "$TMP/LiteScribe.zip"
ditto -x -k "$TMP/LiteScribe.zip" "$TMP"
pkill -x LiteScribe 2>/dev/null || true
mkdir -p "$DEST" && rm -rf "$DEST/LiteScribe.app"
ditto "$TMP/LiteScribe.app" "$DEST/LiteScribe.app"
xattr -dr com.apple.quarantine "$DEST/LiteScribe.app" 2>/dev/null || true
echo "Installed $DEST/LiteScribe.app"
open "$DEST/LiteScribe.app"
