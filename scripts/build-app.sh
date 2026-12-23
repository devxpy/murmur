#!/usr/bin/env bash
# Builds Murmur.app into ./build. Set MURMUR_SIGN_IDENTITY to a stable code-signing
# identity so macOS keeps Accessibility/Microphone grants across rebuilds.
set -euo pipefail
cd "$(dirname "$0")/.."
CONFIG="${CONFIG:-release}"
swift build -c "$CONFIG"
BIN="$(swift build -c "$CONFIG" --show-bin-path)/Murmur"
APP="build/Murmur.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Murmur"
cp App/Info.plist "$APP/Contents/Info.plist"
cp App/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"   # regenerate: swift scripts/make-icon.swift
# Prefer the stable "Murmur Dev" identity (scripts/make-signing-identity.sh) so
# macOS keeps permission grants across rebuilds; fall back to ad-hoc.
IDENTITY="${MURMUR_SIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ]; then
  IDENTITY="$(security find-identity -p codesigning | awk -F'"' '/"Murmur Dev"/{print $2; exit}')"
fi
codesign --force --sign "${IDENTITY:--}" "$APP"
echo "Signed with: ${IDENTITY:-ad-hoc}"
echo "Built $APP"
