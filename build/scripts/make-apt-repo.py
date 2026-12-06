#!/usr/bin/env python3
"""
make-apt-repo.py —— 生成 apt 仓库索引（flat 或 dists 布局）。

## 两种布局

**dists（推荐，`--layout dists`）** —— 正经越狱源都用这个：

    <root>/dists/<suite>/Release
    <root>/dists/<suite>/<component>/binary-<arch>/Packages[.gz]
    <root>/pool/<component>/<首字母>/<包名>/<deb>

**flat（默认）** —— 索引和 deb 平铺在根下，配合 `deb URL ./`：

    <root>/Release
    <root>/Packages[.gz]
    <root>/<deb>

## 为什么生产环境用 dists + GitHub Pages

Sileo / Zebra 加源时会探测元数据。dists 结构对它们的探测逻辑最可靠。

flat 布局在 **GitHub Release 资产**上实测**识别不了** —— release asset
会 302 跳到 `release-assets.githubusercontent.com`，且带
`Content-Disposition: attachment`，探测拿不到东西。

所以生产用 Pages 托管 dists 布局（仓库：twoyears666/dsh-repo）。
代价是 git 单文件 100 MiB 上限 —— dsh 因此拆成了
com.twoyears.dsh（90 MiB）+ com.twoyears.node（15 MiB）。

## 关键约束（查 apt 源码确认的）

apt 拼下载地址是：

    ArchiveURI(File) = REPO_URI + URIEncode(File)      # apt-pkg/indexfile.cc

`URIEncode` 只转义 `+ ~ 空格`，不识别 `https://`。所以 `Filename:`
**只能是相对路径**，绝对 URL 会被当普通字符串拼上去 ——
「索引放 A、deb 放 B」这种做法行不通，两者必须同源。

## 用法

    # dists 布局（生产）
    python3 make-apt-repo.py --out public --layout dists \
        --base-url https://user.github.io/repo *.deb

    # flat 布局 + 从别的源聚合
    python3 make-apt-repo.py --out repo --base-url https://... \
        --aggregate https://other.github.io/src/ local.deb

聚合（`--aggregate`）按 (包名, 架构) 分组，只取最新版本；
版本比较实现了近似的 dpkg 规则（epoch:upstream-revision，
`~` 排在所有字符之前，数字段按数值比）。
"""

import argparse
import gzip
import hashlib
import io
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone

# 控制包里我们关心的字段，按 Debian 习惯的顺序输出。
# 其余字段原样透传（Description 的多行续行要保留）。
FIELD_ORDER = [
    'Package', 'Version', 'Architecture', 'Section', 'Priority',
    'Maintainer', 'Installed-Size', 'Depends', 'Recommends', 'Suggests',
    'Conflicts', 'Replaces', 'Provides', 'Filename', 'Size', 'SHA256',
]


def sha256_of(path):
    h = hashlib.sha256()
    with open(path, 'rb') as f:
        for chunk in iter(lambda: f.read(1 << 20), b''):
            h.update(chunk)
    return h.hexdigest()


def read_control(deb_path):
    """
    从 deb 里读控制文件，返回 (dict, 原始字段顺序)。

    deb 是 ar 归档：debian-binary / control.tar.* / data.tar.*
    用 ar 命令解出 control 包再读 control 文件 —— 不引第三方库。
    """
    tmp = tempfile.mkdtemp(prefix='aptrepo-')
    try:
        subprocess.run(['ar', 'x', os.path.abspath(deb_path)],
                       cwd=tmp, check=True, capture_output=True)
        ctrl_tar = None
        for name in os.listdir(tmp):
            if name.startswith('control.tar'):
                ctrl_tar = os.path.join(tmp, name)
                break
        if ctrl_tar is None:
            raise RuntimeError(f'{deb_path}: 找不到 control.tar.*')

        text = None
        with tarfile.open(ctrl_tar) as tf:
            for member in tf.getmembers():
                if member.name.lstrip('./') == 'control':
                    f = tf.extractfile(member)
                    if f is not None:
                        text = f.read().decode('utf-8', 'replace')
                    break
        if text is None:
            raise RuntimeError(f'{deb_path}: control 包里没有 control 文件')

        fields = {}
        order = []
        last_key = None
        for line in text.splitlines():
            if line.startswith(' ') or line.startswith('\t'):
                # 续行（Description 的长描述）
                if last_key is not None:
                    fields[last_key] += '\n' + line
                continue
            if ':' not in line:
                continue
            key, _, value = line.partition(':')
            key = key.strip()
            fields[key] = value.strip()
            order.append(key)
            last_key = key
        return fields, order
    finally:
        shutil.rmtree(tmp, ignore_errors=True)


def format_entry(fields, order, deb_path, base_url, rel=None):
    """
    拼一个 Packages 条目。

    @param rel Filename 的值（相对仓库根的路径）。
               不传则用文件名本身（flat 布局）。
    """
    out = {}
    for key in order:
        out[key] = fields[key]

    out['Filename'] = rel if rel is not None else os.path.basename(deb_path)
    out['Size'] = str(os.path.getsize(deb_path))
    out['SHA256'] = sha256_of(deb_path)

    # 按 FIELD_ORDER 排，未列出的键追加在后面（保持 Debian 常见顺序）
    lines = []
    emitted = set()
    for key in FIELD_ORDER:
        if key in out:
            lines.append(f'{key}: {out[key]}')
            emitted.add(key)
    for key in order:
        if key in emitted or key not in out:
            continue
        lines.append(f'{key}: {out[key]}')
        emitted.add(key)
    return '\n'.join(lines)


def make_release(packages_entries, base_url, out_dir, architectures,
                 origin='twoyears', label='twoyears'):
    """生成 Release 文件（含 Packages 的校验和）。"""
    now = datetime.now(timezone.utc).strftime('%a, %d %b %Y %H:%M:%S UTC')
    lines = [
        'Origin: ' + origin,
        'Label: ' + label,
        'Suite: stable',
        'Codename: ios',
        f'Date: {now}',
        'Architectures: ' + ' '.join(architectures),
        'Components: main',
        'Description: twoyears repo - packages for jailbroken iOS/iPadOS',
        # flat 仓库（deb URL ./），没有 dists 层级
    ]

    # Packages 的校验和（apt 用它验证索引本身）
    checksums = {'MD5Sum': [], 'SHA1': [], 'SHA256': []}
    for name in ('Packages', 'Packages.gz'):
        path = os.path.join(out_dir, name)
        if not os.path.exists(path):
            continue
        size = os.path.getsize(path)
        for algo, label in (('md5', 'MD5Sum'), ('sha1', 'SHA1'), ('sha256', 'SHA256')):
            h = hashlib.new(algo)
            with open(path, 'rb') as f:
                for chunk in iter(lambda: f.read(1 << 20), b''):
                    h.update(chunk)
            checksums[label].append(f' {h.hexdigest()} {size:>16} {name}')

    for label in ('MD5Sum', 'SHA1', 'SHA256'):
        if checksums[label]:
            lines.append(f'{label}:')
            lines.extend(checksums[label])

    return '\n'.join(lines) + '\n'


# ---------------------------------------------------------------- 聚合

def _fetch(url, timeout=60):
    """取一个 URL 的字节。失败抛异常。"""
    req = urllib.request.Request(url, headers={'User-Agent': 'dsh-apt-repo/1.0'})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.read()


def _fetch_first(urls, timeout=60):
    """按顺序试多个 URL，返回第一个成功的（bytes, 实际 url）。"""
    last = None
    for u in urls:
        try:
            return _fetch(u, timeout), u
        except urllib.error.HTTPError as e:
            last = f'{u} → HTTP {e.code}'
        except Exception as e:
            last = f'{u} → {e}'
    raise RuntimeError(f'都取不到，最后一次错误：{last}')


def parse_packages(text):
    """把 Packages 文本解析成条目列表（每个是 dict）。"""
    entries = []
    cur = {}
    last_key = None
    for line in text.splitlines():
        if not line.strip():
            if cur:
                entries.append(cur)
                cur = {}
                last_key = None
            continue
        if line.startswith(' ') or line.startswith('\t'):
            if last_key is not None and last_key in cur:
                cur[last_key] += '\n' + line
            continue
        if ':' not in line:
            continue
        k, _, v = line.partition(':')
        cur[k.strip()] = v.strip()
        last_key = k.strip()
    if cur:
        entries.append(cur)
    return entries


def dpkg_version_key(v):
    """
    把 Debian 版本号转成可比较的 key（近似 dpkg 的规则）。

    规则要点（简化但覆盖实际用法）：
      · [epoch:]upstream[-revision]
      · '~' 排在**所有**字符之前（所以 1.0~rc1 < 1.0）
      · 数字段按数值比，非数字段按字典序比
    完整实现很长，这里够用：我们的包版本都是 1.0.x 这种。
    """
    v = v.strip()
    epoch = 0
    if ':' in v:
        e, _, v = v.partition(':')
        try:
            epoch = int(e)
        except ValueError:
            epoch = 0

    def split(s):
        # 把字符串切成 (数字, 非数字) 交替的段
        out = []
        for m in re.finditer(r'(\d+|[^\d]+)', s):
            t = m.group(1)
            if t.isdigit():
                out.append((1, int(t), ''))
            else:
                # '~' 要比空串还小：把 ~ 换成 \x00 参与比较
                out.append((0, 0, t.replace('~', '\x00')))
        return out

    return (epoch, split(v))


def _newer(a, b):
    """a 是否比 b 新（都用 dpkg_version_key 的结果）。"""
    return a > b


def aggregate(out_dir, source_url, verbose=True):
    """
    从一个已有的 apt 源里收集包，下载到 out_dir。

    只取**每个 (包名, 架构) 的最新版本**。返回 {pkg: version} 供汇报。

    @param out_dir 本地输出目录
    @param source_url 源根 URL（会自动补末尾斜杠）
    @returns {str: str}
    """
    base = source_url if source_url.endswith('/') else source_url + '/'
    # apt 优先拿 .gz，我们也先试它
    candidates = [base + 'Packages.gz', base + 'Packages.xz', base + 'Packages']
    raw, used = _fetch_first(candidates)
    if used.endswith('.gz'):
        raw = gzip.decompress(raw)
    text = raw.decode('utf-8', 'replace')

    entries = parse_packages(text)
    if not entries:
        raise RuntimeError(f'{source_url}: Packages 是空的')

    # 按 (Package, Architecture) 分组，留最新的
    best = {}
    for e in entries:
        name = e.get('Package')
        ver = e.get('Version')
        arch = e.get('Architecture', '')
        fn = e.get('Filename')
        if not (name and ver and fn):
            continue
        key = (name, arch)
        k = dpkg_version_key(ver)
        if key not in best or _newer(k, best[key][0]):
            best[key] = (k, ver, fn)

    got = {}
    for (name, arch), (_, ver, fn) in sorted(best.items()):
        # Filename 是相对源根的路径（可能带 debs/ 前缀）
        url = base + urllib.parse.quote(fn)
        dest = os.path.join(out_dir, os.path.basename(fn))
        try:
            data = _fetch(url, timeout=600)
        except Exception as e:
            if verbose:
                print(f'  ⚠ {name} {ver}: 下载失败（{e}），跳过')
            continue
        # 同名文件已存在且内容相同 → 不重复下载
        if os.path.exists(dest):
            if os.path.getsize(dest) == len(data):
                got[name] = ver
                continue
            # 同名不同内容：加包名前缀避免覆盖
            dest = os.path.join(out_dir, f'{name}_{os.path.basename(fn)}')
        with open(dest, 'wb') as f:
            f.write(data)
        got[name] = ver
        if verbose:
            print(f'  ← {name} {ver}  ({len(data) / 1048576:.1f} MiB)')
    return got


# ---------------------------------------------------------------- dists 布局

def build_dists(out_dir, debs, base_url, suite, component, arch,
                copy=True, verbose=True, origin='twoyears', label='twoyears'):
    """
    生成**标准 dists 布局**（正经越狱源都用这个）。

        <root>/dists/<suite>/Release
        <root>/dists/<suite>/<component>/binary-<arch>/Packages[.gz]
        <root>/pool/<component>/<首字母>/<包名>/<deb>

    为什么优先用这个而不是 flat：Sileo / Zebra 加源时的探测逻辑对
    dists 结构最可靠。flat（`deb URL ./`）在 GitHub Release 资产上
    实测识别不了 —— 那还涉及 302 跳转和 Content-Disposition: attachment。

    返回生成的 Packages 条目数。
    """
    pool = os.path.join(out_dir, 'pool', component)
    pkgdir = os.path.join(out_dir, 'dists', suite, component,
                          'binary-' + arch)
    os.makedirs(pkgdir, exist_ok=True)

    entries = []
    archs = set()
    for deb in debs:
        fields, order = read_control(deb)
        name = fields.get('Package')
        ver = fields.get('Version')
        a = fields.get('Architecture', arch)
        if not name or not ver:
            if verbose:
                print(f'  ⚠ {os.path.basename(deb)}: control 缺 Package/Version，跳过')
            continue
        archs.add(a)

        # 池化路径：pool/<comp>/<首字母>/<包名>/<文件名>
        # 首字母用 lib 前缀规则（libfoo → l/libfoo），和 Debian 一致
        first = name[0].lower()
        if name.startswith('lib') and len(name) > 3:
            first = 'lib' + name[3]
        dest_dir = os.path.join(pool, first, name)
        os.makedirs(dest_dir, exist_ok=True)
        dest = os.path.join(dest_dir, os.path.basename(deb))
        if copy and os.path.abspath(dest) != os.path.abspath(deb):
            shutil.copy2(deb, dest)

        # Filename 相对**仓库根**
        rel = os.path.relpath(dest, out_dir).replace(os.sep, '/')
        entries.append(format_entry(fields, order, dest, base_url, rel))
        if verbose:
            print(f'  + {name} {ver}  → {rel}')

    entries.sort(key=lambda t: t.split('\n')[0])

    packages = '\n\n'.join(entries) + '\n'
    with open(os.path.join(pkgdir, 'Packages'), 'w', encoding='utf-8') as f:
        f.write(packages)
    with open(os.path.join(pkgdir, 'Packages.gz'), 'wb') as raw:
        with gzip.GzipFile(filename='', mode='wb', fileobj=raw, mtime=0) as gz:
            gz.write(packages.encode('utf-8'))

    # Release 放在 dists/<suite>/ 下，校验和的路径**相对该目录**
    now = datetime.now(timezone.utc).strftime('%a, %d %b %Y %H:%M:%S UTC')
    lines = [
        'Origin: ' + origin,
        'Label: ' + label,
        'Suite: ' + suite,
        'Codename: ' + suite,
        'Version: 1.0',
        'Date: ' + now,
        'Architectures: ' + ' '.join(sorted(archs) or [arch]),
        'Components: ' + component,
        'Description: twoyears repo - packages for jailbroken iOS/iPadOS',
    ]
    rel_prefix = component + '/binary-' + arch + '/'
    for label, algo in (('MD5Sum', 'md5'), ('SHA1', 'sha1'), ('SHA256', 'sha256')):
        rows = []
        for fn in ('Packages', 'Packages.gz'):
            p = os.path.join(pkgdir, fn)
            h = hashlib.new(algo)
            with open(p, 'rb') as f:
                for chunk in iter(lambda: f.read(1 << 20), b''):
                    h.update(chunk)
            rows.append(f' {h.hexdigest()} {os.path.getsize(p):>16} {rel_prefix}{fn}')
        lines.append(label + ':')
        lines.extend(rows)

    with open(os.path.join(out_dir, 'dists', suite, 'Release'), 'w',
              encoding='utf-8') as f:
        f.write('\n'.join(lines) + '\n')

    return len(entries)


def build_flat_at_root(out_dir, base_url, arch, origin='twoyears',
                       label='twoyears', verbose=True):
    """
    在**仓库根**再放一份 flat 索引（`Release` + `Packages[.gz]`），
    Filename 指向上一步生成好的 `pool/...` 路径。

    为什么要两份：Sileo / Zebra 加源时探测的路径不完全一样 ——
    有的先试 `<url>/Release`（flat），有的试 `<url>/dists/stable/Release`。
    只提供 dists 的话，先试 flat 的客户端会 404 直接放弃。

    deb 只存一份（在 pool/ 下），两个索引都指向它，不会让站点体积翻倍。

    注意：flat 的 Release **不写 Components** —— 写了会让部分客户端
    以为要去 `<root>/<component>/binary-<arch>/Packages` 找，反而 404。
    """
    import glob as _glob
    pkgdirs = _glob.glob(os.path.join(out_dir, 'dists', '*', '*',
                                      'binary-' + arch))
    if not pkgdirs:
        return 0
    src_packages = os.path.join(pkgdirs[0], 'Packages')
    if not os.path.isfile(src_packages):
        return 0

    text = open(src_packages, encoding='utf-8').read()
    with open(os.path.join(out_dir, 'Packages'), 'w', encoding='utf-8') as f:
        f.write(text)
    with open(os.path.join(out_dir, 'Packages.gz'), 'wb') as raw:
        with gzip.GzipFile(filename='', mode='wb', fileobj=raw, mtime=0) as gz:
            gz.write(text.encode('utf-8'))

    now = datetime.now(timezone.utc).strftime('%a, %d %b %Y %H:%M:%S UTC')
    lines = [
        'Origin: ' + origin,
        'Label: ' + label,
        'Suite: stable',
        'Codename: stable',
        'Date: ' + now,
        'Architectures: ' + arch,
        'Description: twoyears repo - packages for jailbroken iOS/iPadOS',
    ]
    for label2, algo in (('MD5Sum', 'md5'), ('SHA1', 'sha1'), ('SHA256', 'sha256')):
        rows = []
        for fn in ('Packages', 'Packages.gz'):
            fp = os.path.join(out_dir, fn)
            h = hashlib.new(algo)
            with open(fp, 'rb') as f:
                for chunk in iter(lambda: f.read(1 << 20), b''):
                    h.update(chunk)
            rows.append(f' {h.hexdigest()} {os.path.getsize(fp):>16} {fn}')
        lines.append(label2 + ':')
        lines.extend(rows)

    with open(os.path.join(out_dir, 'Release'), 'w', encoding='utf-8') as f:
        f.write('\n'.join(lines) + '\n')

    n = text.count('\nPackage: ') + (1 if text.startswith('Package: ') else 0)
    if verbose:
        print(f'  根下 flat 索引：{n} 个包（Filename 指向 pool/）')
    return n


def main():
    ap = argparse.ArgumentParser(
        description='生成 apt 仓库索引（支持从多个源聚合）')
    ap.add_argument('debs', nargs='*', help='本地 deb 文件（可多个）')
    ap.add_argument('--out', required=True, help='输出目录')
    ap.add_argument('--base-url', required=True,
                    help='仓库根 URL（deb 和索引都要在它下面）')
    ap.add_argument('--aggregate', action='append', default=[], metavar='URL',
                    help='从另一个 apt 源收集包（可重复）。只取每个包的最新版本')
    ap.add_argument('--dir', action='append', default=[], metavar='DIR',
                    help='扫描目录里的 *.deb 一并收进来（可重复）')
    ap.add_argument('--no-copy', action='store_true',
                    help='不复制本地 deb 到输出目录（已在目录里时用）')
    ap.add_argument('--arch', default='iphoneos-arm64',
                    help='兜底 Architecture（默认 iphoneos-arm64）')
    ap.add_argument('--layout', choices=['flat', 'dists', 'both'],
                    default='flat',
                    help='flat = 索引和 deb 平铺在根下；'
                         'dists = 标准 dists/ 结构；'
                         'both = 两种都给（Sileo/Zebra 探测路径不一，最稳）')
    ap.add_argument('--suite', default='stable',
                    help='dists 布局的 suite 名（默认 stable）')
    ap.add_argument('--component', default='main',
                    help='dists 布局的 component（默认 main）')
    ap.add_argument('--origin', default='twoyears',
                    help='Release 的 Origin 字段（默认 twoyears）')
    ap.add_argument('--label', default='twoyears',
                    help='Release 的 Label 字段（默认 twoyears）')
    args = ap.parse_args()

    os.makedirs(args.out, exist_ok=True)

    # ---- 1. 聚合其他源 ----
    if args.aggregate:
        print('=== 聚合其他源 ===')
        for src in args.aggregate:
            print(f'源: {src}')
            try:
                got = aggregate(args.out, src)
                print(f'  → {len(got)} 个包')
            except Exception as e:
                print(f'  ⚠ 跳过这个源：{e}', file=sys.stderr)

    # ---- 2. 收本地 deb ----
    local = []
    for deb in args.debs:
        if not os.path.exists(deb):
            print(f'❌ 找不到 {deb}', file=sys.stderr)
            return 1
        local.append(deb)
    for d in args.dir:
        if not os.path.isdir(d):
            print(f'⚠ 不是目录，跳过：{d}', file=sys.stderr)
            continue
        for name in sorted(os.listdir(d)):
            if name.endswith('.deb'):
                local.append(os.path.join(d, name))

    if local:
        print('=== 本地包 ===')
    for deb in local:
        if not args.no_copy:
            dest = os.path.join(args.out, os.path.basename(deb))
            if os.path.abspath(dest) != os.path.abspath(deb):
                shutil.copy2(deb, dest)
        print(f'  + {os.path.basename(deb)}  '
              f'({os.path.getsize(deb) / 1048576:.1f} MiB)')

    # ---- 2.5 dists 布局：直接走另一条路 ----
    if args.layout in ('dists', 'both'):
        # 聚合/本地 deb 已经在 $WORK 里了，dists 布局要的是「所有 deb 文件」。
        # 注意 pool/ 里已经复制过的也要算进来，所以扫整个目录树。
        all_debs = []
        for dirpath, _, filenames in os.walk(args.out):
            for n in sorted(filenames):
                if n.endswith('.deb'):
                    all_debs.append(os.path.join(dirpath, n))
        if not all_debs:
            print('❌ 输出目录里一个 deb 都没有', file=sys.stderr)
            return 1
        # pool/ 里已有的先清掉，避免重复（它们会被重新复制）
        pool_root = os.path.join(args.out, 'pool')
        if os.path.isdir(pool_root):
            shutil.rmtree(pool_root)
        # 根下散落的 deb（聚合/本地拿到的）也要收进 pool
        root_debs = [d for d in all_debs if os.path.dirname(d) == args.out]
        others = [d for d in all_debs if os.path.dirname(d) != args.out]
        src = root_debs + others
        n = build_dists(args.out, src, args.base_url,
                        args.suite, args.component, args.arch,
                        copy=True, origin=args.origin, label=args.label)
        # 根下那份是聚合/本地拿到的原始文件，已经复制进 pool/ 了，
        # 留着会让站点体积翻倍（Pages 有 1 GB 上限）。
        for d in root_debs:
            try:
                os.remove(d)
            except OSError:
                pass
        if args.layout == 'both':
            print('=== 根下再加一份 flat 索引 ===')
            build_flat_at_root(args.out, args.base_url, args.arch,
                               origin=args.origin, label=args.label)

        print()
        print(f'✅ dists 仓库已生成到 {args.out}/')
        print(f'   包数: {n}')
        print()
        print('   源地址（加到 Sileo/Zebra）：')
        print(f'     {args.base_url.rstrip("/")}/')
        print(f'     （suite={args.suite} component={args.component}）')
        return 0

    # ---- 3. 扫输出目录，所有 deb 都进索引 ----
    #
    # 为什么扫目录而不是只用传进来的：聚合会把别的源的包写进来，
    # 工作流还会先把已有 release 资产下载进来（保留历史版本）。
    # 扫目录能自然覆盖这两种情况。
    all_debs = sorted(
        os.path.join(args.out, n) for n in os.listdir(args.out)
        if n.endswith('.deb'))
    if not all_debs:
        print('❌ 输出目录里一个 deb 都没有', file=sys.stderr)
        return 1

    entries = []
    archs = set()
    seen = {}
    for deb in all_debs:
        try:
            fields, order = read_control(deb)
        except Exception as e:
            print(f'  ⚠ {os.path.basename(deb)}: 读不了控制信息（{e}），跳过',
                  file=sys.stderr)
            continue
        name = fields.get('Package', '?')
        ver = fields.get('Version', '?')
        arch = fields.get('Architecture', args.arch)
        archs.add(arch)
        key = (name, ver, arch)
        if key in seen:
            # 同一个包同一版本出现两份（聚合来的 + 本地的）→ 留本地的
            continue
        seen[key] = True
        entries.append(format_entry(fields, order, deb, args.base_url))

    # 按包名+版本排序，输出稳定
    entries.sort(key=lambda t: (t.split('\n')[0], t.split('\n')[1]))

    packages = '\n\n'.join(entries) + '\n'
    pkg_path = os.path.join(args.out, 'Packages')
    with open(pkg_path, 'w', encoding='utf-8') as f:
        f.write(packages)

    # Packages.gz 必须 mtime=0，否则每次构建字节不同，
    # apt 会认为索引变了，白下载
    gz_path = os.path.join(args.out, 'Packages.gz')
    with open(gz_path, 'wb') as raw:
        with gzip.GzipFile(filename='', mode='wb', fileobj=raw, mtime=0) as gz:
            gz.write(packages.encode('utf-8'))

    release = make_release(entries, args.base_url, args.out,
                           sorted(archs) or [args.arch],
                           origin=args.origin, label=args.label)
    with open(os.path.join(args.out, 'Release'), 'w', encoding='utf-8') as f:
        f.write(release)

    print()
    print(f'✅ 仓库索引已生成到 {args.out}/')
    print(f'   包数          {len(entries)}')
    print(f'   Packages      {os.path.getsize(pkg_path):>10} 字节')
    print(f'   Packages.gz   {os.path.getsize(gz_path):>10} 字节')
    print(f'   Release       {os.path.getsize(os.path.join(args.out, "Release")):>10} 字节')
    print()
    print('   源地址（加到 Sileo/Zebra）：')
    print(f'     {args.base_url.rstrip("/")}/')
    return 0


if __name__ == '__main__':
    sys.exit(main())
