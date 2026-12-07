#!/usr/bin/env python3
"""
fix-pnpm-shebang.py —— 把 pnpm 发行版里 `#!/bin/sh` 的脚本改成可移植的形式。

## 问题

pnpm 的 npm 发行版自带一批 shell 脚本：

    dist/node_modules/.bin/node-which
    dist/node_modules/.bin/semver
    dist/node_modules/.bin/node-gyp
    dist/node_modules/.bin/nopt
    dist/node_modules/node-gyp/gyp/gyp

它们的第一行都是 `#!/bin/sh`。rootless 越狱上这个路径不一定能解析
（系统 `/bin/sh` 存在与否因版本/越狱而异，而 `/var/jb/usr/bin/sh`
才是 Procursus 那套）。shebang 是**内核**解析的，libiosexec 那种
dylib 拦截管不到，所以路径不对就是 ENOENT，`pnpm install` 到需要
跑这些脚本时直接失败。

## 修法

统一改成：

    #!/usr/bin/env sh

`/usr/bin/env` 是 iOS 系统自带的，`sh` 由 PATH 决定 —— 不管 `sh` 在
`/bin` 还是 `/var/jb/usr/bin`，都能找到。比硬编码任何一个路径都稳。

用法：

    python3 fix-pnpm-shebang.py <pnpm 目录>
"""

import os
import sys

OLD = '#!/bin/sh'
NEW = b'#!/usr/bin/env sh\n'


def fix_file(path):
    """
    改一个文件，返回是否改动。

    只在**文件第一行**正好是 `#!/bin/sh` 时才改，正文里出现的同样
    字符串不动。
    """
    try:
        with open(path, 'rb') as f:
            raw = f.read()
    except OSError:
        return False

    nl = raw.find(b'\n')
    if nl < 0:
        return False
    first = raw[:nl].rstrip(b'\r')
    if first != OLD.encode():
        return False

    rest = raw[nl + 1:]
    with open(path, 'wb') as f:
        f.write(NEW)
        f.write(rest)
    return True


def main():
    if len(sys.argv) < 2:
        print(__doc__)
        return 2
    root = sys.argv[1]
    if not os.path.isdir(root):
        print(f'❌ 不是目录: {root}', file=sys.stderr)
        return 1

    changed = []
    for dirpath, _, filenames in os.walk(root):
        for name in filenames:
            full = os.path.join(dirpath, name)
            if os.path.islink(full) or not os.path.isfile(full):
                continue
            if fix_file(full):
                changed.append(os.path.relpath(full, root))

    print(f'  pnpm shebang: 改了 {len(changed)} 个文件')
    for c in sorted(changed):
        print(f'    {c}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
