#!/bin/sh
# export-mac-to-ipad.sh —— 把这台 Mac 上的 DSH 数据打包，用于导入 iPad。
#
# ## 为什么单独写一个
#
# Mac 的 ~/.dsh 里混了两类东西：
#   数据：sessions / storages / profiles 的配置文件 / skills / attachments
#   运行时：dsh-runtimes（310 MB，Mac 专用二进制）
#           profiles/desktop/node_modules（Mac 依赖树）
#
# 全打包会把 300+ MB 的 Mac 二进制塞进 iPad，既没用又占空间。
#
# ## 好消息：会话格式一致
#
# Mac 和 iPad 版都用 session.v4.jsonl.zstd，同一个 dsh 版本，
# 所以**不需要格式转换**，直接拷过去就能读。
#
# ## 唯一要注意的：projectKey 路径不同
#
# Mac 上会话按 cwd 分组，目录名是
#   --Users-ipadbookpro-Documents-deepseek-harness-vfl--
# iPad 上的工作区路径完全不同（/var/mobile/Media/...），
# 所以导入后这些会话会归到一个 iPad 上不存在的工作区分组里。
#
# 不影响使用 —— 会话本身能打开、能读，只是分组名是 Mac 的路径。
# 如果需要归到 iPad 的工作区，得手动改目录名（见脚本末尾提示）。

set -eu

# 脚本自身所在目录 —— 用来找同目录下的 export-filter.cjs
HERE=$(cd "$(dirname "$0")" && pwd)

SRC="${DSH_HOME:-$HOME/.dsh}"
OUT="${1:-/Users/ipadbookpro/Desktop/dsh-mac-export.tar.gz}"

if [ ! -d "$SRC" ]; then
    echo "❌ 找不到 $SRC" >&2
    exit 1
fi

echo "=== 从 Mac 导出 DSH 数据 ==="
echo "源:   $SRC"
echo "目标: $OUT"
echo

# ---------------------------------------------------------------- 清单

# 要带的（数据）
#
# ⚠ 不带 profiles/：里面是 provider / 模型 / API key 配置
#    （cordis.patch.yml 里有 providers、baseURL、apiKeyEnv）。
#    用户明确要求不要把 apikey 和模型配置带过去 ——
#    iPad 那边自己配，不继承 Mac 的。
INCLUDE=""
for part in sessions storages skills attachments; do
    [ -d "$SRC/$part" ] || continue
    SZ=$(du -sk "$SRC/$part" 2>/dev/null | awk '{print $1*1024}')
    printf '  ✅ %-14s %s\n' "$part/" "$(du -sh "$SRC/$part" 2>/dev/null | cut -f1)"
    INCLUDE="$INCLUDE $part"
done

# 明确排除的（运行时）
echo
for part in dsh-runtimes profiles; do
    [ -d "$SRC/$part" ] || continue
    case "$part" in
        dsh-runtimes) REASON="Mac 专用运行时，不带走" ;;
        profiles)     REASON="provider/模型/API key 配置，不带" ;;
    esac
    printf '  ⏭  %-14s %s (%s)\n' "$part/" "$(du -sh "$SRC/$part" 2>/dev/null | cut -f1)" "$REASON"
done

# ---------------------------------------------------------------- 暂存

STAGE=$(mktemp -d "${TMPDIR:-/tmp}/dsh-mac-export.XXXXXX")
trap 'rm -rf "$STAGE"' EXIT INT TERM

echo
echo "准备暂存…"

# sessions 和 storages 交给 node 处理：需要读 workspace.json 拿到
# 归档会话列表（archivedSessionIds），把它们剔掉 ——
# 用户明确说归档的不用导。
#
# 不能只删会话目录：workspace.json 里还留着指向它们的 sessionIds，
# 导入后 UI 会出现空条目。所以两边一起过滤。
FILTER="$HERE/export-filter.cjs"
NODE_BIN=$(command -v node 2>/dev/null || true)

if [ -f "$FILTER" ] && [ -n "${NODE_BIN:-}" ]; then
    "$NODE_BIN" "$FILTER" "$SRC" "$STAGE" 2>&1 | sed 's/^/  /'
else
    echo "  ⚠ 找不到 export-filter.cjs 或 node，归档会话不会被剔除"
    for part in sessions storages; do
        [ -d "$SRC/$part" ] || continue
        mkdir -p "$STAGE/$part"
        ( cd "$SRC/$part" && tar cf - --exclude='session.lock' . ) 2>/dev/null \
            | ( cd "$STAGE/$part" && tar xf - ) 2>/dev/null || true
    done
fi

# 其余部分整体带
for part in $INCLUDE; do
    case "$part" in
        sessions|storages) continue ;;   # 上面已处理
    esac
    mkdir -p "$STAGE/$part"
    ( cd "$SRC/$part" && tar cf - --exclude='session.lock' . ) 2>/dev/null \
        | ( cd "$STAGE/$part" && tar xf - ) 2>/dev/null || true
done

# 保险：扫一遍暂存目录，万一有明文 key 残留就报出来
# （配置类文件已排除，这里只是兜底检查）
LEAK=$(grep -rlE 'sk-[A-Za-z0-9]{20,}' "$STAGE" 2>/dev/null | head -3 || true)
if [ -n "$LEAK" ]; then
    echo
    echo "⚠ 暂存目录里发现疑似明文 key，已中止："
    echo "$LEAK" | sed 's/^/    /'
    exit 1
fi

# ---------------------------------------------------------------- MANIFEST

{
    echo "从 macOS 导出的 DSH 数据"
    echo "=========================="
    echo "导出时间: $(date '+%Y-%m-%d %H:%M:%S %Z')"
    echo "源:       $SRC"
    echo
    echo "包含:"
    for part in $INCLUDE; do
        echo "  $part/"
    done
    echo
    echo "已排除:"
    echo "  dsh-runtimes/   Mac 专用运行时"
    echo "  profiles/       provider / 模型 / API key 配置（用户要求不带）"
    echo "  *.lock          会话锁，导入后自动重建"
    echo
    echo "会话格式: session.v4.jsonl.zstd（与 iPad 版一致，无需转换）"
    echo
    echo "导入到 iPad:"
    echo "  1. 把本压缩包传到 iPad 的 /var/mobile/Media/deepseek-harness/"
    echo "  2. 解压到 data/ 下（或直接解压后把内容移进 data/）:"
    echo "       cd /var/mobile/Media/deepseek-harness"
    echo "       tar xzf dsh-mac-export.tar.gz -C data"
    echo "  3. 修正属主:"
    echo "       chown -R 501:501 /var/mobile/Media/deepseek-harness/data"
    echo "  4. 重启内核:"
    echo "       dsh-ctl restart"
    echo
    echo "注意: 会话会归到 Mac 的工作区分组名下（如"
    echo "      --Users-ipadbookpro-Documents-...），因为 projectKey"
    echo "      是按创建时的 cwd 算的。能正常打开阅读，只是分组名是 Mac 路径。"
    echo "      想归到 iPad 工作区，把 sessions/ 下的分组目录改名即可"
    echo "      （名字要符合 dsh 的 projectKey 编码规则，见源码 projectKey()）。"
} > "$STAGE/MANIFEST.txt"

# ---------------------------------------------------------------- 打包

echo "打包…"
mkdir -p "$(dirname "$OUT")" 2>/dev/null || true
tar -czf "$OUT" -C "$STAGE" . 2>/dev/null || {
    echo "❌ 打包失败" >&2
    exit 1
}

SZ=$(du -h "$OUT" | cut -f1)
echo
echo "✅ 导出完成"
echo "   文件: $OUT"
echo "   大小: $SZ"
echo
echo "会话数: $(find "$STAGE/sessions" -mindepth 2 -maxdepth 2 -type d 2>/dev/null | wc -l | tr -d ' ')"
echo "附件数: $(find "$STAGE/attachments" -type f 2>/dev/null | wc -l | tr -d ' ')"
