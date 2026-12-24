#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC_APP="$ROOT/RightClickPro.app"
DEST_APP="/Applications/RightClickPro.app"
APPEX="$DEST_APP/Contents/PlugIns/RightClickProFinderSync.appex"

if [ ! -d "$SRC_APP" ]; then
  echo "未找到 ${SRC_APP}，正在先执行编译..."
  bash "$ROOT/Scripts/build.sh"
fi

echo "==> 退出旧实例与旧访达扩展（如正在运行）"
pluginkit -e ignore -i com.local.RightClickPro.FinderSync || true
pkill -x RightClickProFinderSync 2>/dev/null || true
pkill -x RightClickPro 2>/dev/null || true
pluginkit -r "$SRC_APP/Contents/PlugIns/RightClickProFinderSync.appex" || true

echo "==> 安装到 $DEST_APP"
rm -rf "$DEST_APP"
cp -R "$SRC_APP" "$DEST_APP"

echo "==> 注册并启用访达扩展"
pluginkit -a "$APPEX" || true
pluginkit -e use -i com.local.RightClickPro.FinderSync || true

echo "==> 启动 RightClickPro"
open "$DEST_APP"

echo ""
echo "✅ 安装并启动完成！"
echo "首次使用请前往系统设置开启："
echo "  1. 隐私与安全性 → 屏幕录制 → 勾选 RightClickPro"
echo "  2. 通用 → 登录项与扩展 → 访达扩展 → 勾选 RightClickPro 访达扩展"
echo "  （在 iCloud Drive 等受限目录可随时按 ⌥R 呼出快捷右键面板）"
