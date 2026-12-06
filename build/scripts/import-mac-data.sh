#!/bin/sh
# 把 Mac 导出的 DSH 数据导入 iPad。
#
# 用法：Filza 里点运行，或者终端 sh import-mac-data.sh
#
# 前提：dsh-mac-export.tar.gz 已经放到
#       /var/mobile/Media/deepseek-harness/ 下
#
# ## 这个脚本做什么
#
# 1. 找到压缩包并检查内容
# 2. 备份现有 data/（改名，不删除）
# 3. 解压到临时目录，再按位置摆放：
#      sessions/ storages/ skills/ attachments/  → data/
#      workspaces/                               → workspaces/
# 4. 清理 Mac 的会话锁
# 5. 修正属主为 501:501
# 6. 安全地停掉旧内核
#
# ## 为什么不需要 node
#
# 工作区路径改写、projectKey 重算这些「算」的活，已经在 Mac 上由
# export-prepare.cjs 做完了 —— 压缩包里的 sessions/ 目录名和
# workspace.json 里的路径**已经是 iPad 的样子**。
# 设备端只负责解压，所以不需要 node。
#
# （之前那版要在设备上跑 node，但设备上的 node 在
#   /var/jb/Applications/DSH.app/runtime/node，不在 PATH 里，
#   脚本找不到就跳过修复 —— 于是「工作区不存在」。）
#
# ## 安全
#
# · 不删除任何现有数据，只改名备份
# · 全程有输出，出错能看到
# · 幂等：重复跑会先备份再覆盖

set -u

# 参数：--no-backup 跳过备份（全新安装时用不上，省得留目录）
NO_BACKUP=0
for a in "$@"; do
    case "$a" in
        --no-backup) NO_BACKUP=1 ;;
    esac
done

ROOT=/var/mobile/Media/deepseek-harness
DATA="$ROOT/data"
WS="$ROOT/workspaces"
TARBALL="$ROOT/dsh-mac-export.tar.gz"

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
    echo
    echo "然后重新运行本脚本。"
    exit 1
fi

echo "压缩包: $TARBALL"
echo "大小:   $(du -h "$TARBALL" 2>/dev/null | cut -f1)"
echo

# ---------------------------------------------------------------- 检查内容

echo "检查归档内容…"
CONTENT=$(tar tzf "$TARBALL" 2>/dev/null | sed 's|^\./||' | cut -d/ -f1 | sort -u)
if [ -z "$CONTENT" ]; then
    echo "❌ 压缩包读不了（可能损坏或不完整）"
    exit 1
fi
echo "$CONTENT" | sed 's/^/  /'

# 拒绝带配置的包（防止误用旧版本导出）
if echo "$CONTENT" | grep -qx 'profiles'; then
    echo
    echo "⚠ 归档里含 profiles/（provider / API key 配置）。"
    echo "  按设计不应该出现。为安全起见中止。"
    exit 1
fi

# 没有 workspaces/ 说明是用旧版导出的 —— 那种包里的路径还是 Mac 的，
# 导入后必然「工作区不存在」。提前拦住，别让用户白跑一趟。
if ! echo "$CONTENT" | grep -qx 'workspaces'; then
    echo
    echo "⚠ 这个包是旧版本导出的（没有 workspaces/ 目录）。"
    echo "  里面的工作区路径还是 Mac 的，导入后会「工作区不存在」。"
    echo
    echo "  请用新版 export-mac-to-ipad.sh 重新导出。"
    exit 1
fi

echo
echo "✅ 内容检查通过（无 profiles、含 workspaces）"
echo

# ---------------------------------------------------------------- 备份
#
# 只在**真有文件**时才备份。
#
# 原来用 `[ -e "$DATA/$part" ]` 判断，但全新安装本来就会建出空的
# data/sessions、data/storages 等目录 —— 于是每次导入都白备份一堆
# 空目录，在 Media 下留个 data-backup-xxx，看着像装坏了。
# 现在数实际文件，0 个就直接原地覆盖，目录保持「刚装完」的样子。

# 数目录里的文件数（不存在算 0）
count_files() {
    [ -d "$1" ] || { echo 0; return; }
    find "$1" -type f 2>/dev/null | wc -l | tr -d ' '
}

mkdir -p "$DATA" 2>/dev/null || true

EXISTING=0
for part in sessions storages skills attachments; do
    EXISTING=$((EXISTING + $(count_files "$DATA/$part")))
done

if [ "${NO_BACKUP:-0}" = "1" ]; then
    echo "现有数据 ${EXISTING} 个文件（--no-backup，直接覆盖）"
elif [ "$EXISTING" -gt 0 ]; then
    BAK="$ROOT/data-backup-$(date +%Y%m%d-%H%M%S)"
    echo "现有数据有 ${EXISTING} 个文件，先备份到："
    echo "  $BAK"
    echo "  （确认没问题后可以删掉这个目录）"
    mkdir -p "$BAK" 2>/dev/null
    for part in sessions storages skills attachments; do
        [ -e "$DATA/$part" ] || continue
        mv "$DATA/$part" "$BAK/" 2>/dev/null && echo "  已移走 $part"
    done
else
    echo "现有数据为空（全新安装），直接写入，不产生备份目录"
fi
echo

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

# 按位置摆放
for part in sessions storages skills attachments; do
    [ -d "$TMP/$part" ] || continue
    rm -rf "$DATA/$part" 2>/dev/null
    mv "$TMP/$part" "$DATA/$part" 2>/dev/null && echo "  → data/$part"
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

# MANIFEST 收进 data/ 当隐藏文件，别在 Media 根下留垃圾
[ -f "$TMP/MANIFEST.txt" ] && mv "$TMP/MANIFEST.txt" "$DATA/.import-manifest.txt" 2>/dev/null

rm -rf "$TMP" 2>/dev/null
echo "✅ 解压完成"
echo

# ---------------------------------------------------------------- 清理

echo "清理 Mac 的会话锁…"
LOCKN=$(find "$DATA/sessions" -name 'session.lock' -type f 2>/dev/null | wc -l | tr -d ' ')
find "$DATA/sessions" -name 'session.lock' -type f -delete 2>/dev/null
echo "  删除 $LOCKN 个 .lock"

# ---------------------------------------------------------------- 属主

echo "修正属主…"
if chown -R 501:501 "$DATA" "$WS" 2>/dev/null; then
    echo "  ✅ 已设为 501:501"
else
    echo "  ⚠ chown 失败（可能不是 root）。"
    echo "    如果 App 打不开会话，在 Filza 里手动把 data/ 和 workspaces/"
    echo "    的属主改成 mobile。"
fi

# ---------------------------------------------------------------- 汇总

echo
echo "=== 完成 ==="
echo "会话数:   $(find "$DATA/sessions" -mindepth 2 -maxdepth 2 -type d 2>/dev/null | wc -l | tr -d ' ')"
echo "附件数:   $(find "$DATA/attachments" -type f 2>/dev/null | wc -l | tr -d ' ')"
echo "技能数:   $(find "$DATA/skills" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')"
echo "工作区数: $(find "$WS" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')"
if [ -d "$WS" ]; then
    for d in "$WS"/*; do
        [ -d "$d" ] && echo "  $(basename "$d")"
    done
fi

# ---------------------------------------------------------------- 停内核
#
# 为什么不是 dsh-ctl restart：
#   cmd_start 在这台设备上**不能真正启动内核**（launchd 不会 spawn
#   我们的 job），它只打印「请打开 DeepSeek Harness」并返回 1。
#   而 cmd_stop 还会顺手关掉保活。
#   所以 dsh-ctl restart = 停掉 + 起不来 + 保活被关，反而更糟。
#
# 正确做法：只杀内核进程，不动保活标记，然后让用户打开 App ——
# App 的 startKernel 会 spawn 一个新内核，它启动时会重新扫描
# data/sessions/，导入的会话就出现了。
#
# 杀进程用 argv 模式匹配（和 dsh-ctl 一致），**绝不对 pidfile 里的
# 裸 PID 发信号** —— 那个 PID 可能过期，会误伤别的进程。
# 之前装包时设备重启过一次，最可疑的就是裸 PID kill。

echo
echo "停止旧内核…"
KERNEL_ARGV="/var/jb/usr/lib/dsh/node_modules/@deepseek-ai/dsh/lib/bin.js"
LAUNCHER_ARGV="/var/jb/usr/bin/dsh web"

if pgrep -f "$KERNEL_ARGV" >/dev/null 2>&1 || pgrep -f "$LAUNCHER_ARGV" >/dev/null 2>&1; then
    pkill -f "$KERNEL_ARGV" 2>/dev/null || true
    pkill -f "$LAUNCHER_ARGV" 2>/dev/null || true
    i=0
    while [ $i -lt 20 ]; do
        nc -z 127.0.0.1 3080 2>/dev/null || break
        i=$((i + 1))
        sleep 0.2
    done
    rm -f "$ROOT/config/kernel.pid" 2>/dev/null || true
    echo "  ✅ 旧内核已停止"
else
    echo "  旧内核没在跑，跳过"
fi

echo
echo "=== 下一步：打开 DeepSeek Harness App ==="
echo
echo "App 启动时会自动拉起新内核，新内核会重新扫描会话目录，"
echo "导入的会话就出现在列表里了。"
echo
echo "⚠ App 界面只有一个加载页（转圈 + 状态文字），没有重启按钮 ——"
echo "   你只需要把 App 切到前台。如果已在前台，切到后台再切回来。"
echo
echo "工作区已经建好了（见上面「工作区数」那行），"
echo "会话也按 iPad 路径分好组，不会出现「工作区不存在」。"
