/*
 * jit_exec.c —— 带 JIT 授权地启动一个子进程（iOS）。
 *
 * ## 为什么需要它
 *
 * iOS 强制 W^X：只有带 **CS_DEBUGGED** 代码签名标志的进程才允许 JIT。
 * 这个标志**不继承** —— 父进程有，fork+exec 出来的子进程没有。所以：
 *
 *   · App 起内核时能授权（它有 POSIX_SPAWN_START_SUSPENDED 的时机）
 *   · 从 shell 起的 node / pnpm 拿不到授权 → V8 一碰 JIT 页就 SIGBUS
 *     （终端显示 `zsh: bus error`）
 *
 * entitlement（allow-jit / dynamic-codesigning）在 iOS 上**不充分**，
 * 真正放行的是 CS_DEBUGGED。
 *
 * ## 为什么 shell 做不到
 *
 * 必须「进程已创建、但还没执行到 V8 初始化」这个窗口里授权。
 * `cmd & pid=$!; kill -STOP $pid` 有竞态 —— V8 可能已经初始化完了。
 * 只有 posix_spawn(POSIX_SPAWN_START_SUSPENDED) 能精确停在这个点。
 *
 * ## 用法
 *
 *   jit_exec [--fallback-jitless] <program> [args...]
 *
 * 流程：
 *   1. START_SUSPENDED 起子进程（此刻它还没跑起来）
 *   2. 请求越狱给它 CS_DEBUGGED
 *      · 先试 libjailbreak 的 JIT 符号
 *      · 再试 `jbctl proc_set_debugged <pid>`
 *   3. 成功 → SIGCONT，等它结束，原样透传退出码/信号
 *      失败 → 杀掉（它还没执行到 V8），改用 --jitless 重起
 *
 * `--fallback-jitless` 表示「JIT 不可用时给参数前面加 --jitless」。
 * 不带这个开关就只试 JIT，失败直接报错。
 *
 * 这个程序本身不需要任何特殊权限 —— 它只是 spawn + 调越狱接口。
 */

#include <dlfcn.h>
#include <errno.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

/* 越狱暴露的库（不同越狱/版本路径不一样，挨个试） */
static const char *kLibs[] = {
    "/var/jb/usr/lib/libjailbreak.dylib",
    "/var/jb/usr/lib/libjailbreak/libjailbreak.dylib",
    "/var/jb/usr/lib/libroothide.dylib",
    "/usr/lib/libjailbreak.dylib",
    "/var/jb/basebin/libjailbreak.dylib",
};

/* 不同版本导出的 JIT 符号名 */
static const char *kSyms[] = {
    "jbclient_jit_enable",
    "jbdJITEnable",
    "jbdJITEnableProcess",
    "jbd_jit_enable",
    "jailbreakd_jit_enable",
    "enable_jit",
    "JITEnable",
    "jitEnable",
};

/* jbctl 的常见位置（Dopamine 在 /var/jb/usr/bin） */
static const char *kJbctl[] = {
    "/var/jb/usr/bin/jbctl",
    "/var/jb/basebin/jbctl",
    "/usr/bin/jbctl",
};

typedef int (*jit_fn_t)(pid_t);

/* ---------------------------------------------------------------- 工具 */

static int spawn_suspended(pid_t *pid, char *const argv[], int suspended) {
    posix_spawnattr_t attr;
    posix_spawnattr_init(&attr);

    short flags = POSIX_SPAWN_SETSID;   /* 脱离调用者的进程组，Ctrl-C 不误杀 */
    if (suspended) flags |= POSIX_SPAWN_START_SUSPENDED;
    posix_spawnattr_setflags(&attr, flags);

    int rc = posix_spawn(pid, argv[0], NULL, &attr, argv, environ);
    posix_spawnattr_destroy(&attr);
    return rc;
}

/* 等子进程，返回它该有的退出码 */
static int reap(pid_t pid) {
    int st = 0;
    while (waitpid(pid, &st, 0) < 0) {
        if (errno != EINTR) return 127;
    }
    if (WIFEXITED(st)) return WEXITSTATUS(st);
    if (WIFSIGNALED(st)) {
        int sig = WTERMSIG(st);
        fprintf(stderr, "jit_exec: 子进程被信号 %d 终止 (%s)\n",
                sig, strsignal(sig));
        return 128 + sig;
    }
    return 127;
}

/* ---------------------------------------------------------------- JIT */

/*
 * 先试 libjailbreak 导出的 JIT 函数。返回 1 表示成功授权。
 */
static int jit_via_lib(pid_t pid) {
    for (size_t i = 0; i < sizeof(kLibs) / sizeof(kLibs[0]); i++) {
        void *h = dlopen(kLibs[i], RTLD_NOW);
        if (!h) continue;
        for (size_t j = 0; j < sizeof(kSyms) / sizeof(kSyms[0]); j++) {
            jit_fn_t fn = (jit_fn_t)dlsym(h, kSyms[j]);
            if (!fn) continue;
            errno = 0;
            int rc = fn(pid);
            if (rc == 0) return 1;
        }
        /* 这个库没有可用符号，换下一个 */
    }
    return 0;
}

/*
 * 再试 jbctl 命令。Dopamine 的 jbctl 有 proc_set_debugged <pid>，
 * 正是给进程打上 CS_DEBUGGED。
 */
static int jit_via_jbctl(pid_t pid) {
    for (size_t i = 0; i < sizeof(kJbctl) / sizeof(kJbctl[0]); i++) {
        if (access(kJbctl[i], X_OK) != 0) continue;

        char pidbuf[16];
        snprintf(pidbuf, sizeof(pidbuf), "%d", (int)pid);
        char *argv[] = { (char *)kJbctl[i], "proc_set_debugged", pidbuf, NULL };

        pid_t helper = 0;
        if (spawn_suspended(&helper, argv, 0) != 0) continue;

        int st = 0;
        if (waitpid(helper, &st, 0) < 0) continue;
        if (WIFEXITED(st) && WEXITSTATUS(st) == 0) return 1;
    }
    return 0;
}

/* ---------------------------------------------------------------- 主流程 */

/* 用 --jitless 重起（只有在调用方允许时才用） */
static int run_with_jitless(char *prog, char **args, int nargs) {
    /* args 是 [prog, a1, a2, ...]，共 nargs 项 */
    char **av = calloc((size_t)nargs + 2, sizeof(char *));
    if (!av) { fprintf(stderr, "jit_exec: 内存不足\n"); return 127; }

    int k = 0;
    av[k++] = prog;
    av[k++] = "--jitless";
    for (int i = 1; i < nargs; i++) av[k++] = args[i];
    av[k] = NULL;

    pid_t pid = 0;
    int rc = spawn_suspended(&pid, av, 0);
    free(av);
    if (rc != 0) {
        fprintf(stderr, "jit_exec: 起 %s 失败: %s\n", prog, strerror(rc));
        return 127;
    }
    return reap(pid);
}

static void usage(void) {
    fprintf(stderr,
            "用法: jit_exec [--fallback-jitless] <program> [args...]\n");
}

int main(int argc, char **argv) {
    int fallback = 0;
    int argi = 1;

    if (argc > 1 && strcmp(argv[1], "--fallback-jitless") == 0) {
        fallback = 1;
        argi = 2;
    }
    if (argc <= argi) { usage(); return 2; }

    char *prog = argv[argi];
    int nargs = argc - argi;          /* prog + 参数 */
    char **args = &argv[argi];

    /* 1) 暂停着创建 —— 此刻还没执行到 V8 */
    pid_t pid = 0;
    int rc = spawn_suspended(&pid, args, 1);
    if (rc != 0) {
        fprintf(stderr, "jit_exec: 起 %s 失败: %s\n", prog, strerror(rc));
        return 127;
    }

    /* 2) 在 V8 初始化之前授权 */
    int ok = jit_via_lib(pid);
    if (!ok) ok = jit_via_jbctl(pid);

    if (!ok) {
        /* 授权不了。它还停着，直接杀，改用 --jitless。 */
        kill(pid, SIGKILL);
        waitpid(pid, NULL, 0);
        if (!fallback) {
            fprintf(stderr, "jit_exec: 这台设备无法为 %s 打开 JIT\n", prog);
            return 126;
        }
        return run_with_jitless(prog, args, nargs);
    }

    /* 3) 放行 */
    kill(pid, SIGCONT);
    int code = reap(pid);

    /*
     * 授权成功但进程还是被 SIGBUS/SIGSEGV 打死 —— 说明「接口返回成功」
     * 不等于真能用（不同越狱/芯片行为不一致）。这种情况下用 --jitless
     * 重来一次，而不是让用户看到一次莫名的崩溃。
     */
    if (fallback && (code == 128 + SIGBUS || code == 128 + SIGSEGV)) {
        fprintf(stderr,
                "jit_exec: JIT 已授权但进程仍崩（%d），改用 --jitless 重试\n",
                code);
        return run_with_jitless(prog, args, nargs);
    }

    return code;
}
