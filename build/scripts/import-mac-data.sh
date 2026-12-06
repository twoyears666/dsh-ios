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

# ---------------------------------------------------------------- 汇总

echo
echo "=== 完成 ==="
echo "会话数: $(find "$DATA/sessions" -mindepth 2 -maxdepth 2 -type d 2>/dev/null | wc -l | tr -d ' ')"
echo "附件数: $(find "$DATA/attachments" -type f 2>/dev/null | wc -l | tr -d ' ')"
echo "技能数: $(find "$DATA/skills" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')"
echo
echo "下一步：重启内核让会话列表重新扫描"
echo
echo "  dsh-ctl restart"
echo
echo "（App 界面没有重启按钮，只有加载页。要么用 dsh-ctl，"
echo "  要么让 DSH 里的 agent 替你执行这条命令。）"
echo
echo "注意：会话会归在 Mac 的工作区分组名下（--Users-ipadbookpro-...），"
echo "      能正常打开阅读，只是分组名是 Mac 的路径。"
