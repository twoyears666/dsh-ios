#!/bin/sh
#
# remove-broken-pkg.sh —— 从 dpkg 数据库里移除「坏掉的包」
#
# 场景：某个包卡在 install ok half-configured / half-installed，
# 导致 Sileo 打不开、apt 全挂，而它本身又修不好（比如文件已残缺）。
# 这时可以把它从 dpkg 数据库里摘掉，让包管理器恢复工作。
#
# 用法：
#     sh remove-broken-pkg.sh                     # 列出所有坏包（只读）
#     sh remove-broken-pkg.sh <包名>              # 预览：会做什么（只读）
#     sh remove-broken-pkg.sh <包名> --apply      # 真的移除
#     sh remove-broken-pkg.sh <包名> --apply --purge   # 同时删掉它的文件
#
# ┌──────────────────────────────────────────────────────────────┐
# │ 防误删的三道闸                                                │
# ├──────────────────────────────────────────────────────────────┤
# │ 1. 只允许移除**状态不正常**的包。                             │
# │    状态是 install ok installed 的健康包，本脚本一律拒绝。      │
# │ 2. 关键包永不删除（dpkg / apt / Sileo / 越狱基础组件 …）。     │
# │    即使它状态坏了也不删 —— 删了包管理器就彻底没救了。          │
# │ 3. 默认只预览，必须显式加 --apply 才真正修改。                 │
# │    而且会先把 status 和 info/ 备份到带时间戳的文件。           │
# └──────────────────────────────────────────────────────────────┘
#
# 默认**不删已安装的文件**（只从数据库摘除记录）。要删文件加 --purge。
#

LOG_DIR=/var/mobile/Media/deepseek-harness/logs
LOG="$LOG_DIR/dpkg-remove.log"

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

# 关键包黑名单：这些删了包管理器/越狱环境就废了，一律拒绝
is_critical() {
    case "$1" in
        dpkg|dpkg-dev|apt|apt-utils|libapt-pkg*|libapt-inst*) return 0 ;;
        sileo|zebra|cydia|installer|trollstore*) return 0 ;;
        firmware|base|bash|zsh|coreutils|shell-cmds|uikittools) return 0 ;;
        diskdev-cmds|file-cmds|system-cmds|sed|grep|findutils) return 0 ;;
        ellekit|libhooker|substrate*|mobilesubstrate|preferenceloader) return 0 ;;
        libc*|launchctl|uikit*) return 0 ;;
        *)
            # 名字里带这些关键词的一律当关键包
            case "$1" in
                *dpkg*|*apt*|*sileo*|*zebra*|*ellekit*|*substrate*) return 0 ;;
            esac
            return 1 ;;
    esac
}

# 从 status 里读某个包的 Status 字段
pkg_status() {
    awk -v p="$1" '
        BEGIN { inpkg = 0 }
        /^Package: / { inpkg = ($0 == "Package: " p) }
        inpkg && /^Status: / { print substr($0, 9); exit }' "$2" 2>/dev/null
}

DPKG_DIR=$(find_dpkg_root)
DPKG_BIN=$(find_dpkg_bin)

say "=================================================="
say " 移除坏包   $(date '+%Y-%m-%d %H:%M:%S')"
say "=================================================="
say ""

if [ -z "$DPKG_DIR" ]; then
    say "✗ 找不到 dpkg 数据库目录"
    say "  （/var/jb/var/lib/dpkg 和 /var/lib/dpkg 都没有）"
    say "  越狱环境本身损坏，先重装越狱环境。"
    say ""
    exit 1
fi

STATUS="$DPKG_DIR/status"
say "dpkg 数据库: $DPKG_DIR"
say "dpkg 可执行: ${DPKG_BIN:-（找不到）}"
say ""

if [ ! -f "$STATUS" ]; then
    say "✗ status 不存在 —— 数据库被删了"
    say "  先用 fix-dpkg.sh 从 status-old 恢复，再谈移除。"
    say ""
    exit 1
fi

# ---------------------------------------------------------------- 无参数：列坏包
if [ $# -eq 0 ]; then
    say "--- 当前状态不正常的包 ---"
    say ""
    LIST=$(awk '
        /^Package: / { pkg = substr($0, 10) }
        /^Status: /  {
            st = substr($0, 9)
            if (st != "install ok installed" && st !~ /^deinstall ok config-files/) {
                printf "%s\t%s\n", pkg, st
            }
        }' "$STATUS" 2>/dev/null)

    if [ -z "$LIST" ]; then
        say "  ✓ 没有坏包，不需要移除任何东西"
        say ""
        exit 0
    fi

    printf '%s\n' "$LIST" | while IFS='	' read -r pkg st; do
        mark="  "
        if is_critical "$pkg"; then
            mark="🔒"
        fi
        say "$mark $pkg"
        say "     $st"
    done
    say ""
    say "🔒 = 关键包，本脚本拒绝移除（删了包管理器就废了）"
    say ""
    say "预览某个包会被怎么处理："
    say "     sh remove-broken-pkg.sh <包名>"
    say "确认无误后真正执行："
    say "     sh remove-broken-pkg.sh <包名> --apply"
    say ""
    exit 0
fi

# ---------------------------------------------------------------- 指定包
PKG="$1"
APPLY=0
PURGE=0
shift
for a in "$@"; do
    case "$a" in
        --apply)  APPLY=1 ;;
        --purge)  PURGE=1 ;;
        --yes)    APPLY=1 ;;
        *) say "⚠ 忽略未知参数: $a" ;;
    esac
done

say "目标包: $PKG"
say ""

# 闸 1：包必须存在于 status
CUR=$(pkg_status "$PKG" "$STATUS")
if [ -z "$CUR" ]; then
    say "✗ status 里没有这个包：$PKG"
    say "  拼写检查一下。列出所有包："
    say "     grep '^Package: ' $STATUS"
    say ""
    exit 1
fi
say "当前状态: $CUR"

# 闸 2：只允许移除「坏掉」的包
case "$CUR" in
    "install ok installed")
        say ""
        say "✗ 拒绝执行：这个包状态**正常**（install ok installed）"
        say ""
        say "  本工具只用于移除坏包。移除健康包请用："
        say "     ${DPKG_BIN:-dpkg} --remove $PKG"
        say ""
        say "  这样 dpkg 才能正确执行卸载流程、清理依赖。"
        say "  直接改数据库会留下孤儿文件，比现在更糟。"
        say ""
        exit 1
        ;;
    "deinstall ok config-files")
        say ""
        say "✓ 这个包已经只剩配置文件记录（deinstall ok config-files）"
        say "  不需要移除，也不会阻塞 dpkg。"
        say ""
        exit 0
        ;;
    *"half-configured"*|*"half-installed"*|*"unpacked"*|*"triggers"*)
        say "→ 状态不正常，可以移除" ;;
    *)
        say "→ 状态异常（$CUR），按坏包处理" ;;
esac
say ""

# 闸 3：关键包永不删除
if is_critical "$PKG"; then
    say "🔒 拒绝执行：这是**关键包**"
    say ""
    say "  删掉它会让包管理器或越狱环境彻底无法工作，"
    say "  到时候连修复工具都装不了 —— 比现在严重得多。"
    say ""
    say "  关键包（含关键词）包括："
    say "     dpkg / apt / sileo / zebra / ellekit / substrate /"
    say "     preferenceloader / firmware / base / bash / coreutils …"
    say ""
    say "  如果确实是它坏了，正确做法是重装越狱环境："
    say "     Dopamine → Settings → Reinstall Jailbreak Environment"
    say ""
    exit 1
fi

# 显示这个包会涉及什么
say "--- 这个包的情况 ---"
LISTFILE="$DPKG_DIR/info/$PKG.list"
if [ -f "$LISTFILE" ]; then
    N=$(wc -l <"$LISTFILE" 2>/dev/null | tr -d ' ')
    say "  文件清单: $LISTFILE ($N 个文件)"
    say "  前 10 个:"
    head -10 "$LISTFILE" 2>/dev/null | sed 's/^/      /'
    [ "$N" -gt 10 ] && say "      …（还有 $((N - 10)) 个）"
else
    say "  文件清单: 不存在（info/$PKG.list）"
    N=0
fi

say ""
say "  维护者脚本:"
FOUND=0
for ext in preinst postinst prerm postrm; do
    if [ -f "$DPKG_DIR/info/$PKG.$ext" ]; then
        say "      ✓ $PKG.$ext"
        FOUND=1
    fi
done
[ "$FOUND" = "0" ] && say "      （没有）"
say ""

# ---------------------------------------------------------------- 预览 / 执行
say "--- 将要做什么 ---"
say "  1. 备份 status 到 status.bak.<时间戳>"
say "  2. 从 status 里删除 $PKG 的整段记录"
say "  3. 把 info/$PKG.* 移到 info/removed.<时间戳>/"
if [ "$PURGE" = "1" ]; then
    say "  4. ⚠ 删除清单里的 $N 个文件（--purge）"
else
    say "  4. 保留已安装的文件（不加 --purge 就不删）"
fi
say ""

if [ "$APPLY" != "1" ]; then
    say "=================================================="
    say " 这是**预览**，什么都没改。"
    say ""
    say " 确认无误后执行："
    say "     sh remove-broken-pkg.sh $PKG --apply"
    [ "$PURGE" = "1" ] && say "     （--purge 会删文件，慎用）"
    say "=================================================="
    say ""
    exit 0
fi

# 需要 root
UID_NOW=$(id -u 2>/dev/null || echo 9999)
if [ "$UID_NOW" != "0" ]; then
    say "✗ 需要 root 才能修改 $STATUS"
    say "  在 Filza 里请用「以 root 运行」。"
    say ""
    exit 1
fi

TS=$(date '+%Y%m%d-%H%M%S')
say "--- 开始执行 ---"

# 1. 备份 status
BACKUP="$STATUS.bak.$TS"
if cp -p "$STATUS" "$BACKUP" 2>/dev/null; then
    say "  ✓ 备份 status → $BACKUP"
else
    say "  ✗ 备份失败，中止"
    exit 1
fi

# 2. 从 status 删除该包
TMP="$STATUS.rm.$$"
awk -v p="$PKG" '
    /^Package: / {
        inpkg = ($0 == "Package: " p)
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
    say "  ✗ 生成的新 status 是空的，中止（原文件未动）"
    rm -f "$TMP" 2>/dev/null || true
    exit 1
fi

OLD_N=$(grep -c '^Package: ' "$STATUS" 2>/dev/null || echo 0)
NEW_N=$(grep -c '^Package: ' "$TMP" 2>/dev/null || echo 0)
say "  包数量: $OLD_N → $NEW_N"

# 必须正好少 1 个
if [ "$NEW_N" != "$((OLD_N - 1))" ]; then
    say "  ✗ 包数量变化不对（预期少 1 个），中止"
    rm -f "$TMP" 2>/dev/null || true
    exit 1
fi

if grep -q "^Package: $PKG\$" "$TMP" 2>/dev/null; then
    say "  ✗ 新 status 里居然还有这个包，中止"
    rm -f "$TMP" 2>/dev/null || true
    exit 1
fi

if mv "$TMP" "$STATUS" 2>/dev/null; then
    chmod 644 "$STATUS" 2>/dev/null || true
    chown 0:0 "$STATUS" 2>/dev/null || true
    say "  ✓ 已从 status 移除 $PKG"
else
    say "  ✗ 替换失败，从备份恢复"
    cp -p "$BACKUP" "$STATUS" 2>/dev/null || true
    rm -f "$TMP" 2>/dev/null || true
    exit 1
fi

# 3. 归档 info/ 里的文件
ARCH="$DPKG_DIR/info/removed.$TS"
if mkdir -p "$ARCH" 2>/dev/null; then
    MOVED=0
    for f in "$DPKG_DIR/info/$PKG".*; do
        [ -e "$f" ] || continue
        mv "$f" "$ARCH/" 2>/dev/null && MOVED=$((MOVED+1))
    done
    say "  ✓ 归档 $MOVED 个 info 文件到 $ARCH"
else
    say "  ⚠ 无法创建归档目录，info 文件留在原处（不影响 dpkg 工作）"
fi

# 4. 可选：删文件
if [ "$PURGE" = "1" ]; then
    if [ -f "$LISTFILE" ]; then
        say ""
        say "  ⚠ 删除清单里的文件（--purge）"
        DEL=0
        while IFS= read -r f; do
            [ -n "$f" ] || continue
            case "$f" in
                /*) ;;
                *) continue ;;
            esac
            # 保护：绝不删这些目录本身
            case "$f" in
                /|/var|/var/jb|/var/jb/usr|/var/jb/usr/bin|/var/jb/usr/lib) continue ;;
                /var/mobile|/var/mobile/Media|/var/mobile/Media/deepseek-harness) continue ;;
            esac
            if [ -f "$f" ] || [ -L "$f" ]; then
                rm -f "$f" 2>/dev/null && DEL=$((DEL+1))
            fi
        done <"$LISTFILE"
        say "  已删除 $DEL 个文件"
    fi
fi

# 5. 收尾
say ""
say "--- 收尾 ---"
if [ -n "$DPKG_BIN" ]; then
    OUT=$("$DPKG_BIN" --audit 2>&1)
    if [ -n "$OUT" ]; then
        say "  ⚠ dpkg --audit 仍有报告："
        printf '%s\n' "$OUT" | while read -r line; do say "      $line"; done
        say ""
        say "  可能还有其它坏包。运行："
        say "     sh remove-broken-pkg.sh"
    else
        say "  ✓ dpkg --audit 干净"
    fi
fi

say ""
say "=================================================="
say " 已移除 $PKG ✓"
say ""
say " 现在打开 Sileo 试试。"
if [ "$PURGE" != "1" ]; then
    say " 它的文件还留在磁盘上（没加 --purge）。"
fi
say ""
say " 如果装错了，可以从备份整体回滚："
say "     cp $BACKUP $STATUS"
say "=================================================="
say ""
say "备份: $BACKUP"
say "归档: $ARCH"
say "日志: $LOG"
say ""

exit 0
