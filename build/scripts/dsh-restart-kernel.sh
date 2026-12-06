#!/bin/sh
# dsh-restart-kernel —— 真正把内核停掉，让 App 重新拉起一个干净的。
#
# ## 为什么需要这个
#
# 内核是 App 用 posix_spawn 起的、detached 的进程，App 退出它也不死。
# App 每次启动会先看 pidfile：如果那个 pid 还活着、且版本号相同，
# 就直接**复用**它 —— 不会重新读数据目录。
#
# 所以往 data/ 里放了新会话、改了 workspace.json 之后，光「打开 App」
# 是不够的：老内核还在，内存里是旧状态，界面自然还是空的。
#
# 而 `dsh-ctl restart` 也不管用：它的 cmd_start 在这台设备上不能真正
# 启动内核（launchd 不 spawn 我们的 job），只会打印「请打开 App」。
#
# ## 为什么不用 pkill
#
# 设备上不一定有 pgrep / pkill（procps 没装就没有）。命令不存在时
# `pkill ... || true` 会把失败吞掉，看起来「杀过了」其实没杀 ——
# 之前就是这个坑：脚本说停掉了，App 日志里却在「复用已有内核」。
#
# 这里改成用 ps 列进程、按命令行匹配，纯 shell 解析，不依赖 procps。
#
# ## 安全
#
# 杀之前**核对命令行**：只有确实包含本移植版内核路径的进程才杀。
# 绝不对 pidfile 里的裸 PID 直接发信号 —— 那个 PID 可能过期，
# 会误伤 SpringBoard 之类的系统进程（之前设备重启过，最可疑就是这个）。
#
# 用法：sh dsh-restart-kernel.sh

set -u

ROOT=/var/mobile/Media/deepseek-harness
PIDFILE="$ROOT/config/kernel.pid"
PATTERN="dsh/lib/bin.js"
LAUNCHER="usr/bin/dsh web"

echo "=== 停止 dsh 内核 ==="
echo

# ---------------------------------------------------------------- 列进程

# iOS 的 ps 是 BSD 风格。不同版本参数支持不一样，逐个试。
list_procs() {
    ps ax 2>/dev/null && return 0
    ps -A 2>/dev/null && return 0
    ps -e 2>/dev/null && return 0
    ps 2>/dev/null && return 0
    return 1
}

if ! list_procs >/dev/null 2>&1; then
    echo "❌ 连 ps 都用不了，无法定位内核进程"
    echo "   手动办法：重启设备（内核不会自启，App 打开时会重新拉起）"
    exit 1
fi

# 找出所有匹配的 pid（内核本体 + web 启动器）
PIDS=$(list_procs 2>/dev/null | grep -F "$PATTERN" | grep -v grep | awk '{print $1}')
LPIDS=$(list_procs 2>/dev/null | grep -F "$LAUNCHER" | grep -v grep | awk '{print $1}')

ALL="$PIDS
$LPIDS"

echo "pidfile: $(cat "$PIDFILE" 2>/dev/null || echo '不存在')"
echo "匹配到的进程:"
FOUND=0
for p in $ALL; do
    [ -n "$p" ] || continue
    FOUND=$((FOUND + 1))
    # 打印该进程的命令行，方便确认
    CMD=$(list_procs 2>/dev/null | awk -v pid="$p" '$1 == pid { $1=""; $2=""; $3=""; $4=""; sub(/^ +/, ""); print; exit }')
    echo "  pid $p: $(echo "$CMD" | cut -c1-120)"
done

if [ "$FOUND" = "0" ]; then
    echo "  没有（内核本来就没在跑）"
    rm -f "$PIDFILE" 2>/dev/null
    echo
    echo "✅ 无需操作。打开 App 就会起一个新内核，它会读最新的数据。"
    exit 0
fi

# ---------------------------------------------------------------- 杀

echo
echo "停止中…"
for p in $ALL; do
    [ -n "$p" ] || continue
    # 二次核对：这个 pid 的命令行里必须真的有我们的路径
    LINE=$(list_procs 2>/dev/null | awk -v pid="$p" '$1 == pid { print; exit }')
    case "$LINE" in
        *"$PATTERN"*|*"$LAUNCHER"*) ;;
        *) echo "  跳过 pid $p（命令行不匹配，可能是别的进程）"; continue ;;
    esac
    kill -TERM "$p" 2>/dev/null && echo "  → TERM pid $p" || echo "  ⚠ TERM pid $p 失败"
done

# 等端口释放
i=0
while [ $i -lt 30 ]; do
    nc -z 127.0.0.1 3080 2>/dev/null || break
    i=$((i + 1))
    sleep 0.2
done

# 还在的话上 KILL
STILL=$(list_procs 2>/dev/null | grep -F "$PATTERN" | grep -v grep | awk '{print $1}')
if [ -n "$STILL" ]; then
    echo "  还活着，用 KILL:"
    for p in $STILL; do
        LINE=$(list_procs 2>/dev/null | awk -v pid="$p" '$1 == pid { print; exit }')
        case "$LINE" in
            *"$PATTERN"*) kill -9 "$p" 2>/dev/null && echo "    → KILL pid $p" ;;
        esac
    done
    sleep 1
fi

rm -f "$PIDFILE" 2>/dev/null
echo "  已删除 pidfile"

# ---------------------------------------------------------------- 结果

echo
echo "=== 结果 ==="
if nc -z 127.0.0.1 3080 2>/dev/null; then
    echo "⚠ 端口 3080 仍在监听 —— 可能没杀干净"
    echo "  再跑一次本脚本，或重启设备"
else
    echo "✅ 端口 3080 已释放，内核已停"
    echo
    echo "现在打开 DeepSeek Harness App（或切到后台再切回来）。"
    echo "App 会发现没有内核，拉起一个新的 —— 新内核启动时会重新"
    echo "扫描 data/sessions/ 和 data/storages/，导入的数据就出现了。"
fi
echo
echo "已装版本: $(cat /var/jb/usr/lib/dsh/VERSION 2>/dev/null || echo 取不到)"
