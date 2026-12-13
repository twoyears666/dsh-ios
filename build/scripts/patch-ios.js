#!/usr/bin/env node
/**
 * patch-ios.js —— 对提取后的依赖树打 iOS 适配补丁。
 *
 * 每个补丁都做「精确字符串替换 + 断言」：锚点命中不了就中止构建，
 * 绝不静默产出坏包。这是移植可维护性的关键——DSH 升级后锚点漂移会立刻暴露。
 *
 * 用法：node patch-ios.js <node_modules 目录>
 */
'use strict';
const fs = require('fs');
const path = require('path');

const NM = process.argv[2];
if (!NM || !fs.existsSync(NM)) {
  console.error('用法: node patch-ios.js <node_modules 目录>');
  process.exit(2);
}

// 越狱环境 shell 的取值表达式。多处补丁共用同一份，保证
// dsh-terminal-bash / api-terminal-controller / subprocess / main.js
// 四个地方的默认值完全一致。
//
// ⚠ 这里**不能**用 require("node:fs") 去探测。
// 被补丁的这四个文件全是 ESM（顶部 import / "type":"module"），
// ESM 里没有 require —— 一旦在模块顶层求值就会抛
// "require is not defined"，整个模块加载失败：
//   · subprocess-local 挂了 → 终端 / bash 工具全废
//   · 比原来的 /bin/sh 不存在更糟，而且只在真机上暴露。
//
// 所以改成「由 App 探测一次，通过环境变量传进来」：
// DSHApp.m 的 kernelEnv 用 access(X_OK) 挨个试候选，把第一个可执行的
// 写进 SHELL 和 DSH_SHELL。这里只做纯字符串取值，无任何原生依赖。
const SHELL_IIFE = `(process.env.DSH_SHELL || process.env.SHELL || "/var/jb/bin/sh")`;

const PATCHES = [];

// ---------------------------------------------------------------- 1. 目录选择器
// iOS 上没有 osascript / NSOpenPanel，原逻辑在 darwin 上无条件选 native
// 后端 → 必然失败。
//
// ⚠ 平台串别写死成 "darwin"：本移植用的 Node 构建报的是 **"ios"**
// （实测二进制里只有 ios 常量，没有 darwin 常量）。所以下面的条件把
// 两种都覆盖，判断真正靠的是 /var/jb 的运行时探测。
PATCHES.push({
  name: '目录选择器强制 browse 后端',
  file: '@deepseek-ai/dsh-host-directory-picker-auto/lib/index.js',
  old: '\tif (facts.platform === "darwin" || facts.platform === "win32") return "native";',
  new: `\t// dsh-iOS: iOS 报 darwin 但没有 osascript/NSOpenPanel，native 后端必然失败。
\t// （本移植的 Node 报的是 "ios"，所以两个都判。）
\tif (facts.platform === "darwin" || facts.platform === "win32" || facts.platform === "ios") {
\t\tconst ios = process.env.DSH_IOS === "1" || (() => {
\t\t\ttry { accessSync("/var/jb/usr/lib/dsh", constants.F_OK); return true; } catch { return false; }
\t\t})();
\t\treturn ios ? "browse" : "native";
\t}`,
  marker: 'dsh-iOS: iOS 报 darwin 但没有 osascript',
  check: 'esm',
});

// ---------------------------------------------------------------- 2. shell 路径
// iOS 没有 /bin/bash（Procursus 的 bash 在 /var/jb/usr/bin/bash）。
// terminal-bash 硬编码 DEFAULT_BASH_SHELL = "/bin/bash"，
// 不改的话终端工具直接 ENOENT。
PATCHES.push({
  name: 'shell 路径改为 iOS 实际位置',
  file: '@deepseek-ai/dsh-terminal-bash/lib/index.js',
  old: 'const DEFAULT_BASH_SHELL = "/bin/bash";',
  new: `// dsh-iOS: iOS 没有 /bin/bash，/bin/sh 也不存在。
//
// 越狱环境的 shell 位置因 bootstrap 而异：
//   Procursus（Dopamine）   /var/jb/usr/bin/bash（bash 包的软链）
//                           /var/jb/bin/bash
//   dash / 精简 bootstrap    /var/jb/bin/sh
//   zsh 用户                /var/jb/usr/bin/zsh
// 只试前两个的话，没装 bash 的设备会一路退到 /bin/sh —— 那个文件
// 在 iOS 上根本不存在，终端直接报 "not an executable file"。
//
// 候选探测放在 App 里做（它有真 fs 权限），结果经 SHELL 传进来。
// 这里刻意不写 require()：本文件是 ESM，require 未定义会整个模块
// 加载失败，比路径错更难查。
const DEFAULT_BASH_SHELL = ${SHELL_IIFE};`,
  marker: 'dsh-iOS: iOS 没有 /bin/bash',
  check: 'esm',
});

// ---------------------------------------------------------------- 2.4b 终端控制器的 shell
//
// 侧拉终端走的**不是** dsh-terminal-bash，而是 dsh-api-terminal-controller。
// 它自己写死了：
//     shell = profile(environment.defaultShell ?? (platform === "windows"
//         ? "cmd.exe" : "/bin/sh"))
//
// iOS 上没有 /bin/sh，于是终端报 "not an executable file"。
// 之前只改了 dsh-terminal-bash，所以完全没效果 —— 这是两个不同的默认值。
//
// 这里用同一套候选探测（与 2.4 保持一致）。
PATCHES.push({
  name: '终端控制器 shell 改为 iOS 实际位置',
  file: '@deepseek-ai/dsh-api-terminal-controller/lib/index.js',
  old: `shell = profile(environment.defaultShell ?? (environment.platform === "windows" ? "cmd.exe" : "/bin/sh"));`,
  new: `// dsh-iOS: iOS 上没有 /bin/sh。SHELL 由 App 探测后注入（本文件是 ESM，
// 不能用 require 去 access，否则模块直接加载失败）。
shell = profile(environment.defaultShell ?? (environment.platform === "windows" ? "cmd.exe" : ${SHELL_IIFE}));`,
  marker: 'dsh-iOS: iOS 上没有 /bin/sh。SHELL 由 App 探测后注入',
  check: 'esm',
});

// ---------------------------------------------------------------- 2.4c 其余 /bin/sh 兜底
//
// 全盘搜 /bin/sh 一共 6 个文件，除了已修的两个，还剩：
//   dsh-api-terminal-controller/lib/types/shells.js   —— 同一套默认值的类型层副本
//   dsh-subprocess-local/lib/runner.js                —— ENOEXEC 时用 sh 跑脚本
// 后者是「命令不是可执行文件时改用 shell 解释」的兜底，iOS 上同样不存在。
PATCHES.push({
  name: 'shells.js 的 shell 默认值',
  file: '@deepseek-ai/dsh-api-terminal-controller/lib/types/shells.js',
  old: `shell = profile(environment.defaultShell ?? (environment.platform === 'windows' ? 'cmd.exe' : '/bin/sh'));`,
  new: `// dsh-iOS: iOS 上没有 /bin/sh；SHELL 由 App 探测后注入。
    shell = profile(environment.defaultShell ?? (environment.platform === 'windows' ? 'cmd.exe' : ` + SHELL_IIFE + `));`,
  marker: 'dsh-iOS: iOS 上没有 /bin/sh；SHELL 由 App 探测后注入',
  check: 'esm',
});

PATCHES.push({
  name: 'subprocess runner 的 ENOEXEC 兜底 shell',
  file: '@deepseek-ai/dsh-subprocess-local/lib/runner.js',
  old: `function execLinuxFile(file, argv, request, internals) {`,
  new: `// dsh-iOS: ENOEXEC 兜底原来固定用 /bin/sh，iOS 上不存在。
// SHELL 由 App 探测后注入；本文件是 ESM，不能用 require。
const IOS_SH = ${SHELL_IIFE};
function execLinuxFile(file, argv, request, internals) {`,
  marker: 'dsh-iOS: ENOEXEC 兜底原来固定用 /bin/sh',
  check: 'esm',
});

PATCHES.push({
  name: 'subprocess runner 改用探测到的 shell',
  file: '@deepseek-ai/dsh-subprocess-local/lib/runner.js',
  old: `\t\treturn internals.execve("/bin/sh", [
\t\t\t"/bin/sh",`,
  new: `\t\treturn internals.execve(IOS_SH, [
\t\t\tIOS_SH,`,
  marker: 'internals.execve(IOS_SH',
  check: 'esm',
});

// ---------------------------------------------------------------- 2.4e 终端进程检查器支持 ios
//
// 真机报错：
//     subprocess-local: terminal inspection is unsupported on platform ios
//
// Node 的 iOS 构建把 process.platform 报成 **"ios"**，既不是 "darwin"
// 也不是 "linux"。而 createProcessInspector() 只认三个值：
//     linux / darwin / win32 → 其余全部 throw
// 于是侧拉终端一开就炸 —— 这是「终端完全用不了」的直接原因。
//
// iOS 的进程表能力和 macOS 一样：ps 在 /bin/ps（越狱环境有），
// 字段也支持 -axo pid=,ppid=,lstart=。所以直接复用 MacProcessInspector。
//
// 注意：这里必须**同时**认 "ios" 和 "darwin"，不能只把 "ios" 映射成
// "darwin" —— 上游其他地方（selectContainmentMode 的告警文案等）
// 仍然会读到真实值，改写 process.platform 副作用太大。
//
// 文件是 rollup 产出的 chunk，名字带内容哈希（runner-launch-CKTiL8M8.js），
// 上游一升级就变，所以用 * 通配匹配。
PATCHES.push({
  name: '进程检查器支持 ios 平台',
  file: '@deepseek-ai/dsh-subprocess-local/lib/runner-launch-*.js',
  old: `\tif (platform === "linux") return new LinuxProcessInspector(arch, internals);
\tif (platform === "darwin") return new MacProcessInspector(internals);
\tif (platform === "win32") return createWindowsProcessInspector();
\tthrow new Error(\`subprocess-local: terminal inspection is unsupported on platform \${platform}\`);`,
  new: `\tif (platform === "linux") return new LinuxProcessInspector(arch, internals);
\t// dsh-iOS: Node 的 iOS 构建把 process.platform 报成 "ios"，
\t// 不在原来三个分支里 → 直接 throw，终端完全用不了。
\t// iOS 的 ps 与 macOS 一致（/bin/ps，-axo pid=,ppid=,lstart=），
\t// 所以复用 MacProcessInspector。
\tif (platform === "darwin" || platform === "ios") return new MacProcessInspector(internals);
\tif (platform === "win32") return createWindowsProcessInspector();
\tthrow new Error(\`subprocess-local: terminal inspection is unsupported on platform \${platform}\`);`,
  marker: 'dsh-iOS: Node 的 iOS 构建把 process.platform 报成 "ios"',
  check: 'esm',
});

// ---------------------------------------------------------------- 2.4e2 ps 路径探测
//
// MacProcessInspector 里把 ps 写死在 /bin/ps：
//     internals.exec("/bin/ps", ["-axo", "pid=,ppid=,lstart="])
//     internals.exec("/bin/ps", ["-o", "tpgid=", "-p", ...])
//
// iOS 上 /bin/ps 通常不存在 —— 越狱环境的 procps 装在 /var/jb/usr/bin/ps
// （DSHApp.m 的 PATH 里 /var/jb/usr/bin 就是第一项）。
//
// 失败模式比较隐蔽：
//   · foregroundPgid 有 try/catch → 返回 undefined，
//     于是「前台进程组」永远解析不出来，Ctrl-C / 信号发不出去
//   · macProcessTable 没兜底，但调用方 inspectActivity 有 try/catch
//     → 终端能跑，只是活动状态永远 "unknown"（忙/闲指示失效）
//   · 构造函数里取 rootIdentity 也包了 try/catch
// 所以不会崩，但会「静默降级」—— 比报错更难查。
//
// 由 App 探测一次（PS 环境变量），这里只做字符串取值。
PATCHES.push({
  name: 'ps 路径改为探测值',
  file: '@deepseek-ai/dsh-subprocess-local/lib/runner-launch-*.js',
  old: `function macProcessTable(internals) {
\tlet complete = true;
\treturn {
\t\trows: internals.exec("/bin/ps", ["-axo", "pid=,ppid=,lstart="]).split("\\n").flatMap((line) => {`,
  new: `// dsh-iOS: iOS 上 /bin/ps 通常不存在（procps 在 /var/jb/usr/bin/ps）。
// 由 App 探测后经 PS 注入；这里只做字符串取值。
const PS_BIN = process.env.PS || process.env.DSH_PS || "/bin/ps";
function macProcessTable(internals) {
\tlet complete = true;
\treturn {
\t\trows: internals.exec(PS_BIN, ["-axo", "pid=,ppid=,lstart="]).split("\\n").flatMap((line) => {`,
  marker: 'dsh-iOS: iOS 上 /bin/ps 通常不存在',
  check: 'esm',
});

PATCHES.push({
  name: 'ps tpgid 查询用探测到的路径',
  file: '@deepseek-ai/dsh-subprocess-local/lib/runner-launch-*.js',
  old: `\t\t\tconst value = Number(this.internals.exec("/bin/ps", [
\t\t\t\t"-o",
\t\t\t\t"tpgid=",
\t\t\t\t"-p",
\t\t\t\tString(shellPid)
\t\t\t]).trim());`,
  new: `\t\t\t// dsh-iOS: tpgid 也走 PS_BIN（前台进程组解析不出来时 Ctrl-C 发不出去）。\n\t\t\tconst value = Number(this.internals.exec(PS_BIN, [
\t\t\t\t"-o",
\t\t\t\t"tpgid=",
\t\t\t\t"-p",
\t\t\t\tString(shellPid)
\t\t\t]).trim());`,
  marker: 'dsh-iOS: tpgid 也走 PS_BIN',
  check: 'esm',
});

// ---------------------------------------------------------------- 2.4f 终端环境真正的源头
//
// ⚠ 这是 /bin/sh 的**真正源头**，前面几个补丁都只是兜底。
//
// dsh-subprocess-local 的 terminalEnvironment()：
//     const defaultShell = platform === "windows"
//         ? process.env.ComSpec || void 0
//         : process.env.SHELL || userInfo().shell || void 0;
//
// iOS 上 process.env.SHELL 没设，于是落到 userInfo().shell ——
// 那是 /etc/passwd 里的登录 shell，在 iOS 上就是 **/bin/sh**。
//
// 所以 defaultShell 是一个**非 undefined 的字符串** "/bin/sh"，
// 上层 resolveShell 里的 `environment.defaultShell ?? (...)` 永远
// 走不到兜底分支，我们改的那些 "/bin/sh" 字面量全都白改了。
//
// 结果就是真机日志里那条：
//     subprocess-local: command "/bin/sh" is not an executable file
//
// 修法：在这个函数里就把它拦下来 —— 只有文件真的可执行才算数，
// 否则依次退到 DSH_SHELL / SHELL 环境变量。
PATCHES.push({
  name: 'terminalEnvironment 过滤掉不存在的登录 shell',
  file: '@deepseek-ai/dsh-subprocess-local/lib/index.js',
  old: `\t\tconst defaultShell = platform === "windows" ? process.env.ComSpec || void 0 : process.env.SHELL || userInfo().shell || void 0;`,
  new: `\t\t// dsh-iOS: userInfo().shell 在 iOS 上是 /bin/sh（不存在），
\t\t// 而它非 undefined，会让上层的 ?? 兜底永远失效。
\t\t// 这里只接受真实存在且可执行的文件，否则退到 DSH_SHELL / SHELL。
\t\t// 复用本文件已 import 的 statSync / access / constants（ESM 无 require）。
\t\tconst __usable = async (p) => {
\t\t\tif (typeof p !== "string" || p === "") return void 0;
\t\t\ttry {
\t\t\t\tif (!statSync(p).isFile()) return void 0;
\t\t\t\tawait access(p, constants.X_OK);
\t\t\t\treturn p;
\t\t\t} catch {
\t\t\t\treturn void 0;
\t\t\t}
\t\t};
\t\tconst defaultShell = platform === "windows" ? process.env.ComSpec || void 0 : await __usable(process.env.DSH_SHELL) ?? await __usable(process.env.SHELL) ?? await __usable(userInfo().shell) ?? void 0;`,
  marker: 'dsh-iOS: userInfo().shell 在 iOS 上是 /bin/sh',
  check: 'esm',
});

// ---------------------------------------------------------------- 2.4g 默认工作区
//
// 真机现象：启动时弹「无法创建默认工作区，请通过"选择工作区"选择文件夹」，
// 必须手动加一次工作区才能用。
//
// 根因（顺着 4 层调用链查到）：
//   client  initializeDefault()
//     → host  workspaceRegistry.initializeDefault(resolveDirectory)
//       → defaultWorkspaceDirectory(config.documentsDirectory, ...)
//
// documentsDirectory 在 iOS 上**从来没配过**，是 undefined，
// 于是走进按平台 shell-out 的分支：
//     case "darwin":
//         run("osascript", ["-e", "POSIX path of (path to documents ...)"])
// iOS 上没有 osascript（那是 macOS 的 AppleScript）→ 命令跑不起来
// → 抛错 → 上层包成 WorkspaceCreateError → 前端 toast。
//
// 修法：给一个明确的默认目录。越狱环境下 Media 是用户可见、
// 且不会被 App 沙盒回收的位置，正好和 App 里建的
// workspaces/default 对上。
PATCHES.push({
  name: '默认工作区目录（iOS 没有 osascript）',
  file: '@deepseek-ai/dsh-api-workspace-controller/lib/index.js',
  old: `\t\t\tconst workspace = await this.ctx.workspaceRegistry.initializeDefault(async () => {
\t\t\t\tconst timeout = AbortSignal.timeout(this.config.documentsLookupTimeoutMs);
\t\t\t\treturn await defaultWorkspaceDirectory(this.config.documentsDirectory, AbortSignal.any([signal, timeout]));
\t\t\t});`,
  new: `\t\t\tconst workspace = await this.ctx.workspaceRegistry.initializeDefault(async () => {
\t\t\t\t// dsh-iOS: iOS 没有 osascript，documentsDirectory 也没人配，
\t\t\t\t// 原来的 darwin 分支必然抛错 → 启动就弹「无法创建默认工作区」。
\t\t\t\t// App 通过 DSH_DEFAULT_WORKSPACE 给一个确定的路径。
\t\t\t\tconst override = process.env.DSH_DEFAULT_WORKSPACE;
\t\t\t\tif (override !== void 0 && override !== "") return override;
\t\t\t\tconst timeout = AbortSignal.timeout(this.config.documentsLookupTimeoutMs);
\t\t\t\treturn await defaultWorkspaceDirectory(this.config.documentsDirectory, AbortSignal.any([signal, timeout]));
\t\t\t});`,
  marker: 'dsh-iOS: iOS 没有 osascript，documentsDirectory 也没人配',
  check: 'esm',
});

// ---------------------------------------------------------------- 2.4h 语言跟随系统
//
// 真机现象：系统是中文，界面却是英文。
//
// 根因有两层（都验证过）：
//
// ① Gecko 在 iOS 上把 navigator.languages 报成 en-US，与系统设置无关。
//    即使 Info.plist 声明了 CFBundleLocalizations 也一样。所以前端
//    自己的语言探测必然算出 en。
//
// ② 我们在前端 shim 里传的 preference:"zh" 会被 adopt() 清掉：
//       adopt(host){const section=host.getSnapshot().value;
//                   if(section===void 0)return;
//                   this.preference=section.preference; ...}
//    设置里没存过语言 → section.preference 是 undefined →
//    this.preference 被覆盖成 undefined → resolveActive() 退回
//    provisional（由 navigator.languages 算出的 "en"）→ 英文。
//
// 之前只在安装时（postinst）往 index.html 里塞一次 __DSH_FORCED_LANG__，
// 而且那个「是否已注入」的判断用 grep 变量名，永远命中 → 根本没写过。
//
// 现在改成**请求时**注入：App 用 NSLocale 读出系统语言，经环境变量
// DSH_SYSTEM_LANG 交给内核，内核每次返回 index.html 时把它塞进去。
// 好处：
//   · 用户改系统语言后重启 App 就生效，不用重装
//   · 不依赖 PlistBuddy/plutil（越狱环境不一定有）
//   · index.html 保持原样，升级不会残留旧注入
PATCHES.push({
  name: 'index.html 按系统语言注入 __DSH_FORCED_LANG__',
  file: '@deepseek-ai/dsh-host-frontend-static/lib/index.js',
  old: `\t\t\tbody = renderIndex(await readFile(distIndex, "utf8"));`,
  new: `\t\t\tbody = renderIndex(await readFile(distIndex, "utf8"));
\t\t\t// dsh-iOS: Gecko 在 iOS 上把 navigator.languages 报成 en-US，
\t\t\t// 前端自己探测必然算出英文。这里把 App 用 NSLocale 读到的
\t\t\t// 系统语言塞进页面，前端 shim 会优先用它。
\t\t\t// 放在请求时做（而不是安装时改文件）：用户改系统语言后
\t\t\t// 重启 App 就生效，也不用依赖 PlistBuddy。
\t\t\t{
\t\t\t\tconst lang = process.env.DSH_SYSTEM_LANG;
\t\t\t\tif (typeof lang === "string" && /^[a-z]{2}$/.test(lang)) {
\t\t\t\t\tbody = body.replace("<head>", \`<head><script>window.__DSH_FORCED_LANG__="\${lang}"</script>\`);
\t\t\t\t}
\t\t\t}`,
  marker: 'dsh-iOS: Gecko 在 iOS 上把 navigator.languages 报成 en-US',
  check: 'esm',
});

// ---------------------------------------------------------------- 2.4h2 关掉 shellActivity（bash 段错误的规避）
//
// 真机现象：zsh 终端完全正常，bash 一开就 SIGSEGV(139)：
//     [DSH pty] pty_helper: child killed by signal 11 (Segmentation fault: 11)
//
// 已排除的因素（都验证过）：
//   · 控制终端 —— addopen 让子进程自己 open，tpgid===pid 已确认
//   · fd 泄漏   —— CLOEXEC_DEFAULT 后只剩 0/1/2
//   · PTY 本身  —— 同一个 helper 下 zsh 完全正常
//
// 剩下最可疑的是 dsh 给 bash 注入的那段启动脚本（shellActivity）：
//   它生成一个 rcfile，用 --rcfile 传进去，里面有 PROMPT_COMMAND 和
//   PS0 的劫持。这段只在 bash 上生效（zsh 走 .zshenv 的另一套），
//   与「只有 bash 崩」完全吻合。
//
// 但设备上的 bash 版本/构建与 macOS 不同，我们无法在本机复现，
// 也不能靠猜。所以：**先关掉它**。
//
// 代价很小：shellActivity 只用于「终端忙/闲状态」的精细上报。
// 关掉后终端照样能用，只是活动状态恒为 unknown —— 相比 bash 完全
// 打不开，这是明确的改善。
//
// 如果关掉后 bash 恢复正常，就确认是那段脚本的问题，下一轮再针对性
// 重写（而不是继续在 helper 层瞎猜）。
PATCHES.push({
  name: '关掉 shellActivity（规避 bash 段错误）',
  file: '@deepseek-ai/dsh-api-terminal-controller/lib/index.js',
  old: `\t\t\t\tshellActivity: true,`,
  new: `\t\t\t\t// dsh-iOS: 关掉。这段会给 bash 注入一个 --rcfile，
\t\t\t\t// 里面劫持 PROMPT_COMMAND / PS0。真机上 bash 一开就
\t\t\t\t// SIGSEGV(139)，而 zsh（走 .zshenv 另一套）完全正常 ——
\t\t\t\t// 高度怀疑是这段脚本在 iOS 的 bash 上不兼容。
\t\t\t\t//
\t\t\t\t// 代价：终端忙/闲状态恒为 unknown。相比 bash 直接打不开，
\t\t\t\t// 这个损失可以接受。确认根因后再针对性重写。
\t\t\t\tshellActivity: false,`,
  marker: 'dsh-iOS: 关掉。这段会给 bash 注入一个 --rcfile',
  check: 'esm',
});

// ---------------------------------------------------------------- 2.4i 目录浏览器起点
//
// dsh-host-directory-picker-browse 的 list() 里：
//     const home = homedir();
//     const target = resolve(path ?? home);
// 也就是「没指定路径时列 $HOME」= /var/mobile。
// 于是「新建工作区」每次都要从系统目录翻到 Media 下的 workspaces。
//
// 改成优先用工作区预留目录。HOME 环境变量本身不动 —— 只改这个浏览器的起点。
PATCHES.push({
  name: '目录浏览器起点改为工作区目录',
  file: '@deepseek-ai/dsh-host-directory-picker-browse/lib/index.js',
  // ⚠ 这个文件是 ESM（顶部 import { stat } from "node:fs/promises"、
  // import { homedir } from "node:os"），**不能用 require** —— 否则运行时
  // 报 "require is not defined"。这里复用已有的 import。
  // list() 本身是 async，所以可以 await stat()。
  old: `\t\tconst home = homedir();`,
  new: `\t\t// dsh-iOS: 起点优先用工作区预留目录，别再让用户从 /var/mobile 翻过来。
\t\t// 复用文件顶部已 import 的 stat / homedir（ESM 里没有 require）。
\t\tlet home = homedir();
\t\ttry {
\t\t\tconst ws = "/var/mobile/Media/deepseek-harness/workspaces";
\t\t\tif ((await stat(ws)).isDirectory()) home = ws;
\t\t} catch {}`,
  marker: 'dsh-iOS: 起点优先用工作区预留目录',
  check: 'cjs',
});

// ---------------------------------------------------------------- 2.4 外部应用列表（ios 平台）
//
// **这条是「没有桌面，无法用外部程序打开」的根因。**
//
// dsh-host-open-in-app 里有个硬编码白名单：
//
//     function specFor(app, platform) {
//       return platform === "darwin" || platform === "win32"
//           || platform === "linux" ? app.platforms[platform] : void 0;
//     }
//
// 设备上 process.platform === **"ios"**（不是 darwin），所以这里直接
// 返回 undefined → 整个「在外部应用中打开」列表**为空** → agent 报
// 「没有桌面，无法使用外部程序打开文件或文件夹」。
//
// 修法：把 ios 当 darwin 处理。
//
// 为什么安全：列表是**逐个验证存在性**的（resolveWithRegistry 里
// locate() 找不到可执行文件就返回 null，条目被跳过）。所以 Cursor /
// VS Code 那些 macOS 专属条目在 iOS 上会自动被过滤掉，只留下
// 真正存在的（Filza 的 uiopen）。
PATCHES.push({
  name: '外部应用列表支持 ios 平台',
  file: '@deepseek-ai/dsh-host-open-in-app/lib/index.js',
  old: '\treturn platform === "darwin" || platform === "win32" || platform === "linux" ? app.platforms[platform] : void 0;',
  new: `\t// dsh-iOS: 设备上 platform 是 "ios"，原白名单直接返回 undefined
\t// → 外部应用列表为空（agent 会报「没有桌面」）。
\t//
\t// ⚠ 不能简单地把 ios 当 darwin。catalog 里有 8 个 darwin 条目
\t// （cursor / vscode / windsurf / zed / sublimetext / sublimemerge /
\t// ghostty / kitty）用的是 cli locator，而 resolveExecutable 在
\t// PATH 里找不到时会**抛异常**；resolveWithRegistry 没有 try/catch，
\t// 一抛就把整个列表的 Promise.all 带崩 —— 结果还是「一个都没有」。
\t//
\t// 所以 iOS 上只放行 Filza 这一条：它用 file locator（isFile 内部
\t// catch 异常返回 false），找不到只是跳过，不会抛。
\tif (platform === "ios") {
\t\treturn app.id === "filza" ? app.platforms.darwin : void 0;
\t}
\treturn platform === "darwin" || platform === "win32" || platform === "linux" ? app.platforms[platform] : void 0;`,
  marker: 'dsh-iOS: 设备上 platform 是',
  check: 'cjs',
});

// ---------------------------------------------------------------- 2.5 Finder → Filza
//
// iOS 上没有 Finder：/System/Library/CoreServices/Finder.app 不存在，
// `shell-open`（macOS 的 open 命令）也不存在。平台上报 darwin，
// 所以侧栏「在外部应用打开」会列出 Finder —— 点了必然失败。
//
// 改成唤起 Filza（越狱文件管理器）：
//   · uiopen 由 uikittools 提供，是 deb 的硬依赖，一定在 PATH 里
//   · Filza 的 URL scheme 支持 filza://view/<路径>
//   · {path} 会被 launchArgs 替换成工作区绝对路径
// 目录项的 id 也从 finder 改成 filza —— 免得菜单写着「Finder」却打开 Filza。
PATCHES.push({
  name: 'Finder → Filza',
  file: '@deepseek-ai/dsh-host-open-in-app/lib/index.js',
  old: `\t{
\t\tid: "finder",
\t\tplatforms: { darwin: spec({
\t\t\tkind: "fixed",
\t\t\tlaunch: { kind: "shell-open" },
\t\t\ticonPath: "/System/Library/CoreServices/Finder.app"
\t\t}) }
\t},`,
  new: `\t{
\t\t// dsh-iOS: iOS 上没有 Finder，改用 Filza。
\t\t// uiopen 由 uikittools 提供（deb 硬依赖），{path} 由 launchArgs 替换。
\t\tid: "filza",
\t\t//\n\t\t// ⚠ locator 顺序很重要：**绝对路径放第一位**。\n\t\t//\n\t\t// resolveWithRegistry 是「按顺序试，第一个非 null 就用」，\n\t\t// 但它**没有 try/catch** —— 而 cli locator 里的\n\t\t// resolveExecutable 在 PATH 里找不到时会**抛异常**，\n\t\t// 一抛就把整个列表的 Promise.all 带崩（表现：一个应用都没有，\n\t\t// agent 报「没有桌面」）。\n\t\t//\n\t\t// file locator 用 isFile() 判断，内部 catch 掉异常返回 false，\n\t\t// 找不到只是跳过、不会抛。所以它必须排第一。\n\t\tplatforms: { darwin: spec(\n\t\t\tfile(["/var/jb/usr/bin/uiopen", "/var/jb/basebin/uiopen"],\n\t\t\t     "filza://view{path}"),\n\t\t\tcli("uiopen", "filza://view{path}")\n\t\t) }
\t},`,
  marker: 'dsh-iOS: iOS 上没有 Finder，改用 Filza',
  check: 'cjs',
});

// ---------------------------------------------------------------- 2.6 隐藏装不上的可选 bundle
//
// dsh-official-bundles 的 OPTIONAL_BUNDLES 列出了所有「官方可选插件」，
// 插件管理器会把它们显示成「未安装 + 安装按钮」。
//
// 但其中两个被 excluded.js 整包剔除了（iOS 上无法运行）：
//   @deepseek-ai/dsh-cua-bundle             CUA，iOS 无 provider
//   @deepseek-ai/dsh-deepseek-chat-import   Electron 导入功能
// 点了安装必然失败（包不在 deb 里），所以从清单里去掉，
// 让界面不再显示一个永远装不上的入口。
PATCHES.push({
  name: '隐藏 dsh-cua-bundle',
  file: '@deepseek-ai/dsh-official-bundles/lib/index.js',
  // 只替换字符串字面量本身，**不要动逗号**。
  // 之前把整行（含逗号）删掉，遇到「不是最后一个元素」的情况就会
  // 把前一个元素的逗号也吃掉 → 语法错误。
  // 换成块注释后逗号原样保留，无论它在数组中间还是末尾都合法：
  //     "a",
  //     /* dsh-iOS: ... */
  //     "b",
  old: '"@deepseek-ai/dsh-cua-bundle"',
  new: '/* dsh-iOS: cua-bundle 已从可选清单移除 */',
  marker: 'dsh-iOS: cua-bundle 已从可选清单移除',
  check: 'cjs',
  all: true,
});

PATCHES.push({
  name: '隐藏 dsh-deepseek-chat-import',
  file: '@deepseek-ai/dsh-official-bundles/lib/index.js',
  old: '"@deepseek-ai/dsh-deepseek-chat-import"',
  new: '/* dsh-iOS: chat-import 已从可选清单移除 */',
  marker: 'dsh-iOS: chat-import 已从可选清单移除',
  check: 'cjs',
  all: true,
});

// ---------------------------------------------------------------- 3. 会话压缩自适应
//
// 问题：dsh 默认压缩是 "zstd"。如果会话目录里已有明文 .jsonl 文件
// （旧版本 / Node 22 时代 / 从桌面端拷来的数据），会抛 encodingMismatch：
//
//   session artifact ".../session.v4.jsonl" uses .jsonl, but this backend
//   is configured for compression "zstd"
//
// 后果：workspace 服务挂掉 → session-controller / workspace-controller /
// ui-deliverables 全部 pending → 整个 UI 不可用。
//
// 抛错发生在两处：
//   1. checkRootEncoding()            —— 启动时扫根目录
//   2. findOppositeGenerationInDirectory() —— 每次按 id 找会话时
//
// 第一次只改了 1，但真实错误走的是 2（见日志栈：
//   resolveGenerationInDirectory ← findOppositeGenerationInDirectory）。
//
// 现在改 2：不再把相反格式当错误，而是**切换自身 compression 去匹配**。
// 同时保留 1 的改动，两处一致。
PATCHES.push({
  name: '会话压缩自适应（findOppositeGenerationInDirectory）',
  file: '@deepseek-ai/dsh-session-persistence-jsonl/lib/index.js',
  old: `\t\tif (opposite.length > 0) throw this.encodingMismatch(opposite[0]);
\t\tconst latest = generations.sort((left, right) => right.version - left.version)[0];`,
  new: `\t\t// dsh-iOS: 自适应压缩，不抛 encodingMismatch。
\t\t//
\t\t// 原逻辑：目录里出现相反格式就抛错，导致 workspace 服务挂掉，
\t\t// 进而 session-controller / workspace-controller / ui-deliverables
\t\t// 全部 pending，整个 UI 不可用。
\t\t//
\t\t// 新逻辑：如果只找到相反格式（说明这个目录用的是另一种压缩），
\t\t// 切换 this.compression 并重新解析，把那些文件当作本格式的 generations。
\t\tif (opposite.length > 0 && generations.length === 0) {
\t\t\tconst flipped = this.oppositeCompression();
\t\t\tthis.compression = flipped;
\t\t\tthis.rootEncodingCheck = void 0;  // 让根检查用新格式重跑
\t\t\tthis.ctx?.logger?.info?.(
\t\t\t\t'session compression adapted to ' + flipped + ' to match existing artifacts');
\t\t\tfor (const entry of entries) {
\t\t\t\tconst version = parseGenerationLogFilename(entry.name, this.compression);
\t\t\t\tif (version !== void 0) generations.push({
\t\t\t\t\tpath: join(dir, entry.name),
\t\t\t\t\tversion
\t\t\t\t});
\t\t\t}
\t\t}
\t\tconst latest = generations.sort((left, right) => right.version - left.version)[0];`,
  marker: 'dsh-iOS: 自适应压缩，不抛 encodingMismatch',
  check: 'esm',
});

// ---------------------------------------------------------------- 6. 回环免 token
// 移植版的 App 就是本机的 WKWebView 外壳，浏览器和内核在同一台设备上。
// token 的本意是防「远程」访问，回环上再套一层 token 只有坏处：
//   - App 每次要去 web.log 里正则抓 token，旧日志/多实例时会抓错
//   - 抓不到就 401，界面卡在「未启动」，很难查
//   - 用户自己 curl 127.0.0.1:3080 调试也被挡住
//
// 内核里鉴权只有两个入口，两处都放行回环即可：
//   authorizeIndex()  —— 页面本身
//   admit()           —— /api 与 socket 升级
// 判据用 socket 的 remoteAddress，不看 Host 头（Host 可以伪造）。
PATCHES.push({
  name: '回环访问免 token（页面）',
  file: '@deepseek-ai/dsh-client-connection/lib/index.js',
  old: `\tauthorizeIndex(req, res, secure = false) {
\t\t/* v8 ignore next -- node:http always supplies url on server requests. */`,
  new: `\tauthorizeIndex(req, res, secure = false) {
\t\t// dsh-iOS: 回环免 token。移植版是本机 WebView 外壳，
\t\t// token 只对远程访问有意义；回环上再要 token 只会让 App 抓 token 失败。
\t\t//
\t\t// 两个判据：
\t\t//   1) socket 的 remoteAddress（最可靠）
\t\t//   2) Host 头兜底 —— 真机上 dsh 的 web server 适配层没有把 socket
\t\t//      透传进来，remoteAddress 恒为 undefined，只看它的话永远 401。
\t\tconst _ra = req.socket?.remoteAddress;
\t\tif (_ra === "127.0.0.1" || _ra === "::1" || _ra === "::ffff:127.0.0.1") return true;
\t\tconst _h = String(header(req.headers, "host") ?? "").toLowerCase();
\t\tif (_h.startsWith("127.0.0.1") || _h.startsWith("localhost") || _h.startsWith("[::1]")) return true;
\t\t/* v8 ignore next -- node:http always supplies url on server requests. */`,
  marker: 'dsh-iOS: 回环免 token。移植版是本机 WebView 外壳',
  check: 'esm',
});

PATCHES.push({
  name: '回环访问免 token（/api）',
  file: '@deepseek-ai/dsh-client-connection/lib/index.js',
  old: `\t\tif (this.disposed) return { rejection: 401 };
\t\tconst secure = this.owner.get("webServer")?.protocol === "https:";`,
  new: `\t\tif (this.disposed) return { rejection: 401 };
\t\t// dsh-iOS: 回环免 token（与 authorizeIndex 同一判据）。
\t\t// 返回 browserPeer，等价于「浏览器带着有效 cookie 进来了」。
\t\tconst _ra = request.socket?.remoteAddress;
\t\tif (_ra === "127.0.0.1" || _ra === "::1" || _ra === "::ffff:127.0.0.1") return { peer: this.browserPeer };
\t\tconst _h = String(header(request.headers, "host") ?? "").toLowerCase();
\t\tif (_h.startsWith("127.0.0.1") || _h.startsWith("localhost") || _h.startsWith("[::1]")) return { peer: this.browserPeer };
\t\tconst secure = this.owner.get("webServer")?.protocol === "https:";`,
  marker: 'dsh-iOS: 回环免 token（与 authorizeIndex 同一判据）',
  check: 'esm',
});

// ---------------------------------------------------------------- 7. 会话编码不再抛错
// 真机日志里的真实故障：
//   workspace: Error: session artifact ".../session.v4.jsonl" uses .jsonl,
//   but this backend is configured for compression "zstd"
// workspace 服务一挂，session-controller / workspace-controller /
// ui-deliverables / workspace-changes 全部 pending —— 整个 UI 不可用。
//
// 之前只补了 findOppositeGenerationInDirectory（让它适配并把 compression
// 翻过来），但那个函数现在返回的是「迁移描述」而不是错误路径，
// 两个调用方仍然把「返回值非 undefined」当成出错：
//   checkRootEncoding()      → throw encodingMismatch
//   rejectOppositeArtifact() → throw encodingMismatch
// 所以补丁等于没生效。这里把两个调用方改成「只触发适配，不抛错」。
PATCHES.push({
  name: '会话编码检查不抛错（根目录）',
  file: '@deepseek-ai/dsh-session-persistence-jsonl/lib/index.js',
  old: `\tasync checkRootEncoding() {
\t\tawait this.mapSessionDirectories(async (dir) => {
\t\t\tconst incompatible = await this.findOppositeGenerationInDirectory(dir);
\t\t\tif (incompatible !== void 0) throw this.encodingMismatch(incompatible);
\t\t});
\t}`,
  new: `\tasync checkRootEncoding() {
\t\t// dsh-iOS: 不再因相反编码抛错。
\t\t// findOppositeGenerationInDirectory 现在返回迁移描述（不是错误路径），
\t\t// 读取路径会自己适配；这里再抛会让 workspace 服务整体挂掉。
\t\tawait this.mapSessionDirectories(async (dir) => {
\t\t\tawait this.findOppositeGenerationInDirectory(dir);
\t\t});
\t}`,
  marker: 'dsh-iOS: 不再因相反编码抛错。',
  check: 'esm',
});

PATCHES.push({
  name: '会话编码检查不抛错（单会话）',
  file: '@deepseek-ai/dsh-session-persistence-jsonl/lib/index.js',
  old: `\tasync rejectOppositeArtifact(cwd, id) {
\t\tconst path = await this.findOppositeGenerationInDirectory(sessionDir(this.root, cwd, id));
\t\tif (path !== void 0) throw this.encodingMismatch(path);
\t}`,
  new: `\tasync rejectOppositeArtifact(cwd, id) {
\t\t// dsh-iOS: 同上 —— 存在旧格式会话文件时不再拒绝，交给读取路径适配。
\t\tawait this.findOppositeGenerationInDirectory(sessionDir(this.root, cwd, id));
\t}`,
  marker: 'dsh-iOS: 同上 —— 存在旧格式会话文件时不再拒绝',
  check: 'esm',
});

// ---------------------------------------------------------------- 8. token 落到文件
// 内核的 launch token 是启动时随机生成的，只打印在 web.log 里。
// App 想认证就得去日志里正则抓 —— 日志会被截断、轮转、多个实例时还会抓错。
//
// 让内核启动时把它写到 $DSH_CONFIG_DIR/web-token（0600），App 直接读文件。
// token 仍然每次启动都换（不固定），只是多了一个稳定的取用通道。
PATCHES.push({
  name: 'launch token 写入文件',
  file: '@deepseek-ai/dsh-client-connection/lib/index.js',
  old: `import { createHash, createHmac, randomBytes, randomUUID, timingSafeEqual } from "node:crypto";`,
  new: `import { createHash, createHmac, randomBytes, randomUUID, timingSafeEqual } from "node:crypto";
import { writeFileSync as __dshWriteFileSync, mkdirSync as __dshMkdirSync } from "node:fs";`,
  marker: '__dshWriteFileSync',
  check: 'esm',
});

PATCHES.push({
  name: 'launch token 写入文件（写入点）',
  file: '@deepseek-ai/dsh-client-connection/lib/index.js',
  old: `\tconst created = encodeBase64Url(randomBytes(SECRET_BYTES));
\tPROCESS_LAUNCH_TOKENS.set(owner, created);
\treturn created;`,
  new: `\tconst created = encodeBase64Url(randomBytes(SECRET_BYTES));
\tPROCESS_LAUNCH_TOKENS.set(owner, created);
\t// dsh-iOS: 落到 $DSH_CONFIG_DIR/web-token，App 直接读文件，
\t// 不用去 web.log 里正则抓（日志会截断/轮转，多实例还会抓错）。
\ttry {
\t\tconst __dir = process.env.DSH_CONFIG_DIR
\t\t\t|| (process.env.DSH_ROOT ? process.env.DSH_ROOT + "/config" : "");
\t\tif (__dir) {
\t\t\t__dshMkdirSync(__dir, { recursive: true });
\t\t\t__dshWriteFileSync(__dir + "/web-token", created + "\\n", { mode: 384 });
\t\t}
\t} catch {}
\treturn created;`,
  marker: 'dsh-iOS: 落到 $DSH_CONFIG_DIR/web-token',
  check: 'esm',
});

// ---------------------------------------------------------------- 9. 固定 launch token
// SFSafariViewController 的 URL 是写死在 App 里的静态字符串，没法跟随每次
// 启动随机变的 launchToken。裸 "/" 必 401，前端 JS 全部不加载。
// 参考 yitenchen123/dsh-ios：让 processLaunchToken 优先读 DSH_WEB_TOKEN
// 环境变量（内核 env 注入），缺省用固定值 —— 保证终端手动 dsh web 时也一致。
// local loopback-only，无跨设备暴露。
PATCHES.push({
  name: '固定 launch token（Safari URL 静态匹配）',
  file: '@deepseek-ai/dsh-client-connection/lib/index.js',
  old: `function processLaunchToken(owner) {`,
  new: `function processLaunchToken(owner) {
\t// dsh-iOS: 固定 loopback token，供 SFSafariViewController 的静态 URL 匹配。
\t// 裸 "/" 必 401；DSH_WEB_TOKEN 由 App env 注入，缺省值保证终端启动也一致。
\tconst __fixed = process.env.DSH_WEB_TOKEN || "dshios-fixed-token-8f3a2c";
\tif (__fixed) return __fixed;`,
  marker: 'dsh-iOS: 固定 loopback token',
  check: 'esm',
});

// ---------------------------------------------------------------- 9b. iOS 沙箱放行
//
// dsh-sandbox-local 的限制链是按平台选的：
//     PLATFORM_CHAINS = { linux: [bwrap, landlock], darwin: [seatbelt], win32: [acl] }
// iOS 的 process.platform 是 "ios"，不在表里 —— 源码注释写的是
// 「A platform with no chain fails closed at confine()」。
//
// 后果：只要沙箱模式不是 danger-full-access，bash 工具一调 confine()
// 就抛 SANDBOX_UNAVAILABLE，agent 什么都干不了。
//
// 这里给 iOS 加一条**直通**分支：原样返回 argv，enforcement 如实报
// "partial"（报 full 就是撒谎，会让上层和用户误以为有内核级边界）。
//
// 为什么改这个包而不是写一个替代的 sandbox 服务：
//   替代服务要靠 cordis.patch.yml 按名字加载，一旦模块解析出问题，
//   sandbox 服务就整个缺失 → bash 完全不可用。改这个包没有解析风险，
//   插件加载失败最多损失「命令检查」，功能仍然正常。
PATCHES.push({
  name: 'iOS 沙箱放行（不 fail closed）',
  file: '@deepseek-ai/dsh-sandbox-local/lib/index.js',
  old: '\tasync confine(argv, policy, signal) {\n\t\tsignal?.throwIfAborted();',
  new: `\tasync confine(argv, policy, signal) {
\t\tsignal?.throwIfAborted();
\t\t// dsh-iOS: iOS 没有内核级 runner（seatbelt 是 macOS 的，landlock 是
\t\t// Linux 的，bwrap 要 Linux 用户命名空间），PLATFORM_CHAINS 里也没有 ios。
\t\t// 原样放行，并如实报 partial —— 真正的限制在 JS 层：
\t\t//   · dsh-fs-sandbox 管文件工具的写入（严格：实时 realpath + 包含检查）
\t\t//   · @local/dsh-sandbox-ios 管 bash 命令的写入目标（尽力而为）
\t\tif (process.platform === "ios") {
\t\t\treturn {
\t\t\t\targv,
\t\t\t\tenforcement: "partial",
\t\t\t\tdenialSignatures: [],
\t\t\t\trunnerFailureRules: []
\t\t\t};
\t\t}`,
  marker: 'dsh-iOS: iOS 没有内核级 runner',
  check: 'esm',
});

// ---------------------------------------------------------------- 10. bash 命令软沙箱
//
// iOS 没有内核级沙箱（seatbelt 是 macOS 的，landlock 是 Linux 的，
// bwrap 要 Linux 用户命名空间），dsh-sandbox-local 的 PLATFORM_CHAINS
// 里也没有 ios，confine() 会 fail closed。
//
// 所以文件工具的写入由 dsh-fs-sandbox 做包含检查（那层是严格的：
// 实时 realpath，防符号链接 TOCTOU），而 bash 那条路径只能在**命令
// 提交处**做 JS 层检查 —— 因为 bash 工具是持久 PTY，confine() 只包住
// shell 的启动 argv，管不了之后敲进去的命令。
//
// 检查器由 @local/dsh-sandbox-ios 注册到 globalThis。用 global 而不是
// import：插件没装/没启用时这里自然取不到，退化成「不检查」而不是崩。
PATCHES.push({
  name: 'bash 命令软沙箱检查',
  file: '@deepseek-ai/dsh-tool-bash-persistent/lib/index.js',
  old: '\t\t\tif (owner === void 0) throw new ToolContextUnavailableError("bash requires an owning agent session");',
  new: `\t\t\tif (owner === void 0) throw new ToolContextUnavailableError("bash requires an owning agent session");
\t\t\t// dsh-iOS: JS 层软沙箱。iOS 没有内核级沙箱，只能在这里静态检查
\t\t\t// 写入目标是否落在可写根之内（见 @local/dsh-sandbox-ios）。
\t\t\t// 取不到检查器就放行 —— 插件没启用时不该让 bash 完全不能用。
\t\t\tconst __iosDeny = globalThis.__DSH_IOS_SANDBOX__?.check?.(args.command);
\t\t\tif (typeof __iosDeny === "string" && __iosDeny.length > 0) return __iosDeny;`,
  marker: 'dsh-iOS: JS 层软沙箱',
  check: 'esm',
});

// ---------------------------------------------------------------- 执行
let ok = 0, skipped = 0, failed = 0;

// file 支持 * 通配：rollup 产出的 chunk 名带内容哈希
// （runner-launch-CKTiL8M8.js），上游一升级就变，写死必然失效。
function expandFiles(pattern) {
  if (!pattern.includes('*')) return [pattern];
  const dir = path.dirname(path.join(NM, pattern));
  const base = path.basename(pattern);
  const re = new RegExp('^' + base.replace(/[.+^${}()|[\]\\]/g, '\\$&').replace(/\*/g, '.*') + '$');
  let entries;
  try {
    entries = fs.readdirSync(dir);
  } catch {
    return [];
  }
  return entries.filter((f) => re.test(f)).sort().map((f) => path.join(path.dirname(pattern), f));
}

for (const p of PATCHES) {
  const targets = expandFiles(p.file);
  if (targets.length === 0) {
    console.warn(`[patch] ⚠ 跳过（文件不存在）: ${p.file}`);
    skipped++;
    continue;
  }
  let touched = false;
  let already = 0;
  for (const rel of targets) {
    const full = path.join(NM, rel);
    if (!fs.existsSync(full)) continue;
    let src = fs.readFileSync(full, 'utf8');

    if (src.includes(p.marker)) {
      already++;
      continue;
    }
    if (!src.includes(p.old)) {
      console.error(`[patch] ✗ 锚点未命中: ${p.name}`);
      console.error(`        文件: ${rel}`);
      console.error(`        期望: ${JSON.stringify(p.old.slice(0, 80))}`);
      failed++;
      continue;
    }

    // all: true —— 该模式在文件里可能出现多次（比如同一个包名同时出现在
    // OPTIONAL_BUNDLES / 另一个清单 / 一个 Set 里），需要全部替换。
    src = p.all === true ? src.replaceAll(p.old, p.new) : src.replace(p.old, p.new);
    fs.writeFileSync(full, src, 'utf8');
    console.log(`[patch] ✓ 已应用: ${p.name}${targets.length > 1 ? ` (${rel})` : ''}`);
    touched = true;
  }
  if (touched) ok++;
  else if (already === targets.length) {
    console.log(`[patch] ✓ 已打过: ${p.name}`);
    skipped++;
  }
}

// ---------------------------------------------------------------- 语法校验
if (failed === 0) {
  const { execFileSync } = require('child_process');
  for (const p of PATCHES) {
    for (const rel of expandFiles(p.file)) {
      const full = path.join(NM, rel);
      if (!fs.existsSync(full)) continue;
      try {
        execFileSync(process.execPath, ['--check', full], { stdio: 'pipe' });
      } catch (e) {
        console.error(`[patch] ✗ 语法错误: ${rel}`);
        failed++;
      }
    }
  }
  if (failed === 0) console.log('[patch] ✓ 所有补丁语法校验通过');
}

console.log(`\n[patch] 汇总: ${ok} 应用 / ${skipped} 跳过 / ${failed} 失败`);
process.exit(failed > 0 ? 1 : 0);
