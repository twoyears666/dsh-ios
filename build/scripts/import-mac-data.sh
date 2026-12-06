#!/bin/sh
# 把 Mac 导出的 DSH 数据导入 iPad。
#
# 用法：Filza 里点运行，或者终端 sh import-mac-data.sh
#
# 前提：dsh-mac-export.tar.gz 已经放到
#       /var/mobile/Media/deepseek-harness/ 下
#
# ## 顺序很重要：先杀内核，再动文件
#
# 内核把 workspace.json 之类缓存在内存里。如果内核还活着就替换
# 数据文件，它可能在退出时把内存里的旧状态写回去，覆盖掉刚导入的
# 内容 —— 表现就是「导入了但没生效」。
#
# 所以第一步就把内核停掉，之后才碰数据。
#
# ## 为什么不需要 node
#
# 工作区路径改写、projectKey 重算这些「算」的活，已经在 Mac 上由
# export-prepare.cjs 做完了 —— 压缩包里的 sessions/ 目录名、
# workspace.json 的路径、projcache 里的 cwd 全是 iPad 的样子。
# 设备端只负责解压和摆放。
#
# ## 安全
#
# · 直接覆盖 data/ 和 workspaces/，不产生 data-backup-xxx
#   导入的目的就是替换成 Mac 的数据，留旧数据只会混在一起
# · 杀进程按 argv 模式匹配，绝不对 pidfile 里的裸 PID 发信号

set -u

ROOT=/var/mobile/Media/deepseek-harness
DATA="$ROOT/data"
WS="$ROOT/workspaces"
TARBALL="$ROOT/dsh-mac-export.tar.gz"

KERNEL_ARGV="/var/jb/usr/lib/dsh/node_modules/@deepseek-ai/dsh/lib/bin.js"
LAUNCHER_ARGV="/var/jb/usr/bin/dsh web"

echo "=== 导入 Mac 的 DSH 数据 ==="
echo

# ---------------------------------------------------------------- 找包

if [ ! -f "$TARBALL" ]; then
    for c in "$ROOT"/dsh-mac-export*.tar.gz /var/mobile/Media/dsh-mac-export*.tar.gz; do
        [ -f "$c" ] && TARBALL="$c" && break
    done
fi

if [ ! -f "$TARBALL" ]; then
    echo "❌ 找不到 dsh-mac-export.tar.gz"
    echo
    echo "请先把它放到："
    echo "  $ROOT/"
    exit 1
fi

echo "压缩包: $TARBALL"
echo "大小:   $(du -h "$TARBALL" 2>/dev/null | cut -f1)"
echo

# ---------------------------------------------------------------- 检查内容

echo "检查归档内容…"
CONTENT=$(tar tzf "$TARBALL" 2>/dev/null | sed 's|^\./||' | cut -d/ -f1 | sort -u)
if [ -z "$CONTENT" ]; then
    echo "❌ 压缩包读不了（损坏或不完整）"
    exit 1
fi
echo "$CONTENT" | sed 's/^/  /'

if echo "$CONTENT" | grep -qx 'profiles'; then
    echo
    echo "⚠ 归档里含 profiles/（provider / API key 配置），为安全起见中止。"
    exit 1
fi

# 没有 workspaces/ 说明是旧版导出的 —— 那种包里的路径还是 Mac 的，
# 导入后必然「工作区不存在」。提前拦住。
if ! echo "$CONTENT" | grep -qx 'workspaces'; then
    echo
    echo "⚠ 这个包是旧版本导出的（没有 workspaces/ 目录）。"
    echo "  里面的工作区路径还是 Mac 的，导入后会「工作区不存在」。"
    echo "  请用新版 export-mac-to-ipad.sh 重新导出。"
    exit 1
fi

echo
echo "✅ 内容检查通过"
echo

# ---------------------------------------------------------------- 先停内核
#
# 必须在动数据之前。理由见文件头注释。

echo "停止旧内核…"
#
# 不能用 pgrep/pkill：设备上不一定装了 procps，命令不存在时
# `pkill ... || true` 会把失败吞掉 —— 看起来「杀过了」其实没杀。
# 之前就栽在这：脚本说停掉了，App 日志里却在「复用已有内核 1.0.0」，
# 于是界面还是旧状态、数据看着像没导入。
#
# 改成 ps 列进程 + 命令行匹配，纯 shell 解析。杀之前二次核对命令行，
# 绝不对 pidfile 里的裸 PID 发信号（那个 PID 可能过期，会误伤系统进程）。

list_procs() {
    ps ax 2>/dev/null && return 0
    ps -A 2>/dev/null && return 0
    ps -e 2>/dev/null && return 0
    ps 2>/dev/null && return 0
    return 1
}

if ! list_procs >/dev/null 2>&1; then
    echo "  ⚠ 没有可用的 ps，无法停内核"
    echo "    请手动重启设备后再打开 App"
else
    KPIDS=$(list_procs 2>/dev/null | grep -F "$KERNEL_ARGV" | grep -v grep | awk '{print $1}')
    LPIDS=$(list_procs 2>/dev/null | grep -F "$LAUNCHER_ARGV" | grep -v grep | awk '{print $1}')
    KILLED=0
    for p in $KPIDS $LPIDS; do
        [ -n "$p" ] || continue
        LINE=$(list_procs 2>/dev/null | awk -v pid="$p" '$1 == pid { print; exit }')
        case "$LINE" in
            *"$KERNEL_ARGV"*|*"$LAUNCHER_ARGV"*)
                kill -TERM "$p" 2>/dev/null && KILLED=$((KILLED + 1))
                ;;
        esac
    done

    # 等端口释放
    i=0
    while [ $i -lt 30 ]; do
        nc -z 127.0.0.1 3080 2>/dev/null || break
        i=$((i + 1))
        sleep 0.2
    done

    # 还在就上 KILL
    STILL=$(list_procs 2>/dev/null | grep -F "$KERNEL_ARGV" | grep -v grep | awk '{print $1}')
    for p in $STILL; do
        [ -n "$p" ] || continue
        LINE=$(list_procs 2>/dev/null | awk -v pid="$p" '$1 == pid { print; exit }')
        case "$LINE" in
            *"$KERNEL_ARGV"*) kill -9 "$p" 2>/dev/null && KILLED=$((KILLED + 1)) ;;
        esac
    done

    rm -f "$ROOT/config/kernel.pid" 2>/dev/null

    if nc -z 127.0.0.1 3080 2>/dev/null; then
        echo "  ⚠ 端口 3080 仍在监听，可能没杀干净"
        echo "    跑一下 dsh-restart-kernel.sh，或重启设备"
    elif [ "$KILLED" -gt 0 ]; then
        echo "  ✅ 已停止 $KILLED 个进程，端口已释放"
    else
        echo "  内核本来就没在跑"
    fi
fi

echo

# ---------------------------------------------------------------- 覆盖
#
# 直接覆盖，不做备份。
#
# 之前用 `[ -e "$DATA/$part" ]` 判断要不要备份，对空目录也成立 ——
# 全新安装本来就有空的 sessions/storages，于是白留一个
# data-backup-xxx，看着像装坏了。
#
# 现在干脆不备份：导入的目的就是替换成 Mac 的数据，
# 留旧数据反而会和导入的混在一起。真要保底，先自己拷一份再跑。

mkdir -p "$DATA" 2>/dev/null || true

# ---------------------------------------------------------------- 解压

TMP="$ROOT/.import-tmp.$$"
rm -rf "$TMP" 2>/dev/null
mkdir -p "$TMP" 2>/dev/null

echo "解压…"
if ! tar xzf "$TARBALL" -C "$TMP" 2>/dev/null; then
    echo "❌ 解压失败"
    echo "   可用空间: $(df -h "$ROOT" 2>/dev/null | tail -1 | awk '{print $4}')"
    rm -rf "$TMP" 2>/dev/null
    exit 1
fi

for part in sessions storages skills attachments; do
    [ -d "$TMP/$part" ] || continue
    rm -rf "$DATA/$part" 2>/dev/null
    if mv "$TMP/$part" "$DATA/$part" 2>/dev/null; then
        echo "  → data/$part"
    else
        echo "  ❌ 移动 $part 失败"
    fi
done

if [ -d "$TMP/workspaces" ]; then
    mkdir -p "$WS" 2>/dev/null
    for d in "$TMP/workspaces"/*; do
        [ -d "$d" ] || continue
        name=$(basename "$d")
        if [ -e "$WS/$name" ]; then
            echo "  → workspaces/$name（已存在，跳过）"
        else
            mv "$d" "$WS/$name" 2>/dev/null && echo "  → workspaces/$name"
        fi
    done
fi

[ -f "$TMP/MANIFEST.txt" ] && mv "$TMP/MANIFEST.txt" "$DATA/.import-manifest.txt" 2>/dev/null

# ---------------------------------------------------------------- 路径规范化
#
# ⚠ 这一步不做，会话会全部显示「未分组」。
#
# dsh 判定会话属于哪个工作区，比较的是：
#     realpath(header.cwd)  ===  workspace.path
# （源码 dsh-workspace：candidateMatches 用 sessionPaths.get(id)，
#   而 sessionPaths 存的是 realpathNormalize(header.cwd)；
#   工作区创建时也是 realpathNormalize(path) 后才存）
#
# iOS 上 /var 是指向 /private/var 的符号链接，所以：
#     /var/mobile/Media/...  →  /private/var/mobile/Media/...
#
# Mac 上导出的路径是 /var/mobile/...（没有 /private 前缀），
# 而设备上 dsh 自己建的工作区存的是 /private/var/mobile/...，
# 两个字符串不相等 → 会话被过滤掉 → 未分组。
#
# 所以这里用 pwd -P 让系统自己解析出真实路径，再替换。
# 不能硬编码 /private/var —— 换台设备/换个越狱环境可能不一样。
#
# 注意：**只改 workspace.json，不改会话 header 里的 cwd**。
# 会话目录名是按 header.cwd 的 projectKey 算的，header 改了目录名就对不上；
# 而 workspace 匹配那边本来就会对 header.cwd 做 realpath，所以不用改。

if [ -d "$WS" ] && [ -f "$DATA/storages/workspace.json" ]; then
    WSREAL=$(cd "$WS" 2>/dev/null && pwd -P)
    if [ -n "${WSREAL:-}" ] && [ "$WSREAL" != "$WS" ]; then
        echo
        echo "路径规范化（符号链接）…"
        echo "  $WS"
        echo "  → $WSREAL"
        # 用 | 作分隔符避开路径里的 /；先写临时文件再替换，避免写坏
        if sed "s|$WS|$WSREAL|g" "$DATA/storages/workspace.json" \
                > "$DATA/storages/workspace.json.tmp" 2>/dev/null \
           && [ -s "$DATA/storages/workspace.json.tmp" ]; then
            mv "$DATA/storages/workspace.json.tmp" "$DATA/storages/workspace.json"
            echo "  ✅ workspace.json 已改写成真实路径"
        else
            rm -f "$DATA/storages/workspace.json.tmp" 2>/dev/null
            echo "  ⚠ 改写失败，会话可能显示「未分组」"
        fi
    else
        echo
        echo "路径规范化：$WS 本身就是真实路径，无需改动"
    fi
fi
rm -rf "$TMP" 2>/dev/null
echo "✅ 解压完成"
echo

# ---------------------------------------------------------------- 清理

echo "清理 Mac 的会话锁…"
LOCKN=$(find "$DATA/sessions" -name 'session.lock' -type f 2>/dev/null | wc -l | tr -d ' ')
find "$DATA/sessions" -name 'session.lock' -type f -delete 2>/dev/null
echo "  删除 $LOCKN 个 .lock"

echo "修正属主…"
if chown -R 501:501 "$DATA" "$WS" 2>/dev/null; then
    echo "  ✅ 已设为 501:501"
else
    echo "  ⚠ chown 失败（可能不是 root）"
fi
echo

# ---------------------------------------------------------------- 自检
#
# 光说「完成」没用 —— 把磁盘上真实的状态打出来，出问题时一眼能看出
# 是路径没对上、还是会话没落地。

echo "=== 自检 ==="
echo "会话目录: $(find "$DATA/sessions" -mindepth 2 -maxdepth 2 -type d 2>/dev/null | wc -l | tr -d ' ') 个"
echo "工作区目录: $(find "$WS" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ') 个"

echo
echo "会话分组（应该是 --var-mobile-... 开头）："
if [ -d "$DATA/sessions" ]; then
    for g in "$DATA/sessions"/*; do
        [ -d "$g" ] || continue
        n=$(find "$g" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')
        echo "  $(basename "$g")  ($n 个会话)"
    done
fi

echo
echo "工作区列表："
if [ -d "$WS" ]; then
    for d in "$WS"/*; do
        [ -d "$d" ] && echo "  $(basename "$d")"
    done
fi

# 检查 workspace.json 里的路径是不是 iPad 的
if [ -f "$DATA/storages/workspace.json" ]; then
    echo
    if grep -q '/Users/' "$DATA/storages/workspace.json" 2>/dev/null; then
        echo "⚠ workspace.json 里还有 Mac 路径（/Users/...）—— 这个包是旧的"
        echo "  工作区会显示但点不进去。请用新版导出脚本重新导出。"
    else
        echo "✅ workspace.json 里的路径都是 iPad 的"
    fi
fi

# ---------------------------------------------------------------- 收尾
#
# 导入成功后把压缩包删掉，让 Media 下只剩 data/ 和 workspaces/，
# 和正常安装的样子一致。
#
# 只在自检通过时才删 —— 万一 workspace.json 里还是 Mac 路径，
# 说明这个包是旧的，留着包方便用户重新导。

CLEAN_OK=1
if [ -f "$DATA/storages/workspace.json" ]; then
    grep -q '/Users/' "$DATA/storages/workspace.json" 2>/dev/null && CLEAN_OK=0
fi
SESSN=$(find "$DATA/sessions" -mindepth 2 -maxdepth 2 -type d 2>/dev/null | wc -l | tr -d ' ')
[ "${SESSN:-0}" -gt 0 ] || CLEAN_OK=0

if [ "$CLEAN_OK" = "1" ]; then
    rm -f "$TARBALL" 2>/dev/null && echo
    echo "已删除压缩包（$TARBALL）"
    echo "Media 目录现在只剩 data/ 和 workspaces/"
else
    echo
    echo "⚠ 自检没完全通过，保留压缩包不动（方便重新导入）"
fi

echo
echo "=== 下一步：打开 DeepSeek Harness App ==="
echo
echo "App 启动时会拉起新内核，新内核重新扫描会话目录，"
echo "导入的会话就出现了。"
echo
echo "⚠ App 界面只有加载页（转圈 + 状态文字），没有重启按钮 ——"
echo "   把 App 切到前台即可；已在前台就切后台再切回来。"
