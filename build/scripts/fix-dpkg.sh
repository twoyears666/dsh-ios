#!/bin/sh
#
# fix-dpkg.sh —— 修复 dpkg 损坏
#
# 用法（Filza 里运行，**需要 root**）：
#     sh fix-dpkg.sh            # 修复
#     sh fix-dpkg.sh --dry-run  # 只看会改什么，不动文件（不需要 root）
#
# 能处理三种情况：
#   A. dpkg 数据库被删（status 不见了）
#        → 用 status-old 恢复（自动，带备份）
#   B. 本包半配置（half-configured）
#        → 只改本包的 Status 行，再 dpkg --configure -a
#   C. 本包半安装（half-installed）
#        → 修状态 + 提示重装 deb
#
# ⚠ 关键：rootless 越狱（Dopamine 等）的 dpkg 数据库在
#     /var/jb/var/lib/dpkg
#   而不是 /var/lib/dpkg。脚本自动探测。
#
# 它**不做**什么：
#   · 不碰其它包的记录（除了整库恢复）
#   · 不删除任何已安装的文件
#   · 数据库和 status-old 都没了时，不会凭空重建（那需要重装越狱环境）
#
# 背景：移植过程中两次把 dpkg 弄成半配置。详见 docs/DPKG-INCIDENTS.md。
#

PKG=com.twoyears.dsh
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
    for d in /var/jb/var/lib/dpkg /var/lib/dpkg; do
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

say "=================================================="
say " dpkg 修复   $(date '+%Y-%m-%d %H:%M:%S')"
[ "$DRY" = "1" ] && say " *** DRY-RUN 模式：只看不改 ***"
say "=================================================="
say ""

# ---------------------------------------------------------------- 0. 环境
say "--- 0. 环境探测 ---"
DPKG_DIR=$(find_dpkg_root)
DPKG_BIN=$(find_dpkg_bin)

if [ -z "$DPKG_DIR" ]; then
    say "  ✗ 找不到 dpkg 数据库目录"
    say "     （/var/jb/var/lib/dpkg 和 /var/lib/dpkg 都不存在）"
    say ""
    say "  这是越狱环境本身损坏，不是本包的问题。"
    say "  修复：在 Dopamine / 越狱工具里选「重新安装越狱环境」。"
    say "  你的用户数据（/var/mobile/Media 下）不会丢。"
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
        say "    在 Filza 里请用「以 root 运行」执行本脚本。"
        say "    只想看看会改什么，加 --dry-run"
        say ""
        exit 1
    fi
else
    say "  ✓ 有 root 权限"
fi
say ""

STATUS="$DPKG_DIR/status"
STATUS_OLD="$DPKG_DIR/status-old"

# ---------------------------------------------------------------- A. 数据库被删
if [ ! -f "$STATUS" ]; then
    say "--- A. dpkg 数据库被删（status 不存在）---"
    say ""
    say "  这是最严重的情况：dpkg 不知道任何包的存在，"
    say "  Sileo / apt 全部无法工作。"
    say ""

    if [ -f "$STATUS_OLD" ]; then
        SZ=$(wc -c <"$STATUS_OLD" 2>/dev/null | tr -d ' ')
        NPKG=$(grep -c '^Package: ' "$STATUS_OLD" 2>/dev/null || echo 0)
        say "  ✓ 发现 status-old（$SZ 字节，$NPKG 个包记录）"
        say ""
        say "  status-old 是 dpkg 上次成功操作前写下的副本，"
        say "  用它恢复可以把数据库回滚到「上一次正常状态」。"
        say ""

        if [ "$DRY" = "1" ]; then
            say "  [dry-run] 会执行："
            say "     cp -p $STATUS_OLD $STATUS"
            say "     chmod 644 $STATUS && chown 0:0 $STATUS"
            say ""
            say "  status-old 里记录的前 5 个包："
            grep '^Package: ' "$STATUS_OLD" 2>/dev/null | head -5 | sed 's/^/      /'
            say ""
            exit 0
        fi

        # 如果 status 存在但是空文件，先备份
        if [ -e "$STATUS" ]; then
            B="$STATUS.broken.$(date '+%Y%m%d-%H%M%S')"
            cp -p "$STATUS" "$B" 2>/dev/null && say "  ✓ 现有（损坏的）status 已备份到 $B"
        fi

        if cp -p "$STATUS_OLD" "$STATUS" 2>/dev/null; then
            chmod 644 "$STATUS" 2>/dev/null || true
            chown 0:0 "$STATUS" 2>/dev/null || true
            say "  ✓ 已从 status-old 恢复"
        else
            say "  ✗ 恢复失败（权限？）"
            exit 1
        fi
        say ""

        # 恢复后继续走后面的 configure
    else
        say "  ✗ status 和 status-old 都不存在 —— 无法从本机恢复"
        say ""
        say "  为什么不能凭空重建："
        say "    dpkg 的 status 记录了每个包的名字、版本、文件清单、"
        say "    依赖关系、维护者脚本状态。这些信息只有 dpkg 自己写过，"
        say "    没有它就无法推断「装了什么、装到哪、怎么卸」。"
        say ""
        say "  正确的修复方式：重装越狱环境"
        say "    · Dopamine：Settings → Reinstall Jailbreak Environment"
        say "    · 或重新跑越狱工具的安装流程"
        say ""
        say "  用户数据不受影响（/var/mobile/Media 下都还在）。"
        say "  重装后需要重新安装 dsh 的 deb。"
        say ""
        say "  如果你有备份，把 status 文件拷回 $STATUS 再跑本脚本。"
        say ""
        exit 1
    fi
fi

# ---------------------------------------------------------------- 1. 当前状态
say "--- 1. 本包当前状态 ---"
CUR=$(awk -v p="$PKG" '
    BEGIN { inpkg = 0 }
    /^Package: / { inpkg = ($0 == "Package: " p) }
    inpkg && /^Status: / { print substr($0, 9); exit }' "$STATUS" 2>/dev/null)

if [ -z "$CUR" ]; then
    say "  （status 里没有 $PKG 的记录）"
    say ""
    say "  说明本包没装成功，或记录已被移除。"
    say "  这种情况不需要改 status —— 直接重新装 deb 即可。"
    say ""

    if [ -n "$DPKG_BIN" ]; then
        say "  顺便跑一次 dpkg --configure -a 看有没有其它问题："
        if [ "$DRY" = "1" ]; then
            say "     [dry-run] 跳过"
        else
            OUT=$("$DPKG_BIN" --configure -a 2>&1)
            RC=$?
            [ -n "$OUT" ] && printf '%s\n' "$OUT" | while read -r line; do say "      $line"; done
            say "      退出码: $RC"
        fi
    fi
    say ""
    exit 0
fi

say "  $PKG: $CUR"

case "$CUR" in
    "install ok installed")
        say "  ✓ 状态已经正常"
        say ""
        # 状态正常也检查一下 info/ 里的脚本还在不在
        if [ -f "$DPKG_DIR/info/$PKG.postinst" ] || [ -f "$DPKG_DIR/info/$PKG.prerm" ]; then
            say "  ✓ 维护者脚本在 info/ 里"
        else
            say "  ⚠ info/ 里没有本包的维护者脚本 —— 卸载时会报错"
            say "     建议重装一次 deb"
        fi
        say ""
        exit 0
        ;;
    *"half-configured"*)
        say "  ⚠ 半配置状态，需要修复" ;;
    *"half-installed"*)
        say "  ⚠ 半安装状态（解包没完成）—— 修完状态后建议重装 deb" ;;
    *)
        say "  ⚠ 状态异常，按半配置处理" ;;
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
    say "  ✓ 只有本包有问题"
fi
say ""

# ---------------------------------------------------------------- 3. 备份
BACKUP="$STATUS.bak.$(date '+%Y%m%d-%H%M%S')"
say "--- 3. 备份 ---"
if [ "$DRY" = "1" ]; then
    say "  [dry-run] 会备份到 $BACKUP"
else
    if cp -p "$STATUS" "$BACKUP" 2>/dev/null; then
        say "  ✓ $BACKUP"
    else
        say "  ✗ 备份失败 —— 为安全起见中止"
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
            print; exit
        }' "$STATUS" 2>/dev/null | sed 's/^/      /'
    say ""
    exit 0
fi

awk -v p="$PKG" '
    BEGIN { inpkg = 0; done = 0 }
    /^Package: / { inpkg = ($0 == "Package: " p); print; next }
    inpkg && !done && /^Status: / {
        print "Status: install ok installed"; done = 1; inpkg = 0; next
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
OLD_PKGS=$(grep -c '^Package: ' "$STATUS" 2>/dev/null || echo 0)
NEW_PKGS=$(grep -c '^Package: ' "$TMP" 2>/dev/null || echo 0)
say "  大小: $OLD_SIZE → $NEW_SIZE"
say "  包数: $OLD_PKGS → $NEW_PKGS"

FAIL=0
[ "$OLD_PKGS" = "$NEW_PKGS" ] || { say "  ✗ 包数量变了"; FAIL=1; }
grep -q "^Package: $PKG\$" "$TMP" 2>/dev/null || { say "  ✗ 找不到本包"; FAIL=1; }
NEW_CUR=$(awk -v p="$PKG" '
    BEGIN { inpkg = 0 }
    /^Package: / { inpkg = ($0 == "Package: " p) }
    inpkg && /^Status: / { print substr($0, 9); exit }' "$TMP" 2>/dev/null)
say "  本包新状态: ${NEW_CUR:-（空）}"
[ "$NEW_CUR" = "install ok installed" ] || { say "  ✗ 状态没改成预期值"; FAIL=1; }

DIFF=$((OLD_SIZE - NEW_SIZE)); [ "$DIFF" -lt 0 ] && DIFF=$((-DIFF))
if [ "$DIFF" -gt 64 ]; then
    say "  ✗ 大小变化 $DIFF 字节，超出预期"
    FAIL=1
fi

if [ "$FAIL" != "0" ]; then
    say ""
    say "  ✗ 校验未通过 —— 中止，原文件未动"
    rm -f "$TMP" 2>/dev/null || true
    exit 1
fi
say "  ✓ 校验通过"
say ""

# ---------------------------------------------------------------- 6. 替换
say "--- 6. 替换 status ---"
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
if [ -n "$DPKG_BIN" ]; then
    OUT=$("$DPKG_BIN" --configure -a 2>&1)
    RC=$?
    [ -n "$OUT" ] && printf '%s\n' "$OUT" | while read -r line; do say "  $line"; done
    say "  退出码: $RC"
    if [ "$RC" != "0" ]; then
        say ""
        say "  ⚠ 仍然失败。可能还有其它包有问题，或 postinst 本身报错。"
        say "    运行 sh check-dpkg.sh 看详细情况。"
    else
        say "  ✓ 配置完成"
    fi
else
    say "  （没有 dpkg 可执行文件，跳过）"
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
    say " 如果 Sileo 还是打不开，可以整库回滚到本次备份："
    say "     cp $BACKUP $STATUS"
    say "=================================================="
fi
say ""
say "备份文件: $BACKUP"
say "完整日志: $LOG"
say ""

exit 0
