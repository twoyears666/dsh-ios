#!/bin/sh
#
# check-dpkg.sh —— 检查 dpkg / Sileo 健康状态
#
# 用法（Filza 里运行，或以 root 在终端执行）：
#     sh check-dpkg.sh
#
# 输出同时写到：
#     /var/mobile/Media/deepseek-harness/logs/dpkg-check.log
#
# 这个脚本**只读**，不修改任何东西。放心跑。
#
# ⚠ 关键：rootless 越狱（Dopamine 等）的 dpkg 数据库在
#     /var/jb/var/lib/dpkg
#   而不是 /var/lib/dpkg。脚本会自动探测，不要写死。
#
# 背景：移植过程中两次把 dpkg 弄成「半配置」，Sileo 直接打不开。
# 详见 docs/DPKG-INCIDENTS.md。
#

PKG=com.twoyears.dsh
LOG_DIR=/var/mobile/Media/deepseek-harness/logs
LOG="$LOG_DIR/dpkg-check.log"

mkdir -p "$LOG_DIR" 2>/dev/null || true
: 2>/dev/null >"$LOG" || true

# 日志目录可能不存在（或没权限），探测一次，不可写就只输出到屏幕
LOG_OK=0
if : 2>/dev/null >>"$LOG"; then LOG_OK=1; fi

say() {
    printf '%s\n' "$*"
    if [ "$LOG_OK" = "1" ]; then
        printf '%s\n' "$*" 2>/dev/null >>"$LOG" || true
    fi
    return 0
}

# ---------------------------------------------------------------- 探测函数
#
# 返回 dpkg 数据库根目录。优先 rootless（/var/jb），再 rootful。
# 即使目录里缺 status，也返回它 —— 让调用方报告具体缺什么。
find_dpkg_root() {
    # rootless 的 dpkg 数据库有两种布局，都要试：
    #   /var/jb/Library/dpkg      ← Dopamine 等（dpkg 报错信息里就是这个）
    #   /var/jb/var/lib/dpkg      ← 另一种 rootless 布局
    # 再退到 rootful 的 /var/lib/dpkg
    for d in /var/jb/Library/dpkg /var/jb/var/lib/dpkg /var/lib/dpkg /Library/dpkg; do
        [ -d "$d" ] && { printf '%s\n' "$d"; return 0; }
    done
    return 1
}

# 返回 dpkg 可执行文件
find_dpkg_bin() {
    for b in /var/jb/usr/bin/dpkg /var/jb/bin/dpkg /usr/bin/dpkg /bin/dpkg; do
        [ -x "$b" ] && { printf '%s\n' "$b"; return 0; }
    done
    return 1
}

say "=================================================="
say " dpkg 健康检查   $(date '+%Y-%m-%d %H:%M:%S')"
say "=================================================="
say ""

PROBLEMS=0

# ---------------------------------------------------------------- 0. 环境探测
say "--- 0. 环境 ---"
if [ -L /var/jb ] || [ -d /var/jb ]; then
    say "  越狱类型: rootless（/var/jb 存在）"
    JTYPE=rootless
else
    say "  越狱类型: rootful（没有 /var/jb）"
    JTYPE=rootful
fi

DPKG_DIR=$(find_dpkg_root)
if [ -n "$DPKG_DIR" ]; then
    say "  dpkg 数据库: $DPKG_DIR"
else
    say "  ✗ 找不到 dpkg 数据库目录（/var/jb/var/lib/dpkg 和 /var/lib/dpkg 都没有）"
    say "     这说明越狱环境本身损坏，不是本包的问题。"
    say "     修复：在 Dopamine / 越狱工具里选「重新安装越狱环境」。"
    PROBLEMS=1
fi

DPKG_BIN=$(find_dpkg_bin)
if [ -n "$DPKG_BIN" ]; then
    say "  dpkg 可执行: $DPKG_BIN"
    say "  版本: $("$DPKG_BIN" --version 2>&1 | head -1)"
else
    say "  ✗ 找不到 dpkg 可执行文件"
    say "     （/var/jb/usr/bin/dpkg、/usr/bin/dpkg 都不可执行）"
    PROBLEMS=1
fi
say ""

# ---------------------------------------------------------------- 1. 数据库文件
say "--- 1. dpkg 数据库文件 ---"
if [ -n "$DPKG_DIR" ]; then
    for f in status status-old available diversions; do
        if [ -e "$DPKG_DIR/$f" ]; then
            SZ=$(wc -c <"$DPKG_DIR/$f" 2>/dev/null | tr -d ' ')
            say "  ✓ $f ($SZ 字节)"
        else
            case "$f" in
                status)
                    say "  ✗ status 缺失 ← **数据库被删**"
                    PROBLEMS=1
                    ;;
                status-old)
                    say "  ⚠ status-old 缺失（没有上一份良好状态可回滚）"
                    ;;
                available)
                    say "  ⚠ available 缺失（不影响已装包，只影响搜索）"
                    ;;
                *)
                    say "  · $f 不存在（正常）"
                    ;;
            esac
        fi
    done

    if [ -d "$DPKG_DIR/info" ]; then
        NINFO=$(ls -1 "$DPKG_DIR/info" 2>/dev/null | wc -l | tr -d ' ')
        say "  ✓ info/ ($NINFO 个文件)"
    else
        say "  ✗ info/ 缺失 —— 所有包的维护者脚本都没了，无法卸载/重配"
        PROBLEMS=1
    fi

    if [ -d "$DPKG_DIR/updates" ]; then
        say "  ✓ updates/ 存在"
    fi
fi
say ""

# ---------------------------------------------------------------- 2. status 内容
STATUS=""
[ -n "$DPKG_DIR" ] && [ -f "$DPKG_DIR/status" ] && STATUS="$DPKG_DIR/status"

if [ -z "$STATUS" ]; then
    say "--- 2. 包状态 ---"
    say "  （status 缺失，跳过包状态检查）"
    say ""
    if [ -z "$DPKG_DIR" ]; then
        say "  ⚠⚠ **dpkg 数据库目录整个不存在** —— 越狱环境已损坏"
        say ""
        say "     /var/jb/var/lib/dpkg 和 /var/lib/dpkg 都没有。"
        say "     这不是本包能修的范围，需要重装越狱环境："
        say "       · Dopamine：Settings → Reinstall Jailbreak Environment"
        say "       · 或重新跑越狱工具的安装流程"
        say ""
        say "     用户数据不受影响（/var/mobile/Media 下都还在）。"
        say "     重装后需要重新安装 dsh 的 deb。"
    elif [ -f "$DPKG_DIR/status-old" ]; then
        say "  ⚠⚠ **dpkg 数据库被删了** —— status 不见了"
        say ""
        say "     好消息：status-old 还在（$(wc -c <"$DPKG_DIR/status-old" 2>/dev/null | tr -d ' ') 字节），"
        say "     可以用它恢复："
        say "         sh fix-dpkg.sh"
    else
        say "  ⚠⚠ **dpkg 数据库被删了** —— 这是最严重的情况："
        say ""
        say "     status 和 status-old 都没了，无法从本机恢复。"
        say "     需要重装越狱环境："
        say "       · Dopamine：Settings → Reinstall Jailbreak Environment"
        say "       · 或重新跑越狱工具的安装流程"
        say ""
        say "     注意：重装越狱环境不会删你的用户数据"
        say "     （/var/mobile/Media 下的东西都还在）。"
    fi
    say ""
else
    say "--- 2. 包状态 ---"
    TOTAL=$(grep -c '^Package: ' "$STATUS" 2>/dev/null || echo 0)
    say "  已记录包数: $TOTAL"

    OTHERS=$(awk '
        /^Package: / { pkg = substr($0, 10) }
        /^Status: /  {
            st = substr($0, 9)
            if (st != "install ok installed" && st !~ /^deinstall ok config-files/) {
                printf "      %-42s %s\n", pkg, st
            }
        }' "$STATUS" 2>/dev/null)

    if [ -n "$OTHERS" ]; then
        say "  ⚠ 以下包状态不正常（应该是 install ok installed）："
        printf '%s\n' "$OTHERS"
        say ""
        say "  如果某个坏包修不好、又卡住 dpkg，可以把它摘掉："
        say "     sh remove-broken-pkg.sh              （先列出坏包）"
        say "     sh remove-broken-pkg.sh <包名>       （预览）"
        say "     sh remove-broken-pkg.sh <包名> --apply   （执行）"
        say "  注意：关键包（dpkg/apt/Sileo 等）会被拒绝，健康包也会被拒绝。"
        PROBLEMS=1
    else
        say "  ✓ 所有包状态都是 install ok installed"
    fi
    say ""

    # 本包
    say "--- 3. $PKG 的状态 ---"
    INFO=$(awk -v p="$PKG" '
        BEGIN { RS = "" }
        $0 ~ "Package: " p "($|[^a-zA-Z0-9])" { print; exit }' "$STATUS" 2>/dev/null)
    if [ -n "$INFO" ]; then
        printf '%s\n' "$INFO" | while read -r line; do
            case "$line" in
                Package:*|Status:*|Version:*|Architecture:*)
                    say "  $line" ;;
            esac
        done
        case "$INFO" in
            *"half-configured"*)
                say ""
                say "  ⚠⚠ 本包处于 **半配置** 状态 —— Sileo 打不开就是这个原因"
                say "      修复：sh fix-dpkg.sh"
                ;;
            *"half-installed"*)
                say ""
                say "  ⚠ 本包半安装（解包没完成）"
                say "      修复：sh fix-dpkg.sh，然后重装 deb"
                ;;
            *"install ok installed"*)
                say ""
                say "  ✓ 本包状态正常" ;;
        esac
    else
        say "  （status 里没有本包记录 —— 还没装成功，或记录已被移除）"
    fi
    say ""
fi

# ---------------------------------------------------------------- 4. dpkg --audit
say "--- 4. dpkg --audit ---"
if [ -n "$DPKG_BIN" ]; then
    AUDIT=$("$DPKG_BIN" --audit 2>&1)
    if [ -z "$AUDIT" ]; then
        say "  ✓ 没有报告问题"
    elif printf '%s\n' "$AUDIT" | grep -q "^dpkg: error:"; then
        say "  ⚠ **致命错误**（dpkg 无法正常工作）："
        printf '%s\n' "$AUDIT" | head -12 | while read -r line; do say "      $line"; done
        say ""
        say "  修复：sh fix-dpkg.sh"
        PROBLEMS=1
    else
        say "  ℹ 有提示，但**不是致命错误**（dpkg 可以正常工作）："
        printf '%s\n' "$AUDIT" | head -12 | while read -r line; do say "      $line"; done
        say ""
        say "  这些通常不影响使用。比如「missing the md5sums control file」"
        say "  指的是虚拟包（cy+cpu.arm64 / cy+kernel.darwin 等）没有文件清单，"
        say "  属正常现象 —— 它们是 cydia/firmware 提供的依赖占位包。"
    fi
else
    say "  （没有 dpkg 可执行文件，跳过）"
fi
say ""

# ---------------------------------------------------------------- 5. 锁
say "--- 5. dpkg 锁文件 ---"
LOCKED=0
if [ -n "$DPKG_DIR" ]; then
    for l in "$DPKG_DIR/lock" "$DPKG_DIR/lock-frontend"; do
        [ -f "$l" ] || continue
        if command -v fuser >/dev/null 2>&1; then
            if fuser "$l" >/dev/null 2>&1; then
                say "  ⚠ $l 被占用"
                LOCKED=1
                PROBLEMS=1
            fi
        fi
    done
fi
[ "$LOCKED" = "0" ] && say "  ✓ 没有进程占用 dpkg 锁"
say ""

# ---------------------------------------------------------------- 6. 磁盘
say "--- 6. 磁盘空间 ---"
say "  $(df -h /var 2>/dev/null | tail -1)"
AVAIL=$(df -k /var 2>/dev/null | tail -1 | awk '{print $4}')
if [ -n "$AVAIL" ] && [ "$AVAIL" -lt 204800 ] 2>/dev/null; then
    say "  ⚠ /var 剩余不足 200MB，安装可能失败"
fi
say ""

# ---------------------------------------------------------------- 7. 本包文件
say "--- 7. $PKG 的安装文件 ---"
APP=/var/jb/Applications/DSH.app
for f in "$APP/DSH" "$APP/Info.plist" "$APP/runtime/node" \
         /var/jb/usr/bin/dsh /var/jb/usr/lib/dsh/VERSION; do
    [ -e "$f" ] && say "  ✓ $f" || say "  ✗ 缺失 $f"
done
say ""

# ---------------------------------------------------------------- 8. Gecko
say "--- 8. Gecko 内嵌 ---"
if [ -d "$APP/Frameworks/GeckoView.framework" ]; then
    for g in Frameworks/GeckoView.framework/GeckoView \
             Frameworks/GeckoShell.framework/GeckoShell \
             Frameworks/XUL \
             "PlugIns/Reynard Helper.appex/Reynard Helper" \
             jb_ptrace_jit; do
        [ -e "$APP/$g" ] && say "  ✓ $g" || say "  ⚠ 缺 $g"
    done
    say "  dylib 数量: $(find "$APP/Frameworks" -name '*.dylib' 2>/dev/null | wc -l | tr -d ' ')"
else
    say "  （没有内嵌 Gecko，渲染走 Safari 兜底）"
fi
say ""

# ---------------------------------------------------------------- 总结
say "=================================================="
if [ "$PROBLEMS" = "0" ]; then
    say " 结论：dpkg 状态正常 ✓"
else
    say " 结论：发现问题 ⚠"
    say ""
    if [ -z "$STATUS" ]; then
        say " dpkg 数据库被删 —— 见上面第 2 节的恢复说明"
    else
        say " 本包半配置 → sh fix-dpkg.sh"
        say " 其它问题   → 见上面各节的提示"
    fi
fi
say "=================================================="
say ""
say "完整日志：$LOG"
say ""

exit 0
