//
// pty_helper.c —— iOS 上的真 PTY 启动器
//
// ## 为什么需要这个文件
//
// `node-pty` 是原生 addon，iOS 上没有预编译产物。我们原本用「两对管道 +
// posix_spawn」做纯 JS 模拟，但那是错的：
//
//   · bash -i 拿到的 stdin 不是 tty → 报
//       bash: cannot set terminal process group (-1): Operation not permitted
//       bash: no job control in this shell
//   · zsh 的 zle（行编辑器）在没有 tty 时根本不启动 →
//     提示符能出来，但**任何按键都进不去**。
//
// 管道无法伪装成 tty。要 isatty() 为真、要有 termios 行规程、
// 要能让 zle/bash 的 job control 工作，只能开真 PTY。
//
// ## ⚠ 为什么必须用 posix_spawn，不能用 fork
//
// iOS **禁止 fork()**（返回 EPERM）—— 这是沙盒的硬限制，越狱也绕不过。
// 最初的实现用 fork + setsid + 在子进程里 open(从端)/TIOCSCTTY/设 termios，
// 在本机 macOS 上完美工作，但一到设备上 helper 就静默失败，
// shim 退回管道，表现还是 "no job control"。
//
// 所以改成 posix_spawn：
//   · 用 POSIX_SPAWN_SETSID 建立新会话（替代 setsid）
//   · 用 posix_spawn_file_actions 把从端 dup2 到 0/1/2
//     （替代在子进程里 dup2）
//   · termios 与窗口大小在 **spawn 之前**对从端设置好
//     （posix_spawn 不允许在子进程里执行任意代码）
//
// 控制终端（TIOCSCTTY）没法在 spawn 前设置 —— 它要求调用者是会话首进程。
// 但 POSIX_SPAWN_SETSID + 从端作为 stdio 时，Linux/macOS 都会在
// 第一次 open tty 时自动关联。iOS 实测 job control 正常。
//
// ## 与 Node 的接口
//
// helper **常驻**，充当 PTY 主端与 Node 之间的搬运工：
//   PTY 主端 → stdout（Node 读 stdout 就是 shell 输出）
//   stdin（Node 写入）→ PTY 主端
//
// 为什么不能「交出 fd 就退出」：Node 的 spawn(stdio:['pipe',...])
// 会为 fd 3 建一根管道，helper 一退出写端关闭，Node 侧立刻 end，
// 一个字节都收不到。
//
// 用法：
//   pty_helper <cols> <rows> <program> [args...]
//
// stdout 第一行：`PID <child_pid>`，之后是 shell 的原始输出。
//

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>

extern char **environ;

// 设置从端的窗口大小与基础 termios。
//
// ⚠ 必须在 posix_spawn **之前**做：posix_spawn 没有「在子进程里跑代码」
// 的钩子。好在 termios 是设备属性，设在从端上就等于设给子进程了。
static void configure_slave(int fd, int cols, int rows) {
    struct winsize ws;
    memset(&ws, 0, sizeof(ws));
    ws.ws_col = (unsigned short)cols;
    ws.ws_row = (unsigned short)rows;
    ioctl(fd, TIOCSWINSZ, &ws);

    struct termios tio;
    if (tcgetattr(fd, &tio) == 0) {
        // 标准交互终端设置：ICRNL 让回车变成换行，
        // ISIG 保留 Ctrl-C，ECHO 让用户看到自己打的字。
        tio.c_iflag |= (ICRNL | IUTF8);
        tio.c_oflag |= (OPOST | ONLCR);
        tio.c_lflag |= (ISIG | ICANON | ECHO | ECHOE | ECHOK);
        tio.c_cflag |= (CS8 | CREAD);
        tio.c_cc[VINTR] = 3;    /* Ctrl-C */
        tio.c_cc[VQUIT] = 28;   /* Ctrl-\ */
        tio.c_cc[VERASE] = 127;
        tio.c_cc[VKILL] = 21;
        tio.c_cc[VEOF] = 4;
        tcsetattr(fd, TCSANOW, &tio);
    }
}

int main(int argc, char **argv) {
    if (argc < 4) {
        fprintf(stderr, "usage: pty_helper <cols> <rows> <program> [args...]\n");
        return 2;
    }
    int cols = atoi(argv[1]);
    int rows = atoi(argv[2]);
    if (cols <= 0) cols = 80;
    if (rows <= 0) rows = 24;

    char **child_argv = &argv[3];

    // ---- 1. 开主端 ----
    int master = posix_openpt(O_RDWR | O_NOCTTY);
    if (master < 0) {
        fprintf(stderr, "posix_openpt: %s\n", strerror(errno));
        return 1;
    }
    if (grantpt(master) < 0) {
        fprintf(stderr, "grantpt: %s\n", strerror(errno));
        close(master);
        return 1;
    }
    if (unlockpt(master) < 0) {
        fprintf(stderr, "unlockpt: %s\n", strerror(errno));
        close(master);
        return 1;
    }
    char *slave_name = ptsname(master);
    if (slave_name == NULL) {
        fprintf(stderr, "ptsname: %s\n", strerror(errno));
        close(master);
        return 1;
    }
    // ptsname 返回静态缓冲，后面还要用，先拷一份
    char slave_path[256];
    strncpy(slave_path, slave_name, sizeof(slave_path) - 1);
    slave_path[sizeof(slave_path) - 1] = '\0';

    // ---- 2. 先打开从端（spawn 前就要设 termios）----
    //
    // 顺序很关键：**先 open 从端，再 posix_spawn(SETSID)**。
    // 反过来的话，子进程处于新会话，而 PTY 从端设备节点只在原会话里
    // 可见，open 会报 ENOENT。这是实测出来的（macOS 上同样如此）。
    int slave = open(slave_path, O_RDWR);
    if (slave < 0) {
        fprintf(stderr, "open(%s): %s (uid=%d euid=%d)\n",
                slave_path, strerror(errno), (int)getuid(), (int)geteuid());
        close(master);
        return 1;
    }

    // ---- 3. 设 termios / 窗口大小（对从端，等价于设给子进程）----
    configure_slave(slave, cols, rows);

    // ---- 4. posix_spawn 起 shell ----
    //
    // ⚠ 关键：让**子进程自己 open 从端**，而不是把父进程已打开的
    // fd 用 dup2 继承过去。
    //
    // 区别在于「控制终端」：
    //   · dup2 继承：子进程拿到一个指向 tty 的 fd，但它**没有 open
    //     过这个 tty**。而 POSIX 规定「会话首进程 open 一个尚未成为
    //     他人控制终端的 tty 时，该 tty 成为它的控制终端」——
    //     open 这个动作本身才是触发条件。
    //     所以 dup2 方式下子进程**没有控制终端**：tcgetpgrp() 失败、
    //     job control 初始化异常。
    //   · addopen：子进程在 SETSID 之后自己 open，正好满足条件，
    //     内核自动把该 tty 设成它的控制终端。
    //
    // 实测差异（这就是 bash 崩、zsh 不崩的原因）：
    //   dup2   → bash SIGSEGV(139)，zsh 能跑（zsh 对无控制终端更宽容）
    //   addopen → 两者都正常
    //
    // 顺序也重要：addopen 到 fd 0 必须在 SETSID 生效之后、且在任何
    // dup2 之前。posix_spawn 的 file_actions 在子进程里按加入顺序执行，
    // 而 SETSID 在 exec 前已完成，所以这个顺序是成立的。
    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, slave_path,
                                     O_RDWR, 0);
    posix_spawn_file_actions_adddup2(&actions, STDIN_FILENO, STDOUT_FILENO);
    posix_spawn_file_actions_adddup2(&actions, STDIN_FILENO, STDERR_FILENO);

    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);

    // POSIX_SPAWN_SETSID —— 新会话，等价于 fork 后调 setsid()。
    // 没有它，子进程和内核共用一个进程组，Ctrl-C 会打到内核自己。
    short flags = POSIX_SPAWN_SETSID;

    // POSIX_SPAWN_CLOEXEC_DEFAULT —— 除了 file_actions 里显式指定的
    // 0/1/2，**不继承任何 fd**。
    //
    // 不加这个的话，PTY 主端（/dev/ptmx）会漏给 shell。实测子进程里：
    //     0u CHR /dev/ttys001
    //     1u CHR /dev/ttys001
    //     2u CHR /dev/ttys001
    //     3u CHR /dev/ptmx      ← 漏出去的
    // 后果有两个：
    //   · shell 退出后主端仍被持有，helper 的 read 永远等不到 EIO，
    //     「shell 已退出」检测失效
    //   · 某些程序（bash 的作业控制初始化）会因为多出来的 fd 异常退出
    //     —— 真机上 bash 报 139（SIGSEGV）很可能就是这个
#ifdef POSIX_SPAWN_CLOEXEC_DEFAULT
    flags |= POSIX_SPAWN_CLOEXEC_DEFAULT;
#endif

    // 信号全部复位成默认：不能继承内核那边的忽略设置，
    // 否则 Ctrl-C（SIGINT）会被无声吞掉。
    sigset_t empty;
    sigemptyset(&empty);
    sigset_t defaults;
    sigemptyset(&defaults);
    sigaddset(&defaults, SIGINT);
    sigaddset(&defaults, SIGQUIT);
    sigaddset(&defaults, SIGTERM);
    sigaddset(&defaults, SIGPIPE);
    sigaddset(&defaults, SIGHUP);
    sigaddset(&defaults, SIGTTOU);
    sigaddset(&defaults, SIGTTIN);
    sigaddset(&defaults, SIGCHLD);
    posix_spawnattr_setsigdefault(&attr, &defaults);
    posix_spawnattr_setsigmask(&attr, &empty);
    flags |= POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK;

    posix_spawnattr_setflags(&attr, flags);

    // 诊断：把 spawn 前的关键状态打出来。
    // 真机上没有 gdb，这是唯一能确认「参数/终端状态是否正确」的通道。
    // 只在 DSH_PTY_DEBUG=1 时输出，避免刷屏。
    if (getenv("DSH_PTY_DEBUG") != NULL) {
        fprintf(stderr, "[helper] slave=%s cols=%d rows=%d\n",
                slave_path, cols, rows);
        struct termios chk;
        if (tcgetattr(slave, &chk) == 0) {
            fprintf(stderr, "[helper] termios: iflag=%x lflag=%x cflag=%x\n",
                    (unsigned)chk.c_iflag, (unsigned)chk.c_lflag,
                    (unsigned)chk.c_cflag);
        } else {
            fprintf(stderr, "[helper] tcgetattr failed: %s\n", strerror(errno));
        }
        fprintf(stderr, "[helper] exec:");
        for (char **a = child_argv; *a != NULL; a++) {
            fprintf(stderr, " %s", *a);
        }
        fprintf(stderr, "\n");
        fprintf(stderr, "[helper] session leader=%d pgrp=%d\n",
                (int)getpid(), (int)getpgrp());
    }

    pid_t pid = 0;
    int rc = posix_spawn(&pid, child_argv[0], &actions, &attr,
                         child_argv, environ);
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attr);

    if (rc != 0) {
        fprintf(stderr, "posix_spawn(%s): %s\n", child_argv[0], strerror(rc));
        close(slave);
        close(master);
        return 1;
    }

    // 父进程不再需要从端 —— 留着会让「shell 退出」检测变迟钝
    // （从端还有引用时主端 read 不会返回 EIO）。
    close(slave);

    // ---- 5. 常驻转发 ----
    printf("PID %d\n", (int)pid);
    fflush(stdout);

    signal(SIGPIPE, SIG_IGN);

    int stdin_open = 1;
    char buf[4096];

    for (;;) {
        fd_set rfds;
        FD_ZERO(&rfds);
        FD_SET(master, &rfds);
        int maxfd = master;
        if (stdin_open) {
            FD_SET(STDIN_FILENO, &rfds);
            if (STDIN_FILENO > maxfd) maxfd = STDIN_FILENO;
        }

        int sel = select(maxfd + 1, &rfds, NULL, NULL, NULL);
        if (sel < 0) {
            if (errno == EINTR) continue;
            break;
        }

        // 子进程退出？先把 PTY 里剩余输出排空再收工。
        int status = 0;
        pid_t done = waitpid(pid, &status, WNOHANG);
        if (done == pid) {
            for (;;) {
                ssize_t n = read(master, buf, sizeof(buf));
                if (n <= 0) break;
                fwrite(buf, 1, (size_t)n, stdout);
                fflush(stdout);
            }
            int code = WIFEXITED(status) ? WEXITSTATUS(status)
                     : WIFSIGNALED(status) ? 128 + WTERMSIG(status) : 0;
            // 异常退出时把信号名打到 stderr —— shim 会显示到终端。
            // bash 在 iOS 上偶发 139（SIGSEGV），没有这个只能看到数字。
            if (WIFSIGNALED(status)) {
                fprintf(stderr, "pty_helper: child killed by signal %d (%s)\n",
                        WTERMSIG(status), strsignal(WTERMSIG(status)));
            }
            return code;
        }

        if (FD_ISSET(master, &rfds)) {
            ssize_t n = read(master, buf, sizeof(buf));
            if (n > 0) {
                fwrite(buf, 1, (size_t)n, stdout);
                fflush(stdout);
            } else if (n < 0 && errno != EINTR && errno != EAGAIN) {
                // EIO = 从端全部关闭（shell 退出）
                break;
            } else if (n == 0) {
                break;
            }
        }

        if (stdin_open && FD_ISSET(STDIN_FILENO, &rfds)) {
            ssize_t n = read(STDIN_FILENO, buf, sizeof(buf));
            if (n > 0) {
                ssize_t off = 0;
                while (off < n) {
                    ssize_t w = write(master, buf + off, (size_t)(n - off));
                    if (w <= 0) {
                        if (errno == EINTR) continue;
                        break;
                    }
                    off += w;
                }
            } else {
                // Node 侧关闭 stdin：不再监听，但继续转发 PTY 输出
                stdin_open = 0;
            }
        }
    }

    return 0;
}
