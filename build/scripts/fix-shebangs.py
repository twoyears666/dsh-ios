#!/usr/bin/env python3
"""
fix-shebangs.py —— 把包内脚本的 shebang 规范成 rootless 上真实存在的绝对路径。

## 为什么必须改

iOS 的系统根是**封印的只读卷，本来就不带 shell**：

    /bin/ 里只有 df、ps 之类，没有 sh

shell 都在越狱前缀下：`/var/jb/usr/bin/{sh,dash,bash,zsh}`。

shebang 是**内核**解析的。`#!/bin/sh` 在 rootless 上就是 ENOENT。

### 为什么「终端里能跑，Node spawn 就不行」

Procursus 的 bash/zsh **链接了 libiosexec**，它会自己读脚本的 shebang
并按 `SHEBANG_REDIRECT_PATH`（rootless 下是 `/var/jb`）重写解释器路径，
所以 `#!/bin/sh` 在终端里能跑。

但 **Node 的 `child_process.spawn()` 是裸 `posix_spawn`**，没有这层拦截，
内核直接 ENOENT。于是：

    bash/zsh 里跑 pnpm   → 正常
    dsh 里 spawn pnpm    → ENOENT（plugin_manager 报错就是这个）

## 改哪些

只改**指向 rootless 上不存在的路径**的：

    #!/bin/sh            → #!/var/jb/usr/bin/sh
    #! /bin/sh           → #!/var/jb/usr/bin/sh
    #!/usr/bin/env sh    → #!/var/jb/usr/bin/sh
    #!/bin/bash          → #!/var/jb/usr/bin/bash
    #!/usr/bin/env bash  → #!/var/jb/usr/bin/bash

**不动** `#!/usr/bin/env node` 这类 —— `/usr/bin/env` 是系统自带的，
`node` 由 PATH 决定，而内核 PATH 里有 `/var/jb/usr/bin`（实测确认），
能解析到我们的 node wrapper。改它反而会把路径写死进第三方文件。

## 用法

    python3 fix-shebangs.py <root> [--check]

`--check` 只报告不改，用于 CI 断言。
"""

import os
import sys

# 第一行 → 目标第一行
RULES = {
    '#!/bin/sh': '#!/var/jb/usr/bin/sh',
    '#! /bin/sh': '#!/var/jb/usr/bin/sh',
    '#!/usr/bin/env sh': '#!/var/jb/usr/bin/sh',
    '#!/bin/bash': '#!/var/jb/usr/bin/bash',
    '#! /bin/bash': '#!/var/jb/usr/bin/bash',
    '#!/usr/bin/env bash': '#!/var/jb/usr/bin/bash',
}

# 这些是 ELF/Mach-O 等二进制，读到 '#' 开头纯属巧合，跳过
BINARY_MAGIC = (b'\xcf\xfa\xed\xfe', b'\xce\xfa\xed\xfe', b'\xca\xfe\xba\xbe',
                b'\x7fELF', b'\x00asm', b'\x1f\x8b', b'\xfd7zXZ')


def classify(path):
    """返回 (旧第一行, 新第一行) 或 None。"""
    try:
        with open(path, 'rb') as f:
            head = f.read(512)
    except OSError:
        return None
    if not head or head.startswith(BINARY_MAGIC):
        return None
    nl = head.find(b'\n')
    if nl < 0:
        return None
    first = head[:nl].rstrip(b'\r')
    try:
        text = first.decode('utf-8')
    except UnicodeDecodeError:
        return None
    if text in RULES:
        return text, RULES[text]
    return None


def rewrite(path, old, new):
    with open(path, 'rb') as f:
        raw = f.read()
    nl = raw.find(b'\n')
    cr = b'\r' if raw[:nl].endswith(b'\r') else b''
    with open(path, 'wb') as f:
        f.write(new.encode('utf-8') + cr + b'\n' + raw[nl + 1:])


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    root = sys.argv[1]
    check_only = '--check' in sys.argv
    if not os.path.isdir(root):
        print(f'❌ 不是目录: {root}', file=sys.stderr)
        return 1

    found = []
    for dirpath, dirnames, filenames in os.walk(root):
        # ⚠ DEBIAN/ 里的维护者脚本（preinst/postinst/prerm）**不能动**。
        # 它们由 dpkg 直接 exec，而 Procursus 的 dpkg 链接了 libiosexec，
        # `#!/bin/sh` 本来就能跑；改成依赖 /var/jb/usr/bin/sh 反而多一层
        # 风险 —— 万一 dash 还没装，postinst 起不来，dpkg 立刻变半配置，
        # 那是这个项目最不能出现的事故。
        dirnames[:] = [d for d in dirnames if d != 'DEBIAN']
        for name in filenames:
            full = os.path.join(dirpath, name)
            if os.path.islink(full) or not os.path.isfile(full):
                continue
            hit = classify(full)
            if not hit:
                continue
            old, new = hit
            rel = os.path.relpath(full, root)
            found.append((rel, old, new))
            if not check_only:
                rewrite(full, old, new)

    if check_only:
        if found:
            print(f'❌ 还有 {len(found)} 个脚本的 shebang 在 rootless 上不存在：')
            for rel, old, _ in sorted(found):
                print(f'    {rel}  ← {old}')
            return 1
        print('  ✅ 所有 shebang 都是 rootless 上真实存在的绝对路径')
        return 0

    print(f'  shebang 规范化: 改了 {len(found)} 个文件')
    for rel, old, new in sorted(found):
        print(f'    {rel}: {old} → {new}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
