#!/bin/bash
# Builds the downloadable build/Mimo-<version>.dmg (drag-to-Applications).
# The app inside has no local model folder baked in: on first launch it
# downloads its speech model to ~/Library/Application Support/Mimo/models.
# Usage: scripts/make-release.sh 1.0.0
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION="${1:?usage: scripts/make-release.sh <version, e.g. 1.0.0>}"

RELEASE=1 VERSION="$VERSION" ./build.sh

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
cp -R build/Mimo.app "$STAGE/"
ln -s /Applications "$STAGE/Applications"
DMG="build/Mimo-$VERSION.dmg"
rm -f "$DMG"
hdiutil create -volname "Mimo" -srcfolder "$STAGE" -format UDZO -o "$DMG" >/dev/null

# Put the normal development build back.
VERSION="$VERSION" ./build.sh >/dev/null
echo "==> $DMG ($(du -h "$DMG" | cut -f1))"
