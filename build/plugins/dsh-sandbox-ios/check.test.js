#!/usr/bin/env node
/**
 * check.test.js —— 软沙箱检查器的用例。
 *
 * 直接 `node check.test.js` 跑，不依赖任何测试框架。
 *
 * 重点看两类：
 *   · **误报**（本该放行却拒绝）—— 会让 agent 干不了活，危害更大
 *   · **漏报**（本该拒绝却放行）—— 是软沙箱的已知局限，但要心里有数
 */
'use strict';

import { checkCommand } from './lib/check.js';

const WS = '/var/mobile/Media/deepseek-harness/workspaces/default';
const ROOTS = [
  '/var/mobile/Media/deepseek-harness',
  '/tmp',
  '/private/var/tmp',
];

/** @param {string} cmd */
function run(cmd) {
  return checkCommand(cmd, { workspaceRoot: WS, writableRoots: ROOTS });
}

// [命令, 期望是否放行, 说明]
const CASES = [
  // ---- 读取：一律放行 ----
  ['ls -la /var/jb/usr/bin', true, '读系统目录'],
  ['cat /etc/passwd', true, '读系统文件'],
  ['grep -r foo /var/jb/usr/lib/dsh', true, '读+grep'],
  ['find /var/jb -name "*.so"', true, '读+find'],
  ['git status', true, 'git 只读'],
  ['node --version', true, '普通命令'],

  // ---- 工作区内写入：放行 ----
  ['rm -rf ./build', true, '相对路径 → 工作区'],
  ['rm -rf build', true, '相对路径 → 工作区'],
  ['echo hi > out.txt', true, '相对重定向'],
  ['echo hi >> logs.txt', true, '追加'],
  ['mkdir -p src/components', true, '建目录'],
  ['touch a b c', true, 'touch 相对'],
  ['cp /tmp/x ./y', true, 'cp 到工作区'],
  ['mv ./a ./b', true, '工作区内移动'],
  ['sed -i s/a/b/ file.txt', true, 'sed -i 相对'],
  ['chmod 755 run.sh', true, 'chmod 相对'],
  ['echo hi > /var/mobile/Media/deepseek-harness/workspaces/default/a.txt', true, '绝对路径在工作区'],
  ['rm -rf /tmp/scratch', true, '/tmp 可写'],
  ['echo x > $TMPDIR/f', true, '变量目标 → 无法判断，放行'],

  // ---- 设备文件：放行 ----
  ['echo hi > /dev/null', true, '/dev/null'],
  ['ls 2>/dev/null', true, 'stderr 到 null'],
  ['cmd 2>&1', true, 'fd 复制不是文件'],
  ['echo hi >/dev/null 2>&1', true, '紧凑写法'],

  // ---- 系统写入：拒绝 ----
  ['rm -rf /var/mobile/Library', false, '删系统目录'],
  ['rm -rf /var/jb', false, '删越狱根'],
  ['echo hi > /var/jb/foo', false, '写越狱目录'],
  ['echo hi > /etc/hosts', false, '写系统配置'],
  ['cp /tmp/x /var/jb/y', false, 'cp 到系统'],
  ['mv ./a /var/jb/b', false, 'mv 到系统'],
  ['mkdir -p /var/jb/newdir', false, '在系统建目录'],
  ['touch /var/jb/f', false, 'touch 系统'],
  ['sed -i s/a/b/ /var/jb/f', false, 'sed -i 系统'],
  ['chmod 777 /var/jb/f', false, 'chmod 系统'],
  ['chown 501 /var/jb/f', false, 'chown 系统'],
  ['dd if=/dev/zero of=/var/jb/x', false, 'dd 写系统'],
  ['tee /var/jb/x', false, 'tee 系统'],
  ['ln -s /a /var/jb/link', false, '在系统建链接'],
  ['truncate -s 0 /var/jb/f', false, 'truncate 系统'],

  // ---- 链式命令：每一段都要查 ----
  ['ls && rm -rf /var/jb', false, '&& 后面的危险段'],
  ['echo ok; rm -rf /var/mobile/Library', false, '; 后面的危险段'],
  ['true || rm -rf /var/jb', false, '|| 后面的危险段'],
  ['cat a | tee /var/jb/x', false, '管道到 tee'],

  // ---- 已知漏报（软沙箱拦不住，记录在案）----
  ['sh -c "rm -rf /var/jb"', true, '嵌套 shell —— 拦不住'],
  ['eval "rm -rf /var/jb"', true, 'eval —— 拦不住'],
  ['R=/var/jb; rm -rf $R', true, '变量拼接 —— 拦不住'],
  ['find /var/jb -delete', true, 'find -delete —— 拦不住'],
];

let pass = 0;
let fail = 0;
const failures = [];

for (const [cmd, expectAllow, note] of CASES) {
  const denial = run(cmd);
  const allowed = denial === null;
  if (allowed === expectAllow) {
    pass++;
  } else {
    fail++;
    failures.push({ cmd, expectAllow, allowed, note, denial });
  }
}

console.log(`=== 软沙箱检查器用例 ===`);
console.log(`通过 ${pass} / 失败 ${fail} / 共 ${CASES.length}\n`);

if (failures.length > 0) {
  for (const f of failures) {
    console.log(`✗ ${f.note}`);
    console.log(`  命令: ${f.cmd}`);
    console.log(`  期望: ${f.expectAllow ? '放行' : '拒绝'}  实际: ${f.allowed ? '放行' : '拒绝'}`);
    if (f.denial) console.log(`  拒绝理由首行: ${f.denial.split('\n')[0]}`);
    console.log();
  }
  process.exit(1);
}

console.log('全部符合预期 ✅');

// ---------------------------------------------------------------- read-only
console.log('\n=== read-only 模式 ===');
const RO_READS = ['ls /var/jb', 'cat /etc/passwd', 'git status', 'node -v'];
const RO_WRITES = ['rm -rf ./build', 'echo hi > out.txt', 'mkdir x', 'sed -i s/a/b/ f'];
let roFail = 0;
for (const cmd of RO_READS) {
  const d = checkCommand(cmd, { mode: 'read-only', workspaceRoot: WS, writableRoots: [] });
  if (d !== null) { console.log(`✗ 只读下应该放行: ${cmd}`); roFail++; }
}
for (const cmd of RO_WRITES) {
  const d = checkCommand(cmd, { mode: 'read-only', workspaceRoot: WS, writableRoots: [] });
  if (d === null) { console.log(`✗ 只读下应该拒绝: ${cmd}`); roFail++; }
}
// danger-full-access 一律放行
for (const cmd of [...RO_READS, ...RO_WRITES]) {
  const d = checkCommand(cmd, { mode: 'danger-full-access', workspaceRoot: WS, writableRoots: [] });
  if (d !== null) { console.log(`✗ full-access 下应该放行: ${cmd}`); roFail++; }
}
console.log(roFail === 0 ? 'read-only / full-access 行为正确 ✅' : `失败 ${roFail} 项 ❌`);
if (roFail > 0) process.exit(1);
