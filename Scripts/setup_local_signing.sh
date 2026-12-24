#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
IDENTITY_FILE="$ROOT/.codesign-identity"
DEFAULT_NAME="RightClickPro Local Dev"

if security find-identity -v -p codesigning 2>/dev/null | grep -Fq "\"$DEFAULT_NAME\""; then
  printf '%s\n' "$DEFAULT_NAME" > "$IDENTITY_FILE"
  echo "✅ 已检测到本地代码签名证书「${DEFAULT_NAME}」，并写入：$IDENTITY_FILE"
  echo "   后续运行 bash Scripts/build.sh 将自动使用该证书签名，重编译不再丢失屏幕录制权限。"
  exit 0
fi

cat <<EOF
未检测到本地代码签名证书「${DEFAULT_NAME}」。

按以下步骤在「钥匙串访问」创建一次即可（完全本地、免费）：
1. 打开「钥匙串访问 (Keychain Access)」。
2. 顶部菜单选择：钥匙串访问 → 证书助理 → 创建证书…
3. 填写：
   - 名称：$DEFAULT_NAME
   - 身份类型：自签名根证书
   - 证书类型：代码签名 (Code Signing)
4. 创建后，双击该证书 → 展开「信任」→ 将「代码签名」改为「始终信任」。
5. 重新运行本脚本：
   bash Scripts/setup_local_signing.sh

如果你已有其他可用证书（例如 Apple Development），也可直接指定：
   CODESIGN_IDENTITY="<证书名称或 SHA-1>" bash Scripts/build.sh
或将该证书名称写入：$IDENTITY_FILE
EOF
