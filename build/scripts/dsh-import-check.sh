#!/bin/sh
# dsh-import-check —— 导入后自检：看设备上到底发生了什么。
#
# 用法：Filza 里点运行，或终端 sh dsh-import-check.sh
#
# 输出会写到 Media 下的 dsh-import-check.txt，方便直接发给别人看。

set -u

ROOT=/var/mobile/Media/deepseek-harness
DATA="$ROOT/data"
WS="$ROOT/workspaces"
OUT="$ROOT/dsh-import-check.txt"

# 同时打到屏幕和文件
exec > "$OUT" 2>&1

echo "=== dsh 导入自检 ==="
echo "时间: $(date '+%Y-%m-%d %H:%M:%S')"
echo

# ---------------------------------------------------------------- 内核

echo "--- 内核 ---"
if nc -z 127.0.0.1 3080 2>/dev/null; then
    echo "端口 3080: 在监听（内核活着）"
else
    echo "端口 3080: 没监听（内核没起来）"
fi

# 不用 pgrep：设备上不一定有 procps，命令不存在时会误报「没有」
PROCS=$(ps ax 2>/dev/null || ps -A 2>/dev/null || ps -e 2>/dev/null || ps 2>/dev/null)
KP=$(echo "$PROCS" | grep -F 'dsh/lib/bin.js' | grep -v grep | awk '{print $1}')
if [ -n "$KP" ]; then
    echo "内核进程: 有"
    echo "$KP" | head -3 | sed 's/^/  pid /'
else
    echo "内核进程: 没有"
fi
echo "pidfile: $(cat "$ROOT/config/kernel.pid" 2>/dev/null || echo '不存在')"
echo "启动器进程: $(echo "$PROCS" | grep -F 'usr/bin/dsh web' | grep -v grep | wc -l | tr -d ' ') 个"

echo "已装版本: $(cat /var/jb/usr/lib/dsh/VERSION 2>/dev/null || echo 取不到)"
echo

# ---------------------------------------------------------------- 目录

echo "--- Media 根目录 ---"
ls -la "$ROOT" 2>/dev/null | head -20
echo

echo "--- data/ ---"
ls -la "$DATA" 2>/dev/null | head -20
echo

echo "--- workspaces/ ---"
ls -la "$WS" 2>/dev/null | head -20
echo

# ---------------------------------------------------------------- 会话

echo "--- 会话 ---"
if [ -d "$DATA/sessions" ]; then
    echo "分组数: $(find "$DATA/sessions" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')"
    echo "会话数: $(find "$DATA/sessions" -mindepth 2 -maxdepth 2 -type d 2>/dev/null | wc -l | tr -d ' ')"
    echo "日志文件: $(find "$DATA/sessions" -name 'session.v*.jsonl*' 2>/dev/null | wc -l | tr -d ' ')"
    echo
    echo "各分组："
    for g in "$DATA/sessions"/*; do
        [ -d "$g" ] || continue
        n=$(find "$g" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')
        echo "  $(basename "$g")  ($n)"
    done
    echo
    echo "抽一个会话文件看大小："
    find "$DATA/sessions" -name 'session.v*.jsonl*' 2>/dev/null | head -3 | while read -r f; do
        ls -l "$f" 2>/dev/null | awk '{print "  "$5" bytes  "$NF}'
    done
else
    echo "没有 sessions 目录"
fi
echo

# ---------------------------------------------------------------- 注册表

echo "--- storages/ ---"
ls -la "$DATA/storages" 2>/dev/null
echo

if [ -f "$DATA/storages/workspace.json" ]; then
    echo "workspace.json 大小: $(wc -c < "$DATA/storages/workspace.json" 2>/dev/null | tr -d ' ') 字节"
    echo "里面的路径："
    grep -o '"path": *"[^"]*"' "$DATA/storages/workspace.json" 2>/dev/null | head -12 | sed 's/^/  /'
    echo
    if grep -q '/Users/' "$DATA/storages/workspace.json" 2>/dev/null; then
        echo "⚠ 还有 Mac 路径"
    else
        echo "✅ 没有 Mac 路径"
    fi
    echo
    echo "unit / initialized:"
    grep -oE '"(name|version|initialized)": *[^,}]*' "$DATA/storages/workspace.json" 2>/dev/null | head -5 | sed 's/^/  /'
else
    echo "⚠ 没有 workspace.json"
fi
echo

# ---------------------------------------------------------------- 日志（关键）

echo "--- 内核日志（最近 60 行）---"
LOGDIR="$ROOT/logs"
if [ -d "$LOGDIR" ]; then
    LATEST=$(ls -t "$LOGDIR"/*.log 2>/dev/null | head -1)
    if [ -n "${LATEST:-}" ]; then
        echo "文件: $LATEST"
        tail -60 "$LATEST" 2>/dev/null
    else
        echo "logs/ 里没有 .log 文件，列一下目录："
        ls -la "$LOGDIR" 2>/dev/null | head
    fi
else
    echo "没有 logs 目录"
fi
echo

# ---------------------------------------------------------------- 真实位置
#
# 关键排查点：dsh 到底把工作区注册表写在哪儿。
# `storages` 这个目录名在 dsh 代码里搜不到（全包 asar 0 命中），
# 所以不能假设它一定在 $DATA/storages 下。
# 这里全盘找一遍所有可能的位置。

echo "--- 全盘搜工作区注册表 ---"
find /var/mobile -maxdepth 6 -name 'workspace*.json' 2>/dev/null | head -10 | while read -r f; do
    echo "  $f  ($(wc -c < "$f" 2>/dev/null | tr -d ' ') 字节)"
done
echo

echo "--- 搜所有含 workspaces 表的 json ---"
find /var/mobile -maxdepth 6 -name '*.json' -size -2M 2>/dev/null | head -200 | while read -r f; do
    if grep -q '"workspaces"' "$f" 2>/dev/null; then
        echo "  $f"
    fi
done
echo

echo "--- dsh 数据目录候选 ---"
for d in \
    /var/mobile/Media/deepseek-harness \
    /var/mobile/Media/deepseek-harness/data \
    /var/mobile/Media/deepseek-harness/config \
    /var/mobile/.dsh \
    /var/jb/var/mobile/.dsh \
    /var/root/.dsh; do
    if [ -d "$d" ]; then
        echo "  $d  →  $(find "$d" -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ') 个子目录"
        ls "$d" 2>/dev/null | head -8 | sed 's/^/      /'
    fi
done
echo

# ---------------------------------------------------------------- 属主

echo "--- 属主检查 ---"
ls -ld "$DATA" "$DATA/sessions" "$DATA/storages" "$WS" 2>/dev/null
echo
echo "抽一个会话文件的属主："
find "$DATA/sessions" -name 'session.v*.jsonl*' 2>/dev/null | head -1 | while read -r f; do
    ls -l "$f" 2>/dev/null
done

echo
echo "=== 自检结束 ==="
echo "结果已写入: $OUT"
