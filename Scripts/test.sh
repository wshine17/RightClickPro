#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
SDK="$(xcrun --show-sdk-path)"
TARGET="arm64-apple-macosx14.0"

echo "==> 安装与回退测试（仅临时目录）"
python3 -B "$ROOT/Tests/InstallerTests.py"

mkdir -p "$ROOT/build"

SOURCES=(
  "$ROOT/Sources/Shared/AppConfig.swift"
  "$ROOT/Sources/Shared/IPCCommand.swift"
  "$ROOT/Sources/App/HotkeyManager.swift"
  "$ROOT/Sources/App/UI/ToastHUD.swift"
  "$ROOT/Sources/App/Screenshot/ScreenCaptureEngine.swift"
  "$ROOT/Sources/App/Screenshot/AnnotationModels.swift"
  "$ROOT/Sources/App/Screenshot/OCRService.swift"
  "$ROOT/Sources/App/Screenshot/AutoRedactionService.swift"
  "$ROOT/Sources/App/Screenshot/ScreenshotToolbarView.swift"
  "$ROOT/Sources/App/Screenshot/ScreenshotHistoryStore.swift"
  "$ROOT/Sources/App/Screenshot/ScreenshotDeliveryService.swift"
  "$ROOT/Sources/App/Screenshot/PinWindowController.swift"
  "$ROOT/Sources/App/Screenshot/QuickAccessOverlayController.swift"
  "$ROOT/Sources/App/Screenshot/ImageAnnotatorWindowController.swift"
  "$ROOT/Sources/App/Screenshot/ScreenshotOverlayController.swift"
  "$ROOT/Sources/App/Screenshot/ImageStitcher.swift"
  "$ROOT/Sources/App/Screenshot/ScrollingCaptureController.swift"
  "$ROOT/Sources/App/Screenshot/ScreenRecorderController.swift"
  "$ROOT/Sources/App/FinderActions/ImageConverterService.swift"
  "$ROOT/Sources/App/FinderActions/FileInfoInspectorWindowController.swift"
  "$ROOT/Sources/App/FinderActions/BatchRenameWindowController.swift"
  "$ROOT/Sources/App/FinderActions/FinderActionExecutor.swift"
  "$ROOT/Sources/App/FinderActions/QuickMenuPanelController.swift"
  "$ROOT/Sources/App/UI/MenuBarController.swift"
  "$ROOT/Sources/App/UI/PreferencesView.swift"
  "$ROOT/Tests/StitchRegression.swift"
  "$ROOT/Tests/OverlayRegression.swift"
  "$ROOT/Tests/StabilityRegression.swift"
  "$ROOT/Tests/Release143Tests.swift"
  "$ROOT/Tests/CoreTests.swift"
)

echo "==> 编译 CoreTests（链接全部生产模块）"
xcrun swiftc -O -swift-version 5 -parse-as-library -target "$TARGET" -sdk "$SDK" \
  "${SOURCES[@]}" \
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
  -framework PDFKit \
  -framework Carbon \
  -framework ServiceManagement \
  -o "$ROOT/build/CoreTests"

echo "==> 运行 CoreTests"
"$ROOT/build/CoreTests"
