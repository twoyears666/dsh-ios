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
# 背景：移植过程中两次把 dpkg 弄成「半配置」，Sileo 直接打不开。
# 详见 docs/DPKG-INCIDENTS.md。
#

PKG=com.twoyears.dsh
STATUS=/var/lib/dpkg/status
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

say "=================================================="
say " dpkg 健康检查   $(date '+%Y-%m-%d %H:%M:%S')"
say "=================================================="
say ""

# ---------------------------------------------------------------- 1. dpkg 本身
say "--- 1. dpkg 是否可用 ---"
if command -v dpkg >/dev/null 2>&1; then
    say "  ✓ 路径: $(command -v dpkg)"
    VER=$(dpkg --version 2>&1 | head -1)
    say "  ✓ 版本: $VER"
else
    say "  ✗ 找不到 dpkg —— 包管理器已经损坏，需要用 Filza 手动修"
fi
say ""

# ---------------------------------------------------------------- 2. 半配置包
say "--- 2. 非正常状态的包 ---"
BAD=0
if command -v dpkg >/dev/null 2>&1; then
    AUDIT=$(dpkg --audit 2>&1)
    if [ -n "$AUDIT" ]; then
        say "  ⚠ dpkg --audit 报告："
        printf '%s\n' "$AUDIT" | while read -r line; do
            say "      $line"
        done
        BAD=1
    else
        say "  ✓ dpkg --audit 没有报告问题"
    fi
fi

# 直接从 status 文件里找所有 Status 不是 install ok installed 的包
if [ -f "$STATUS" ]; then
    say ""
    say "  扫描 $STATUS ..."
    OTHERS=$(awk '
        /^Package: / { pkg = substr($0, 10) }
        /^Status: /  {
            st = substr($0, 9)
            if (st != "install ok installed" && st !~ /^deinstall ok config-files/) {
                printf "      %-40s %s\n", pkg, st
            }
        }' "$STATUS" 2>/dev/null)

    if [ -n "$OTHERS" ]; then
        say "  ⚠ 以下包状态不正常（应该是 install ok installed）："
        printf '%s\n' "$OTHERS"
        BAD=1
    else
        say "  ✓ 所有包状态都是 install ok installed"
    fi
else
    say "  ✗ 找不到 $STATUS —— dpkg 数据库可能被删了"
    BAD=1
fi
say ""

# ---------------------------------------------------------------- 3. 本包状态
say "--- 3. $PKG 的状态 ---"
if [ -f "$STATUS" ]; then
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
                say "  ⚠⚠ 本包处于 **半配置** 状态 —— 这就是 Sileo 打不开的原因"
                say "      修复：sh fix-dpkg.sh"
                BAD=1
                ;;
            *"install ok installed"*)
                say ""
                say "  ✓ 本包状态正常"
                ;;
        esac
    else
        say "  （status 里没有本包的记录，说明还没装或已被移除）"
    fi
fi
say ""

# ---------------------------------------------------------------- 4. 锁文件
say "--- 4. dpkg 锁文件 ---"
LOCKED=0
for l in /var/lib/dpkg/lock /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock-frontend; do
    [ -f "$l" ] || continue
    if command -v fuser >/dev/null 2>&1; then
        if fuser "$l" >/dev/null 2>&1; then
            say "  ⚠ $l 被占用"
            LOCKED=1
        fi
    fi
done
[ "$LOCKED" = "0" ] && say "  ✓ 没有进程占用 dpkg 锁"
say ""

# ---------------------------------------------------------------- 5. 磁盘
say "--- 5. 磁盘空间 ---"
DF=$(df -h /var 2>/dev/null | tail -1)
say "  $DF"
AVAIL=$(df -k /var 2>/dev/null | tail -1 | awk '{print $4}')
if [ -n "$AVAIL" ] && [ "$AVAIL" -lt 204800 ] 2>/dev/null; then
    say "  ⚠ /var 剩余不足 200MB，安装可能失败"
fi
say ""

# ---------------------------------------------------------------- 6. 本包文件
say "--- 6. $PKG 的安装文件 ---"
APP=/var/jb/Applications/DSH.app
for f in "$APP/DSH" "$APP/Info.plist" "$APP/runtime/node" \
         /var/jb/usr/bin/dsh /var/jb/usr/lib/dsh/VERSION; do
    if [ -e "$f" ]; then
        say "  ✓ $f"
    else
        say "  ✗ 缺失 $f"
    fi
done
say ""

# ---------------------------------------------------------------- 7. Gecko 内嵌
say "--- 7. Gecko 内嵌（新版本才有）---"
if [ -d "$APP/Frameworks/GeckoView.framework" ]; then
    for g in Frameworks/GeckoView.framework/GeckoView \
             Frameworks/GeckoShell.framework/GeckoShell \
             Frameworks/XUL \
             "PlugIns/Reynard Helper.appex/Reynard Helper" \
             jb_ptrace_jit; do
        [ -e "$APP/$g" ] && say "  ✓ $g" || say "  ⚠ 缺 $g"
    done
    N=$(find "$APP/Frameworks" -name '*.dylib' 2>/dev/null | wc -l | tr -d ' ')
    say "  dylib 数量: $N"
else
    say "  （没有内嵌 Gecko，渲染走 Safari 兜底）"
fi
say ""

# ---------------------------------------------------------------- 总结
say "=================================================="
if [ "$BAD" = "0" ]; then
    say " 结论：dpkg 状态正常 ✓"
else
    say " 结论：发现问题 ⚠"
    say ""
    say " 如果本包是半配置，运行："
    say "     sh fix-dpkg.sh"
    say ""
    say " 如果 Sileo 打不开但不是本包的问题："
    say "     dpkg --configure -a"
fi
say "=================================================="
say ""
say "完整日志：$LOG"
say ""

exit 0
