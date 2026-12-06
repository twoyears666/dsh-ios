#!/usr/bin/env node
/**
 * export-filter.cjs —— 导出前的数据过滤：剔除归档会话。
 *
 * ## 为什么单独一个脚本
 *
 * 归档会话（archivedSessionIds）在 dsh 里是「收起来不看」的会话，
 * 用户明确说不用导。它们不只是「不显示」——如果只删会话目录而不改
 * workspace.json，会留下一堆指向不存在会话的 sessionIds，UI 里可能
 * 出现空条目。
 *
 * 所以要做两件事：
 *   1. 不复制这些会话的目录
 *   2. 从 workspace.json 里摘掉它们的 id
 *      （global.archivedSessionIds / global.pinnedSessionIds /
 *        每个 workspace 的 sessionIds）
 *
 * ## 用法
 *
 *   node export-filter.cjs <源 DSH_HOME> <暂存目录>
 *
 * 会把过滤后的数据写到 <暂存目录>/sessions 和 <暂存目录>/storages，
 * 并打印统计。其他部分（skills/attachments）由 shell 脚本处理。
 */
'use strict';

const fs = require('node:fs');
const path = require('node:path');

const SRC = process.argv[2];
const STAGE = process.argv[3];

if (!SRC || !STAGE) {
  console.error('用法: node export-filter.cjs <源 DSH_HOME> <暂存目录>');
  process.exit(2);
}

const SRC_SESSIONS = path.join(SRC, 'sessions');
const SRC_STORAGE = path.join(SRC, 'storages', 'workspace.json');
const DST_SESSIONS = path.join(STAGE, 'sessions');
const DST_STORAGE = path.join(STAGE, 'storages', 'workspace.json');

// ---------------------------------------------------------------- 读归档列表

let archived = new Set();
let doc = null;

if (fs.existsSync(SRC_STORAGE)) {
  try {
    doc = JSON.parse(fs.readFileSync(SRC_STORAGE, 'utf8'));
    const ids = doc.global && doc.global.archivedSessionIds;
    if (Array.isArray(ids)) archived = new Set(ids);
  } catch (e) {
    console.error(`⚠ workspace.json 解析失败: ${e.message}`);
    console.error('  将不带归档过滤，全部会话照原样导出。');
  }
}

console.log(`归档会话: ${archived.size} 个（不导出）`);

// ---------------------------------------------------------------- 复制会话

fs.mkdirSync(DST_SESSIONS, { recursive: true });

let copied = 0;
let skipped = 0;
let bytes = 0;

if (fs.existsSync(SRC_SESSIONS)) {
  for (const group of fs.readdirSync(SRC_SESSIONS, { withFileTypes: true })) {
    if (!group.isDirectory()) continue;
    const srcGroup = path.join(SRC_SESSIONS, group.name);
    let dstGroup = null;

    let entries;
    try {
      entries = fs.readdirSync(srcGroup, { withFileTypes: true });
    } catch {
      continue;
    }

    for (const sess of entries) {
      if (!sess.isDirectory()) continue;
      // 目录名就是 sessionId（encodeSegment 对 [A-Za-z0-9._-] 原样保留）
      if (archived.has(sess.name)) {
        skipped++;
        continue;
      }
      if (dstGroup === null) {
        dstGroup = path.join(DST_SESSIONS, group.name);
        fs.mkdirSync(dstGroup, { recursive: true });
      }
      const from = path.join(srcGroup, sess.name);
      const to = path.join(dstGroup, sess.name);
      try {
        fs.cpSync(from, to, {
          recursive: true,
          // 会话锁是 Mac 的，导入后会自动重建，没必要带
          filter: (p) => !p.endsWith('session.lock'),
        });
        for (const f of fs.readdirSync(to)) {
          try { bytes += fs.statSync(path.join(to, f)).size; } catch {}
        }
        copied++;
      } catch (e) {
        console.error(`  ⚠ ${sess.name}: ${e.message}`);
      }
    }
  }
}

console.log(`会话: 复制 ${copied} 个，跳过 ${skipped} 个归档（${(bytes / 1048576).toFixed(1)} MB）`);

// ---------------------------------------------------------------- 过滤注册表

if (doc && archived.size > 0) {
  let touched = 0;

  // 全局：归档列表清空（那些会话根本没导），置顶列表摘掉不存在的
  if (doc.global) {
    if (Array.isArray(doc.global.archivedSessionIds)) {
      doc.global.archivedSessionIds = [];
      touched++;
    }
    if (Array.isArray(doc.global.pinnedSessionIds)) {
      const before = doc.global.pinnedSessionIds.length;
      doc.global.pinnedSessionIds = doc.global.pinnedSessionIds.filter(
        (id) => !archived.has(id));
      if (doc.global.pinnedSessionIds.length !== before) touched++;
    }
  }

  // 每个工作区的 sessionIds 摘掉归档的
  const table = doc.tables && doc.tables.workspaces;
  if (table && typeof table === 'object') {
    for (const ws of Object.values(table)) {
      if (!ws || !Array.isArray(ws.sessionIds)) continue;
      const before = ws.sessionIds.length;
      ws.sessionIds = ws.sessionIds.filter((id) => !archived.has(id));
      if (ws.sessionIds.length !== before) touched++;
    }
  }

  fs.mkdirSync(path.dirname(DST_STORAGE), { recursive: true });
  fs.writeFileSync(DST_STORAGE, JSON.stringify(doc, null, 2) + '\n');
  console.log(`workspace.json: 已过滤（${touched} 处引用被清理）`);
} else if (doc) {
  fs.mkdirSync(path.dirname(DST_STORAGE), { recursive: true });
  fs.writeFileSync(DST_STORAGE, JSON.stringify(doc, null, 2) + '\n');
  console.log('workspace.json: 已复制（无归档需过滤）');
}
