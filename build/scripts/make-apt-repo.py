#!/usr/bin/env python3
"""
make-apt-repo.py —— 生成 apt 仓库索引（Release + Packages）。

## 为什么需要自己生成

GitHub 没有现成的 apt 仓库托管，但可以拼出来：
把 `Release` / `Packages` / `.deb` 放进**同一个 base URL 下**即可。

## 关键约束（查 apt 源码确认的）

apt 拼下载地址是：

    ArchiveURI(File) = REPO_URI + URIEncode(File)      # apt-pkg/indexfile.cc

也就是说 `Filename:` 字段**只能是相对路径**，绝对 URL 不行 ——
`URIEncode` 只转义 `+ ~ 空格`，不会识别 `https://`。

所以「索引放 GitHub Pages、deb 放 Releases」这个常见做法**行不通**：
拼出来的地址会变成 `https://pages/repo/https://github.com/...`。

可行的做法是让索引和 deb 同源：
  · GitHub Pages  —— 但 git 单文件硬上限 100 MiB，本包的 deb 是 ~102 MiB，超了
  · GitHub Release —— 单资产上限 2 GiB，且公开可免认证下载（302 → 签名 URL）

所以用**固定 tag 的 Release 当仓库根**：

    deb [trusted=yes] https://github.com/OWNER/REPO/releases/download/repo/ ./

每次发版用 `gh release upload --clobber` 覆盖同名资产，URL 保持不变。

## 输出

  <out>/Release          仓库元信息 + Packages 的校验和
  <out>/Packages         包列表（纯文本）
  <out>/Packages.gz      gzip 压缩版（apt 优先拿这个）
  <out>/<deb 文件名>      可选（--copy-deb 时复制过来）

## 用法

  python3 make-apt-repo.py --out repo/ --base-url https://... \
      com.twoyears.dsh_1.0.5_iphoneos-arm64.deb [more.deb ...]

  # 只生成索引，不复制 deb（deb 已经由别的步骤上传）
  python3 make-apt-repo.py --out repo/ --base-url https://... --no-copy *.deb
"""

import argparse
import gzip
import hashlib
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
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


def format_entry(fields, order, deb_path, base_url):
    """拼一个 Packages 条目。"""
    out = {}
    for key in order:
        out[key] = fields[key]

    out['Filename'] = os.path.basename(deb_path)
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


def make_release(packages_entries, base_url, out_dir, architectures):
    """生成 Release 文件（含 Packages 的校验和）。"""
    now = datetime.now(timezone.utc).strftime('%a, %d %b %Y %H:%M:%S UTC')
    lines = [
        'Origin: dsh-ios',
        'Label: dsh-ios',
        'Suite: stable',
        'Codename: ios',
        f'Date: {now}',
        'Architectures: ' + ' '.join(architectures),
        'Components: main',
        'Description: DeepSeek Harness for jailbroken iOS/iPadOS',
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


def main():
    ap = argparse.ArgumentParser(description='生成 apt 仓库索引')
    ap.add_argument('debs', nargs='+', help='deb 文件（可多个，同包不同版本）')
    ap.add_argument('--out', required=True, help='输出目录')
    ap.add_argument('--base-url', required=True,
                    help='仓库根 URL（deb 和索引都要在它下面）')
    ap.add_argument('--no-copy', action='store_true',
                    help='不把 deb 复制到输出目录（只生成索引）')
    ap.add_argument('--arch', default='iphoneos-arm64',
                    help='Architecture 字段（默认 iphoneos-arm64）')
    args = ap.parse_args()

    os.makedirs(args.out, exist_ok=True)

    entries = []
    archs = set()
    for deb in args.debs:
        if not os.path.exists(deb):
            print(f'❌ 找不到 {deb}', file=sys.stderr)
            return 1
        fields, order = read_control(deb)
        entries.append(format_entry(fields, order, deb, args.base_url))
        archs.add(fields.get('Architecture', args.arch))
        if not args.no_copy:
            dest = os.path.join(args.out, os.path.basename(deb))
            if os.path.abspath(dest) != os.path.abspath(deb):
                shutil.copy2(deb, dest)
        print(f'  + {os.path.basename(deb)}  '
              f'({os.path.getsize(deb) / 1048576:.1f} MiB)')

    # Packages：条目之间空一行
    packages = '\n\n'.join(entries) + '\n'
    pkg_path = os.path.join(args.out, 'Packages')
    with open(pkg_path, 'w', encoding='utf-8') as f:
        f.write(packages)

    # Packages.gz：必须用 mtime=0，否则每次构建字节不同，
    # apt 会认为索引变了，白下载
    gz_path = os.path.join(args.out, 'Packages.gz')
    with open(gz_path, 'wb') as raw:
        with gzip.GzipFile(filename='', mode='wb', fileobj=raw, mtime=0) as gz:
            gz.write(packages.encode('utf-8'))

    release = make_release(entries, args.base_url, args.out, sorted(archs) or [args.arch])
    with open(os.path.join(args.out, 'Release'), 'w', encoding='utf-8') as f:
        f.write(release)

    print()
    print(f'✅ 仓库索引已生成到 {args.out}/')
    print(f'   Packages      {os.path.getsize(pkg_path):>10} 字节')
    print(f'   Packages.gz   {os.path.getsize(gz_path):>10} 字节')
    print(f'   Release       {os.path.getsize(os.path.join(args.out, "Release")):>10} 字节')
    print()
    print('   源地址（加到 Sileo/Zebra）：')
    print(f'     {args.base_url.rstrip("/")}/')
    return 0


if __name__ == '__main__':
    sys.exit(main())
