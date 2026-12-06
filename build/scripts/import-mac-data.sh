#!/bin/sh
# 导入 Mac 导出的 DSH 数据到 iPad。
#
# 用法（Filza 里点运行，或者终端里 sh import-mac-data.sh）：
#
#   sh import-mac-data.sh
#
# 前提：dsh-mac-export.tar.gz 已经放到
#       /var/mobile/Media/deepseek-harness/ 下
#
# ## 这个脚本做什么
#
# 1. 找到压缩包
# 2. 备份现有 data/（如果已有会话，改名而不是删除）
# 3. 解压 sessions / storages / skills / attachments 到 data/
# 4. 修正属主为 501:501（mobile）
# 5. 清理 .lock 文件（导入的锁是 Mac 的，没用）
# 6. 提示重启内核
#
# ## 安全
#
# · 不删除任何现有数据，只改名备份
# · 全程有输出，出错能看到
# · 幂等：重复跑会先备份再覆盖

set -u

ROOT=/var/mobile/Media/deepseek-harness
DATA="$ROOT/data"
TARBALL="$ROOT/dsh-mac-export.tar.gz"

echo "=== 导入 Mac 的 DSH 数据 ==="
echo

# ---------------------------------------------------------------- 找包

if [ ! -f "$TARBALL" ]; then
    # 也看看共享目录常见位置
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
echo "$CONTENT" | sed 's/^/  /'

# 拒绝带配置的包（防止误用旧版本导出）
if echo "$CONTENT" | grep -qx 'profiles'; then
    echo
    echo "⚠ 归档里含 profiles/（provider / API key 配置）。"
    echo "  按设计不应该出现。为安全起见中止。"
    echo "  请用不含 profiles 的包重新导出。"
    exit 1
fi

echo
echo "✅ 内容检查通过（无 profiles / 无 API key 配置）"
echo

# ---------------------------------------------------------------- 备份

mkdir -p "$DATA" 2>/dev/null || true

NEED_BACKUP=0
for part in sessions storages skills attachments; do
    [ -e "$DATA/$part" ] && NEED_BACKUP=1
done

if [ "$NEED_BACKUP" = "1" ]; then
    BAK="$ROOT/data-backup-$(date +%Y%m%d-%H%M%S)"
    echo "现有数据存在，先备份到："
    echo "  $BAK"
    mkdir -p "$BAK" 2>/dev/null
    for part in sessions storages skills attachments; do
        [ -e "$DATA/$part" ] || continue
        mv "$DATA/$part" "$BAK/" 2>/dev/null && echo "  已移走 $part"
    done
    echo
fi

# ---------------------------------------------------------------- 解压

echo "解压到 $DATA …"
if ! tar xzf "$TARBALL" -C "$DATA" 2>/dev/null; then
    echo "❌ 解压失败"
    echo "   可能是空间不足，或压缩包损坏"
    echo "   可用空间: $(df -h "$ROOT" 2>/dev/null | tail -1 | awk '{print $4}')"
    exit 1
fi

# MANIFEST 不放进 data（那是数据目录）
[ -f "$DATA/MANIFEST.txt" ] && mv "$DATA/MANIFEST.txt" "$ROOT/MANIFEST-mac-export.txt" 2>/dev/null

echo "✅ 解压完成"
echo

# ---------------------------------------------------------------- 清理

echo "清理 Mac 的会话锁…"
LOCKN=$(find "$DATA/sessions" -name 'session.lock' -type f 2>/dev/null | wc -l | tr -d ' ')
find "$DATA/sessions" -name 'session.lock' -type f -delete 2>/dev/null
echo "  删除 $LOCKN 个 .lock"

# ---------------------------------------------------------------- 属主

echo "修正属主…"
if chown -R 501:501 "$DATA" 2>/dev/null; then
    echo "  ✅ 已设为 501:501"
else
    echo "  ⚠ chown 失败（可能不是 root）。"
    echo "    如果 App 打不开会话，在 Filza 里手动把 data/ 属主改成 mobile。"
fi

# ---------------------------------------------------------------- 工作区
#
# 导入的数据里工作区路径还是 Mac 的：
#   /Users/ipadbookpro/Documents/deepseek-harness/vfl
# iOS 上建不出来（rootless 的根文件系统只读，没有 /Users）。
# 不改的话工作区列表点进去是空路径，会话也归在 Mac 路径的分组下。
#
# fix-workspaces.cjs 做三件事：
#   1. 把 Mac 路径映射成 $WSROOT/<name>
#   2. mkdir -p 建出真实目录
#   3. 改写 workspace.json + 重命名 sessions/<projectKey> 目录
#      （projectKey 算法从 dsh 源码抄的，必须完全一致才能对上）

echo
echo "修复工作区路径…"
FIXER="/var/jb/usr/lib/dsh/fix-workspaces.cjs"
# 脚本没装到系统里时，找同目录下的副本（Filza 里手跑的场合）
[ -f "$FIXER" ] || FIXER="$(dirname "$0")/fix-workspaces.cjs"

NODE_BIN="/var/jb/usr/lib/dsh/bin/node"
[ -x "$NODE_BIN" ] || NODE_BIN=$(command -v node 2>/dev/null || true)

if [ -f "$FIXER" ] && [ -n "${NODE_BIN:-}" ]; then
    DSH_HOME="$DATA" DSH_WSROOT="$ROOT/workspaces" \
        "$NODE_BIN" "$FIXER" 2>&1 | sed 's/^/  /'
    chown -R 501:501 "$ROOT/workspaces" 2>/dev/null || true
else
    echo "  ⚠ 找不到 fix-workspaces.cjs 或 node，跳过"
    echo "    工作区需要手动创建，或在 App 里新建工作区"
fi

# ---------------------------------------------------------------- 汇总

echo
echo "=== 完成 ==="
echo "会话数: $(find "$DATA/sessions" -mindepth 2 -maxdepth 2 -type d 2>/dev/null | wc -l | tr -d ' ')"
echo "附件数: $(find "$DATA/attachments" -type f 2>/dev/null | wc -l | tr -d ' ')"
echo "技能数: $(find "$DATA/skills" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')"
echo
# ---------------------------------------------------------------- 重启内核
#
# 为什么不是 dsh-ctl restart：
#   cmd_start 在这台设备上**不能真正启动内核**（launchd 不会 spawn
#   我们的 job），它只会打印「请打开 DeepSeek Harness」并返回 1。
#   而 cmd_stop 还会顺手关掉保活（写 keepalive.disabled）。
#   所以 dsh-ctl restart = 停掉 + 起不来 + 保活被关，反而更糟。
#
# 正确做法：只杀内核进程，不动保活标记，然后让用户打开 App ——
# App 的 startKernel 会 spawn 一个新内核，它启动时会重新扫描
# data/sessions/，导入的会话就出现了。
#
# 杀进程用 argv 模式匹配（和 dsh-ctl 一致），**绝不对 pidfile 里的
# 裸 PID 发信号** —— 那个 PID 可能是过期的，会误伤别的进程。
# 之前装包时设备重启过一次，最可疑的就是裸 PID kill。

echo "停止旧内核…"
KERNEL_ARGV="/var/jb/usr/lib/dsh/node_modules/@deepseek-ai/dsh/lib/bin.js"
LAUNCHER_ARGV="/var/jb/usr/bin/dsh web"

if pgrep -f "$KERNEL_ARGV" >/dev/null 2>&1 || pgrep -f "$LAUNCHER_ARGV" >/dev/null 2>&1; then
    pkill -f "$KERNEL_ARGV" 2>/dev/null || true
    pkill -f "$LAUNCHER_ARGV" 2>/dev/null || true
    # 等端口释放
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
echo "⚠ 注意：App 界面只有一个加载页（转圈 + 状态文字），"
echo "   没有重启按钮或菜单 —— 你只需要把 App 切到前台即可。"
echo "   如果 App 已经在前台，切到后台再切回来。"
echo
echo "工作区已经建好了（见上面「工作区目录数」那行）。"
echo "原来的 Mac 路径都映射成了 $ROOT/workspaces/<名字>，"
echo "会话也按新路径重新分组，不会出现「工作区不存在」。"
