#!/bin/bash
# Builds Recast.app next to this script. Usage: ./build.sh [--open]
set -euo pipefail
cd "$(dirname "$0")"

if ! xcrun --find swift >/dev/null 2>&1; then
  echo "Swift is not installed. Run: xcode-select --install"; exit 1
fi

# Version 27 of the Command Line Tools lacks the SwiftUI macros its own SDK needs.
# The macOS 26 SDK that comes with them works without. Xcode has everything.
TOOLS="$(xcode-select -p)"
if [[ -z "${SDKROOT:-}" && ! -d "$TOOLS/Platforms" && -d "$TOOLS/SDKs/MacOSX26.sdk" ]]; then
  export SDKROOT="$TOOLS/SDKs/MacOSX26.sdk"
fi

swift build -c release
BIN="$(swift build -c release --show-bin-path)/Recast"
APP="Recast.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/Recast"
cp Support/Info.plist "$APP/Contents/Info.plist"

# The layered glass icon needs Xcode to compile. The flat one stands in without it.
cp Support/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"
if ! xcrun actool "$PWD/Support/AppIcon.icon" --compile "$PWD/$APP/Contents/Resources" \
    --app-icon AppIcon --platform macosx --minimum-deployment-target 26.0 \
    --output-partial-info-plist "$(mktemp)" >/dev/null 2>&1; then
  echo "Note: Xcode's icon compiler isn't available, so the app gets a flat icon."
fi

codesign --force --sign - "$APP"
echo "Built $(pwd)/$APP"
if [[ ! -x /opt/local/bin/ffmpeg && ! -x /opt/homebrew/opt/ffmpeg-full/bin/ffmpeg ]] && ! command -v ffmpeg >/dev/null 2>&1; then
  echo "Note: ffmpeg not found. Recast needs it: sudo port install ffmpeg, or brew install ffmpeg-full"
fi
if [[ ! -x /opt/local/lib/ImageMagick7/bin/magick ]] && ! command -v magick >/dev/null 2>&1 && ! command -v convert >/dev/null 2>&1; then
  echo "Note: ImageMagick not found. Images need it: sudo port install ImageMagick7, or brew install imagemagick"
fi
[[ "${1:-}" == "--open" ]] && open "$APP" || true
