#!/bin/sh
#
# fix-dpkg.sh —— 修复「本包半配置」导致的 dpkg / Sileo 损坏
#
# 用法（Filza 里运行，**需要 root**）：
#     sh fix-dpkg.sh            # 修复
#     sh fix-dpkg.sh --dry-run  # 只看会改什么，不动文件
#
# 它做什么：
#   1. 备份 /var/lib/dpkg/status
#   2. 只把 com.twoyears.dsh 的
#          Status: install ok half-configured
#      改成
#          Status: install ok installed
#   3. 校验改完的文件还正常（大小、包数量、本包还在）
#   4. 跑 dpkg --configure -a
#   5. 出问题自动回滚备份
#
# 它**不做**什么：
#   · 不碰其它包的记录
#   · 不删除任何已安装的文件
#   · 不改 /var/lib/dpkg/info/ 下的脚本
#
# 背景：移植过程中两次把 dpkg 弄成半配置（set -e / set -u 事故），
# Sileo 直接打不开。详见 docs/DPKG-INCIDENTS.md。
#

PKG=com.twoyears.dsh
STATUS=/var/lib/dpkg/status
LOG_DIR=/var/mobile/Media/deepseek-harness/logs
LOG="$LOG_DIR/dpkg-fix.log"
DRY=0

for a in "$@"; do
    case "$a" in
        --dry-run|-n) DRY=1 ;;
    esac
done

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
say " dpkg 修复   $(date '+%Y-%m-%d %H:%M:%S')"
[ "$DRY" = "1" ] && say " *** DRY-RUN 模式：只看不改 ***"
say "=================================================="
say ""

# ---------------------------------------------------------------- 0. 前置检查
say "--- 0. 前置检查 ---"
UID_NOW=$(id -u 2>/dev/null || echo 9999)
say "  当前 uid: $UID_NOW"
if [ "$UID_NOW" != "0" ]; then
    if [ "$DRY" = "1" ]; then
        # dry-run 只读，不需要 root
        say "  （dry-run 模式只读，不需要 root）"
    else
        say ""
        say "  ✗ 需要 root 才能修改 $STATUS"
        say "    在 Filza 里请用「以 root 运行」执行本脚本。"
        say "    只想看看会改什么，可以加 --dry-run"
        say ""
        exit 1
    fi
else
    say "  ✓ 有 root 权限"
fi

if [ ! -f "$STATUS" ]; then
    say "  ✗ 找不到 $STATUS"
    say ""
    say "  dpkg 数据库可能已被删除。尝试用 status-old 恢复："
    say "     ls -l /var/lib/dpkg/status*"
    say "     cp /var/lib/dpkg/status-old $STATUS"
    say ""
    exit 1
fi
say "  ✓ $STATUS 存在 ($(wc -c <"$STATUS" | tr -d ' ') 字节)"

if ! command -v dpkg >/dev/null 2>&1; then
    say "  ⚠ 找不到 dpkg 命令，只修状态文件、不跑 --configure"
fi
say ""

# ---------------------------------------------------------------- 1. 当前状态
say "--- 1. 当前状态 ---"
CUR=$(awk -v p="$PKG" '
    BEGIN { inpkg = 0 }
    /^Package: / { inpkg = ($0 == "Package: " p) }
    inpkg && /^Status: / { print substr($0, 9); exit }' "$STATUS" 2>/dev/null)

if [ -z "$CUR" ]; then
    say "  （status 里没有 $PKG 的记录）"
    say ""
    say "  说明本包根本没装成功，或者记录已被移除。"
    say "  这种情况不需要改 status —— 直接重新装 deb 即可。"
    say ""
    exit 0
fi

say "  $PKG 当前 Status: $CUR"

case "$CUR" in
    "install ok installed")
        say "  ✓ 状态已经正常，不需要修"
        say ""
        exit 0
        ;;
    *"half-configured"*)
        say "  ⚠ 确认是半配置状态，需要修复"
        ;;
    *"half-installed"*)
        say "  ⚠ 是半安装状态（解包没完成）"
        say "    修完状态后建议重装一次 deb"
        ;;
    *)
        say "  ⚠ 状态异常：$CUR"
        ;;
esac
say ""

# ---------------------------------------------------------------- 2. 其它坏包
say "--- 2. 其它状态不正常的包 ---"
OTHERS=$(awk '
    /^Package: / { pkg = substr($0, 10) }
    /^Status: /  {
        st = substr($0, 9)
        if (st != "install ok installed" && st !~ /^deinstall ok config-files/) {
            printf "  %-42s %s\n", pkg, st
        }
    }' "$STATUS" 2>/dev/null)

if [ -n "$OTHERS" ]; then
    printf '%s\n' "$OTHERS"
    say ""
    say "  注意：本脚本只修 $PKG，其它包请另行处理。"
else
    say "  ✓ 只有本包有问题（或者都没问题）"
fi
say ""

# ---------------------------------------------------------------- 3. 备份
BACKUP="$STATUS.bak.$(date '+%Y%m%d-%H%M%S')"
if [ "$DRY" = "1" ]; then
    say "--- 3. 备份 ---"
    say "  [dry-run] 会备份到 $BACKUP"
else
    say "--- 3. 备份 ---"
    if cp -p "$STATUS" "$BACKUP" 2>/dev/null; then
        say "  ✓ 已备份到 $BACKUP"
    else
        say "  ✗ 备份失败 —— 为安全起见中止"
        say ""
        exit 1
    fi
fi
say ""

# ---------------------------------------------------------------- 4. 改写
TMP="$STATUS.new.$$"
say "--- 4. 改写 Status 行 ---"
say "  $CUR"
say "      ↓"
say "  install ok installed"
say ""

if [ "$DRY" = "1" ]; then
    say "  [dry-run] 不写文件。预览改动后的本包段落："
    say ""
    awk -v p="$PKG" '
        BEGIN { RS = ""; ORS = "\n\n" }
        $0 ~ "Package: " p "($|[^a-zA-Z0-9])" {
            sub(/Status: [^\n]*/, "Status: install ok installed")
            print
            exit
        }' "$STATUS" 2>/dev/null | sed 's/^/      /'
    say ""
    exit 0
fi

# 只改本包段落里的 Status 行，其它字节原样保留
awk -v p="$PKG" '
    BEGIN { inpkg = 0; done = 0 }
    /^Package: / {
        inpkg = ($0 == "Package: " p)
        print
        next
    }
    inpkg && !done && /^Status: / {
        print "Status: install ok installed"
        done = 1
        inpkg = 0
        next
    }
    { print }' "$STATUS" >"$TMP" 2>/dev/null

if [ ! -s "$TMP" ]; then
    say "  ✗ 生成的新文件是空的 —— 中止，原文件未动"
    rm -f "$TMP" 2>/dev/null || true
    exit 1
fi

# ---------------------------------------------------------------- 5. 校验
say "--- 5. 校验新文件 ---"
OLD_SIZE=$(wc -c <"$STATUS" | tr -d ' ')
NEW_SIZE=$(wc -c <"$TMP" | tr -d ' ')
say "  大小: $OLD_SIZE → $NEW_SIZE 字节"

OLD_PKGS=$(grep -c '^Package: ' "$STATUS" 2>/dev/null || echo 0)
NEW_PKGS=$(grep -c '^Package: ' "$TMP" 2>/dev/null || echo 0)
say "  包数量: $OLD_PKGS → $NEW_PKGS"

FAIL=0
[ "$OLD_PKGS" = "$NEW_PKGS" ] || { say "  ✗ 包数量变了！"; FAIL=1; }
grep -q "^Package: $PKG\$" "$TMP" 2>/dev/null || { say "  ✗ 新文件里找不到本包"; FAIL=1; }
NEW_CUR=$(awk -v p="$PKG" '
    BEGIN { inpkg = 0 }
    /^Package: / { inpkg = ($0 == "Package: " p) }
    inpkg && /^Status: / { print substr($0, 9); exit }' "$TMP" 2>/dev/null)
say "  本包新状态: ${NEW_CUR:-（空）}"
[ "$NEW_CUR" = "install ok installed" ] || { say "  ✗ 状态没改成预期值"; FAIL=1; }

# 大小变化应该只有几个字节
DIFF=$((OLD_SIZE - NEW_SIZE))
[ "$DIFF" -lt 0 ] && DIFF=$((-DIFF))
if [ "$DIFF" -gt 64 ]; then
    say "  ✗ 文件大小变化 $DIFF 字节，超出预期（只改一行 Status）"
    FAIL=1
fi

if [ "$FAIL" != "0" ]; then
    say ""
    say "  ✗ 校验未通过 —— 中止，原文件未动"
    rm -f "$TMP" 2>/dev/null || true
    say ""
    exit 1
fi
say "  ✓ 校验通过"
say ""

# ---------------------------------------------------------------- 6. 替换
say "--- 6. 替换 status 文件 ---"
if mv "$TMP" "$STATUS" 2>/dev/null; then
    chmod 644 "$STATUS" 2>/dev/null || true
    chown 0:0 "$STATUS" 2>/dev/null || true
    say "  ✓ 已替换"
else
    say "  ✗ 替换失败 —— 从备份恢复"
    cp -p "$BACKUP" "$STATUS" 2>/dev/null || true
    rm -f "$TMP" 2>/dev/null || true
    exit 1
fi
say ""

# ---------------------------------------------------------------- 7. configure
say "--- 7. dpkg --configure -a ---"
if command -v dpkg >/dev/null 2>&1; then
    OUT=$(dpkg --configure -a 2>&1)
    RC=$?
    if [ -n "$OUT" ]; then
        printf '%s\n' "$OUT" | while read -r line; do
            say "  $line"
        done
    fi
    say "  退出码: $RC"
    if [ "$RC" != "0" ]; then
        say ""
        say "  ⚠ dpkg --configure -a 仍然失败"
        say "    这通常意味着还有其它包有问题，或者 postinst 本身报错。"
        say "    运行 sh check-dpkg.sh 看详细情况。"
    else
        say "  ✓ 配置完成"
    fi
else
    say "  （没有 dpkg 命令，跳过）"
fi
say ""

# ---------------------------------------------------------------- 8. 复查
say "--- 8. 复查 ---"
NOW=$(awk -v p="$PKG" '
    BEGIN { inpkg = 0 }
    /^Package: / { inpkg = ($0 == "Package: " p) }
    inpkg && /^Status: / { print substr($0, 9); exit }' "$STATUS" 2>/dev/null)
say "  $PKG 现在: ${NOW:-（无记录）}"

REMAIN=$(awk '
    /^Package: / { pkg = substr($0, 10) }
    /^Status: /  {
        st = substr($0, 9)
        if (st != "install ok installed" && st !~ /^deinstall ok config-files/) {
            printf "  %-42s %s\n", pkg, st
        }
    }' "$STATUS" 2>/dev/null)

say ""
if [ -z "$REMAIN" ]; then
    say "  ✓ 所有包状态正常"
    say ""
    say "=================================================="
    say " 修复完成 ✓"
    say ""
    say " 现在打开 Sileo 应该能正常用了。"
    say " 建议再重装一次 dsh 的 deb 确保文件完整。"
    say "=================================================="
else
    say "  ⚠ 仍有状态不正常的包："
    printf '%s\n' "$REMAIN"
    say ""
    say "=================================================="
    say " 部分完成 —— 本包已修，但还有其它包有问题"
    say ""
    say " 如果 Sileo 还是打不开，试试用 status-old 整体回滚："
    say "     cp $BACKUP $STATUS"
    say " 或用上一份已知良好状态："
    say "     cp /var/lib/dpkg/status-old $STATUS"
    say "=================================================="
fi
say ""
say "备份文件: $BACKUP"
say "完整日志: $LOG"
say ""

exit 0
