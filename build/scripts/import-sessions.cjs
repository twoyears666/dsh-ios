#!/usr/bin/env node
/**
 * import-sessions.cjs —— 把另一个 dsh-ios 移植版（yitenchen）的会话数据
 * 导入到本移植版。
 *
 * ## 背景
 *
 * 两个移植版的 DSH_HOME 位置不同：
 *   本版          /var/mobile/Media/deepseek-harness/data
 *   yitenchen     /var/jb/var/mobile/.dsh
 *
 * 但**内部结构完全一致**，因为用的是同一份 dsh 源码：
 *   <DSH_HOME>/sessions/<projectKey>/<sessionId>/session.vN.jsonl[.zstd]
 *
 * 唯一的实质差异是**压缩格式**：
 *   · 本版默认 compression: "zstd" → 文件后缀 .jsonl.zstd
 *   · yitenchen 的 +ios8 改成 compression: "none" → 文件后缀 .jsonl
 *     （他的理由：Node 22.12 的 zlib zstd 有 bug，写了 gzip 帧
 *       但读取端要求 ZSTD_MAGIC，导致会话写了读不出来）
 *
 * 而 dsh 的读取端 parseGenerationLogFilename(filename, compression)
 * 只认**配置里那一种后缀** —— 配置是 zstd 时，明文 .jsonl 会被
 * 完全忽略（不是报错，是当不存在）。所以不能直接把文件拷过来。
 *
 * ## 做法
 *
 * 逐文件判断真实编码，转成本版需要的格式：
 *   · 明文 .jsonl       → 用 zstd 压缩，改名 .jsonl.zstd
 *   · 已压缩 .jsonl.zstd → 直接复制
 *   · 其他后缀           → 跳过并报告
 *
 * 用魔数判断真实编码，而不是看后缀 —— yitenchen 的历史数据里可能
 * 混有「后缀是 .jsonl 但内容其实是 gzip」的畸形文件（他 +ios8 之前
 * 写坏的），那种要单独处理并告警。
 *
 * ## 安全
 *
 * · 默认**不覆盖**已有会话（除非 --force）
 * · 全程只读源目录，不修改
 * · 先写 .tmp 再 rename，避免中途失败留下半截文件
 * · 幂等：重复跑不会产生重复数据（按 session 目录去重）
 *
 * 用法：
 *   node import-sessions.cjs [源 DSH_HOME] [目标 DSH_HOME] [选项]
 *
 * 选项：
 *   --dry-run    只报告，不写文件
 *   --force      覆盖目标已存在的会话
 *   --keep-plain 目标也用明文（不压缩），需要在配置里设 compression: none
 *
 * 示例：
 *   node import-sessions.cjs /var/jb/var/mobile/.dsh \
 *        /var/mobile/Media/deepseek-harness/data --dry-run
 */
'use strict';

const fs = require('node:fs');
const path = require('node:path');
const zlib = require('node:zlib');

// ---------------------------------------------------------------- 参数

const argv = process.argv.slice(2);
const flags = new Set(argv.filter((a) => a.startsWith('--')));
const positional = argv.filter((a) => !a.startsWith('--'));

const SRC_HOME = positional[0];
const DST_HOME = positional[1];
const DRY = flags.has('--dry-run');
const FORCE = flags.has('--force');
const KEEP_PLAIN = flags.has('--keep-plain');

if (!SRC_HOME || !DST_HOME) {
  console.error('用法: node import-sessions.cjs <源 DSH_HOME> <目标 DSH_HOME> [--dry-run] [--force] [--keep-plain]');
  process.exit(2);
}

const SRC_SESSIONS = path.join(SRC_HOME, 'sessions');
const DST_SESSIONS = path.join(DST_HOME, 'sessions');

// ---------------------------------------------------------------- 编码探测

/**
 * Zstandard 帧魔数：0x28 B5 2F FD（小端读作 0xFD2FB528）。
 */
const ZSTD_MAGIC = 0xfd2fb528;
/** gzip 魔数：1F 8B。yitenchen +ios8 之前写坏的会话就是这个。 */
const GZIP_MAGIC_0 = 0x1f;
const GZIP_MAGIC_1 = 0x8b;

/**
 * 判断文件真实编码。
 *
 * 不信任后缀 —— yitenchen 的历史数据里存在「后缀 .jsonl 但内容是
 * gzip」的畸形文件（他 +ios8 修的正是这个 bug）。
 *
 * @param {string} file
 * @returns {'zstd'|'gzip'|'plain'|'empty'|'unknown'}
 */
function detectEncoding(file) {
  let fd;
  try {
    fd = fs.openSync(file, 'r');
    const buf = Buffer.alloc(8);
    const n = fs.readSync(fd, buf, 0, 8, 0);
    if (n === 0) return 'empty';
    if (n >= 4 && buf.readUInt32LE(0) === ZSTD_MAGIC) return 'zstd';
    if (n >= 2 && buf[0] === GZIP_MAGIC_0 && buf[1] === GZIP_MAGIC_1) return 'gzip';
    // 明文 JSONL：第一行应该是 JSON 对象
    const head = buf.subarray(0, Math.min(n, 8)).toString('utf8');
    if (head.trimStart().startsWith('{')) return 'plain';
    return 'unknown';
  } catch {
    return 'unknown';
  } finally {
    if (fd !== undefined) {
      try { fs.closeSync(fd); } catch {}
    }
  }
}

// ---------------------------------------------------------------- 转换

/**
 * 把一个会话日志文件转成目标格式。
 *
 * @param {string} srcFile
 * @param {string} dstFile
 * @param {'zstd'|'plain'} targetEncoding
 * @returns {{ok: boolean, action: string, detail?: string}}
 */
function convertFile(srcFile, dstFile, targetEncoding) {
  const enc = detectEncoding(srcFile);

  if (enc === 'empty') {
    return { ok: false, action: 'skip', detail: '空文件' };
  }
  if (enc === 'unknown') {
    return { ok: false, action: 'skip', detail: '无法识别的编码（不是 zstd/gzip/JSONL）' };
  }
  if (enc === 'gzip') {
    // yitenchen +ios8 之前写坏的：gzip 帧。本版读不了。
    // 可以解开成明文再按目标格式处理 —— 但内容是 gzip 包着的 JSONL，
    // 解开后是合法数据，值得救。
    try {
      const raw = zlib.gunzipSync(fs.readFileSync(srcFile));
      if (targetEncoding === 'zstd') {
        const out = zlib.zstdCompressSync(raw);
        writeAtomic(dstFile, out);
      } else {
        writeAtomic(dstFile, raw);
      }
      return { ok: true, action: 'rescued-gzip', detail: `解压 gzip → ${targetEncoding}` };
    } catch (e) {
      return { ok: false, action: 'skip', detail: `gzip 解压失败: ${e.message}` };
    }
  }

  if (targetEncoding === 'zstd') {
    if (enc === 'zstd') {
      // 已经是目标格式，直接拷
      fs.mkdirSync(path.dirname(dstFile), { recursive: true });
      fs.copyFileSync(srcFile, dstFile);
      return { ok: true, action: 'copy', detail: '已是 zstd' };
    }
    // 明文 → zstd
    const raw = fs.readFileSync(srcFile);
    const out = zlib.zstdCompressSync(raw);
    writeAtomic(dstFile, out);
    return { ok: true, action: 'compress', detail: `${raw.length} → ${out.length} B` };
  }

  // 目标要明文
  if (enc === 'plain') {
    fs.mkdirSync(path.dirname(dstFile), { recursive: true });
    fs.copyFileSync(srcFile, dstFile);
    return { ok: true, action: 'copy', detail: '已是明文' };
  }
  // zstd → 明文
  const raw = zlib.zstdDecompressSync(fs.readFileSync(srcFile));
  writeAtomic(dstFile, raw);
  return { ok: true, action: 'decompress', detail: `${raw.length} B` };
}

/** 先写临时文件再 rename，避免中途失败留下半截文件。 */
function writeAtomic(file, data) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  const tmp = file + '.tmp-import';
  fs.writeFileSync(tmp, data);
  fs.renameSync(tmp, file);
}

// ---------------------------------------------------------------- 遍历

/**
 * 递归列出目录下所有会话日志候选文件。
 *
 * 结构：sessions/<projectKey>/<sessionId>/session.vN.jsonl[.zstd]
 * 也可能有历史 generation（v0/v1/...），都要带上。
 *
 * @param {string} dir
 * @param {string[]} out
 */
function collectLogs(dir, out) {
  let entries;
  try {
    entries = fs.readdirSync(dir, { withFileTypes: true });
  } catch {
    return;
  }
  for (const e of entries) {
    const full = path.join(dir, e.name);
    if (e.isDirectory()) {
      collectLogs(full, out);
      continue;
    }
    // 只认会话日志（含历史 generation），跳过临时文件/锁文件
    if (/^session\.v\d+\.jsonl(\.zstd)?$/.test(e.name)) {
      out.push(full);
    }
  }
}

// ---------------------------------------------------------------- 主流程

function main() {
  console.log('=== dsh 会话导入 ===');
  console.log(`源:   ${SRC_HOME}`);
  console.log(`目标: ${DST_HOME}`);
  console.log(`模式: ${DRY ? '仅报告（dry-run）' : '实际写入'}${FORCE ? ' / 覆盖已有' : ' / 不覆盖已有'}`);
  console.log(`目标编码: ${KEEP_PLAIN ? '明文 .jsonl' : 'zstd .jsonl.zstd'}`);
  console.log();

  if (!fs.existsSync(SRC_SESSIONS)) {
    console.error(`❌ 源目录不存在: ${SRC_SESSIONS}`);
    console.error('   确认源 DSH_HOME 是否正确（yitenchen 版默认 /var/jb/var/mobile/.dsh）');
    process.exit(1);
  }

  const srcLogs = [];
  collectLogs(SRC_SESSIONS, srcLogs);

  if (srcLogs.length === 0) {
    console.log('源目录里没有会话日志。');
    console.log('可能原因：源版本还没产生过会话，或 DSH_HOME 指错了。');
    process.exit(0);
  }

  console.log(`找到 ${srcLogs.length} 个会话日志文件\n`);

  const stats = { copy: 0, compress: 0, decompress: 0, 'rescued-gzip': 0, skip: 0, exists: 0 };
  const problems = [];
  const targetSuffix = KEEP_PLAIN ? '.jsonl' : '.jsonl.zstd';

  for (const srcFile of srcLogs) {
    // 相对 sessions/ 的路径，保证 projectKey / sessionId 原样保留
    const rel = path.relative(SRC_SESSIONS, srcFile);
    // 目标文件名统一成目标编码对应的后缀
    const relBase = rel.replace(/\.jsonl(\.zstd)?$/, '');
    const dstRel = relBase + targetSuffix;
    const dstFile = path.join(DST_SESSIONS, dstRel);

    if (fs.existsSync(dstFile) && !FORCE) {
      stats.exists++;
      continue;
    }

    if (DRY) {
      const enc = detectEncoding(srcFile);
      const size = fs.statSync(srcFile).size;
      console.log(`  [dry] ${rel}`);
      console.log(`        源编码=${enc} 大小=${size}B → ${dstRel}`);
      continue;
    }

    const r = convertFile(srcFile, dstFile, KEEP_PLAIN ? 'plain' : 'zstd');
    if (r.ok) {
      stats[r.action] = (stats[r.action] || 0) + 1;
      console.log(`  ✓ ${rel} → ${dstRel}  (${r.action}${r.detail ? ': ' + r.detail : ''})`);
    } else {
      stats.skip++;
      problems.push(`${rel}: ${r.detail}`);
      console.log(`  ⚠ ${rel}: ${r.detail}`);
    }
  }

  console.log('\n=== 汇总 ===');
  console.log(`  复制（已是对应格式）: ${stats.copy}`);
  console.log(`  压缩（明文→zstd）:    ${stats.compress}`);
  console.log(`  解压（zstd→明文）:    ${stats.decompress}`);
  console.log(`  修复（gzip 畸形）:    ${stats['rescued-gzip']}`);
  console.log(`  跳过（已存在）:       ${stats.exists}`);
  console.log(`  跳过（有问题）:       ${stats.skip}`);

  if (problems.length > 0) {
    console.log('\n有问题的文件：');
    for (const p of problems) console.log(`  · ${p}`);
  }

  if (DRY) {
    console.log('\n（dry-run，未写入任何文件。去掉 --dry-run 实际执行）');
    return;
  }

  // 提示：如果是明文模式，要确保配置里 compression 也是 none
  if (KEEP_PLAIN) {
    console.log('\n⚠ 用了 --keep-plain，请确认 dsh 配置里 session-persistence-jsonl');
    console.log('  的 compression 也是 "none"，否则明文文件会被忽略。');
  } else {
    console.log('\n完成。重启内核后会话应出现在列表里：');
    console.log('  dsh-ctl restart');
  }
}

main();
