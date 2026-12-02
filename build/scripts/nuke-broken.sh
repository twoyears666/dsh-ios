#!/bin/sh
#
# nuke-broken.sh —— 一条命令清掉所有坏包
#
# 用法（Filza 里以 root 运行）：
#     sh nuke-broken.sh
#
# 不需要任何参数、不需要确认、不会卡住。
# 它会：
#   1. 找出所有状态不正常的包
#   2. 跳过关键包（dpkg / apt / Sileo 等，删了包管理器就废了）
#   3. 备份 status
#   4. 一次性把所有坏包从数据库里摘掉
#   5. 归档它们的 info/ 文件
#   6. 报告结果
#
# 不调用 dpkg 的任何修复命令（--configure 会卡住，而且 Sileo 用不了时
# 它必然也失败）。
#
# 不删已安装的文件 —— 只摘数据库记录。文件留在磁盘上不占多少空间，
# 但留着至少能手动找回东西。
#
# 如果跑完 Sileo 还是打不开，说明坏的是关键包，看输出的提示。
#

LOG_DIR=/var/mobile/Media/deepseek-harness/logs
LOG="$LOG_DIR/dpkg-nuke.log"

mkdir -p "$LOG_DIR" 2>/dev/null || true
: 2>/dev/null >"$LOG" || true
LOG_OK=0
if : 2>/dev/null >>"$LOG"; then LOG_OK=1; fi

say() {
    printf '%s\n' "$*"
    if [ "$LOG_OK" = "1" ]; then
        printf '%s\n' "$*" 2>/dev/null >>"$LOG" || true
    fi
    return 0
}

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

is_critical() {
    case "$1" in
        dpkg|dpkg-dev|apt|apt-utils|libapt-pkg*|libapt-inst*) return 0 ;;
        sileo|zebra|cydia|installer|trollstore*) return 0 ;;
        firmware|base|bash|zsh|coreutils|shell-cmds|uikittools) return 0 ;;
        diskdev-cmds|file-cmds|system-cmds|sed|grep|findutils) return 0 ;;
        ellekit|libhooker|substrate*|mobilesubstrate|preferenceloader) return 0 ;;
        libc*|launchctl|uikit*) return 0 ;;
        *)
            case "$1" in
                *dpkg*|*apt*|*sileo*|*zebra*|*ellekit*|*substrate*) return 0 ;;
            esac
            return 1 ;;
    esac
}

say "=================================================="
say " 清理坏包   $(date '+%Y-%m-%d %H:%M:%S')"
say "=================================================="
say ""

DPKG_DIR=$(find_dpkg_root)
if [ -z "$DPKG_DIR" ]; then
    say "✗ 找不到 dpkg 数据库目录"
    say "  （/var/jb/var/lib/dpkg 和 /var/lib/dpkg 都没有）"
    say ""
    say "  越狱环境本身损坏，需要重装："
    say "    Dopamine → Settings → Reinstall Jailbreak Environment"
    say ""
    exit 1
fi
say "数据库: $DPKG_DIR"

UID_NOW=$(id -u 2>/dev/null || echo 9999)
if [ "$UID_NOW" != "0" ]; then
    say "当前 uid: $UID_NOW"
    say ""
    say "✗ 需要 root"
    say ""
    say "  在 Filza 里：长按本脚本 → 以 root 运行"
    say "  或者：sudo sh nuke-broken.sh"
    say ""
    exit 1
fi
say "✓ root"
say ""

STATUS="$DPKG_DIR/status"
if [ ! -f "$STATUS" ]; then
    say "✗ status 不存在 —— 数据库被删了"
    say ""
    if [ -f "$DPKG_DIR/status-old" ]; then
        say "  但 status-old 还在，先恢复它："
        say "     sh fix-dpkg.sh"
    else
        say "  status-old 也没有，只能重装越狱环境："
        say "     Dopamine → Settings → Reinstall Jailbreak Environment"
    fi
    say ""
    exit 1
fi

# ---------------------------------------------------------------- 找坏包
BROKEN=$(awk '
    /^Package: / { pkg = substr($0, 10) }
    /^Status: /  {
        st = substr($0, 9)
        if (st != "install ok installed" && st !~ /^deinstall ok config-files/) {
            printf "%s\t%s\n", pkg, st
        }
    }' "$STATUS" 2>/dev/null)

if [ -z "$BROKEN" ]; then
    say "✓ 没有坏包，不需要清理"
    say ""
    exit 0
fi

N=$(printf '%s\n' "$BROKEN" | grep -c . 2>/dev/null)
[ -z "$N" ] && N=0
say "发现 $N 个状态不正常的包："
say ""
printf '%s\n' "$BROKEN" | while IFS='	' read -r p st; do
    if is_critical "$p"; then
        say "  🔒 $p"
    else
        say "  ·  $p"
    fi
    say "       $st"
done
say ""

# ---------------------------------------------------------------- 分流
TARGETS="$DPKG_DIR/.nuke-targets.$$"
SKIPPED="$DPKG_DIR/.nuke-skipped.$$"
: 2>/dev/null >"$TARGETS" || TARGETS=/tmp/nuke-targets.$$
: 2>/dev/null >"$SKIPPED" || SKIPPED=/tmp/nuke-skipped.$$
: 2>/dev/null >"$TARGETS" || true
: 2>/dev/null >"$SKIPPED" || true

printf '%s\n' "$BROKEN" | while IFS='	' read -r p st; do
    [ -n "$p" ] || continue
    if is_critical "$p"; then
        printf '%s\n' "$p" >>"$SKIPPED" 2>/dev/null || true
    else
        printf '%s\n' "$p" >>"$TARGETS" 2>/dev/null || true
    fi
done

NT=$(grep -c . "$TARGETS" 2>/dev/null); [ -z "$NT" ] && NT=0
NS=$(grep -c . "$SKIPPED" 2>/dev/null); [ -z "$NS" ] && NS=0

if [ "$NT" = "0" ]; then
    say "⚠ 坏包全是关键包，不能删："
    say ""
    while IFS= read -r p; do
        [ -n "$p" ] && say "     $p"
    done <"$SKIPPED"
    say ""
    say "  删掉它们会让包管理器彻底无法工作，比现在严重得多。"
    say ""
    say "  唯一正解：重装越狱环境"
    say "     Dopamine → Settings → Reinstall Jailbreak Environment"
    say ""
    say "  用户数据在 /var/mobile/Media，不受影响。"
    say ""
    rm -f "$TARGETS" "$SKIPPED" 2>/dev/null || true
    exit 1
fi

say "将要移除 $NT 个："
while IFS= read -r p; do
    [ -n "$p" ] && say "     $p"
done <"$TARGETS"
if [ "$NS" != "0" ]; then
    say ""
    say "跳过 $NS 个关键包（🔒）："
    while IFS= read -r p; do
        [ -n "$p" ] && say "     $p"
    done <"$SKIPPED"
fi
say ""

# ---------------------------------------------------------------- 备份
BACKUP="$STATUS.bak.$(date '+%Y%m%d-%H%M%S')"
if cp -p "$STATUS" "$BACKUP" 2>/dev/null; then
    say "✓ 备份 → $BACKUP"
else
    say "✗ 备份失败，中止"
    rm -f "$TARGETS" "$SKIPPED" 2>/dev/null || true
    exit 1
fi

# ---------------------------------------------------------------- 摘除
TMP="$STATUS.nuke.$$"
awk -v lf="$TARGETS" '
    BEGIN { while ((getline l < lf) > 0) if (l != "") want[l] = 1; close(lf) }
    /^Package: / {
        cur = substr($0, 10)
        inpkg = (cur in want)
        if (inpkg) next
        print
        next
    }
    inpkg {
        if ($0 == "") inpkg = 0
        next
    }
    { print }' "$STATUS" >"$TMP" 2>/dev/null

if [ ! -s "$TMP" ]; then
    say "✗ 生成的新文件是空的，中止（原文件未动）"
    rm -f "$TMP" "$TARGETS" "$SKIPPED" 2>/dev/null || true
    exit 1
fi

# ---------------------------------------------------------------- 校验
OLD_N=$(grep -c '^Package: ' "$STATUS" 2>/dev/null); [ -z "$OLD_N" ] && OLD_N=0
NEW_N=$(grep -c '^Package: ' "$TMP" 2>/dev/null); [ -z "$NEW_N" ] && NEW_N=0
EXPECT=$((OLD_N - NT))

say "包数量: $OLD_N → $NEW_N（预期 $EXPECT）"

if [ "$NEW_N" != "$EXPECT" ]; then
    say "✗ 数量不对，中止（原文件未动）"
    rm -f "$TMP" "$TARGETS" "$SKIPPED" 2>/dev/null || true
    exit 1
fi

# 关键包必须还在
FAIL=0
while IFS= read -r p; do
    [ -n "$p" ] || continue
    if grep -q "^Package: $p\$" "$TMP" 2>/dev/null; then
        say "✓ 关键包保留: $p"
    else
        say "✗ 关键包被误删: $p —— 中止！"
        FAIL=1
    fi
done <"$SKIPPED"

# 目标包必须都不在了
while IFS= read -r p; do
    [ -n "$p" ] || continue
    if grep -q "^Package: $p\$" "$TMP" 2>/dev/null; then
        say "✗ 没删干净: $p"
        FAIL=1
    fi
done <"$TARGETS"

if [ "$FAIL" != "0" ]; then
    say ""
    say "✗ 校验失败，中止（原文件未动）"
    rm -f "$TMP" "$TARGETS" "$SKIPPED" 2>/dev/null || true
    exit 1
fi
say "✓ 校验通过"

# ---------------------------------------------------------------- 替换
if mv "$TMP" "$STATUS" 2>/dev/null; then
    chmod 644 "$STATUS" 2>/dev/null || true
    chown 0:0 "$STATUS" 2>/dev/null || true
    say "✓ 已替换 status"
else
    say "✗ 替换失败，从备份恢复"
    cp -p "$BACKUP" "$STATUS" 2>/dev/null || true
    rm -f "$TMP" "$TARGETS" "$SKIPPED" 2>/dev/null || true
    exit 1
fi

# ---------------------------------------------------------------- 归档 info
TS=$(date '+%Y%m%d-%H%M%S')
ARCH="$DPKG_DIR/info/removed.$TS"
MOVED=0
if mkdir -p "$ARCH" 2>/dev/null; then
    while IFS= read -r p; do
        [ -n "$p" ] || continue
        for f in "$DPKG_DIR/info/$p".*; do
            [ -e "$f" ] || continue
            mv "$f" "$ARCH/" 2>/dev/null && MOVED=$((MOVED+1))
        done
    done <"$TARGETS"
    say "✓ 归档 $MOVED 个 info 文件 → $ARCH"
fi
rm -f "$TARGETS" "$SKIPPED" 2>/dev/null || true

# ---------------------------------------------------------------- 复查
say ""
say "--- 复查 ---"
LEFT=$(awk '
    /^Package: / { pkg = substr($0, 10) }
    /^Status: /  {
        st = substr($0, 9)
        if (st != "install ok installed" && st !~ /^deinstall ok config-files/) {
            printf "%s\t%s\n", pkg, st
        }
    }' "$STATUS" 2>/dev/null)

say ""
if [ -z "$LEFT" ]; then
    say "=================================================="
    say " 清理完成 ✓"
    say ""
    say " 所有包状态正常，现在打开 Sileo 应该能用了。"
    say "=================================================="
else
    NL=$(printf '%s\n' "$LEFT" | grep -c . 2>/dev/null); [ -z "$NL" ] && NL=0
    say " 还剩 $NL 个状态不正常的包："
    printf '%s\n' "$LEFT" | while IFS='	' read -r p st; do
        say "     $p"
        say "         $st"
    done
    say ""
    say "=================================================="
    say " 部分完成"
    say ""
    say " 剩下的都是关键包，不能删。需要重装越狱环境："
    say "   Dopamine → Settings → Reinstall Jailbreak Environment"
    say "=================================================="
fi
say ""
say "备份: $BACKUP"
say "日志: $LOG"
say ""

exit 0
