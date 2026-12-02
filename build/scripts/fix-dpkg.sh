#!/bin/sh
#
# fix-dpkg.sh —— 修复 dpkg 损坏（通用，不限某个包）
#
# 用法（Filza 里运行，**需要 root**）：
#     sh fix-dpkg.sh                  # 修所有坏包（默认不碰 dpkg 命令）
#     sh fix-dpkg.sh <包名> [<包名>]  # 只修指定的包
#     sh fix-dpkg.sh --dry-run        # 只看会改什么，不动文件（不需要 root）
#     sh fix-dpkg.sh --configure      # 修完再跑一次 dpkg --configure -a
#                                     # （可能卡住，只在确定 Sileo 能用时才加）
#
# 处理顺序：
#
#   ① status 被删 → 从 status-old 恢复
#   ② 直接定位所有状态不正常的包
#   ③ 备份 + 一次性把它们的 Status 改成 install ok installed
#   ④ 校验（包数量不变 / 目标状态正确 / 大小变化合理）
#   ⑤ 复查
#
# ⚠ **默认不调用 dpkg --configure -a。**
#
#   原因：Sileo 修 dpkg 走的就是这条路。你需要跑本脚本，说明
#   Sileo 已经用不了了 —— 那 `dpkg --configure -a` 也大概率失败，
#   而且它可能**卡住不返回**（某个 postinst 在等东西），
#   在 Filza 里没有 Ctrl-C，只能强杀。
#
#   需要的话可以显式加 --configure，脚本会提示风险。
#
# ⚠ rootless 越狱（Dopamine 等）的数据库在 /var/jb/var/lib/dpkg，
#   不是 /var/lib/dpkg。脚本自动探测。
#
# 安全规则：
#   · 只改**状态不正常**的包，健康包一个字节都不动
#   · 改之前备份 status
#   · 校验包数量不变、目标状态正确、文件大小变化合理
#   · 校验不过就中止，原文件不动
#
# 背景：移植过程中两次把 dpkg 弄成半配置。详见 docs/DPKG-INCIDENTS.md。
#

LOG_DIR=/var/mobile/Media/deepseek-harness/logs
LOG="$LOG_DIR/dpkg-fix.log"
DRY=0
TARGETS=""

RUN_CONFIGURE=0
for a in "$@"; do
    case "$a" in
        --dry-run|-n) DRY=1 ;;
        --configure)  RUN_CONFIGURE=1 ;;
        -*)           : ;;
        *)            TARGETS="$TARGETS $a" ;;
    esac
done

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

find_dpkg_bin() {
    for b in /var/jb/usr/bin/dpkg /var/jb/bin/dpkg /usr/bin/dpkg /bin/dpkg; do
        [ -x "$b" ] && { printf '%s\n' "$b"; return 0; }
    done
    return 1
}

# 列出 status 里所有状态不正常的包（"包名<TAB>状态"）
list_broken() {
    awk '
        /^Package: / { pkg = substr($0, 10) }
        /^Status: /  {
            st = substr($0, 9)
            if (st != "install ok installed" && st !~ /^deinstall ok config-files/) {
                printf "%s\t%s\n", pkg, st
            }
        }' "$1" 2>/dev/null
}

# 读单个包的状态
pkg_status() {
    awk -v p="$1" '
        BEGIN { inpkg = 0 }
        /^Package: / { inpkg = ($0 == "Package: " p) }
        inpkg && /^Status: / { print substr($0, 9); exit }' "$2" 2>/dev/null
}

say "=================================================="
say " dpkg 修复（通用）   $(date '+%Y-%m-%d %H:%M:%S')"
[ "$DRY" = "1" ] && say " *** DRY-RUN：只看不改 ***"
say "=================================================="
say ""

# ---------------------------------------------------------------- 0. 环境
say "--- 0. 环境 ---"
DPKG_DIR=$(find_dpkg_root)
DPKG_BIN=$(find_dpkg_bin)

if [ -z "$DPKG_DIR" ]; then
    say "  ✗ 找不到 dpkg 数据库目录"
    say "     （/var/jb/var/lib/dpkg 和 /var/lib/dpkg 都不存在）"
    say ""
    say "  越狱环境本身损坏，不是某个包的问题。"
    say "  修复：Dopamine → Settings → Reinstall Jailbreak Environment"
    say "  你的用户数据（/var/mobile/Media）不会丢。"
    say ""
    exit 1
fi
say "  dpkg 数据库: $DPKG_DIR"
say "  dpkg 可执行: ${DPKG_BIN:-（找不到）}"

UID_NOW=$(id -u 2>/dev/null || echo 9999)
say "  当前 uid: $UID_NOW"
if [ "$UID_NOW" != "0" ]; then
    if [ "$DRY" = "1" ]; then
        say "  （dry-run 只读，不需要 root）"
    else
        say ""
        say "  ✗ 需要 root 才能修改 $DPKG_DIR"
        say "    在 Filza 里请用「以 root 运行」。"
        say "    只看不改：sh fix-dpkg.sh --dry-run"
        say ""
        exit 1
    fi
else
    say "  ✓ 有 root 权限"
fi
say ""

STATUS="$DPKG_DIR/status"
STATUS_OLD="$DPKG_DIR/status-old"

# ---------------------------------------------------------------- ① 数据库被删
if [ ! -f "$STATUS" ]; then
    say "--- ① dpkg 数据库被删（status 不存在）---"
    say ""
    if [ -f "$STATUS_OLD" ]; then
        SZ=$(wc -c <"$STATUS_OLD" 2>/dev/null | tr -d ' ')
        NPKG=$(grep -c '^Package: ' "$STATUS_OLD" 2>/dev/null)
        [ -z "$NPKG" ] && NPKG=0
        say "  ✓ status-old 还在（$SZ 字节，$NPKG 个包记录）"
        say ""
        if [ "$DRY" = "1" ]; then
            say "  [dry-run] 会执行：cp -p $STATUS_OLD $STATUS"
            say ""
            exit 0
        fi
        if [ -e "$STATUS" ]; then
            B="$STATUS.broken.$(date '+%Y%m%d-%H%M%S')"
            cp -p "$STATUS" "$B" 2>/dev/null && say "  ✓ 现有（损坏的）status 已备份到 $B"
        fi
        if cp -p "$STATUS_OLD" "$STATUS" 2>/dev/null; then
            chmod 644 "$STATUS" 2>/dev/null || true
            chown 0:0 "$STATUS" 2>/dev/null || true
            say "  ✓ 已从 status-old 恢复"
        else
            say "  ✗ 恢复失败"
            exit 1
        fi
        say ""
    else
        say "  ✗ status 和 status-old 都不存在 —— 无法从本机恢复"
        say ""
        say "  status 记录了每个包的版本、文件清单、依赖、脚本状态，"
        say "  这些只有 dpkg 自己写过。凭空重建会让 dpkg 以为什么都没装，"
        say "  之后卸载升级全错 —— 比坏掉更危险。"
        say ""
        say "  唯一正解：重装越狱环境"
        say "    · Dopamine → Settings → Reinstall Jailbreak Environment"
        say ""
        say "  用户数据在 /var/mobile/Media，不受影响。"
        say ""
        exit 1
    fi
fi

# ---------------------------------------------------------------- ①b 解析修复
#
# dpkg 读不进 status 文件时，连 --audit 都会失败，什么操作都做不了。
# 最常见的解析错误：
#
#   'Config-Version' field present for package with inappropriate 'Status' field
#
# 原因：Config-Version 只允许出现在 half-configured / unpacked 状态的包里。
# 如果某个包被标成 install ok installed 却还留着 Config-Version，
# dpkg 会直接拒绝解析整个文件。
#
# 修法：把这类多余的 Config-Version 行删掉。
say "--- ①b 检查 status 能否被解析 ---"

CV_BAD=$(awk '
    BEGIN { RS = "" }
    {
        n = split($0, L, "\n")
        pkg = ""; st = ""; hascv = 0
        for (i = 1; i <= n; i++) {
            if (L[i] ~ /^Package: /) pkg = substr(L[i], 10)
            if (L[i] ~ /^Status: /)  st  = substr(L[i], 9)
            if (L[i] ~ /^Config-Version: /) hascv = 1
        }
        if (hascv && st !~ /half-configured/ && st !~ /unpacked/) {
            printf "%s\t%s\n", pkg, st
        }
    }' "$STATUS" 2>/dev/null)

if [ -n "$CV_BAD" ]; then
    say "  ⚠ 发现 Config-Version 与 Status 不匹配的包（dpkg 会解析失败）："
    printf '%s\n' "$CV_BAD" | while IFS='	' read -r p st; do
        say "      $p"
        say "          Status: $st"
    done
    say ""
    say "  这些包的状态不是 half-configured/unpacked，不该有 Config-Version。"
    say "  多余的 Config-Version 会让 dpkg 拒绝解析整个 status 文件 ——"
    say "  这就是 Sileo 完全用不了的原因。"
    say ""

    if [ "$DRY" = "1" ]; then
        say "  [dry-run] 会删掉以上包里的 Config-Version 行"
        say ""
    else
        CV_BACKUP="$STATUS.bak.cv.$(date '+%Y%m%d-%H%M%S')"
        if cp -p "$STATUS" "$CV_BACKUP" 2>/dev/null; then
            say "  ✓ 备份 → $CV_BACKUP"
        else
            say "  ✗ 备份失败，中止"
            exit 1
        fi

        CVTMP="$STATUS.cv.$$"
        awk '
            BEGIN { RS = ""; ORS = "\n\n" }
            {
                n = split($0, L, "\n")
                st = ""
                for (i = 1; i <= n; i++) {
                    if (L[i] ~ /^Status: /) st = substr(L[i], 9)
                }
                allowed = (st ~ /half-configured/ || st ~ /unpacked/)
                out = ""
                for (i = 1; i <= n; i++) {
                    if (!allowed && L[i] ~ /^Config-Version: /) continue
                    out = out (out == "" ? "" : "\n") L[i]
                }
                print out
            }' "$STATUS" >"$CVTMP" 2>/dev/null

        OLDN=$(grep -c '^Package: ' "$STATUS" 2>/dev/null); [ -z "$OLDN" ] && OLDN=0
        NEWN=$(grep -c '^Package: ' "$CVTMP" 2>/dev/null); [ -z "$NEWN" ] && NEWN=0
        say "  包数量: $OLDN → $NEWN"

        if [ -s "$CVTMP" ] && [ "$OLDN" = "$NEWN" ]; then
            if mv "$CVTMP" "$STATUS" 2>/dev/null; then
                chmod 644 "$STATUS" 2>/dev/null || true
                chown 0:0 "$STATUS" 2>/dev/null || true
                say "  ✓ 已删除多余的 Config-Version"
            else
                say "  ✗ 替换失败，从备份恢复"
                cp -p "$CV_BACKUP" "$STATUS" 2>/dev/null || true
                rm -f "$CVTMP" 2>/dev/null || true
                exit 1
            fi
        else
            say "  ✗ 校验失败（空文件或包数变化），中止（原文件未动）"
            rm -f "$CVTMP" 2>/dev/null || true
            exit 1
        fi
        say ""
    fi
else
    say "  ✓ 没有 Config-Version 冲突"
    say ""
fi

# ---------------------------------------------------------------- ② 定位坏包
#
# 这里**不调用 dpkg --configure -a**。
# Sileo 修 dpkg 走的就是那条路；你需要本脚本说明 Sileo 已经用不了，
# 那 dpkg 的 configure 也大概率失败或卡死（某个 postinst 在等东西）。
# 直接看数据库，把状态修正是最快、最不会卡住的做法。
say "--- ② 定位状态不正常的包 ---"
AFTER_CONFIGURE=$(list_broken "$STATUS")
NAFTER=$(printf '%s\n' "$AFTER_CONFIGURE" | grep -c . 2>/dev/null)
[ -z "$NAFTER" ] && NAFTER=0
say "  发现坏包: $NAFTER 个"

if [ "$NAFTER" = "0" ]; then
    say ""
    say "=================================================="
    say " 没有需要修复的包 ✓"
    say "=================================================="
    say ""
    exit 0
fi
say ""

# ---------------------------------------------------------------- ③ 确定目标
say "--- ③ 还需要改数据库的包 ---"
if [ -n "$TARGETS" ]; then
    say "  按参数指定："
    LISTFILE_TMP="/tmp/dsh-fix-targets.$$"
    : >"$LISTFILE_TMP" 2>/dev/null || LISTFILE_TMP="$DPKG_DIR/.fix-targets.$$"
    : >"$LISTFILE_TMP" 2>/dev/null || true
    for p in $TARGETS; do
        st=$(pkg_status "$p" "$STATUS")
        if [ -z "$st" ]; then
            say "    ✗ $p —— status 里没有这个包"
            continue
        fi
        case "$st" in
            "install ok installed")
                say "    ✓ $p —— 已经正常，跳过" ;;
            "deinstall ok config-files")
                say "    ✓ $p —— 只剩配置记录，不用管" ;;
            *)
                say "    · $p ($st)"
                printf '%s\n' "$p" >>"$LISTFILE_TMP" 2>/dev/null || true ;;
        esac
    done
    if [ ! -s "$LISTFILE_TMP" ]; then
        say ""
        say "  没有需要改的包。"
        say ""
        rm -f "$LISTFILE_TMP" 2>/dev/null || true
        exit 0
    fi
else
    LISTFILE_TMP="/tmp/dsh-fix-targets.$$"
    : >"$LISTFILE_TMP" 2>/dev/null || LISTFILE_TMP="$DPKG_DIR/.fix-targets.$$"
    printf '%s\n' "$AFTER_CONFIGURE" | while IFS='	' read -r p st; do
        [ -n "$p" ] || continue
        say "    · $p ($st)"
        printf '%s\n' "$p" >>"$LISTFILE_TMP" 2>/dev/null || true
    done
fi
say ""

NTARGET=$(grep -c . "$LISTFILE_TMP" 2>/dev/null)
[ -z "$NTARGET" ] && NTARGET=0
if [ "$NTARGET" = "0" ]; then
    say "  没有需要改的包。"
    rm -f "$LISTFILE_TMP" 2>/dev/null || true
    exit 0
fi

if [ "$DRY" = "1" ]; then
    say "  [dry-run] 会把以上 $NTARGET 个包的 Status 改成 install ok installed"
    say "  [dry-run] 改动后的这些包的段落："
    say ""
    awk -v lf="$LISTFILE_TMP" '
        BEGIN { while ((getline l < lf) > 0) want[l] = 1; close(lf) }
        BEGIN { RS = ""; ORS = "\n\n" }
        {
            n = split($0, lines, "\n")
            if (n > 0 && lines[1] ~ /^Package: /) {
                p = substr(lines[1], 10)
                if (p in want) {
                    sub(/Status: [^\n]*/, "Status: install ok installed")
                    print
                }
            }
        }' "$STATUS" 2>/dev/null | grep -E "^Package:|^Status:" | sed 's/^/      /'
    say ""
    rm -f "$LISTFILE_TMP" 2>/dev/null || true
    exit 0
fi

# ---------------------------------------------------------------- ④ 备份 + 改写
BACKUP="$STATUS.bak.$(date '+%Y%m%d-%H%M%S')"
say "--- ④ 备份并改写 ---"
if cp -p "$STATUS" "$BACKUP" 2>/dev/null; then
    say "  ✓ 备份 → $BACKUP"
else
    say "  ✗ 备份失败，中止"
    rm -f "$LISTFILE_TMP" 2>/dev/null || true
    exit 1
fi

TMP="$STATUS.new.$$"
awk -v lf="$LISTFILE_TMP" '
    BEGIN { while ((getline l < lf) > 0) want[l] = 1; close(lf) }
    /^Package: / {
        cur = substr($0, 10)
        ispkg = (cur in want)
        print
        next
    }
    ispkg && /^Status: / {
        print "Status: install ok installed"
        ispkg = 0
        next
    }
    { print }' "$STATUS" >"$TMP" 2>/dev/null

if [ ! -s "$TMP" ]; then
    say "  ✗ 新文件是空的，中止（原文件未动）"
    rm -f "$TMP" "$LISTFILE_TMP" 2>/dev/null || true
    exit 1
fi

# 校验
say ""
say "--- ⑤ 校验 ---"
OLD_N=$(grep -c '^Package: ' "$STATUS" 2>/dev/null)
[ -z "$OLD_N" ] && OLD_N=0
NEW_N=$(grep -c '^Package: ' "$TMP" 2>/dev/null)
[ -z "$NEW_N" ] && NEW_N=0
OLD_SZ=$(wc -c <"$STATUS" | tr -d ' ')
NEW_SZ=$(wc -c <"$TMP" | tr -d ' ')
say "  包数量: $OLD_N → $NEW_N"
say "  大小:   $OLD_SZ → $NEW_SZ"

FAIL=0
[ "$OLD_N" = "$NEW_N" ] || { say "  ✗ 包数量变了"; FAIL=1; }

while IFS= read -r p; do
    [ -n "$p" ] || continue
    ns=$(pkg_status "$p" "$TMP")
    if [ "$ns" = "install ok installed" ]; then
        say "  ✓ $p"
    else
        say "  ✗ $p 状态没改成功（$ns）"
        FAIL=1
    fi
done <"$LISTFILE_TMP"

# 大小变化：每个包约 -6 字节（half-configured → installed）
MAXDELTA=$((NTARGET * 32 + 64))
DIFF=$((OLD_SZ - NEW_SZ)); [ "$DIFF" -lt 0 ] && DIFF=$((-DIFF))
if [ "$DIFF" -gt "$MAXDELTA" ]; then
    say "  ✗ 大小变化 $DIFF 字节，超出预期（上限 $MAXDELTA）"
    FAIL=1
fi

if [ "$FAIL" != "0" ]; then
    say ""
    say "  ✗ 校验未通过 —— 中止，原文件未动"
    rm -f "$TMP" "$LISTFILE_TMP" 2>/dev/null || true
    exit 1
fi
say "  ✓ 全部通过"

if mv "$TMP" "$STATUS" 2>/dev/null; then
    chmod 644 "$STATUS" 2>/dev/null || true
    chown 0:0 "$STATUS" 2>/dev/null || true
    say "  ✓ 已替换 status"
else
    say "  ✗ 替换失败，从备份恢复"
    cp -p "$BACKUP" "$STATUS" 2>/dev/null || true
    rm -f "$TMP" "$LISTFILE_TMP" 2>/dev/null || true
    exit 1
fi
rm -f "$LISTFILE_TMP" 2>/dev/null || true
say ""

# ---------------------------------------------------------------- ⑥ 可选 configure
if [ "$RUN_CONFIGURE" = "1" ]; then
    say "--- ⑥ 跑 dpkg --configure -a（你显式要求的）---"
    say "  ⚠ 这一步可能卡住。如果超过一两分钟没动静，"
    say "     在 Filza 里强制结束本脚本即可 —— status 已经改好了，"
    say "     不会因为中断而回退。"
    say ""
    if [ -n "$DPKG_BIN" ]; then
        OUT=$("$DPKG_BIN" --configure -a 2>&1)
        RC=$?
        [ -n "$OUT" ] && printf '%s\n' "$OUT" | head -30 | while read -r line; do say "  $line"; done
        say "  退出码: $RC"
    else
        say "  （没有 dpkg 可执行文件）"
    fi
else
    say "--- ⑥ 跳过 dpkg --configure -a ---"
    say "  默认不跑：Sileo 用不了时它大概率也失败，还可能卡死。"
    say "  需要的话加 --configure。"
fi
say ""

# ---------------------------------------------------------------- ⑦ 复查
say "--- ⑦ 复查 ---"
FINAL=$(list_broken "$STATUS")
NFINAL=$(printf '%s\n' "$FINAL" | grep -c . 2>/dev/null)
[ -z "$NFINAL" ] && NFINAL=0

if [ "$NFINAL" = "0" ]; then
    say "  ✓ 所有包状态正常"
    say ""
    say "=================================================="
    say " 修复完成 ✓"
    say ""
    say " 现在打开 Sileo 应该能正常用了。"
    say "=================================================="
else
    say "  ⚠ 还有 $NFINAL 个包状态不正常："
    printf '%s\n' "$FINAL" | while IFS='	' read -r p st; do
        say "      $p"
        say "          $st"
    done
    say ""
    say "=================================================="
    say " 部分完成 —— 已修的包不再阻塞 dpkg"
    say ""
    say " 剩下的如果修不好，可以移除："
    say "     sh remove-broken-pkg.sh              （列出）"
    say "     sh remove-broken-pkg.sh <包名>       （预览）"
    say "     sh remove-broken-pkg.sh <包名> --apply"
    say "=================================================="
fi
say ""
say "备份: $BACKUP"
say "日志: $LOG"
say ""

exit 0
