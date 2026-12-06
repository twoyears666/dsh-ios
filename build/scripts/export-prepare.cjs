#!/usr/bin/env node
/**
 * export-prepare.cjs —— 导出前的全部预处理，让 iPad 端不需要 node。
 *
 * ## 为什么要在 Mac 上做
 *
 * 原本工作区修复是在 iPad 上跑 node 做的，但设备上的 node 在
 * /var/jb/Applications/DSH.app/runtime/node，**不在 PATH 里**，
 * 脚本很容易找不到。而导出这一步本来就在 Mac 上跑，node 现成可用。
 *
 * 所以把「算」的部分全部前移到这里，iPad 端只需要解压：
 *
 *   1. 剔除归档会话（archivedSessionIds）
 *   2. 把 Mac 工作区路径改写成 iPad 路径
 *   3. 把会话分组目录重命名成 iPad 路径对应的 projectKey
 *   4. 给孤儿会话分组补建工作区
 *   5. 在归档里预建空的 workspaces/<名字>/ 目录
 *
 * ## projectKey 必须完全一致
 *
 * 会话是按 projectKey(cwd) 分目录的。算法从 dsh 源码逐字抄：
 *   非 [A-Za-z0-9._-] → ~XXXX（大写十六进制码位）
 *   连续 / \ : 折叠成一个 -
 *   包成 --<内容>--，去掉开头连字符，超长截到 251
 *
 * 用法：
 *   node export-prepare.cjs <源 DSH_HOME> <暂存目录> [目标工作区根]
 *
 * 目标工作区根默认 /var/mobile/Media/deepseek-harness/workspaces
 */
'use strict';

const fs = require('node:fs');
const path = require('node:path');
const crypto = require('node:crypto');
const zlib = require('node:zlib');

const SRC = process.argv[2];
const STAGE = process.argv[3];
const TARGET_WSROOT =
  process.argv[4] || '/var/mobile/Media/deepseek-harness/workspaces';

if (!SRC || !STAGE) {
  console.error('用法: node export-prepare.cjs <源 DSH_HOME> <暂存目录> [目标工作区根]');
  process.exit(2);
}

const SRC_SESSIONS = path.join(SRC, 'sessions');
const SRC_STORAGE = path.join(SRC, 'storages', 'workspace.json');
const DST_SESSIONS = path.join(STAGE, 'sessions');
const DST_STORAGE = path.join(STAGE, 'storages', 'workspace.json');
const DST_WS = path.join(STAGE, 'workspaces');

// ---------------------------------------------------------------- projectKey

/**
 * 与 dsh 的 projectKey 完全一致。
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

/** encodeSegment：目录名就是它，用来还原 sessionId。 */
function decodeSegment(seg) {
  if (seg === '~002E') return '.';
  if (seg === '~002E~002E') return '..';
  return seg.replace(/~([0-9A-F]{4})/g, (_, h) =>
    String.fromCharCode(parseInt(h, 16)));
}

// ---------------------------------------------------------------- 路径映射

/**
 * Mac 路径 → iPad 路径。
 *   .../Documents/deepseek-harness/<name> → <WSROOT>/<name>
 *   .../Downloads/<name>                  → <WSROOT>/downloads-<name>
 */
function mapPath(macPath) {
  const norm = macPath.replace(/\\/g, '/');
  const base = path.posix.basename(norm);
  if (norm.startsWith('/var/mobile/') || norm.startsWith('/var/jb/')) return norm;
  if (/\/Downloads\//.test(norm)) return path.posix.join(TARGET_WSROOT, 'downloads-' + base);
  return path.posix.join(TARGET_WSROOT, base);
}

// ---------------------------------------------------------------- 读注册表

let doc = null;
if (fs.existsSync(SRC_STORAGE)) {
  try {
    doc = JSON.parse(fs.readFileSync(SRC_STORAGE, 'utf8'));
  } catch (e) {
    console.error(`⚠ workspace.json 解析失败: ${e.message}`);
  }
}

const archived = new Set(
  (doc && doc.global && Array.isArray(doc.global.archivedSessionIds))
    ? doc.global.archivedSessionIds : []);

console.log(`归档会话: ${archived.size} 个（不导出）`);

const table = (doc && doc.tables && doc.tables.workspaces) || {};

// ---------------------------------------------------------------- 1. 路径改写

const renames = [];   // { id, from, to, newKey }
for (const [id, ws] of Object.entries(table)) {
  if (!ws || typeof ws !== 'object') continue;
  const oldPath = ws.path || ws.directory;
  if (typeof oldPath !== 'string' || oldPath.length === 0) continue;
  const newPath = mapPath(oldPath);
  if (newPath === oldPath) continue;
  renames.push({ id, from: oldPath, to: newPath, newKey: projectKey(newPath) });
  if (typeof ws.path === 'string') ws.path = newPath;
  if (typeof ws.directory === 'string') ws.directory = newPath;
}

console.log(`工作区: 改写 ${renames.length} 个路径`);
for (const r of renames) {
  console.log(`  ${path.posix.basename(r.to)}  ←  ${r.from}`);
}

// ---------------------------------------------------------------- 2. 会话目录

fs.mkdirSync(DST_SESSIONS, { recursive: true });

// 旧 key → 新 key
const keyMap = new Map();
for (const r of renames) keyMap.set(projectKey(r.from), r.newKey);

let copied = 0;
let skippedArchived = 0;
let bytes = 0;

// 先把每个分组里的会话按「新 key」归类
const groups = new Map();   // newKey -> [{ srcDir, sessionId }]

if (fs.existsSync(SRC_SESSIONS)) {
  for (const g of fs.readdirSync(SRC_SESSIONS, { withFileTypes: true })) {
    if (!g.isDirectory()) continue;
    const srcGroup = path.join(SRC_SESSIONS, g.name);
    const newKey = keyMap.get(g.name) || g.name;   // 没映射的保持原名（稍后当孤儿处理）
    let entries;
    try {
      entries = fs.readdirSync(srcGroup, { withFileTypes: true });
    } catch {
      continue;
    }
    for (const sess of entries) {
      if (!sess.isDirectory()) continue;
      if (archived.has(sess.name)) {
        skippedArchived++;
        continue;
      }
      if (!groups.has(newKey)) groups.set(newKey, []);
      groups.get(newKey).push({ srcDir: path.join(srcGroup, sess.name), sessionId: sess.name });
    }
  }
}

// ---------------------------------------------------------------- 3. 孤儿分组

// 找出 key 不属于任何已知工作区的分组 —— 给它们补建工作区
const knownKeys = new Set();
for (const ws of Object.values(table)) {
  const p = ws && (ws.path || ws.directory);
  if (typeof p === 'string' && p.length > 0) {
    try { knownKeys.add(projectKey(p)); } catch {}
  }
}

const usedPaths = new Set(
  Object.values(table).map((w) => w && (w.path || w.directory)).filter(Boolean));

for (const key of Array.from(groups.keys())) {
  if (knownKeys.has(key)) continue;

  // 从旧 key 推个可读名字
  const inner = key.replace(/^--/, '').replace(/--$/, '');
  const segs = inner.split('-').filter(Boolean);
  let base = segs.length > 0 ? decodeSegment(segs[segs.length - 1]) : 'orphan';
  if (/Downloads/i.test(inner)) base = 'downloads-' + base;
  if (!base) base = 'orphan';

  let target = path.posix.join(TARGET_WSROOT, base);
  let n = 2;
  while (usedPaths.has(target)) {
    target = path.posix.join(TARGET_WSROOT, `${base}-${n}`);
    n++;
  }
  usedPaths.add(target);

  const newKey = projectKey(target);
  const sessionIds = groups.get(key).map((x) => x.sessionId);

  // 把会话挪到新 key
  groups.set(newKey, groups.get(key));
  groups.delete(key);

  const id = crypto.randomUUID();
  const now = new Date().toISOString();
  table[id] = {
    path: target,
    title: path.posix.basename(target),
    sessionIds,
    createdAt: now,
    updatedAt: now,
  };
  if (doc.global && Array.isArray(doc.global.workspaceIds)) {
    doc.global.workspaceIds.push(id);
  }
  console.log(`孤儿分组 → 补建工作区 ${path.posix.basename(target)}（${sessionIds.length} 个会话）`);
}

// ---------------------------------------------------------------- 4. 复制会话

for (const [key, items] of groups) {
  const dstGroup = path.join(DST_SESSIONS, key);
  fs.mkdirSync(dstGroup, { recursive: true });
  for (const it of items) {
    const to = path.join(dstGroup, it.sessionId);
    try {
      fs.cpSync(it.srcDir, to, {
        recursive: true,
        filter: (p) => !p.endsWith('session.lock'),
      });
      for (const f of fs.readdirSync(to)) {
        try { bytes += fs.statSync(path.join(to, f)).size; } catch {}
      }
      copied++;
    } catch (e) {
      console.error(`  ⚠ ${it.sessionId}: ${e.message}`);
    }
  }
}

console.log(`会话: 复制 ${copied} 个，跳过 ${skippedArchived} 个归档（${(bytes / 1048576).toFixed(1)} MB）`);

// ---------------------------------------------------------------- 4.5 改写会话 header 的 cwd
//
// ⚠ 这是最容易被忽略的一步，也是最关键的。
//
// 会话日志文件（session.vN.jsonl.zstd）的**第一帧**是一行 header，
// 里面存着创建时的 cwd：
//   {"type":"session","version":4,"id":"session-xxx",
//    "cwd":"/Users/ipadbookpro/.../vfl",...}
//
// dsh 读会话时会做一致性校验（assertStoredIdentity）：
// 用 header.cwd 算出 projectKey，要求它和**文件实际所在的目录名**一致。
// 目录名改了、header 没改，就会报：
//   corrupt session log "...": header id "..." and cwd identify "..."
// 然后 workspaceRegistry 服务起不来 → 会话和工作区控制器全部 pending
// → 界面空白（但数据其实都在磁盘上）。
//
// 格式细节：文件是多帧 zstd 拼接（每次追加一帧），读取端要求
// **第一帧正好是一行 header**（assertIndependentHeaderFrame：
// 解出来必须只有一个换行且在末尾）。所以只替换第一帧：
//   新文件 = compress(header行) + compress(其余全部明文)
// 明文内容除 cwd 外完全不变。

/**
 * 改写一个会话日志 header 里的 cwd。
 * @param {string} file
 * @returns {boolean} 是否改动
 */
function rewriteSessionHeaderCwd(file) {
  let buf;
  try {
    buf = fs.readFileSync(file);
  } catch {
    return false;
  }
  // 只处理 zstd 帧（明文 .jsonl 走另一条分支）
  if (buf.length < 4 || buf.readUInt32LE(0) !== 0xfd2fb528) return false;

  let plain;
  try {
    plain = zlib.zstdDecompressSync(buf);
  } catch {
    return false;
  }
  const nl = plain.indexOf(10);
  if (nl < 0) return false;

  let header;
  try {
    header = JSON.parse(plain.subarray(0, nl).toString('utf8'));
  } catch {
    return false;
  }
  if (!header || typeof header.cwd !== 'string' || header.cwd.length === 0) return false;

  const mapped = mapPath(header.cwd);
  if (mapped === header.cwd) return false;

  header.cwd = mapped;
  const newHeaderLine = Buffer.from(JSON.stringify(header) + '\n', 'utf8');
  const rest = plain.subarray(nl + 1);

  try {
    fs.writeFileSync(file, Buffer.concat([
      zlib.zstdCompressSync(newHeaderLine),
      zlib.zstdCompressSync(rest),
    ]));
    return true;
  } catch (e) {
    console.error(`  ⚠ 改写 ${path.basename(path.dirname(file))} 失败: ${e.message}`);
    return false;
  }
}

let headerFixed = 0;
let headerSeen = 0;
/** sessionId → header.createdAt（用于按时间排 sessionIds） */
const createdAtOf = new Map();
(function walkSessionLogs(dir) {
  let entries;
  try {
    entries = fs.readdirSync(dir, { withFileTypes: true });
  } catch {
    return;
  }
  for (const e of entries) {
    const full = path.join(dir, e.name);
    if (e.isDirectory()) { walkSessionLogs(full); continue; }
    if (!/^session\.v\d+\.jsonl(\.zstd)?$/.test(e.name)) continue;
    headerSeen++;
    if (rewriteSessionHeaderCwd(full)) headerFixed++;
    // 顺手记下 createdAt，下面排 sessionIds 用
    try {
      const buf = fs.readFileSync(full);
      if (buf.length >= 4 && buf.readUInt32LE(0) === 0xfd2fb528) {
        const plain = zlib.zstdDecompressSync(buf);
        const nl = plain.indexOf(10);
        const h = JSON.parse(plain.subarray(0, nl).toString('utf8'));
        if (h && typeof h.createdAt === 'number') createdAtOf.set(h.id, h.createdAt);
      }
    } catch {}
  }
})(DST_SESSIONS);

console.log(`会话 header: 检查 ${headerSeen} 个，改写 ${headerFixed} 个 cwd`);

// ---------------------------------------------------------------- 5. 预建工作区目录

// 归档里带上空的 workspaces/<名字>/，导入时直接挪过去，
// 设备端不需要任何计算。
fs.mkdirSync(DST_WS, { recursive: true });
let wsDirs = 0;
for (const ws of Object.values(table)) {
  const p = ws && (ws.path || ws.directory);
  if (typeof p !== 'string' || p.length === 0) continue;
  if (!p.startsWith(TARGET_WSROOT)) continue;
  const name = path.posix.basename(p);
  if (!name) continue;
  fs.mkdirSync(path.join(DST_WS, name), { recursive: true });
  wsDirs++;
}
console.log(`工作区目录: 预建 ${wsDirs} 个`);

// ---------------------------------------------------------------- 5.5 把会话登记进工作区
//
// ⚠ 光改目录名和 header.cwd 还不够，会话会显示「未分组」。
//
// dsh 判定一个会话属于哪个工作区，要同时满足两条：
//   1. 该 sessionId 出现在 workspace.sessionIds 里
//   2. header.cwd 正好等于 workspace.path
//      （源码：candidateMatches = (id, path) =>
//          this.sessionPaths.get(id) === path）
//
// 第 2 条我们已经修好了（header cwd 改写 + 路径映射）。
// 但 Mac 上原来的 sessionIds 只登记了一部分（50 个会话只登记了 18 个），
// 剩下的在 Mac 上本来就属于「未分组」。
//
// 用户要的是「对话都归到工作区」，所以这里按目录分组把每个会话
// 都补登到对应工作区，不再依赖原来那份残缺的 sessionIds。
// 顺序按 header.createdAt 从新到旧，和界面习惯一致。

let attached = 0;
for (const [key, items] of groups) {
  // 找出 projectKey(path) == key 的那个工作区
  let target = null;
  for (const ws of Object.values(table)) {
    const p = ws && (ws.path || ws.directory);
    if (typeof p === 'string' && p.length > 0) {
      try { if (projectKey(p) === key) { target = ws; break; } } catch {}
    }
  }
  if (!target) continue;

  if (!Array.isArray(target.sessionIds)) target.sessionIds = [];
  const have = new Set(target.sessionIds);
  const add = items
    .map((it) => it.sessionId)
    .filter((id) => !have.has(id));
  if (add.length === 0) continue;

  // 新的排前面（按 createdAt 降序），已登记的保持原顺序在后
  add.sort((a, b) => (createdAtOf.get(b) ?? 0) - (createdAtOf.get(a) ?? 0));
  target.sessionIds = [...add, ...target.sessionIds];
  attached += add.length;
}
console.log(`会话归属: 补登 ${attached} 个会话到对应工作区`);

// ---------------------------------------------------------------- 6. 复制 storages

// ⚠ 不能只写 workspace.json：storages/ 下还有 session_projcache/
// （每个会话一个 json，缓存 turn 边界等投影）。之前漏掉它，
// 会话列表可能因为缺缓存而显示不出来。
const SRC_STORAGES = path.join(SRC, 'storages');
const DST_STORAGES = path.join(STAGE, 'storages');

if (fs.existsSync(SRC_STORAGES)) {
  fs.cpSync(SRC_STORAGES, DST_STORAGES, {
    recursive: true,
    filter: (p) => !p.endsWith('workspace.json'),   // 稍后自己写过滤版
  });
}

// projcache 里每个会话都记着创建时的 cwd：
//   record.identity.cwd = "/Users/ipadbookpro/.../vfl"
// 不改的话，即使目录名和 workspace.json 都改好了，会话仍然认为
// 自己在 Mac 路径下 —— 分组和显示都会对不上。
let cwdFixed = 0;
const PROJCACHE = path.join(DST_STORAGES, 'session_projcache', 'sessions');
if (fs.existsSync(PROJCACHE)) {
  for (const f of fs.readdirSync(PROJCACHE)) {
    if (!f.endsWith('.json')) continue;
    const fp = path.join(PROJCACHE, f);
    try {
      const j = JSON.parse(fs.readFileSync(fp, 'utf8'));
      const rec = j && j.record;
      if (!rec) continue;
      let changed = false;

      // 只改**结构性的路径字段**，不碰对话内容。
      //
      // projcache 里还有 prompt / titleInput 之类的文本，里面也会出现
      // /Users/... 的路径 —— 那是用户说的话，改了就是篡改对话记录。
      // 所以按字段名精确改，不做全文替换。
      const fix = (obj, key) => {
        if (!obj || typeof obj[key] !== 'string' || obj[key].length === 0) return;
        const mapped = mapPath(obj[key]);
        if (mapped !== obj[key]) { obj[key] = mapped; changed = true; }
      };

      fix(rec.identity, 'cwd');
      if (rec.rows) {
        // 注意每个字段的层级不一样：
        //   workingDirectory = { ver, seq, val: "/path" }      → 改 .val
        //   forgeWorktree    = { ver, seq, val: { cwd: "/p" } } → 改 .val.cwd
        fix(rec.rows.workingDirectory, 'val');
        fix(rec.rows.forgeWorktree && rec.rows.forgeWorktree.val, 'cwd');
      }

      if (changed) {
        fs.writeFileSync(fp, JSON.stringify(j));
        cwdFixed++;
      }
    } catch (e) {
      // 单个缓存坏了不该让整个导出失败
    }
  }
}
console.log(`projcache: 复制完成，改写 ${cwdFixed} 个会话的路径字段`);

// ---------------------------------------------------------------- 7. 过滤注册表

if (doc) {
  if (doc.global) {
    if (Array.isArray(doc.global.archivedSessionIds)) doc.global.archivedSessionIds = [];
    if (Array.isArray(doc.global.pinnedSessionIds)) {
      doc.global.pinnedSessionIds = doc.global.pinnedSessionIds.filter((id) => !archived.has(id));
    }
  }
  for (const ws of Object.values(table)) {
    if (!ws || !Array.isArray(ws.sessionIds)) continue;
    ws.sessionIds = ws.sessionIds.filter((id) => !archived.has(id));
  }
  fs.mkdirSync(path.dirname(DST_STORAGE), { recursive: true });
  fs.writeFileSync(DST_STORAGE, JSON.stringify(doc, null, 2) + '\n');
  console.log(`workspace.json: 已写入（${Object.keys(table).length} 个工作区）`);
}
