/**
 * node-pty 的 iOS 替代实现（真 PTY）
 *
 * ## 为什么需要
 *
 * `@deepseek-ai/dsh-subprocess-local` 的 `spawnTerminal()` 通过
 * `loadNodePty().spawn(file, args, options)` 启动交互式终端。
 * `node-pty` 是原生 addon（`pty.node`），iOS 上没有预编译产物。
 *
 * ## 为什么必须是真 PTY（重要）
 *
 * 早期版本用「两对管道 + posix_spawn」模拟，注释里写着「对 bash 工具够用」。
 * 那个判断只对**非交互**命令成立。真机上侧拉终端的表现是：
 *
 *   bash:
 *     bash: cannot set terminal process group (-1): Operation not permitted
 *     bash: no job control in this shell
 *   zsh:
 *     提示符能出来，但**任何按键都进不去**。
 *     iOS 上中文输入法的拼音/候选是输入法自己画的，
 *     所以看起来「只有拼音能显示」，实际一个字都没送进 shell。
 *
 * 原因是管道不是 tty：
 *   · bash 拿不到控制终端 → 没有 job control
 *   · zsh 的 zle（行编辑器）检测到非 tty 就不启动 → 不读键
 *   · 没有 termios 行规程 → 没有 echo/ICRNL，输入法提交的字符也进不去
 *
 * 管道无法伪装成 tty。要 `isatty()` 为真、要有行规程、要让 zle/bash
 * 正常工作，只能开真 PTY。
 *
 * ## 怎么做的
 *
 * Node 没暴露 openpty/posix_openpt，所以有一个 C 辅助程序
 * （`pty_helper.c`）负责：
 *   posix_openpt → grantpt → unlockpt → ptsname → fork → setsid →
 *   open(从端) → TIOCSCTTY → 设 termios → execvp
 * 然后把**主端 fd 通过 3 号 fd 交给父进程**，自己退出。
 *
 * 这里用 `child_process.spawn` 起 helper，stdio 里把 fd 3 占位，
 * 拿到主端后包成 Node 的 net.Socket，接口与 node-pty 完全一致。
 *
 * ## 退回路径
 *
 * 如果 helper 不存在或执行失败（比如没编译进去），退回管道模拟，
 * 保证 bash 工具（非交互）仍然可用。此时 `isRealPty` 为 false，
 * 上层可以据此提示用户。
 *
 * ## 接口契约
 *
 * 必须与 node-pty 一致，因为消费方直接调用：
 *   spawn(file, args, options) → {
 *     pid, cols, rows, process,
 *     onData(cb), onExit(cb),
 *     write(data), resize(c, r), kill(sig), pause(), resume()
 *   }
 */

'use strict';

const { spawn: childSpawn, spawnSync } = require('node:child_process');
const { EventEmitter } = require('node:events');
const fs = require('node:fs');
const path = require('node:path');

// ============================================================================
// helper 定位
// ============================================================================

/**
 * 找到 pty_helper 的绝对路径。
 *
 * 打包后它和本文件同目录（build/shims/node-pty-ios/ 整个目录被拷成
 * node_modules/node-pty）。也允许用环境变量覆盖，方便调试。
 */
function findHelper() {
  const fromEnv = process.env.DSH_PTY_HELPER;
  if (fromEnv && fs.existsSync(fromEnv)) return fromEnv;

  const candidates = [
    path.join(__dirname, 'pty_helper'),
    path.join(__dirname, 'bin', 'pty_helper'),
    '/var/jb/usr/lib/dsh/bin/pty_helper',
  ];
  for (const c of candidates) {
    try {
      fs.accessSync(c, fs.constants.X_OK);
      return c;
    } catch {}
  }
  return null;
}

/**
 * 诊断：helper 为什么没被采用。
 *
 * 静默降级是这个 bug 藏了这么久的原因 —— 退回管道后 bash 只会报
 * "no job control"，zsh 干脆不读键，完全看不出是 helper 没起来。
 * 这里把每个候选路径的具体失败原因记下来，供上层显示到终端。
 */
function diagnoseHelper() {
  const lines = [];
  const fromEnv = process.env.DSH_PTY_HELPER;
  if (fromEnv) {
    if (fs.existsSync(fromEnv)) lines.push(`DSH_PTY_HELPER=${fromEnv} ✅`);
    else lines.push(`DSH_PTY_HELPER=${fromEnv} ❌ 不存在`);
  }
  const candidates = [
    path.join(__dirname, 'pty_helper'),
    path.join(__dirname, 'bin', 'pty_helper'),
    '/var/jb/usr/lib/dsh/bin/pty_helper',
  ];
  for (const c of candidates) {
    try {
      const st = fs.statSync(c);
      const mode = (st.mode & 0o777).toString(8);
      try {
        fs.accessSync(c, fs.constants.X_OK);
        lines.push(`${c} ✅ 可执行 (mode ${mode})`);
      } catch (e) {
        lines.push(`${c} ❌ 存在但不可执行 (mode ${mode}, ${e.code})`);
      }
    } catch (e) {
      lines.push(`${c} ❌ ${e.code}`);
    }
  }
  return lines;
}

let helperPath;
let helperChecked = false;
function helper() {
  if (!helperChecked) {
    helperChecked = true;
    helperPath = findHelper();
  }
  return helperPath;
}

function signalNumber(name) {
  const map = {
    SIGINT: 2, SIGKILL: 9, SIGTERM: 15, SIGHUP: 1,
    SIGQUIT: 3, SIGPIPE: 13, SIGTSTP: 20, SIGCONT: 18, SIGWINCH: 28,
  };
  return map[name] || 0;
}

// ============================================================================
// 真 PTY 实现
// ============================================================================

class PtyProcess extends EventEmitter {
  constructor(file, args, options, helperBin) {
    super();

    this.cols = options.cols || 80;
    this.rows = options.rows || 24;
    this.process = file;
    this.isRealPty = true;

    this._exited = false;
    this._exitCode = undefined;
    this._signal = undefined;

    // helper 是**常驻**的转发进程：
    //   · 它在内部建 PTY、fork 出 shell、把 shell 接到从端
    //   · 然后把「PTY 主端 ←→ 自己的 stdin/stdout」打通
    //   · Node 侧只需要一对普通管道
    //
    // 为什么不让 helper「交出 fd 就退出」：那样 fd 3 的管道写端随
    // helper 退出而关闭，Node 的 Socket 立刻 end，一个字节都收不到。
    const child = childSpawn(helperBin, [
      String(this.cols), String(this.rows), file, ...args,
    ], {
      cwd: options.cwd,
      env: options.env,
      stdio: ['pipe', 'pipe', 'pipe'],
    });

    this._helper = child;
    this.pid = undefined;

    // helper 第一行输出 "PID <child_pid>"，其余都是 shell 的输出
    let headerDone = false;
    let headBuf = '';

    child.stdout.on('data', (chunk) => {
      if (this._exited) return;
      if (!headerDone) {
        headBuf += chunk.toString('utf8');
        const nl = headBuf.indexOf('\n');
        if (nl < 0) return;            // pid 行还没收全
        const first = headBuf.slice(0, nl);
        const rest = headBuf.slice(nl + 1);
        const m = /^PID (\d+)\s*$/.exec(first);
        if (m) {
          this.pid = Number(m[1]);
          this.emit('spawn', this.pid);
        }
        headerDone = true;
        headBuf = '';
        if (rest.length > 0) this.emit('data', rest);
        return;
      }
      this.emit('data', chunk.toString('utf8'));
    });

    let errBuf = '';
    child.stderr.on('data', (d) => {
      const text = d.toString('utf8');
      errBuf += text;
      // helper 在 shell 运行期间的诊断（比如子进程被信号杀掉）也要
      // 显示到终端 —— 否则用户只看到 "进程已退出 (139)"，无从下手。
      if (this.pid !== undefined && !this._exited) {
        this.emit('data', `\r\n[DSH pty] ${text.trim()}\r\n`);
      }
    });

    child.on('error', (e) => this._fail(e));

    // helper 退出 = shell 也退出了（helper 常驻到 shell 结束）
    child.on('exit', (code, sig) => {
      if (this._exited) return;
      if (this.pid === undefined) {
        this._fail(new Error(errBuf.trim() || `pty helper exit ${code}`));
        return;
      }
      this._settleExit(code === null ? 0 : code, sig ? signalNumber(sig) : 0);
    });

    // 兜底：拿不到 pid 就超时失败
    this._spawnTimer = setTimeout(() => {
      if (this.pid === undefined && !this._exited) {
        this._fail(new Error(errBuf.trim() || 'pty helper timeout'));
      }
    }, 8000);
  }

  _fail(err) {
    if (this._exited) return;
    this._exited = true;
    this._exitCode = 127;
    clearTimeout(this._spawnTimer);
    this.emit('exit', { exitCode: 127, signal: 0 });
    this.emit('error', err);
  }

  _settleExit(exitCode, signal) {
    if (this._exited) return;
    this._exited = true;
    this._exitCode = exitCode === null ? 0 : exitCode;
    this._signal = signal;
    clearTimeout(this._spawnTimer);
    this.emit('exit', { exitCode: this._exitCode, signal: this._signal });
  }

  onData(cb) {
    this.on('data', cb);
    return { dispose: () => this.off('data', cb) };
  }

  onExit(cb) {
    this.on('exit', cb);
    return { dispose: () => this.off('exit', cb) };
  }

  write(data) {
    if (this._exited) return;
    const stdin = this._helper && this._helper.stdin;
    if (!stdin || !stdin.writable) return;
    try {
      stdin.write(data);
    } catch {}
  }

  resize(cols, rows) {
    this.cols = cols;
    this.rows = rows;
    // 精确的 TIOCSWINSZ 需要 helper 常驻时带一条控制通道；
    // 这里先尽力发 SIGWINCH 让 shell 重排，不至于卡住。
    if (this.pid !== undefined && !this._exited) {
      try { process.kill(this.pid, 'SIGWINCH'); } catch {}
    }
  }

  pause() {
    const o = this._helper && this._helper.stdout;
    if (o) o.pause();
  }

  resume() {
    const o = this._helper && this._helper.stdout;
    if (o) o.resume();
  }

  kill(signal) {
    if (this.pid === undefined) {
      try { this._helper && this._helper.kill('SIGKILL'); } catch {}
      return;
    }
    const sig = signal || 'SIGTERM';
    // helper 里子进程 setsid 过，是进程组组长 → 负 pid 杀整组
    try {
      process.kill(-this.pid, sig);
    } catch {
      try { process.kill(this.pid, sig); } catch {}
    }
  }

  get exitCode() {
    return this._exitCode;
  }
}

// ============================================================================
// 管道退回实现（helper 不可用时）
// ============================================================================

class PipeProcess extends EventEmitter {
  constructor(file, args, options) {
    super();

    this.cols = options.cols || 80;
    this.rows = options.rows || 24;
    this.process = file;
    this.isRealPty = false;
    this._exited = false;
    this._exitCode = undefined;
    this._signal = undefined;

    this._child = childSpawn(file, args, {
      cwd: options.cwd,
      env: options.env,
      stdio: ['pipe', 'pipe', 'pipe'],
      detached: true,
    });

    this.pid = this._child.pid;

    const emitData = (chunk) => {
      if (this._exited) return;
      this.emit('data', chunk.toString('utf8'));
    };
    this._child.stdout.on('data', emitData);
    this._child.stderr.on('data', emitData);

    this._child.on('error', (err) => {
      if (this._exited) return;
      this._exited = true;
      this._exitCode = 127;
      this.emit('exit', { exitCode: 127, signal: 0 });
      this.emit('error', err);
    });

    this._child.on('exit', (code, signal) => {
      if (this._exited) return;
      this._exited = true;
      this._exitCode = code === null ? 0 : code;
      this._signal = signal ? signalNumber(signal) : 0;
      const finish = () => this.emit('exit', { exitCode: this._exitCode, signal: this._signal });
      if (this._child.stdout.readableEnded && this._child.stderr.readableEnded) {
        finish();
      } else {
        let pending = 2;
        // finish 只能跑一次：两条 end 都到 + 200ms 兜底三者是竞态。
        let settled = false;
        const settle = () => { if (settled) return; settled = true; finish(); };
        const done = () => { if (--pending === 0) settle(); };
        this._child.stdout.once('end', done);
        this._child.stderr.once('end', done);
        setTimeout(settle, 200);
      }
    });
  }

  onData(cb) {
    // 退回管道时，先把原因作为第一段输出发给终端 ——
    // 否则用户只看到 "no job control"，完全不知道是 helper 没起来。
    if (this.ptyFallbackReason) {
      const reason = this.ptyFallbackReason;
      this.ptyFallbackReason = undefined;
      setImmediate(() => {
        try {
          let msg = `\r\n[DSH] ${reason}\r\n`;
          if (this.ptyDiagnostics && this.ptyDiagnostics.length > 0) {
            for (const line of this.ptyDiagnostics) msg += `[DSH]   ${line}\r\n`;
          }
          cb(msg);
        } catch {}
      });
    }
    this.on('data', cb);
    return { dispose: () => this.off('data', cb) };
  }

  onExit(cb) {
    this.on('exit', cb);
    return { dispose: () => this.off('exit', cb) };
  }

  write(data) {
    if (this._exited || !this._child.stdin.writable) return;
    try {
      this._child.stdin.write(data);
    } catch {}
  }

  resize(cols, rows) {
    this.cols = cols;
    this.rows = rows;
  }

  pause() {
    this._child.stdout.pause();
    this._child.stderr.pause();
  }

  resume() {
    this._child.stdout.resume();
    this._child.stderr.resume();
  }

  kill(signal) {
    if (this._exited) return;
    try {
      process.kill(-this.pid, signal || 'SIGTERM');
    } catch {
      try { this._child.kill(signal || 'SIGTERM'); } catch {}
    }
  }

  get exitCode() {
    return this._exitCode;
  }
}

// ============================================================================
// 模块导出（与 node-pty 一致）
// ============================================================================

function spawn(file, args, options) {
  const opts = options || {};
  const bin = helper();
  if (bin) {
    try {
      return new PtyProcess(file, args || [], opts, bin);
    } catch (e) {
      // helper 构造失败：退回管道，但把原因记到实例上，
      // 让终端能显示出来（不要再静默降级）。
      const p = new PipeProcess(file, args || [], opts);
      p.ptyFallbackReason =
        `pty_helper 启动失败: ${e && e.message ? e.message : e}`;
      return p;
    }
  }
  const p = new PipeProcess(file, args || [], opts);
  p.ptyFallbackReason =
    '找不到 pty_helper（终端退回管道模式：无 job control、zsh 输入不了）';
  p.ptyDiagnostics = diagnoseHelper();
  return p;
}

/**
 * 当前是否用真 PTY（诊断用，dsh-doctor 可以读）。
 *
 * 注意：这里只判断「helper 存在且可执行」，**不实际运行** ——
 * CI 在 x86 runner 上校验 arm64 iOS 二进制，跑起来会 exec format error。
 */
function usingRealPty() {
  return helper() !== null;
}

/** helper 的绝对路径，找不到返回 null（诊断用）。 */
function helperPathForDiagnostics() {
  return helper();
}

module.exports = { spawn, usingRealPty, helperPathForDiagnostics, diagnoseHelper };
module.exports.default = module.exports;
