#!/bin/bash
# ============================================================================
# build-app.sh —— 编译 dsh iOS 原生 App（需要 iOS SDK / Xcode）
#
# 产物：DSH.app（越狱可直接用的未签名 App，postinst 里 ldid 伪签）
#
# 用法：
#   bash build-app.sh [输出目录]
#
# 环境变量：
#   SDK           iOS SDK 名（默认 iphoneos）
#   MIN_IOS       最低 iOS 版本（默认 14.0）
#   ARCHS         架构（默认 arm64）
# ============================================================================
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/app-src"
OUT="${1:-$HERE/build/app}"

SDK="${SDK:-iphoneos}"
MIN_IOS="${MIN_IOS:-14.0}"
ARCHS="${ARCHS:-arm64}"

log()  { printf '\033[1;34m[app]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[app]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[app]\033[0m %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------- 预检
log "检查 iOS SDK"
SDK_PATH=$(xcrun --sdk "$SDK" --show-sdk-path 2>/dev/null) \
    || die "找不到 iOS SDK。需要 Xcode，或运行：xcode-select --install 后安装 Xcode。

在 GitHub Actions 上：runs-on: macos-15 自带 Xcode，无需额外安装。"

log "  SDK: $SDK_PATH"
log "  SDK 版本: $(xcrun --sdk "$SDK" --show-sdk-version 2>/dev/null || echo '?')"

command -v clang >/dev/null || die "找不到 clang"

# ---------------------------------------------------------------- 目录
APP="$OUT/DSH.app"
rm -rf "$APP"
mkdir -p "$APP"

# ---------------------------------------------------------------- 编译
log "编译 Objective-C 源码"
CFLAGS=(
    -isysroot "$SDK_PATH"
    -target "arm64-apple-ios${MIN_IOS}"
    -miphoneos-version-min="$MIN_IOS"
    -fobjc-arc
    -O2
    -Wall
    -Wno-unused-parameter
    -I"$SRC"
)
LDFLAGS=(
    -isysroot "$SDK_PATH"
    -target "arm64-apple-ios${MIN_IOS}"
    -miphoneos-version-min="$MIN_IOS"
    -framework UIKit
    -framework Foundation
    -framework WebKit
    # SFSafariViewController 在 SafariServices framework 里
    -framework SafariServices
    -framework CoreGraphics
    -framework UniformTypeIdentifiers
    # 语音输入（SFSpeechRecognizer）：录音走 AVAudioEngine，识别走 Speech
    -framework AVFoundation
    -framework Speech
)

# 最小外壳：只编「起内核 + 显示网页」必需的几个文件。
#
# 刻意不再编进来的（用户要求「啥额外功能都不要」）：
#   DSHRootVC / DSHMenu / DSHBridge / DSHBrowserBridge /
#   DSHBrowserControl / DSHVoice
# 它们仍在仓库里，但不再参与构建。
SOURCES=(
    "$SRC/main.m"
    "$SRC/DSHApp.m"
    "$SRC/DSHShell.m"
    "$SRC/DSHProc.m"
    "$SRC/DSHJIT.m"
    "$SRC/DSHGecko.m"
)

for f in "${SOURCES[@]}"; do
    [ -f "$f" ] || die "源文件缺失: $f"
done

log "  源文件: ${#SOURCES[@]} 个"
clang "${CFLAGS[@]}" "${LDFLAGS[@]}" -o "$APP/DSH" "${SOURCES[@]}" \
    || die "编译失败"

log "  ✅ 已生成 $APP/DSH"
file "$APP/DSH"

# ---------------------------------------------------------------- Info.plist
log "写入 Info.plist"
cp "$SRC/Info.plist" "$APP/Info.plist"

# 版本号从环境变量注入，让「关于」页显示真实构建版本，
# 而不是写死的 0.2.2。CFBundleVersion 必须是纯数字点分（App Store 规则），
# 所以 build number 单独用 DSH_BUILD 传。
if [ -n "${DSH_PKGVER:-}" ]; then
    # 形如 0.2.2-rc.5+ios1.g1a2b3c4.57 -> 短版本取 + 之前的部分
    SHORT="${DSH_PKGVER%%+*}"
    plutil -replace CFBundleShortVersionString -string "$SHORT" "$APP/Info.plist"
    log "  版本: $SHORT (包版本 $DSH_PKGVER)"
fi
if [ -n "${DSH_BUILD:-}" ]; then
    plutil -replace CFBundleVersion -string "$DSH_BUILD" "$APP/Info.plist"
fi
plutil -lint "$APP/Info.plist" >/dev/null || die "Info.plist 格式错误"

# ---------------------------------------------------------------- 图标
# 用 DSH 官方图标（从 mac 版 icon.icns 提取后按 iOS 规格缩放）
ICONS="$SRC/icons"
if [ -d "$ICONS" ]; then
    log "安装图标"
    n=0
    for f in "$ICONS"/*.png; do
        [ -f "$f" ] || continue
        cp "$f" "$APP/$(basename "$f")"
        n=$((n+1))
    done
    log "  已复制 $n 个图标"
    ls -1 "$APP"/*.png 2>/dev/null | while read -r f; do
        log "    $(basename "$f")"
    done
else
    warn "无图标源（$ICONS），App 会显示默认图标"
fi

# ---------------------------------------------------------------- Gecko 嵌入
#
# 把 gecko-shell 产出的 Gecko 渲染层（framework + 引擎扩展）嵌进 App，
# 让 dsh 自己就能渲染 Web UI —— 不需要另装一个 TrollStore App 再用
# URL scheme 通信。这是「一个越狱 App 里看 UI」的目标形态。
#
# 嵌入包由 gecko-shell 的 CI 发布在它的 release（tag: embed-kit），
# 由上层 CI 下载后通过 GSH_EMBED_DIR 传进来。
GSRC="$SRC/../gecko-src"
EMBED="${GSH_EMBED_DIR:-}"
GECKO_EMBEDDED=false

if [ -n "$EMBED" ] && [ -d "$EMBED/Frameworks/GeckoView.framework" ]; then
    log "嵌入 Gecko 渲染层"
    mkdir -p "$APP/Frameworks" "$APP/PlugIns"

    # 整个 Frameworks/ 都要拷：
    #   GeckoView.framework  —— API 层（含 Modules/GeckoView.swiftmodule，
    #                           我们的 GeckoShell.framework 要 import 它）
    #   XUL                  —— 引擎主体（224MB）
    #   lib*.dylib           —— NSS / 图形 / 媒体等依赖
    # 少任何一个，Gecko 都起不来。
    if cp -R "$EMBED/Frameworks/." "$APP/Frameworks/"; then
        log "  ✓ Frameworks/（GeckoView.framework + XUL + dylib）"
        log "    共 $(ls -1 "$APP/Frameworks" | wc -l | tr -d ' ') 项"
    else
        warn "  Frameworks 复制失败"
    fi

    if [ -d "$EMBED/PlugIns/Reynard Helper.appex" ]; then
        cp -R "$EMBED/PlugIns/." "$APP/PlugIns/" \
            && log "  ✓ Reynard Helper.appex（Gecko 引擎进程）"

        # appex 的 CFBundleIdentifier 必须**以宿主 App 的 bundle id 为前缀**，
        # 否则 iOS 拒绝注册/启动扩展 —— 表现就是 Gecko 渲染进程起不来、白屏。
        #
        # 上游 Reynard 的 appex 叫 com.minh-ton.Reynard.Helper，
        # 我们的 App 是 com.twoyears.dsh，前缀对不上。
        # Gecko 是按路径找 appex（PlugIns/Reynard Helper.appex）并把 appex
        # 自己的 CFBundleIdentifier 传给 NSExtension 的，所以改名安全。
        APPEX_PLIST="$APP/PlugIns/Reynard Helper.appex/Info.plist"
        HOST_ID=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" \
                  "$SRC/Info.plist" 2>/dev/null)
        if [ -n "$HOST_ID" ] && [ -f "$APPEX_PLIST" ]; then
            OLD_ID=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" \
                     "$APPEX_PLIST" 2>/dev/null)
            if [ "$OLD_ID" != "$HOST_ID.Helper" ]; then
                /usr/libexec/PlistBuddy \
                    -c "Set :CFBundleIdentifier $HOST_ID.Helper" \
                    "$APPEX_PLIST" 2>/dev/null \
                    && log "  ✓ appex bundle id: $OLD_ID → $HOST_ID.Helper" \
                    || warn "  appex bundle id 改写失败"
            fi
        fi
    else
        warn "  嵌入包里没有 Reynard Helper.appex，引擎进程会缺失"
    fi

    # 记录用的是哪个 embed-kit —— 写进 App bundle，
    # 这样它会随 artifact 一起走到打包 job（build/embed 不会）。
    if [ -f "$EMBED/GIT_SHA" ]; then
        cp "$EMBED/GIT_SHA" "$APP/gecko-kit.sha" 2>/dev/null \
            && log "  ✓ Gecko kit SHA: $(cat "$APP/gecko-kit.sha")"
    fi

    # GeckoShell.framework（我们的 Swift 封装层）由 gecko-shell 的 CI 编译，
    # 已经包含在 embed-kit 的 Frameworks/ 里，这里随整个目录一起拷过来。
    #
    # 为什么不在本地编：.swiftmodule 不跨 Swift 编译器版本兼容。
    # GeckoView.framework 是 Xcode 26.6 编的，而 dsh-ios 的 CI 是 Xcode 16.4，
    # 本地 `import GeckoView` 必然失败。必须在同一工具链里编好。
    if [ -d "$APP/Frameworks/GeckoShell.framework" ]; then
        log "  ✓ GeckoShell.framework（来自 embed-kit）"
    else
        warn "  embed-kit 里没有 GeckoShell.framework，将走 Safari 兜底"
    fi

    # ptrace JIT helper：以 root 附着到 Gecko 引擎进程，给它开 JIT
    if [ -f "$GSRC/ptrace_jit.c" ]; then
        clang -arch arm64 -isysroot "$SDK_PATH" \
              -miphoneos-version-min="$MIN_IOS" -O2 \
              "$GSRC/ptrace_jit.c" -o "$APP/jb_ptrace_jit" \
            && chmod 755 "$APP/jb_ptrace_jit" \
            && log "  ✓ jb_ptrace_jit（JIT helper）" \
            || warn "  jb_ptrace_jit 编译失败，Gecko 会退回解释器模式"
    fi

    GECKO_EMBEDDED=true
else
    log "  （没有 Gecko 嵌入包，跳过 —— 渲染走 Safari 兜底）"
fi

# ---------------------------------------------------------------- 伪签
log "伪签（ldid）"
if command -v ldid >/dev/null 2>&1; then
    ldid -S"$SRC/entitlements.plist" "$APP/DSH" \
        && log "  ✅ ldid 伪签完成（主程序）" \
        || log "  ⚠ ldid 失败（postinst 会在设备上补签）"

    if [ "$GECKO_EMBEDDED" = true ]; then
        # 嵌入的**每一个** Mach-O 都要单独签，否则 dlopen / 扩展启动会被拒。
        # Gecko 的 Frameworks 里有 XUL + 十几个 dylib，全都要签。
        # 注意：必须用 -print0 + read -d ''，不能用 `for x in $(find ...)`。
        # appex 的可执行文件叫 "Reynard Helper"（**带空格**），
        # 命令替换会被 shell 按空格拆成两个词，ldid 拿到不存在的路径，
        # 失败又被 2>/dev/null 吞掉 —— 结果就是 appex 完全没签名，
        # iOS 拒绝启动扩展，Gecko 渲染进程起不来，界面白屏。
        signed=0
        failed=0
        BINLIST="$SRC/.gecko-bins.$$"
        find "$APP/Frameworks" "$APP/PlugIns" -type f \
             \( -name "*.dylib" -o -name "XUL" -o -name "GeckoShell" \
                -o -name "GeckoView" -o -name "Reynard Helper" \) \
             -print0 >"$BINLIST" 2>/dev/null
        while IFS= read -r -d '' bin; do
            case "$bin" in
                *"Reynard Helper"*) ent="$GSRC/appex.entitlements" ;;
                *)                  ent="$SRC/entitlements.plist" ;;
            esac
            if ldid -S"$ent" "$bin" 2>/dev/null; then
                signed=$((signed+1))
            else
                failed=$((failed+1))
                warn "  ldid 失败: $bin"
            fi
        done < "$BINLIST"
        rm -f "$BINLIST" 2>/dev/null || true
        log "  ✅ 已伪签 $signed 个 Gecko 组件"
        [ "$failed" != "0" ] && warn "  ⚠ $failed 个签名失败"

        if [ -f "$APP/jb_ptrace_jit" ]; then
            ldid -S"$GSRC/jit_helper.entitlements" "$APP/jb_ptrace_jit" \
                && log "  ✅ jb_ptrace_jit（JIT helper）" \
                || warn "  ldid 失败: jb_ptrace_jit"
        fi
    fi
else
    log "  ⚠ 无 ldid（macOS 上可 brew install ldid；设备上由 postinst 补签）"
fi

# ---------------------------------------------------------------- 校验
log "校验产物"
[ -f "$APP/DSH" ] || die "可执行文件缺失"
[ -f "$APP/Info.plist" ] || die "Info.plist 缺失"

# 语音输入的两条用途说明缺一不可：iOS 在申请权限时会直接 crash，
# 而且崩在设备上很难看出原因，这里提前拦住。
for k in NSMicrophoneUsageDescription NSSpeechRecognitionUsageDescription; do
    v=$(/usr/libexec/PlistBuddy -c "Print :$k" "$APP/Info.plist" 2>/dev/null || true)
    [ -n "$v" ] || die "Info.plist 缺 $k（语音输入会崩溃）"
done
log "  语音权限说明: OK"

# 确认是 iOS 平台 Mach-O
python3 - "$APP/DSH" <<'PY' || die "产物不是 iOS arm64"
import struct, sys
b = open(sys.argv[1], 'rb').read(8192)
if struct.unpack('<I', b[:4])[0] != 0xfeedfacf:
    sys.exit(1)
if struct.unpack('<i', b[4:8])[0] != 0x0100000c:
    sys.exit(1)
ncmds = struct.unpack('<I', b[16:20])[0]
off, plat = 32, None
for _ in range(ncmds):
    cmd, cmdsize = struct.unpack('<II', b[off:off+8])
    if cmd == 0x32:
        plat = struct.unpack('<I', b[off+8:off+12])[0]
    off += cmdsize
    if off > len(b): break
print(f"  Mach-O arm64, platform={plat} ({'iOS' if plat==2 else 'macOS' if plat==1 else '?'})")
sys.exit(0 if plat == 2 else 1)
PY

SIZE=$(du -sh "$APP" | awk '{print $1}')
log "完成: $APP  ($SIZE)"
