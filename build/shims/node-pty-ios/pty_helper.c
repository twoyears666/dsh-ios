//
// pty_helper.c —— iOS 上的真 PTY 启动器
//
// ## 为什么需要这个文件
//
// `node-pty` 是原生 addon，iOS 上没有预编译产物。我们原本用「两对管道 +
// posix_spawn」做纯 JS 模拟（见 index.js 的历史注释），但那是错的：
//
//   · bash -i 拿到的 stdin 不是 tty → 报
//       bash: cannot set terminal process group (-1): Operation not permitted
//       bash: no job control in this shell
//   · zsh 的 zle（行编辑器）在没有 tty 时根本不启动 →
//     提示符能出来，但**任何按键都进不去**。
//     iOS 上中文输入法的候选/拼音是输入法自己画的，所以看起来
//     「只有拼音能显示」，实际是一个字都没送进 shell。
//
// 管道无法伪装成 tty。要 isatty() 为真、要有 termios 行规程、
// 要能让 zle/bash 的 job control 工作，只能开真 PTY。
//
// ## 为什么用 C 而不是纯 JS
//
// Node 没有暴露 openpty / posix_openpt。虽然 iOS 的 Darwin 把
// forkpty/openpty 裁掉了，但 **/dev/ptmx 和 posix_openpt 仍在**
// （越狱环境有完整 POSIX）。所以：
//
//   1. posix_openpt(O_RDWR) → 主端 fd
//   2. grantpt / unlockpt / ptsname → 从端名字（/dev/pts/N）
//   3. fork
//   4. 子进程：setsid() → open(从端) → 设为 stdin/stdout/stderr →
//      设 termios → execvp
//   5. 父进程：把主端 fd 交给 Node
//
// ## 与 Node 的接口
//
// 这个 helper 只做「建 PTY + 起进程」，然后把**主端 fd 通过继承的
// fd 3 交给父进程**，自己立刻退出。Node 侧用 fd 3 读写主端。
//
// 用法：
//   pty_helper <cols> <rows> <program> [args...]
//
// 输出（stdout，一行 JSON 风格，便于解析）：
//   "PID <child_pid>\n"
// 失败时写 stderr 并返回非 0。
//
// 关键：fd 3 必须带 FD_CLOEXEC 清掉，否则 Node 拿不到。
// 这里用 dup2 到 3 并确保不被关闭。
//

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <termios.h>
#include <unistd.h>

extern char **environ;

// 把主端 fd 挪到固定的 3 号，方便 Node 侧直接拿。
// 返回 0 成功，-1 失败。
static int move_master_to_fd3(int master) {
    if (master == 3) {
        // 已经是 3：清掉 CLOEXEC
        int flags = fcntl(3, F_GETFD);
        if (flags < 0) return -1;
        if (fcntl(3, F_SETFD, flags & ~FD_CLOEXEC) < 0) return -1;
        return 0;
    }
    if (dup2(master, 3) < 0) return -1;
    close(master);
    int flags = fcntl(3, F_GETFD);
    if (flags < 0) return -1;
    if (fcntl(3, F_SETFD, flags & ~FD_CLOEXEC) < 0) return -1;
    return 0;
}

// 设置从端的窗口大小与基础 termios。
// 不做这一步的话，readline/zle 会按 80x24 且关闭 echo 之类的默认值走，
// 表现为「能输入但看不到自己打的字」。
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
        tio.c_cc[VINTR] = 3;   // Ctrl-C
        tio.c_cc[VQUIT] = 28;  // Ctrl-\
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
    // ptsname 返回静态缓冲，fork 前后都可能被覆盖 —— 先拷一份
    char slave_path[256];
    strncpy(slave_path, slave_name, sizeof(slave_path) - 1);
    slave_path[sizeof(slave_path) - 1] = '\0';

    // ---- 2. fork ----
    pid_t pid = fork();
    if (pid < 0) {
        fprintf(stderr, "fork: %s\n", strerror(errno));
        close(master);
        return 1;
    }

    if (pid == 0) {
        // ---- 子进程 ----
        //
        // ⚠ 顺序是这里最关键的一点，实测出来的：
        //
        //   1. **先 open(从端)** —— 必须在 setsid 之前
        //   2. 再 setsid()
        //   3. 再 TIOCSCTTY 把它设为控制终端
        //   4. dup2 到 0/1/2
        //
        // 如果反过来（先 setsid 再 open 从端），open 会报
        // ENOENT("No such file or directory") —— 因为 setsid 之后
        // 该进程属于新会话，而 PTY 从端设备节点只在原会话里可见。
        // 这个现象非常反直觉，查了很久；实测对比：
        //   open→setsid : slave=4 ok, setsid ok      ✅
        //   setsid→open : open ENOENT                ❌
        //
        // 另一个坑：从端必须在**任何 fork 让位之前**打开，否则主端
        // 一旦无人持有，内核回收从端，同样 ENOENT。

        // 1. 先开从端（此时还在父进程的会话里，设备节点可见）
        int slave = open(slave_path, O_RDWR);
        if (slave < 0) {
            fprintf(stderr, "open(%s): %s (uid=%d euid=%d)\n",
                    slave_path, strerror(errno), (int)getuid(), (int)geteuid());
            _exit(127);
        }

        // 2. 脱离原会话，成为新会话首进程。
        //
        // 如果本来就是首进程（Node 用 detached:true spawn 时会出现），
        // setsid 会 EPERM。那就让位一次：fork 出孙进程，中间进程退出。
        // 注意此时从端已经打开，孙进程继承它，不会因为主端无人持有
        // 而被回收。
        if (setsid() < 0) {
            pid_t again = fork();
            if (again == 0) {
                if (setsid() < 0) {
                    fprintf(stderr, "warn: setsid failed after fork: %s\n", strerror(errno));
                }
            } else if (again > 0) {
                _exit(0);
            } else {
                fprintf(stderr, "fork: %s\n", strerror(errno));
                _exit(127);
            }
        }

        // 3. 设为控制终端。有了它才有 job control（bash 那句
        //    "cannot set terminal process group" 就是缺这一步）。
        //    失败不致命，继续。
        ioctl(slave, TIOCSCTTY, 0);

        // 4. 设窗口大小与 termios（echo/ICRNL/ISIG 等行规程）
        configure_slave(slave, cols, rows);

        // 5. 接到标准流
        dup2(slave, STDIN_FILENO);
        dup2(slave, STDOUT_FILENO);
        dup2(slave, STDERR_FILENO);
        if (slave > STDERR_FILENO) close(slave);

        // 子进程不需要主端
        close(master);

        // 重置信号处理，避免继承父进程的忽略设置
        signal(SIGINT, SIG_DFL);
        signal(SIGQUIT, SIG_DFL);
        signal(SIGTERM, SIG_DFL);
        signal(SIGPIPE, SIG_DFL);
        signal(SIGHUP, SIG_DFL);
        signal(SIGTTOU, SIG_DFL);
        signal(SIGTTIN, SIG_DFL);
        signal(SIGCHLD, SIG_DFL);

        execvp(child_argv[0], child_argv);
        fprintf(stderr, "execvp(%s): %s\n", child_argv[0], strerror(errno));
        _exit(127);
    }

    // ---- 3. 父进程：常驻转发 ----
    //
    // 为什么不能「交出 fd 就退出」：
    // Node 的 spawn(stdio:['ignore','pipe','pipe','pipe']) 会为 fd 3
    // 创建一根管道，helper 的 dup2(master,3) 覆盖的是这根管道的写端。
    // helper 一旦退出，管道写端关闭，Node 侧的 Socket 立刻 end ——
    // 于是拿不到任何 PTY 数据（实测：[fd3] end 紧接着 [helper exit]）。
    //
    // 所以 helper 必须**一直活着**，充当 PTY 主端与 Node 之间的搬运工：
    //   · PTY 主端 → stdout（Node 读 stdout 就是 shell 输出）
    //   · stdin（Node 写入）→ PTY 主端
    //   · 同时监视子进程退出，把它转成 helper 自己的退出码
    //
    // 这样 Node 侧只需要一对普通管道，不涉及任何 fd 传递技巧。

    // 关掉从端在父进程的副本（子进程已持有）
    // master 保持打开。

    // 通知 Node 子进程 pid（第一行，便于解析）
    printf("PID %d\n", (int)pid);
    fflush(stdout);

    // 忽略 SIGPIPE：Node 侧关闭后写入不应杀死 helper
    signal(SIGPIPE, SIG_IGN);
    signal(SIGWINCH, SIG_IGN);

    int stdin_open = 1;
    char buf[4096];

    // 用 select 同时等「Node 写入」和「PTY 输出」
    for (;;) {
        fd_set rfds;
        FD_ZERO(&rfds);
        FD_SET(master, &rfds);
        int maxfd = master;
        if (stdin_open) {
            FD_SET(STDIN_FILENO, &rfds);
            if (STDIN_FILENO > maxfd) maxfd = STDIN_FILENO;
        }

        int rc = select(maxfd + 1, &rfds, NULL, NULL, NULL);
        if (rc < 0) {
            if (errno == EINTR) continue;
            break;
        }

        // 子进程退出？
        int status = 0;
        pid_t done = waitpid(pid, &status, WNOHANG);
        if (done == pid) {
            // 把 PTY 里剩余的输出排空再退出
            for (;;) {
                ssize_t n = read(master, buf, sizeof(buf));
                if (n <= 0) break;
                fwrite(buf, 1, (size_t)n, stdout);
                fflush(stdout);
            }
            int code = WIFEXITED(status) ? WEXITSTATUS(status)
                     : WIFSIGNALED(status) ? 128 + WTERMSIG(status) : 0;
            fprintf(stderr, "child exited %d\n", code);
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
                // Node 侧关闭了 stdin：不再监听，但继续转发 PTY 输出
                stdin_open = 0;
            }
        }
    }

    return 0;
}
