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

NODE_BIN="/var/jb/usr/lib/dsh/bin/node"
[ -x "$NODE_BIN" ] || NODE_BIN=$(command -v node 2>/dev/null || true)

if [ -z "${NODE_BIN:-}" ]; then
    echo "  ⚠ 找不到 node，跳过工作区修复"
    echo "    工作区需要在 App 里手动新建"
else
    # node 代码直接**嵌在本脚本里**，不再依赖 fix-workspaces.cjs 的位置。
    #
    # 为什么：Filza 跑脚本时 $0 往往只是文件名（不是完整路径），
    # `dirname "$0"` 得到 "."，而 "." 指向 Filza 的工作目录（通常是 /），
    # 不是用户放文件的那个目录 —— 于是"明明放一起了却找不到"。
    # 嵌进来就没有这个查找问题，只需传这一个脚本。
    #
    # 注意 heredoc 必须用引号（<<'...'）：node 代码里有 ${...}
    # 模板字符串，不加引号会被 shell 提前展开。
    FIXER="${ROOT}/.fix-workspaces.$$.cjs"
    cat > "$FIXER" <<'DSH_FIX_WORKSPACES_EOF'
#!/usr/bin/env node
/**
 * fix-workspaces.cjs —— 把导入的 Mac 工作区路径改写成 iPad 上的真实目录。
 *
 * ## 问题
 *
 * 从 Mac 导入的数据里，工作区路径还是 Mac 的：
 *   /Users/ipadbookpro/Documents/deepseek-harness/vfl
 * 这些路径在 iOS 上不存在，而且**没法创建**（rootless 越狱的根文件系统
 * 是只读的，/Users 建不出来）。
 *
 * 后果：
 *   · 工作区列表里点进去 → 目录不存在
 *   · 会话虽然能读，但归在 Mac 路径的 projectKey 分组下
 *
 * ## 做法
 *
 * 1. 读 data/storages/workspace.json（工作区注册表）
 * 2. 把每个 Mac 路径映射成 iPad 路径：
 *      /Users/<user>/Documents/deepseek-harness/<name>
 *        → /var/mobile/Media/deepseek-harness/workspaces/<name>
 *      /Users/<user>/Downloads/<name>
 *        → /var/mobile/Media/deepseek-harness/workspaces/downloads-<name>
 *      （Downloads 的加前缀，避免和 Documents 下的同名目录撞车）
 * 3. mkdir -p 建出真实目录
 * 4. 改回 workspace.json
 * 5. 把 data/sessions/<旧 projectKey>/ 重命名成 <新 projectKey>/
 *    —— 这样会话才会归到新工作区下面
 *
 * ## projectKey 算法
 *
 * 必须和 dsh 完全一致，否则会话分组对不上。从源码抄的：
 *   非 [A-Za-z0-9._-] 的字符 → ~XXXX（大写十六进制码位）
 *   连续的 / \ : 折叠成一个 -
 *   结果包成 --<内容>--，去掉开头的连字符，超长截到 251
 *
 * ## 安全
 *
 * · 改 workspace.json 前先备份成 .bak
 * · 目录重命名用 rename，跨设备时才回退到复制
 * · 已存在同名目标目录时跳过，不覆盖
 * · 幂等：重复跑结果一致
 *
 * 用法：
 *   node fix-workspaces.cjs [--dry-run]
 *
 * 环境变量：
 *   DSH_HOME   数据目录（默认 /var/mobile/Media/deepseek-harness/data）
 *   DSH_WSROOT 工作区根（默认 /var/mobile/Media/deepseek-harness/workspaces）
 */
'use strict';

const fs = require('node:fs');
const path = require('node:path');

const DRY = process.argv.includes('--dry-run');

const HOME = process.env.DSH_HOME || '/var/mobile/Media/deepseek-harness/data';
const WSROOT = process.env.DSH_WSROOT || '/var/mobile/Media/deepseek-harness/workspaces';

const STORAGE = path.join(HOME, 'storages', 'workspace.json');
const SESSIONS = path.join(HOME, 'sessions');

// ---------------------------------------------------------------- projectKey

/**
 * 与 dsh 的 projectKey 完全一致的实现。
 * @param {string} cwd
 * @returns {string}
 */
function projectKey(cwd) {
  if (cwd.length === 0) throw new Error('cannot encode an empty project path');
  let readable = '';
  let separatorRun = false;
  for (let i = 0; i < cwd.length; i++) {
    const code = cwd.charCodeAt(i);
    const ch = String.fromCharCode(code);
    if (ch === '/' || ch === '\\' || ch === ':') {
      if (!separatorRun) readable += '-';
      separatorRun = true;
    } else if (ch !== '~' && /^[A-Za-z0-9._-]$/.test(ch)) {
      readable += ch;
      separatorRun = false;
    } else {
      readable += '~' + code.toString(16).toUpperCase().padStart(4, '0');
      separatorRun = false;
    }
  }
  return `--${(readable.replace(/^-+/, '') || 'root').slice(0, 251)}--`;
}

// ---------------------------------------------------------------- 路径映射

/**
 * 把 Mac 路径映射成 iPad 上的路径。
 *
 * 规则：
 *   .../deepseek-harness/<name>   → <WSROOT>/<name>
 *   .../Downloads/<name>          → <WSROOT>/downloads-<name>
 *   其他（保底）                  → <WSROOT>/<basename>
 *
 * @param {string} macPath
 * @returns {string}
 */
function mapPath(macPath) {
  const norm = macPath.replace(/\\/g, '/');
  const base = path.posix.basename(norm);

  // 已经是 iPad 路径就直接用
  if (norm.startsWith('/var/mobile/') || norm.startsWith('/var/jb/')) return norm;

  if (/\/Downloads\//.test(norm)) {
    return path.posix.join(WSROOT, 'downloads-' + base);
  }
  return path.posix.join(WSROOT, base);
}

// ---------------------------------------------------------------- 主流程

function main() {
  console.log('=== 修复导入的工作区路径 ===');
  console.log(`数据目录: ${HOME}`);
  console.log(`工作区根: ${WSROOT}`);
  console.log(`模式:     ${DRY ? '仅报告' : '实际修改'}`);
  console.log();

  if (!fs.existsSync(STORAGE)) {
    console.error(`❌ 找不到 ${STORAGE}`);
    console.error('   确认已经导入过数据（storages/ 应该一起导入）。');
    process.exit(1);
  }

  const raw = fs.readFileSync(STORAGE, 'utf8');
  let doc;
  try {
    doc = JSON.parse(raw);
  } catch (e) {
    console.error(`❌ workspace.json 解析失败: ${e.message}`);
    process.exit(1);
  }

  const table = doc.tables && doc.tables.workspaces;
  if (!table || typeof table !== 'object') {
    console.error('❌ workspace.json 里没有 tables.workspaces');
    process.exit(1);
  }

  // ---- 1. 收集映射 ----
  const renames = [];   // { id, from, to }
  for (const [id, ws] of Object.entries(table)) {
    if (!ws || typeof ws !== 'object') continue;
    const oldPath = ws.path || ws.directory;
    if (typeof oldPath !== 'string' || oldPath.length === 0) continue;
    const newPath = mapPath(oldPath);
    if (newPath === oldPath) continue;
    renames.push({ id, from: oldPath, to: newPath });
  }

  if (renames.length === 0) {
    console.log('没有需要改写的路径（可能已经修过了）。');
    // 仍然检查目录是否都在
  } else {
    console.log(`找到 ${renames.length} 个工作区需要改写：`);
    for (const r of renames) {
      console.log(`  ${r.from}`);
      console.log(`    → ${r.to}`);
    }
  }
  console.log();

  // ---- 2. 建目录 ----
  console.log('创建工作区目录…');
  for (const r of renames) {
    if (fs.existsSync(r.to)) {
      console.log(`  已存在 ${r.to}`);
      continue;
    }
    if (DRY) {
      console.log(`  [dry] mkdir -p ${r.to}`);
      continue;
    }
    try {
      fs.mkdirSync(r.to, { recursive: true });
      console.log(`  ✅ ${r.to}`);
    } catch (e) {
      console.error(`  ❌ ${r.to}: ${e.message}`);
    }
  }
  console.log();

  // ---- 3. 改 workspace.json ----
  if (renames.length > 0) {
    console.log('改写 workspace.json…');
    for (const r of renames) {
      const ws = table[r.id];
      if (typeof ws.path === 'string') ws.path = r.to;
      if (typeof ws.directory === 'string') ws.directory = r.to;
      // 有些版本还存了 title / name，保持不动（那是显示名）
    }
    if (DRY) {
      console.log('  [dry] 不写文件');
    } else {
      const bak = STORAGE + '.bak';
      if (!fs.existsSync(bak)) {
        fs.copyFileSync(STORAGE, bak);
        console.log(`  已备份 → ${bak}`);
      }
      fs.writeFileSync(STORAGE, JSON.stringify(doc, null, 2) + '\n');
      console.log('  ✅ 已写入');
    }
    console.log();
  }

  // ---- 4. 重命名会话分组目录 ----
  console.log('重命名会话分组目录…');
  if (!fs.existsSync(SESSIONS)) {
    console.log('  没有 sessions 目录，跳过');
  } else {
    let renamed = 0;
    let skipped = 0;
    for (const r of renames) {
      const oldKey = projectKey(r.from);
      const newKey = projectKey(r.to);
      if (oldKey === newKey) continue;
      const oldDir = path.join(SESSIONS, oldKey);
      const newDir = path.join(SESSIONS, newKey);
      if (!fs.existsSync(oldDir)) {
        skipped++;
        continue;
      }
      if (fs.existsSync(newDir)) {
        console.log(`  ⏭  目标已存在，跳过: ${newKey}`);
        skipped++;
        continue;
      }
      if (DRY) {
        console.log(`  [dry] ${oldKey}`);
        console.log(`      → ${newKey}`);
        continue;
      }
      try {
        fs.renameSync(oldDir, newDir);
        console.log(`  ✅ ${oldKey.slice(0, 60)}… → ${newKey.slice(0, 60)}…`);
        renamed++;
      } catch (e) {
        // 跨设备时 rename 会失败，回退到递归复制
        try {
          fs.cpSync(oldDir, newDir, { recursive: true });
          fs.rmSync(oldDir, { recursive: true, force: true });
          console.log(`  ✅ (复制) ${oldKey.slice(0, 60)}…`);
          renamed++;
        } catch (e2) {
          console.error(`  ❌ ${oldKey}: ${e2.message}`);
        }
      }
    }
    console.log(`  重命名 ${renamed} 个，跳过 ${skipped} 个`);
  }
  console.log();

  // ---- 4.5 处理没有对应工作区的会话分组 ----
  //
  // 有些会话的 cwd 从来没被注册成工作区（比如在 ~/Downloads/xxx 下
  // 开的会话）。这些分组目录改完路径后还是 --Users-... 开头，
  // 在 UI 里属于「没有工作区的孤儿会话」，很可能根本看不见。
  //
  // 这里给每个孤儿分组建一个工作区并注册，保证没有会话被漏掉。
  if (!DRY && fs.existsSync(SESSIONS)) {
    const knownKeys = new Set();
    for (const ws of Object.values(table)) {
      const p = ws && (ws.path || ws.directory);
      if (typeof p === 'string' && p.length > 0) {
        try { knownKeys.add(projectKey(p)); } catch {}
      }
    }

    const orphans = fs.readdirSync(SESSIONS, { withFileTypes: true })
      .filter((e) => e.isDirectory() && !knownKeys.has(e.name))
      .map((e) => e.name);

    if (orphans.length > 0) {
      console.log();
      console.log(`发现 ${orphans.length} 个孤儿会话分组（没有对应工作区）：`);
      for (const key of orphans) {
        // 从 key 推一个可读名字：去掉包裹的 --，取最后一段
        const inner = key.replace(/^--/, '').replace(/--$/, '');
        const segs = inner.split('-').filter(Boolean);
        let base = segs.length > 0 ? segs[segs.length - 1] : 'orphan';
        // ~XXXX 还原成字符
        base = base.replace(/~([0-9A-F]{4})/g, (_, h) =>
          String.fromCharCode(parseInt(h, 16)));
        if (/Downloads/i.test(inner)) base = 'downloads-' + base;
        if (!base) base = 'orphan';

        let target = path.posix.join(WSROOT, base);
        // 撞名时加后缀
        let n = 2;
        while (fs.existsSync(target) || Object.values(table).some(
          (w) => (w.path || w.directory) === target)) {
          target = path.posix.join(WSROOT, `${base}-${n}`);
          n++;
        }

        const newKey = projectKey(target);
        const oldDir = path.join(SESSIONS, key);
        const newDir = path.join(SESSIONS, newKey);

        try {
          fs.mkdirSync(target, { recursive: true });
          // 收集里面的会话 id（目录名就是 encodeSegment(sessionId)）
          const sessionIds = fs.readdirSync(oldDir, { withFileTypes: true })
            .filter((e) => e.isDirectory())
            .map((e) => e.name.replace(/~([0-9A-F]{4})/g, (_, h) =>
              String.fromCharCode(parseInt(h, 16))));

          if (!fs.existsSync(newDir)) {
            fs.renameSync(oldDir, newDir);
          }
          const id = require('node:crypto').randomUUID();
          table[id] = {
            path: target,
            title: path.posix.basename(target),
            sessionIds,
            createdAt: new Date().toISOString(),
            updatedAt: new Date().toISOString(),
          };
          if (doc.global && Array.isArray(doc.global.workspaceIds)) {
            doc.global.workspaceIds.push(id);
          }
          console.log(`  ✅ ${key.slice(0, 50)}… → ${path.posix.basename(target)}`);
        } catch (e) {
          console.error(`  ❌ ${key}: ${e.message}`);
        }
      }
      // 重新落盘（工作区表变了）
      try {
        fs.writeFileSync(STORAGE, JSON.stringify(doc, null, 2) + '\n');
        console.log('  ✅ workspace.json 已更新');
      } catch (e) {
        console.error(`  ❌ 写 workspace.json 失败: ${e.message}`);
      }
    }
  }

  // ---- 5. 汇总 ----
  console.log('=== 完成 ===');
  if (fs.existsSync(WSROOT)) {
    let n = 0;
    try {
      n = fs.readdirSync(WSROOT, { withFileTypes: true })
        .filter((e) => e.isDirectory()).length;
    } catch {}
    console.log(`工作区目录数: ${n}`);
    for (const e of fs.readdirSync(WSROOT, { withFileTypes: true })) {
      if (e.isDirectory()) console.log(`  ${e.name}`);
    }
  }
  if (fs.existsSync(SESSIONS)) {
    const groups = fs.readdirSync(SESSIONS, { withFileTypes: true })
      .filter((e) => e.isDirectory()).length;
    console.log(`会话分组数: ${groups}`);
  }

  if (DRY) {
    console.log();
    console.log('（--dry-run，未做任何修改）');
  } else {
    console.log();
    console.log('下一步：把 App 切到前台，让内核重新扫描。');
  }
}

main();
DSH_FIX_WORKSPACES_EOF

    if [ -s "$FIXER" ]; then
        DSH_HOME="$DATA" DSH_WSROOT="$ROOT/workspaces" \
            "$NODE_BIN" "$FIXER" 2>&1 | sed 's/^/  /'
        chown -R 501:501 "$ROOT/workspaces" 2>/dev/null || true
    else
        echo "  ⚠ 无法写出临时脚本，跳过工作区修复"
    fi
    rm -f "$FIXER" 2>/dev/null || true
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
