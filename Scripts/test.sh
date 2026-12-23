#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
SDK="$(xcrun --show-sdk-path)"
TARGET="arm64-apple-macosx14.0"

mkdir -p "$ROOT/build"

SOURCES=(
  "$ROOT/Sources/Shared/AppConfig.swift"
  "$ROOT/Sources/Shared/IPCCommand.swift"
  "$ROOT/Sources/App/HotkeyManager.swift"
  "$ROOT/Sources/App/UI/ToastHUD.swift"
  "$ROOT/Sources/App/Screenshot/ScreenCaptureEngine.swift"
  "$ROOT/Sources/App/Screenshot/AnnotationModels.swift"
  "$ROOT/Sources/App/Screenshot/OCRService.swift"
  "$ROOT/Sources/App/Screenshot/ScreenshotToolbarView.swift"
  "$ROOT/Sources/App/Screenshot/ScreenshotHistoryStore.swift"
  "$ROOT/Sources/App/Screenshot/ScreenshotDeliveryService.swift"
  "$ROOT/Sources/App/Screenshot/PinWindowController.swift"
  "$ROOT/Sources/App/Screenshot/ImageAnnotatorWindowController.swift"
  "$ROOT/Sources/App/Screenshot/ScreenshotOverlayController.swift"
  "$ROOT/Sources/App/Screenshot/ImageStitcher.swift"
  "$ROOT/Sources/App/Screenshot/ScreenRecorderController.swift"
  "$ROOT/Sources/App/FinderActions/ImageConverterService.swift"
  "$ROOT/Tests/CoreTests.swift"
)

EXISTING=()
for f in "${SOURCES[@]}"; do
  if [ -f "$f" ]; then
    EXISTING+=("$f")
  fi
done

echo "==> 编译 CoreTests"
xcrun swiftc -O -swift-version 5 -parse-as-library -target "$TARGET" -sdk "$SDK" \
  "${EXISTING[@]}" \
  -framework AppKit \
  -framework SwiftUI \
  -framework ScreenCaptureKit \
  -framework AVFoundation \
  -framework CoreMedia \
  -framework CoreVideo \
  -framework Vision \
  -framework CoreImage \
  -framework CoreGraphics \
  -framework ImageIO \
  -framework Carbon \
  -o "$ROOT/build/CoreTests"

echo "==> 运行 CoreTests"
"$ROOT/build/CoreTests"
