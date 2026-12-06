#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC_IMG="${1:-}"

if [[ -z "$SRC_IMG" ]]; then
  SRC_IMG="$ROOT_DIR/build/AppIcon-1024.png"
  mkdir -p "$ROOT_DIR/build"
  swift "$ROOT_DIR/scripts/render-icon.swift" "$SRC_IMG"
fi

if [[ ! -f "$SRC_IMG" ]]; then
  echo "Error: icon file not found: $SRC_IMG" >&2
  exit 1
fi

IOS_ICONSET="$ROOT_DIR/iOSClient/Assets.xcassets/AppIcon.appiconset"
MAC_ICONSET="$ROOT_DIR/MacHost/Assets.xcassets/AppIcon.appiconset"

mkdir -p "$IOS_ICONSET" "$MAC_ICONSET"

cat > "$ROOT_DIR/iOSClient/Assets.xcassets/Contents.json" << 'EOF'
{
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
EOF

cat > "$ROOT_DIR/MacHost/Assets.xcassets/Contents.json" << 'EOF'
{
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
EOF

# iOS single 1024x1024 universal icon
sips -s format png -z 1024 1024 "$SRC_IMG" --out "$IOS_ICONSET/AppIcon-1024.png" >/dev/null

cat > "$IOS_ICONSET/Contents.json" << 'EOF'
{
  "images" : [
    {
      "filename" : "AppIcon-1024.png",
      "idiom" : "universal",
      "platform" : "ios",
      "size" : "1024x1024"
    }
  ],
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
EOF

# macOS icon sizes
for sz in 16 32 64 128 256 512 1024; do
  sips -s format png -z "$sz" "$sz" "$SRC_IMG" --out "$MAC_ICONSET/icon_${sz}.png" >/dev/null
done

cat > "$MAC_ICONSET/Contents.json" << 'EOF'
{
  "images" : [
    { "filename" : "icon_16.png",   "idiom" : "mac", "scale" : "1x", "size" : "16x16" },
    { "filename" : "icon_32.png",   "idiom" : "mac", "scale" : "2x", "size" : "16x16" },
    { "filename" : "icon_32.png",   "idiom" : "mac", "scale" : "1x", "size" : "32x32" },
    { "filename" : "icon_64.png",   "idiom" : "mac", "scale" : "2x", "size" : "32x32" },
    { "filename" : "icon_128.png",  "idiom" : "mac", "scale" : "1x", "size" : "128x128" },
    { "filename" : "icon_256.png",  "idiom" : "mac", "scale" : "2x", "size" : "128x128" },
    { "filename" : "icon_256.png",  "idiom" : "mac", "scale" : "1x", "size" : "256x256" },
    { "filename" : "icon_512.png",  "idiom" : "mac", "scale" : "2x", "size" : "256x256" },
    { "filename" : "icon_512.png",  "idiom" : "mac", "scale" : "1x", "size" : "512x512" },
    { "filename" : "icon_1024.png", "idiom" : "mac", "scale" : "2x", "size" : "512x512" }
  ],
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
EOF

echo "Applied app icons to iOSClient and MacHost from: $SRC_IMG"
