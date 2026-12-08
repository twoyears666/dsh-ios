#!/usr/bin/env python3
"""
split-node.py —— 把 Node 运行时从 dsh 包里拆出来，做成独立依赖包。

## 为什么拆

Node 二进制 78.7 MiB（未压缩），而它几乎不变；dsh 本体（node_modules
+ Gecko）才是经常变的部分。拆开之后：

  · 升级 dsh 不用重新下载 Node
  · Node 作为 `Depends` 出现在 Sileo 里，用户能看到它为什么被装
  · 两个包可以独立发版

## 为什么 Node 必须留在 App bundle 里

iOS 上 App 只能 exec **自己 bundle 内**的二进制（bundle 外会被挡）。
所以路径是固定的，不能挪到 `/var/jb/usr/lib/dsh-node/bin/node`：

    /var/jb/Applications/DSH.app/runtime/node

这意味着 Node 包会往 DSH.app 里写文件。dpkg 允许两个包共享目录
（只有**文件**冲突才算冲突），所以：

  · 目录 `DSH.app/runtime/` 由两个包共享
  · `runtime/node` 只归 Node 包
  · 卸载 dsh 时 Node 文件保留（目录非空，不会被删）
  · 卸载 Node 时被 dsh 的 Depends 挡住

## 用法

    python3 split-node.py --root build/root --node-root build/root-node \\
        --node-version 24.19.0 --dsh-version 1.0.6

做的事：

  1. 把 `build/root/var/jb/Applications/DSH.app/runtime/node` 移到
     `build/root-node/...` 同一位置
  2. 生成 `build/root-node/DEBIAN/{control,postinst}`
  3. 给 `build/root/DEBIAN/control` 的 Depends 加上 Node 包
"""

import argparse
import os
import shutil
import sys

NODE_REL = 'var/jb/Applications/DSH.app/runtime/node'
# PATH 上的 node 命令。真正的二进制必须在 App bundle 里（iOS 只允许 App
# exec 自己 bundle 内的二进制），所以这里放一个 wrapper 转过去。
NODE_CMD_REL = 'var/jb/usr/bin/node'
# JIT 授权 helper，和 node 真身同目录（iOS 只允许 exec 自己 bundle 内的二进制）
JIT_EXEC_REL = 'var/jb/Applications/DSH.app/runtime/jit_exec'

# wrapper 而不是符号链接：链接在 bundle 被删/重装时会悬空，而且出问题时
# 没法给一句人话提示。
NODE_CMD = """#!/var/jb/usr/bin/sh
# node —— Node.js 运行时（由 com.twoyears.node 提供）
#
# 真正的二进制在 DSH.app/runtime/node —— iOS 只允许 App exec **自己
# bundle 内**的二进制，所以二进制必须在 bundle 里。这里是个 wrapper，
# 让 `node` 出现在 PATH 上（agent 和用户都能直接跑）。
#
# ## 为什么默认加 --jitless
#
# iOS 强制 W^X：只有带 CS_DEBUGGED 标志的进程才允许 JIT。越狱**不会**
# 全局放开这个，只提供按进程授权的接口，而且必须在 V8 初始化之前授权。
# 从 shell 直接起 node 时没人给它授权，V8 一碰 JIT 页就 SIGBUS
# （终端显示 `zsh: bus error  node`）。
#
# 所以默认注入 --jitless（纯解释器，慢但能跑）。
# 想自己试 JIT：DSH_NODE_JIT=1 node script.js
NODE=/var/jb/Applications/DSH.app/runtime/node

if [ ! -x "$NODE" ]; then
    echo "node: 找不到运行时（$NODE）" >&2
    echo "      重装 com.twoyears.node 即可" >&2
    exit 127
fi

# 已经显式指定就不重复加
case " $* " in
    *" --jitless "*) exec "$NODE" "$@" ;;
esac

# ## JIT 与内存：`zsh: killed` 的真正原因
#
# 曾经观察到「开 JIT 的 node 被 zsh 报 killed」，一度误判成
# 「JIT 让 V8 内存暴涨」。真正的根因是 **entitlement**：
#
#   node 二进制缺少 com.apple.developer.kernel.increased-memory-limit
#
# 这条 entitlement 是 iOS 上放宽 jetsam 内存上限的。App 有它（所以由
# App 拉起的内核能带 JIT 跑得好好的），而从 shell 直接起的 node 没有 ——
# 于是同样的 JIT 内存开销，App 不会被杀，node 会被杀。
#
# 修法不在 wrapper，而在打包：node 用**和 App 同一套 entitlements**
# 签名（见 DEBIAN/postinst 的 ldid 部分）。
#
# 所以默认恢复成「优先开 JIT」：
#
#   （默认）           jit_exec 开 JIT（已签内存 entitlement）  快
#   DSH_NODE_JIT=0     强制 --jitless                          慢但最省内存
#   DSH_NODE_JIT=1     裸跑，不加 --jitless                     通常 bus error
JIT_EXEC=/var/jb/Applications/DSH.app/runtime/jit_exec
# 曾经验证过 JIT 真的不可用（接口说成功但进程立刻 SIGBUS）。
# 有标记就直接走 jitless，不再每次多等 800ms 试一遍。
JIT_BAD=/var/mobile/Media/deepseek-harness/cache/jit-broken
case "${DSH_NODE_JIT:-jit}" in
    0)
        exec "$NODE" --jitless "$@"
        ;;
    1)
        exec "$NODE" "$@"
        ;;
    *)
        if [ -x "$JIT_EXEC" ] && [ ! -f "$JIT_BAD" ]; then
            exec "$JIT_EXEC" --fallback-jitless "$NODE" "$@"
        fi
        # 没有 helper、或已知 JIT 不可用 → 只能 jitless
        exec "$NODE" --jitless "$@"
        ;;
esac
"""

NODE_CONTROL = """Package: com.twoyears.node
Name: Node.js runtime
Version: {version}
Section: Development
Priority: optional
Architecture: iphoneos-arm64
Maintainer: twoyears <noreply@localhost>
Installed-Size: {installed_kb}
Description: Node.js {version} for jailbroken iOS (arm64)
 Standalone Node.js runtime for rootless jailbroken iOS.
 .
 Provides the `node` command on PATH.
 .
 The real binary lives inside an app bundle, because iOS only allows a
 process to execute binaries that belong to its own bundle. /usr/bin/node
 is a thin wrapper that forwards to it. Nothing else in this package is
 tied to any particular app.
"""

NODE_PRERM = """#!/bin/sh
# Node 运行时的 prerm。
#
# 什么都不做 —— 按本项目铁律，维护者脚本里不许调磁盘上的工具
# （卸载过程中那些工具可能正在被 dpkg 删除，调了会失败甚至留下半配置）。
#
# 唯一值得提示的是：如果 dsh 内核还在跑，卸载 Node 之后下次启动会失败。
# 但不在这里停内核 —— 停内核属于 App/dsh-ctl 的职责，不该在 dpkg 事务里做。

echo "  提示：卸载 Node 运行时后，DeepSeek Harness 下次启动会失败。"
echo "        如需恢复：重新安装 com.twoyears.node。"

exit 0
"""

NODE_POSTINST = """#!/bin/sh
# Node 运行时的 postinst。
#
# 极简：只修可执行位。Node 二进制是预编译好的（带 JIT 支持），
# 在 App bundle 内执行不需要额外签名。
#
# 按本项目铁律：任何一步失败都不许让脚本失败 —— 维护者脚本非 0 退出
# 会让 dpkg 把包标成「半配置」，之后 Sileo/dpkg 全部瘫痪。

JB=/var/jb
NODE="$JB/Applications/DSH.app/runtime/node"

if [ -f "$NODE" ]; then
    chmod 755 "$NODE" 2>/dev/null || true
fi
# PATH 上的 wrapper（让 node 能直接跑）
CMD="$JB/usr/bin/node"
[ -f "$CMD" ] && chmod 755 "$CMD" 2>/dev/null || true

exit 0
"""


def read_control(path):
    with open(path, encoding='utf-8') as f:
        return f.read()


def write_control(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, 'w', encoding='utf-8') as f:
        f.write(text)


def set_depends(control_text, extra):
    """
    在 control 的 Depends 里追加一项（已存在则不动）。

    返回 (新文本, 是否改动)。
    """
    lines = control_text.splitlines()
    for i, line in enumerate(lines):
        if line.startswith('Depends:'):
            if extra.split('(')[0].strip() in line:
                return control_text, False
            lines[i] = line.rstrip().rstrip(',') + ', ' + extra
            return '\n'.join(lines) + '\n', True
    # 没有 Depends 字段 → 插在 Architecture 后面
    for i, line in enumerate(lines):
        if line.startswith('Architecture:'):
            lines.insert(i + 1, 'Depends: ' + extra)
            return '\n'.join(lines) + '\n', True
    lines.append('Depends: ' + extra)
    return '\n'.join(lines) + '\n', True


def main():
    ap = argparse.ArgumentParser(description='把 Node 拆成独立依赖包')
    ap.add_argument('--root', required=True, help='dsh 包根（会被就地修改）')
    ap.add_argument('--node-root', required=True, help='Node 包根（会创建）')
    ap.add_argument('--node-version', required=True,
                    help='Node 版本，如 24.19.0（作为 Node 包版本）')
    ap.add_argument('--dsh-version', default='',
                    help='dsh 版本（只用于日志）')
    ap.add_argument('--min-node', default='24.0.0',
                    help='dsh 依赖的最低 Node 版本（默认 24.0.0）')
    args = ap.parse_args()

    src = os.path.join(args.root, NODE_REL)
    if not os.path.isfile(src):
        print(f'❌ 找不到 {src}', file=sys.stderr)
        print('   （payload 里没有 Node 二进制，无法拆分）', file=sys.stderr)
        return 1

    size = os.path.getsize(src)
    print(f'=== 拆分 Node 运行时 ===')
    print(f'  源:   {src}')
    print(f'  大小: {size / 1048576:.1f} MiB')
    print(f'  版本: {args.node_version}')

    # ---- 1. 移动 ----
    dst = os.path.join(args.node_root, NODE_REL)
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    if os.path.exists(dst):
        os.remove(dst)
    shutil.move(src, dst)
    os.chmod(dst, 0o755)
    print(f'  →    {dst}')

    # 顺手清掉空的 runtime 目录（dsh 包里不再需要它）
    rt = os.path.dirname(src)
    try:
        if os.path.isdir(rt) and not os.listdir(rt):
            os.rmdir(rt)
    except OSError:
        pass

    # ---- 1.4 JIT 授权 helper（和 node 真身同目录）----
    #
    # 由 com.twoyears.node 分发：它是「让 node 能跑好」的一部分。
    # 没有它也能工作（wrapper 回退 --jitless），只是慢。
    jit_src = os.path.join(args.root, JIT_EXEC_REL)
    if os.path.isfile(jit_src):
        jit_dst = os.path.join(args.node_root, JIT_EXEC_REL)
        os.makedirs(os.path.dirname(jit_dst), exist_ok=True)
        shutil.move(jit_src, jit_dst)
        os.chmod(jit_dst, 0o755)
        print(f'  →    {jit_dst}（JIT 授权 helper）')
    else:
        print(f'  ⚠ 没有 {jit_src}，wrapper 将只能用 --jitless')

    # ---- 1.5 PATH 上的 node 命令 ----
    cmd = os.path.join(args.node_root, NODE_CMD_REL)
    os.makedirs(os.path.dirname(cmd), exist_ok=True)
    with open(cmd, 'w', encoding='utf-8') as f:
        f.write(NODE_CMD)
    os.chmod(cmd, 0o755)
    print(f'  →    {cmd}（PATH 上的 node 命令）')

    # ---- 2. Node 包的 control / postinst ----
    installed_kb = max(1, size // 1024)
    write_control(os.path.join(args.node_root, 'DEBIAN', 'control'),
                  NODE_CONTROL.format(version=args.node_version,
                                      installed_kb=installed_kb))
    postinst = os.path.join(args.node_root, 'DEBIAN', 'postinst')
    write_control(postinst, NODE_POSTINST)
    os.chmod(postinst, 0o755)
    prerm = os.path.join(args.node_root, 'DEBIAN', 'prerm')
    write_control(prerm, NODE_PRERM)
    os.chmod(prerm, 0o755)
    print(f'  已生成 {args.node_root}/DEBIAN/{{control,postinst,prerm}}')

    # ---- 3. dsh 的 Depends ----
    dsh_control = os.path.join(args.root, 'DEBIAN', 'control')
    text = read_control(dsh_control)
    dep = f'com.twoyears.node (>= {args.min_node})'
    new_text, changed = set_depends(text, dep)
    if changed:
        write_control(dsh_control, new_text)
        print(f'  dsh Depends 已加: {dep}')
    else:
        print(f'  dsh Depends 已有 {dep.split("(")[0].strip()}，不动')

    # ---- 4. 汇报 ----
    print()
    print('✅ 拆分完成')
    print(f'   dsh 包:  {args.root}（不含 Node）')
    print(f'   Node 包: {args.node_root}（{NODE_REL} + {NODE_CMD_REL}）')
    print()
    print('   注意：手动 dpkg -i 装 dsh 时如果不先装 Node 包，')
    print('   会因为 Depends 不满足而失败。用 Sileo 装（会自动补依赖），')
    print('   或先 dpkg -i com.twoyears.node_*.deb。')
    return 0


if __name__ == '__main__':
    sys.exit(main())
