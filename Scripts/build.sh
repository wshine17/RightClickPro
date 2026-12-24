#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
SDK="$(xcrun --show-sdk-path)"
TARGET="arm64-apple-macosx14.0"

BUILD_DIR="$ROOT/build"
STAGING_DIR="$BUILD_DIR/staging"
STAGE_APP="$STAGING_DIR/RightClickPro.app"
STAGE_APPEX="$STAGE_APP/Contents/PlugIns/RightClickProFinderSync.appex"
FINAL_APP="$ROOT/RightClickPro.app"
PREV_APP="$BUILD_DIR/prev_app.app"
TEMPLATES_DIR="$ROOT/Resources/Templates"
ICONSET_DIR="$BUILD_DIR/AppIcon.iconset"
ICNS_PATH="$ROOT/Resources/AppIcon.icns"

# An install build must not overwrite the project's tracked resources.
if [[ "${1:-}" == "--for-install" ]]; then
  TEMPLATES_DIR="$STAGING_DIR/Templates"
  ICNS_PATH="$STAGING_DIR/AppIcon.icns"
fi

# Ensure failure never deletes or corrupts the existing RightClickPro.app
cleanup_on_fail() {
  local code=$?
  if [ $code -ne 0 ]; then
    echo "❌ 构建失败（退出码 ${code}），已保留现有应用：$FINAL_APP" >&2
    rm -rf "$STAGING_DIR"
  fi
}
trap cleanup_on_fail EXIT

echo "==> 准备临时构建目录（不触碰现有应用）"
rm -rf "$STAGING_DIR" "$ICONSET_DIR"
mkdir -p "$BUILD_DIR" \
         "$STAGE_APP/Contents/MacOS" \
         "$STAGE_APP/Contents/Resources/Templates" \
         "$STAGE_APPEX/Contents/MacOS" \
         "$STAGE_APPEX/Contents/Resources"

echo "==> 生成干净的空白文档模板"
python3 "$ROOT/Scripts/generate_templates.py" "$TEMPLATES_DIR"

echo "==> 生成应用图标 AppIcon.icns"
xcrun swift -sdk "$SDK" "$ROOT/Scripts/generate_icon.swift" "$ICONSET_DIR"
iconutil -c icns "$ICONSET_DIR" -o "$ICNS_PATH"

echo "==> 编译主程序 RightClickPro"
APP_SOURCES=(
  "$ROOT/Sources/Shared/AppConfig.swift"
  "$ROOT/Sources/Shared/IPCCommand.swift"
  "$ROOT/Sources/App/HotkeyManager.swift"
  "$ROOT/Sources/App/UI/ToastHUD.swift"
  "$ROOT/Sources/App/Screenshot/ScreenCaptureEngine.swift"
  "$ROOT/Sources/App/Screenshot/AnnotationModels.swift"
  "$ROOT/Sources/App/Screenshot/ScreenshotToolbarView.swift"
  "$ROOT/Sources/App/Screenshot/ScreenshotHistoryStore.swift"
  "$ROOT/Sources/App/Screenshot/ScreenshotDeliveryService.swift"
  "$ROOT/Sources/App/Screenshot/OCRService.swift"
  "$ROOT/Sources/App/Screenshot/AutoRedactionService.swift"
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
  "$ROOT/Sources/App/AppDelegate.swift"
  "$ROOT/Sources/App/main.swift"
)

# Filter out optional files only if missing during early stages (should not happen post-Stage 1)
EXISTING_APP_SOURCES=()
for f in "${APP_SOURCES[@]}"; do
  if [ -f "$f" ]; then
    EXISTING_APP_SOURCES+=("$f")
  fi
done

xcrun swiftc \
  -O \
  -swift-version 5 \
  -target "$TARGET" \
  -sdk "$SDK" \
  "${EXISTING_APP_SOURCES[@]}" \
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
  -o "$STAGE_APP/Contents/MacOS/RightClickPro"

echo "==> 编译 FinderSync 扩展 RightClickProFinderSync.appex"
xcrun clang \
  -target "$TARGET" \
  -isysroot "$SDK" \
  -fapplication-extension \
  -c "$ROOT/Sources/FinderSyncExtension/main.c" \
  -o "$STAGING_DIR/ext_main.o"

xcrun swiftc \
  -O \
  -swift-version 5 \
  -parse-as-library \
  -application-extension \
  -target "$TARGET" \
  -sdk "$SDK" \
  "$ROOT/Sources/Shared/AppConfig.swift" \
  "$ROOT/Sources/Shared/IPCCommand.swift" \
  "$ROOT/Sources/FinderSyncExtension/FinderSyncPrincipal.swift" \
  "$STAGING_DIR/ext_main.o" \
  -framework AppKit \
  -framework FinderSync \
  -Xlinker -e -Xlinker _main \
  -o "$STAGE_APPEX/Contents/MacOS/RightClickProFinderSync"

echo "==> 复制 Info.plist 与资源文件"
cp "$ROOT/Resources/App-Info.plist" "$STAGE_APP/Contents/Info.plist"
cp "$ICNS_PATH" "$STAGE_APP/Contents/Resources/AppIcon.icns"
cp "$TEMPLATES_DIR/"* "$STAGE_APP/Contents/Resources/Templates/"
cp "$ROOT/Resources/Extension-Info.plist" "$STAGE_APPEX/Contents/Info.plist"

echo -n "APPL????" > "$STAGE_APP/Contents/PkgInfo"
echo -n "XPC!????" > "$STAGE_APPEX/Contents/PkgInfo"

SIGN_IDENTITY=""
if [ -n "${CODESIGN_IDENTITY:-}" ]; then
  SIGN_IDENTITY="$CODESIGN_IDENTITY"
elif [ -f "$ROOT/.codesign-identity" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    trimmed="$(echo "$line" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    if [ -n "$trimmed" ] && [[ "$trimmed" != \#* ]]; then
      SIGN_IDENTITY="$trimmed"
      break
    fi
  done < "$ROOT/.codesign-identity"
fi

if [ -z "$SIGN_IDENTITY" ]; then
  if security find-identity -v -p codesigning 2>/dev/null | grep -Fq '"RightClickPro Local Dev"'; then
    SIGN_IDENTITY="RightClickPro Local Dev"
  else
    SIGN_IDENTITY="-"
  fi
fi

if [ "$SIGN_IDENTITY" = "-" ]; then
  echo "==> 执行 Ad-hoc 代码签名（先 .appex，再 .app）"
  echo "    提示：每次重编译会变更 cdhash 并可能使屏幕录制权限失效；可运行 Scripts/setup_local_signing.sh 或设置 CODESIGN_IDENTITY 使用本地证书固定签名。"
  codesign --force --sign - \
    --entitlements "$ROOT/Resources/Extension.entitlements" \
    "$STAGE_APPEX"

  codesign --force --sign - \
    --entitlements "$ROOT/Resources/App.entitlements" \
    "$STAGE_APP"
else
  echo "==> 使用代码签名证书「${SIGN_IDENTITY}」签名（先 .appex，再 .app）"
  codesign --force --sign "$SIGN_IDENTITY" --timestamp=none \
    --entitlements "$ROOT/Resources/Extension.entitlements" \
    "$STAGE_APPEX"

  codesign --force --sign "$SIGN_IDENTITY" --timestamp=none \
    --entitlements "$ROOT/Resources/App.entitlements" \
    "$STAGE_APP"
fi

echo "==> 校验临时产物代码签名"
codesign --verify --deep --strict --verbose=2 "$STAGE_APP"

# Optional intentional fail hook for verifying rollback safety (never set in normal builds)
if [ "${RCP_SIMULATE_POST_SIGN_FAILURE:-0}" = "1" ]; then
  echo "Simulating build failure after staging sign..." >&2
  exit 42
fi

echo "==> 原子替换 RightClickPro.app（保留旧版至 build/prev_app.app）"
if [ -d "$FINAL_APP" ]; then
  rm -rf "$PREV_APP"
  mv "$FINAL_APP" "$PREV_APP"
fi
mv "$STAGE_APP" "$FINAL_APP"
rm -rf "$STAGING_DIR"

echo ""
echo "✅ 构建并替换完成：$FINAL_APP"
