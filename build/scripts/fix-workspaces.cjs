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
