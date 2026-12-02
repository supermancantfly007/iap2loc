#!/bin/bash
# 构建 iAP2Loc.app —— 自包含的原生外壳（内置后端二进制 + MFi 身份）
#
# 用法：
#   ./build.sh              构建到 ./build/iAP2Loc.app
#   ./build.sh --install    构建后安装到 /Applications（覆盖同名 app）
#
# 前置条件：
#   1. Xcode Command Line Tools（需要 swiftc）
#   2. 上游 iap2loc 后端二进制：优先用 vendor/ 里的缓存，
#      否则从 /Applications/iap2loc.app 提取并缓存到 vendor/；
#      vendor/ 不进 git，所以首次构建必须能拿到其中一份
#   3. MFi 身份：~/identity/{identity.pk8, certificate.p7b}（同样不进 git）

set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
APP="$ROOT/build/iAP2Loc.app"
OLD_APP="/Applications/iap2loc.app"
IDENTITY_SRC="$HOME/identity"

INSTALL=0
[ "${1:-}" = "--install" ] && INSTALL=1

echo "==> 清理旧产物"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/identity"

echo "==> 复制后端二进制"
mkdir -p "$ROOT/vendor"
BIN_SRC=""
if [ -x "$ROOT/vendor/iap2loc-backend" ]; then
  BIN_SRC="$ROOT/vendor"
  echo "    用 vendor/ 里的缓存副本（不依赖旧 app）"
elif [ -x "$OLD_APP/Contents/MacOS/iap2loc" ]; then
  BIN_SRC="$OLD_APP/Contents/MacOS"
  echo "    从 $OLD_APP 提取"
  cp "$BIN_SRC/iap2loc" "$ROOT/vendor/iap2loc-backend"
  cp "$BIN_SRC/libiap2macbt.dylib" "$ROOT/vendor/"
else
  echo "错误：找不到 iap2loc 后端二进制，且 vendor/ 里也没有缓存。" >&2
  echo "      先重新安装一次 iap2loc，再跑本脚本。" >&2
  exit 1
fi
if [ "$BIN_SRC" = "$OLD_APP/Contents/MacOS" ]; then
  cp "$BIN_SRC/iap2loc" "$APP/Contents/MacOS/iap2loc-backend"
  cp "$BIN_SRC/libiap2macbt.dylib" "$APP/Contents/MacOS/"
else
  cp "$BIN_SRC/iap2loc-backend" "$APP/Contents/MacOS/"
  cp "$BIN_SRC/libiap2macbt.dylib" "$APP/Contents/MacOS/"
fi

echo "==> 复制 MFi 身份（权限 600）"
for f in identity.pk8 certificate.p7b; do
  if [ ! -f "$IDENTITY_SRC/$f" ]; then
    echo "错误：缺少 $IDENTITY_SRC/$f" >&2
    exit 1
  fi
  cp "$IDENTITY_SRC/$f" "$APP/Contents/Resources/identity/$f"
done
chmod 600 "$APP/Contents/Resources/identity"/*

echo "==> 编译 Swift 外壳"
cp "$ROOT/Info.plist" "$APP/Contents/Info.plist"
swiftc -O -swift-version 5 \
  -o "$APP/Contents/MacOS/iAP2Loc" \
  "$ROOT/Sources/main.swift" \
  -framework AppKit -framework WebKit -framework IOBluetooth

echo "==> adhoc 签名"
codesign --force --deep --sign - "$APP" 2>&1 | sed 's/^/    /'

echo "==> 校验"
codesign --verify --deep --strict "$APP" && echo "    签名 OK"
du -sh "$APP" | sed 's/^/    体积 /'

if [ "$INSTALL" = "1" ]; then
  echo "==> 安装到 /Applications"
  TARGET="/Applications/iAP2Loc.app"

  # macOS 默认大小写不敏感：iAP2Loc.app 与 iap2loc.app 是同一个路径。
  # 若先 mv 旧 app，会把刚装好的新 app 一起拖走，所以这里只区分“同名”与“真不同名”两种情况。
  OLD_BASE=$(basename "$OLD_APP" | tr '[:upper:]' '[:lower:]')
  NEW_BASE=$(basename "$TARGET" | tr '[:upper:]' '[:lower:]')

  rm -rf "$TARGET"
  cp -R "$APP" "$TARGET"
  echo "    已安装：$TARGET"

  if [ "$OLD_BASE" = "$NEW_BASE" ]; then
    echo "    旧 app 与新 app 路径同名（大小写不敏感），已被覆盖，无需再清理"
  elif [ -d "$OLD_APP" ]; then
    echo "==> 旧版 iap2loc.app 移到废纸篓"
    mv "$OLD_APP" "$HOME/.Trash/iap2loc.app.$(date +%s)" 2>/dev/null \
      || echo "    移动失败，请手动删除 $OLD_APP"
  fi
fi

echo "完成：$APP"
