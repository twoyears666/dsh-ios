/**
 * check.js —— iOS 上的命令级软沙箱检查。
 *
 * ## 这个模块做什么
 *
 * iOS 没有内核级沙箱可用（seatbelt 是 macOS 的，landlock 是 Linux 的，
 * bwrap 需要 Linux 用户命名空间）。dsh 的 `dsh-sandbox-local` 在
 * `process.platform === "ios"` 时没有任何可用的限制链，`confine()` 会
 * fail closed —— 于是 bash 工具完全不能用。
 *
 * 所以这里做一层 **JS 层的尽力检查**：解析命令，把「写入型操作」的目标
 * 路径提取出来，要求它们落在可写根之下。不满足就拒绝，并给出可执行的提示。
 *
 * ## 设计取舍：只拦写入，不拦读取
 *
 * 黑名单式地拦「危险命令」误报太多；白名单式地拦「所有路径」又会把
 * agent 正常干活（读 `/var/jb/usr/bin`、跑 git）全堵死。
 *
 * 所以策略是：
 *   · **读取一律放行** —— 读系统文件没有破坏性
 *   · **写入型操作检查目标路径** —— 重定向、rm/mv/cp/touch/mkdir/chmod…
 *   · 不在上面两类里的命令（apt、git、node、ls…）**自然放行**
 *
 * 这个策略的代价是漏报：`sh -c "..."` 嵌套、变量拼接、`eval`、
 * 通过脚本间接写入 —— 这些都拦不住。所以它是「防手滑」而不是
 * 「防恶意」。文件工具那条路径由 `dsh-fs-sandbox` 做真正的包含检查
 * （实时 realpath，防符号链接 TOCTOU），比这里严格得多。
 *
 * ## 零依赖
 *
 * 故意不 import 任何东西（连 node:path 都不用），这样：
 *   · 本地可以直接用 node 跑测试
 *   · 插件加载失败也不影响 dsh 启动
 */

'use strict';

/**
 * 命令名 → 它的「写入目标」在第几个位置参数（从 0 数，跳过选项）。
 * `'last'` 表示最后一个参数（cp/mv/install 的语义）。
 */
const WRITE_COMMANDS = {
  rm: 'all',
  rmdir: 'all',
  unlink: 'all',
  shred: 'all',
  touch: 'all',
  mkdir: 'all',
  truncate: 'all',
  chmod: 'all-after-mode',
  chown: 'all-after-mode',
  chgrp: 'all-after-mode',
  tee: 'all',
  cp: 'last',
  mv: 'last',
  install: 'last',
  ln: 'last',
  dd: 'dd-of',
  sed: 'sed-inplace',
};

/** 这些命令可能出现在真正命令名之前，要跳过。 */
const PREFIX_COMMANDS = new Set([
  'sudo', 'doas', 'env', 'nohup', 'time', 'command', 'builtin',
  'exec', 'nice', 'ionice', 'stdbuf', 'timeout', 'xargs',
]);

/** 允许写入的特殊目标（设备文件，写到它们没有副作用）。 */
const SAFE_TARGETS = new Set([
  '/dev/null', '/dev/zero', '/dev/stdout', '/dev/stderr',
  '/dev/tty', '/dev/fd/1', '/dev/fd/2',
]);

// ---------------------------------------------------------------- 词法

/**
 * 把一段命令切成词，保留引号内的空格。
 * 不追求完整的 shell 语法 —— 够用且不会抛异常就行。
 *
 * @param {string} segment
 * @returns {string[]}
 */
function splitWords(segment) {
  const words = [];
  let cur = '';
  let quote = null;
  let escaped = false;

  for (let i = 0; i < segment.length; i++) {
    const ch = segment[i];

    if (escaped) { cur += ch; escaped = false; continue; }
    if (ch === '\\') { escaped = true; continue; }

    if (quote !== null) {
      if (ch === quote) { quote = null; continue; }
      cur += ch;
      continue;
    }

    if (ch === '"' || ch === "'") { quote = ch; continue; }
    if (ch === ' ' || ch === '\t') {
      if (cur.length > 0) { words.push(cur); cur = ''; }
      continue;
    }
    cur += ch;
  }
  if (cur.length > 0) words.push(cur);
  return words;
}

/**
 * 按 shell 的操作符把命令切成独立段：`;` `&&` `||` `|` 换行。
 * 引号内的不切。
 *
 * @param {string} command
 * @returns {string[]}
 */
function splitSegments(command) {
  const out = [];
  let cur = '';
  let quote = null;
  let escaped = false;

  for (let i = 0; i < command.length; i++) {
    const ch = command[i];

    if (escaped) { cur += ch; escaped = false; continue; }
    if (ch === '\\') { cur += ch; escaped = true; continue; }

    if (quote !== null) {
      cur += ch;
      if (ch === quote) quote = null;
      continue;
    }
    if (ch === '"' || ch === "'") { quote = ch; cur += ch; continue; }

    if (ch === '\n' || ch === ';') {
      out.push(cur); cur = ''; continue;
    }
    if (ch === '|' || ch === '&') {
      out.push(cur); cur = '';
      // `||` / `&&` 吃掉第二个字符
      if (command[i + 1] === ch) i++;
      continue;
    }
    cur += ch;
  }
  out.push(cur);
  return out.filter((s) => s.trim().length > 0);
}

// ---------------------------------------------------------------- 路径

/**
 * 把路径规范化成绝对、无 `.`/`..` 的形式（纯字符串处理，不碰文件系统）。
 *
 * 不做 realpath —— 那需要 IO，而且符号链接的解析在真正执行时可能已经变了。
 * 这里只做词法规范化，配合「不允许路径里有 `..` 逃逸」的保守判断。
 *
 * @param {string} p
 * @param {string} cwd
 * @returns {string|null} 无法确定时返回 null
 */
function normalizePath(p, cwd) {
  if (typeof p !== 'string' || p.length === 0) return null;

  let s = p;

  // 去掉 shell 里常见的引号残留
  s = s.replace(/^['"]|['"]$/g, '');

  // 有变量/命令替换 → 无法静态确定，交给调用方按「未知」处理
  if (/[$`]/.test(s)) return null;

  // ~ 展开
  if (s === '~') s = '/var/mobile';
  else if (s.startsWith('~/')) s = '/var/mobile' + s.slice(1);

  // 相对路径按 cwd 展开
  if (!s.startsWith('/')) {
    if (typeof cwd !== 'string' || cwd.length === 0) return null;
    s = cwd.replace(/\/+$/, '') + '/' + s;
  }

  // 词法规范化
  const parts = [];
  for (const seg of s.split('/')) {
    if (seg === '' || seg === '.') continue;
    if (seg === '..') { parts.pop(); continue; }
    parts.push(seg);
  }
  return '/' + parts.join('/');
}

/**
 * target 是否等于 root 或在其之下。
 * @param {string} target 已规范化的绝对路径
 * @param {string} root 已规范化的绝对路径
 */
function isUnder(target, root) {
  if (target === root) return true;
  const r = root.endsWith('/') ? root : root + '/';
  return target.startsWith(r);
}

// ---------------------------------------------------------------- 检查

/**
 * 从一段命令里找出「写入目标」路径。
 *
 * @param {string} segment
 * @param {string} cwd
 * @returns {{path: string, reason: string}[]}
 */
function collectWriteTargets(segment, cwd) {
  const found = [];

  // ---- 1. 重定向 ----
  // 匹配 > >> 2> &> >| 等，捕获后面的目标
  const redirRe = /(?:^|[\s;|&(])(?:\d?>>?|&>>?|>\|)\s*("[^"]*"|'[^']*'|[^\s;|&<>()]+)/g;
  let m;
  while ((m = redirRe.exec(segment)) !== null) {
    const raw = m[1];
    // `>&1` / `>&2` 这类 fd 复制，不是文件
    if (/^&\d+$/.test(raw)) continue;
    const p = normalizePath(raw, cwd);
    if (p === null) continue;
    if (SAFE_TARGETS.has(p)) continue;
    found.push({ path: p, reason: '重定向写入' });
  }

  // ---- 2. 写入型命令 ----
  const words = splitWords(segment);
  if (words.length === 0) return found;

  // 跳过前缀命令，找到真正的命令名
  let idx = 0;
  while (idx < words.length && PREFIX_COMMANDS.has(words[idx])) {
    idx++;
    // 跳过前缀命令的选项
    while (idx < words.length && words[idx].startsWith('-')) idx++;
  }
  if (idx >= words.length) return found;

  // 取 basename（可能是 /bin/rm 这种绝对路径调用）
  const cmd = words[idx].split('/').pop();
  const rule = WRITE_COMMANDS[cmd];
  if (rule === undefined) return found;

  const rest = words.slice(idx + 1);
  // 去掉选项（保留 `-` 单独一个的情况）
  const positional = [];
  let sawInPlace = false;
  for (const w of rest) {
    if (w === '--') continue;
    if (w.startsWith('-') && w.length > 1) {
      // sed -i / --in-place
      if (cmd === 'sed' && /^-[a-zA-Z]*i/.test(w)) sawInPlace = true;
      if (w === '--in-place') sawInPlace = true;
      continue;
    }
    positional.push(w);
  }

  /** 按规则挑出要检查的位置参数 */
  let targets = [];
  if (rule === 'all') {
    targets = positional;
  } else if (rule === 'last') {
    if (positional.length > 0) targets = [positional[positional.length - 1]];
  } else if (rule === 'all-after-mode') {
    // chmod 755 a b c → 跳过第一个（模式）
    targets = positional.slice(1);
  } else if (rule === 'dd-of') {
    for (const w of rest) {
      if (w.startsWith('of=')) targets.push(w.slice(3));
    }
  } else if (rule === 'sed-inplace') {
    if (sawInPlace) targets = positional;
  }

  for (const t of targets) {
    const p = normalizePath(t, cwd);
    if (p === null) continue;
    if (SAFE_TARGETS.has(p)) continue;
    found.push({ path: p, reason: `${cmd} 写入` });
  }

  return found;
}

/**
 * 检查一条 shell 命令。
 *
 * @param {string} command 模型提交的原始命令
 * @param {object} opts
 * @param {string} opts.mode 沙箱模式（read-only / workspace-write / danger-full-access）
 * @param {string} opts.workspaceRoot 调用会话的工作区根
 * @param {string[]} opts.writableRoots 允许写入的绝对路径（已规范化）
 * @returns {string|null} null = 放行；字符串 = 拒绝理由（面向模型）
 */
function checkCommand(command, opts) {
  if (typeof command !== 'string' || command.trim().length === 0) return null;

  const mode = (opts && typeof opts.mode === 'string') ? opts.mode : 'workspace-write';
  if (mode === 'danger-full-access') return null;

  const workspaceRoot = opts && typeof opts.workspaceRoot === 'string'
    ? normalizePath(opts.workspaceRoot, '/')
    : null;
  const roots = (opts && Array.isArray(opts.writableRoots) ? opts.writableRoots : [])
    .map((r) => normalizePath(r, '/'))
    .filter((r) => r !== null);

  // workspace-write 但一个根都没有 → 无法判断，放行（避免把 agent 全堵死）。
  // read-only 不受此影响：它本来就该拒绝所有写入。
  if (mode === 'workspace-write' && roots.length === 0) return null;

  const cwd = workspaceRoot ?? '/';

  for (const segment of splitSegments(command)) {
    const targets = collectWriteTargets(segment, cwd);
    for (const t of targets) {
      const contained = mode === 'workspace-write'
        && roots.some((r) => isUnder(t.path, r));
      if (contained) continue;

      if (mode === 'read-only') {
        return [
          `[sandbox: file access denied under read-only mode]`,
          ``,
          `当前是只读模式，不能写入（这条命令要写 ${t.path}：${t.reason}）。`,
          ``,
          `只读模式下可以照常读文件、跑查询类命令。`,
          `需要写入 → 让用户把会话切到 workspace-write。`,
        ].join('\n');
      }

      const list = roots.map((r) => '  · ' + r).join('\n');
      return [
        `[sandbox: file access denied under workspace-write mode]`,
        ``,
        `命令要写入 ${t.path}（${t.reason}），但它不在可写范围内。`,
        `可写的目录：`,
        list,
        ``,
        `换一种做法：`,
        `· 需要临时文件 → 写到工作区里，或用 $TMPDIR`,
        `· 需要改系统文件 → 先告诉用户，让他自己决定（不要绕过）`,
      ].join('\n');
    }
  }
  return null;
}

export { checkCommand };
/** 导出内部函数给测试用（生产代码不要依赖）。 */
export const _internal = {
  splitSegments, splitWords, normalizePath, isUnder,
  collectWriteTargets, WRITE_COMMANDS,
};
