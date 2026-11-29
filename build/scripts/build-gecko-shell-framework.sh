#!/bin/sh
#
# build-gecko-shell-framework.sh —— 把 gecko-shell 的封装层编译成 framework
#
# 输入：
#   $1  embed-kit 目录（含 Frameworks/GeckoView.framework、PlugIns/Reynard Helper.appex）
#   $2  输出目录（会生成 GeckoShell.framework）
#
# 依赖：SDK 路径由调用方通过 SDK_PATH 环境变量传入（build-app.sh 里已算好）。
#
# 为什么用 framework 而不是把 Swift 编进 dsh 主二进制：
#   dsh 主程序是 ObjC，clang 不能直接吃 .swift。单独编成 framework 后
#   ObjC 侧用 dlopen + NSClassFromString 在运行时取，链接期零依赖 ——
#   这样即使 Gecko 没装好，dsh 也能正常启动（只是降级到 Safari 兜底）。
#
set -eu

EMBED="$1"
OUT="$2"
SRC_DIR="$(CDPATH= cd -- "$(dirname -- "$0")/../gecko-src" && pwd)"

[ -d "$EMBED/Frameworks/GeckoView.framework" ] || {
    echo "❌ 缺少 $EMBED/Frameworks/GeckoView.framework" >&2
    exit 1
}
[ -f "$SRC_DIR/GSHShell.swift" ] || {
    echo "❌ 缺少 $SRC_DIR/GSHShell.swift" >&2
    exit 1
}
[ -n "${SDK_PATH:-}" ] || {
    echo "❌ 未设置 SDK_PATH" >&2
    exit 1
}

FW="$OUT/GeckoShell.framework"
rm -rf "$FW"
mkdir -p "$FW"

echo "[gecko-fw] 编译 GeckoShell.framework"
xcrun swiftc \
    -emit-library \
    -module-name GeckoShell \
    -target arm64-apple-ios16.0 \
    -miphoneos-version-min=16.0 \
    -sdk "$SDK_PATH" \
    -F "$EMBED/Frameworks" \
    -framework GeckoView \
    -Xlinker -install_name -Xlinker @rpath/GeckoShell.framework/GeckoShell \
    -Xlinker -rpath -Xlinker @executable_path/Frameworks \
    -O \
    "$SRC_DIR/GSHShell.swift" \
    -o "$FW/GeckoShell"

cp "$SRC_DIR/GeckoShell-Info.plist" "$FW/Info.plist"
chmod 755 "$FW/GeckoShell"

# 自检：确认产物是 arm64 动态库、且确实引用了 GeckoView
echo "[gecko-fw] 产物信息"
file "$FW/GeckoShell" | sed 's/^/  /'
otool -L "$FW/GeckoShell" | grep -E "GeckoView|GeckoShell" | sed 's/^/  /' || true
echo "[gecko-fw] ✓ 完成: $FW"
