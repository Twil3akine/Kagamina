#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/build/Release"
INSTALL_DIR="${INSTALL_DIR:-$HOME/Applications}"

cd "$ROOT_DIR"

echo "==> Building KagaminaHost (Release)..."
xcodebuild \
  -project Kagamina.xcodeproj \
  -scheme KagaminaHost \
  -configuration Release \
  -destination 'platform=macOS' \
  CODE_SIGN_IDENTITY="-" \
  CODE_SIGNING_REQUIRED=NO \
  CONFIGURATION_BUILD_DIR="$BUILD_DIR" \
  build

mkdir -p "$INSTALL_DIR"
rm -rf "$INSTALL_DIR/KagaminaHost.app"
cp -R "$BUILD_DIR/KagaminaHost.app" "$INSTALL_DIR/KagaminaHost.app"

echo "==> Installed to $INSTALL_DIR/KagaminaHost.app"
echo "    Run: open \"$INSTALL_DIR/KagaminaHost.app\""
