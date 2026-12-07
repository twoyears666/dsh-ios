/*
 * pnpm_launch.c —— Mach-O 形式的 pnpm 入口。
 *
 * ## 为什么需要它
 *
 * `plugin_manager` 用 `execa(options.command ?? 'pnpm', ...)` 启动 pnpm。
 * 设备上的 `/var/jb/usr/bin/pnpm` 是个 **shell 脚本**，而 iOS 上
 * `execve` 一个脚本会走「解析 shebang → 执行解释器」这条路径，
 * 从 Node 的 `child_process.spawn()` 发起时被 AMFI 拒绝：
 *
 *     spawnSync('/var/jb/usr/bin/pnpm')  →  error: EPERM, status: null
 *
 * 而 Mach-O 二进制能正常 spawn（node / bash / 都验过）。
 * 所以这里做一个**编译好的 pnpm 入口**，让 plugin_manager 有东西可 spawn。
 *
 * ## 它做什么
 *
 * 把 `pnpm <args...>` 翻译成：
 *
 *     <node> --jitless --expose-internals <pnpm.cjs> <args...>
 *
 * 路径都写死成绝对路径 —— 不依赖 PATH、不依赖 shebang、不依赖
 * 调用方给的环境变量。这三样在这台设备上都出过问题。
 *
 * 环境变量覆盖（调试用）：
 *     DSH_PNPM_NODE   node 二进制路径
 *     DSH_PNPM_CJS    pnpm.cjs 路径
 *     DSH_PNPM_JIT=1  不带 --jitless
 */

#include <errno.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

/* node 真身在 App bundle 里（iOS 只允许 App exec 自己 bundle 内的二进制） */
static const char *kNodeCandidates[] = {
    "/var/jb/Applications/DSH.app/runtime/node",
    "/var/jb/usr/lib/dsh/bin/node",
};

static const char *kPnpmCjs =
    "/var/jb/usr/lib/dsh/libexec/pnpm/bin/pnpm.cjs";

/* pnpm 自带的 store/cache 目录都放到数据区，避免写只读位置 */
static const char *kDataRoot = "/var/mobile/Media/deepseek-harness";

static const char *data_root(void) {
    const char *env = getenv("DSH_CACHE_DIR");
    return (env && *env) ? env : kDataRoot;
}

static const char *pick_node(void) {
    /* DSH_NODE 是内核环境里就有的变量（和 shell 版 pnpm 一致），
       DSH_PNPM_NODE 是这个 launcher 专用的调试开关 */
    const char *env = getenv("DSH_PNPM_NODE");
    if (env && *env) return env;
    env = getenv("DSH_NODE");
    if (env && *env) return env;
    for (size_t i = 0; i < sizeof(kNodeCandidates) / sizeof(kNodeCandidates[0]); i++) {
        if (access(kNodeCandidates[i], X_OK) == 0) return kNodeCandidates[i];
    }
    return kNodeCandidates[0];   /* 让后面的错误信息带上路径 */
}

int main(int argc, char **argv) {
    const char *node = pick_node();
    const char *cjs = getenv("DSH_PNPM_CJS");
    if (!cjs || !*cjs) cjs = kPnpmCjs;

    if (access(node, X_OK) != 0) {
        fprintf(stderr, "pnpm: 找不到 node 运行时（%s）\n", node);
        fprintf(stderr, "      重装 com.twoyears.node 即可\n");
        return 127;
    }
    if (access(cjs, R_OK) != 0) {
        fprintf(stderr, "pnpm: 找不到 pnpm 本体（%s）\n", cjs);
        fprintf(stderr, "      重装 com.twoyears.dsh 即可\n");
        return 127;
    }

    /* 参数：node [--jitless] --expose-internals <cjs> <原参数...> */
    int n = argc - 1;                       /* 用户参数个数 */
    char **av = calloc((size_t)n + 6, sizeof(char *));
    if (!av) {
        fprintf(stderr, "pnpm: 内存不足\n");
        return 127;
    }

    int k = 0;
    av[k++] = (char *)node;

    /*
     * 默认 --jitless。
     *
     * CS_DEBUGGED 不继承，从 plugin_manager 起的进程拿不到 JIT 授权，
     * 不带这个参数就会 SIGBUS。想自己试：DSH_PNPM_JIT=1
     * （除非该进程已被越狱授权，否则大概率还是崩 —— 那不是 bug）。
     */
    const char *jit = getenv("DSH_PNPM_JIT");
    if (!(jit && strcmp(jit, "1") == 0)) {
        av[k++] = "--jitless";
    }

    av[k++] = "--expose-internals";
    av[k++] = (char *)cjs;
    for (int i = 1; i < argc; i++) av[k++] = argv[i];
    av[k] = NULL;

    /*
     * 把 pnpm 的目录变量指到数据区。
     *
     * 不这么做的话 pnpm 会按默认值往 $HOME 下写，而内核的 HOME 是
     * /var/mobile（用户明确要求不要改），那里对某些操作不可写。
     */
    char pnpmHome[512], xdgData[512], xdgCache[512], npmCache[512], store[512];
    const char *root = data_root();
    snprintf(pnpmHome, sizeof(pnpmHome), "%s/pnpm", root);
    snprintf(xdgData,  sizeof(xdgData),  "%s/pnpm-data", root);
    snprintf(xdgCache, sizeof(xdgCache), "%s/pnpm-cache", root);
    snprintf(npmCache, sizeof(npmCache), "%s/npm-cache", root);
    snprintf(store,    sizeof(store),    "%s/pnpm/store", root);

    /*
     * 建目录。pnpm 对 store 目录不存在会直接失败，
     * 而 cache 目录可能被用户/清理脚本删掉（实测踩过）。
     * 失败不致命 —— pnpm 自己也会尝试建。
     */
    const char *dirs[] = { pnpmHome, xdgData, xdgCache, npmCache, store };
    for (size_t i = 0; i < sizeof(dirs) / sizeof(dirs[0]); i++) {
        /* 逐级建：store 是 pnpm/store 这种两级路径 */
        char tmp[512];
        snprintf(tmp, sizeof(tmp), "%s", dirs[i]);
        for (char *q = tmp + 1; *q; q++) {
            if (*q != '/') continue;
            *q = '\0';
            mkdir(tmp, 0755);
            *q = '/';
        }
        mkdir(tmp, 0755);
    }
    setenv("PNPM_HOME", pnpmHome, 0);            /* 0 = 已有值不覆盖 */
    setenv("XDG_DATA_HOME", xdgData, 0);
    setenv("XDG_CACHE_HOME", xdgCache, 0);
    setenv("npm_config_cache", npmCache, 0);
    setenv("npm_config_store_dir", store, 0);

    /* PATH 补上越狱前缀 —— 调用方的 PATH 未必有 */
    const char *oldPath = getenv("PATH");
    char newPath[1024];
    snprintf(newPath, sizeof(newPath),
             "/var/jb/usr/bin:/var/jb/bin:%s",
             (oldPath && *oldPath) ? oldPath : "/usr/bin:/bin");
    setenv("PATH", newPath, 1);

    pid_t pid = 0;
    int rc = posix_spawn(&pid, node, NULL, NULL, av, environ);
    free(av);
    if (rc != 0) {
        fprintf(stderr, "pnpm: 启动 node 失败: %s\n", strerror(rc));
        return 127;
    }

    int st = 0;
    while (waitpid(pid, &st, 0) < 0) {
        if (errno != EINTR) return 127;
    }
    if (WIFEXITED(st)) return WEXITSTATUS(st);
    if (WIFSIGNALED(st)) return 128 + WTERMSIG(st);
    return 127;
}
