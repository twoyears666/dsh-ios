#!/usr/bin/env bash
# publish-repo.sh —— 生成并发布 apt 总集源。
#
# 被两处调用（避免逻辑重复）：
#   · .github/workflows/build.yml        —— dsh 自己发版后
#   · .github/workflows/publish-repo.yml —— 手动 / 别的项目发版后
#
# ## 流程
#
#   1. 把 repo release 里现有资产全下载到 build/apt-repo
#      （保留历史版本 —— 用户可以降级）
#   2. 从 REPO_SOURCES 里的每个源聚合包（只取每个包最新版）
#   3. 把 EXTRA_DEBS 指定的本地 deb 也收进来
#   4. 重新生成 Release / Packages / Packages.gz
#   5. --clobber 上传回去（源地址不变）
#
# ## 环境变量
#
#   GITHUB_REPOSITORY  由 Actions 提供，如 owner/repo
#   GH_TOKEN           需要 contents:write
#   REPO_TAG           源所在的 release tag（默认 repo）
#   REPO_SOURCES       要聚合的外部源，一行一个（空行/# 开头忽略）
#   EXTRA_DEBS         本地 deb 的通配（可选，如 "build/dist/*.deb"）
#
# ## 为什么用固定 tag 的 Release 而不是 GitHub Pages
#
# apt 拼下载地址是 ArchiveURI = REPO_URI + Filename
# （apt-pkg/indexfile.cc），Filename 只能是相对路径 —— 所以索引和 deb
# 必须同源。而 git 单文件硬上限 100 MiB，dsh 的 deb 约 102 MiB，
# Pages 放不下。Release 单资产上限 2 GiB，且公开免认证下载。
#
# Pages 上的源（比如 gecko-shell 那个）可以作为**被聚合的源**，
# 只要它的 deb 够小。
set -euo pipefail

REPO_TAG="${REPO_TAG:-repo}"
WORK="${WORK:-build/apt-repo}"
BASE_URL="https://github.com/${GITHUB_REPOSITORY}/releases/download/${REPO_TAG}"

say() { printf '%s\n' "$*"; }

say "=== 发布 apt 总集源 ==="
say "仓库:   ${GITHUB_REPOSITORY}"
say "tag:    ${REPO_TAG}"
say "本地:   ${WORK}"
say "地址:   ${BASE_URL}/"
say

mkdir -p "$WORK"

# ---------------------------------------------------------------- 1. 现有资产
say "--- 下载现有资产（保留历史版本）---"
if gh release view "$REPO_TAG" --repo "$GITHUB_REPOSITORY" >/dev/null 2>&1; then
    gh release download "$REPO_TAG" \
        --repo "$GITHUB_REPOSITORY" \
        --dir "$WORK" --skip-existing || true
    say "现有 .deb: $(find "$WORK" -maxdepth 1 -name '*.deb' | wc -l | tr -d ' ') 个"
else
    say "repo release 还不存在，从零开始"
fi

# ---------------------------------------------------------------- 2. 聚合
say
say "--- 聚合外部源 ---"
ARGS=()
while IFS= read -r line; do
    # 去首尾空白
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    case "$line" in
        ''|'#'*) continue ;;
    esac
    ARGS+=(--aggregate "$line")
    say "  + $line"
done <<< "${REPO_SOURCES:-}"
[ ${#ARGS[@]} -gt 0 ] || say "  （没有配置外部源）"

# ---------------------------------------------------------------- 3. 本地 deb
EXTRA=()
if [ -n "${EXTRA_DEBS:-}" ]; then
    say
    say "--- 本地 deb ---"
    shopt -s nullglob
    for f in $EXTRA_DEBS; do
        EXTRA+=("$f")
        say "  + $(basename "$f")"
    done
    shopt -u nullglob
fi

# ---------------------------------------------------------------- 4. 生成索引
say
say "--- 生成索引 ---"
# 注意**不能**加 --no-copy：EXTRA 里的 deb 在 build/dist 下，
# 不复制进 $WORK 的话最后扫目录时看不到，就不会进索引。
python3 build/scripts/make-apt-repo.py \
    --out "$WORK" \
    --base-url "$BASE_URL" \
    ${ARGS[@]+"${ARGS[@]}"} \
    ${EXTRA[@]+"${EXTRA[@]}"}

say
say "--- Packages ---"
cat "$WORK/Packages"
say "--- Release ---"
cat "$WORK/Release"

# ---------------------------------------------------------------- 5. 发布
say
say "--- 上传 ---"
if ! gh release view "$REPO_TAG" --repo "$GITHUB_REPOSITORY" >/dev/null 2>&1; then
    cat > /tmp/repo-notes.md <<NOTES
DeepSeek Harness 的 apt 仓库（总集源）。

## 添加源

在 Sileo / Zebra 里添加：

    ${BASE_URL}/

源未签名，Sileo 会提示风险，需要选择信任。

## 这个 release 是什么

它的资产就是仓库本体：Release / Packages / Packages.gz / *.deb。
内容聚合了多个项目的包，每次发版用 --clobber 覆盖同名资产，
所以源地址保持不变。

**不要手动删除这个 release** —— 删了源就 404。
NOTES
    gh release create "$REPO_TAG" --repo "$GITHUB_REPOSITORY" \
        --title "apt 源（总集）" \
        --notes-file /tmp/repo-notes.md \
        --prerelease
fi

shopt -s nullglob
FILES=("$WORK"/*.deb "$WORK/Release" "$WORK/Packages" "$WORK/Packages.gz")
shopt -u nullglob
if [ ${#FILES[@]} -eq 0 ]; then
    say "❌ 没有可上传的文件"
    exit 1
fi
say "  共 ${#FILES[@]} 个文件"
gh release upload "$REPO_TAG" --repo "$GITHUB_REPOSITORY" --clobber "${FILES[@]}"

say
say "✅ 已发布：${BASE_URL}/"
