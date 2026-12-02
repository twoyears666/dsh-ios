# dpkg 事故复盘与防护规则

> 本文记录移植过程中**两次把 dpkg 弄坏**、一次**疑似导致设备重启**的完整复盘，
> 以及之后建立的三层防护体系。
>
> 所有规则都不是理论推导，是从真实事故里倒推出来的。

---

## 0. 一句话总结

> **维护者脚本（preinst/postinst/prerm）是唯一能以 root 身份、在 dpkg 事务里
> 执行任意代码的地方。它一旦以非 0 退出，dpkg 就把包标成「半配置」，
> 之后整个包管理器（Sileo/Zebra/dpkg 本身）全部瘫痪——用户连修复工具都装不了。**

所以本项目的铁律是：

```
维护者脚本里，任何一步失败都不许让脚本失败。
宁可不做，不许中途退出。
```

---

## 1. 事故 1：`set -e` + 诊断命令 → dpkg 半配置，Sileo 打不开

### 现象

装完 `.44` 之后：

- Sileo 打开就报错，无法安装/卸载任何包
- `dpkg -l` 显示本包状态是 `iF`（installed, half-configured）
- 用户**无法通过 GUI 恢复**，因为恢复本身也要用 dpkg

### 根因

`.44` 的 postinst 开头加了 `set -e`，然后在里面加了诊断代码：

```sh
tail -n 5 "$LOGDIR/supervise.log"      # 文件不存在 → 退出码 1
grep -q "ready" "$LOGDIR/web.log"      # 没匹配 → 退出码 1
```

`set -e` 让这两行中任意一行失败都**立刻终止整个 postinst**，且退出码非 0。

dpkg 看到 postinst 失败，把包标记为「半配置」并保留在待配置队列里。
之后**任何** dpkg 操作都会先尝试重新配置这个包 → 再次失败 → 全线阻塞。

### 修复

- **彻底移除 `set -e`**
- 所有可能失败的命令都加 `|| true`
- 诊断代码包在函数里，函数结尾 `return 0`
- 脚本最后统一 `exit 0`

### 现在的代码

```sh
# postinst 头部注释
# 这里**故意不用 set -e**。
#
# 真机事故：.44 的 postinst 里加了诊断代码，其中 `tail supervise.log`
# （文件不存在）和 `grep`（没匹配）返回非 0，set -e 让整个脚本以失败退出，
# dpkg 于是把包标成「半配置」，之后 Sileo 调 dpkg 全部失败 ——
# 用户连包管理器都打不开了。
```

---

## 2. 事故 2：`set -u` + 未定义变量 → 又一次半配置

### 现象

`.48` 装完，dpkg 再次半配置。

### 根因

去掉 `set -e` 之后，为了「严谨」加了 `set -u`（未定义变量即报错）。
但 `$LABEL` 这个变量**从来没定义过**：

```sh
set -u
...
LABEL 未定义
launchctl bootout "system/$LABEL"    # ← 这里直接中止
```

脚本在 §5.3 第一行就中止：

- launchd 没清理
- `install.log` 没生成
- 退出码非 0 → dpkg 半配置

### 修复

- **彻底移除 `set -u`**
- 用到的变量全部显式定义（`LABEL=com.twoyears.dsh`）
- `verify-payload.sh` 新增 §2.9：扫描 `set -u` + 未定义变量

### 教训

> 「更严格的 shell 选项」在这个场景下只会帮倒忙。
> 维护者脚本的目标不是「发现错误」，而是**「无论发生什么都正常退出」**。

---

## 3. 事故 3：裸 PID `kill` → 疑似设备重启

### 现象

装包过程中设备**突然重启**。没有 panic 日志，没有明确错误。

### 根因（最可疑的一条）

`dsh-ctl` 和 postinst 里都有这段逻辑：

```sh
PID=$(cat "$PIDFILE")
kill "$PID"          # root 身份
```

问题：**PID 会被复用**。

- 内核崩溃/内核重启后，pidfile 里记录的 PID 可能已经被别的进程占用
- 以 root 身份 `kill` 一个系统进程（`launchd`、`SpringBoard`、`backboardd`）
  → 系统直接重启

### 修复

**所有裸 PID kill 全部删除**，只保留「按命令行路径匹配」的方式：

```sh
# 只杀命令行里带这个路径的进程，绝不误伤
pkill -f "/var/jb/usr/lib/dsh/node_modules/@deepseek-ai/dsh/lib/bin.js"
pkill -f "/var/jb/usr/bin/dsh web"
```

路径匹配的好处：

- PID 复用不会误杀（匹配的是命令行，不是编号）
- 只影响 dsh 自己的进程

`verify-payload.sh` §2.8 专门检查运行期脚本里有没有裸 PID kill。

### 补充：为什么 pidfile 还留着

pidfile 现在**只用于「判断有没有内核在跑」**（`kill(pid, 0)` 探活），
不再用于发送信号。

---

## 4. 事故 4：`nohup` 在安装过程中拉起 root node

### 根因

早期 postinst 里有：

```sh
nohup /var/jb/usr/bin/dsh-supervise >/dev/null 2>&1 &
uicache -p "$APP"
```

在 **dpkg 事务中间**：

- 以 root 拉起一个 300MB 的 node 进程
- 同时触发 `uicache` → SpringBoard respring

系统负载瞬间拉满，安装事务还没结束。

### 修复

- **禁止 `nohup`**（`verify-payload.sh` 红线）
- 内核改由 App 拉起，安装过程完全不启动 node
- 需要刷新图标时用 `uicache -p "$APP"` 但包在 `|| true` 里，且不在事务关键路径上

---

## 5. 事故 5：`launchctl disable` 污染 launchd 禁用表

### 现象

之后 `launchctl bootstrap` 一直失败，即使 plist 完全正常。

### 根因

```sh
launchctl disable "system/com.twoyears.dsh"
```

`disable` 会把 label 写进 launchd 的**持久化禁用表**
（`/var/db/com.apple.xpc.launchd/disabled.*.plist`）。
之后 `bootstrap` 会被直接拒绝，`enable` 也未必能清干净。

### 修复

- 从 `cmd_stop` / `cmd_disable` 里**彻底删除** `launchctl disable`
- 只保留 `bootout`（卸载当前实例，不写禁用表）
- 后来更进一步：**完全放弃 launchd**（这台设备上 launchd 注册成功但从不 spawn，
  见下节）

---

## 6. 事故 6：prerm 调用磁盘上的旧 `dsh-ctl`

### 根因

升级时 dpkg 的执行顺序是：

```
旧包的 prerm → 解包新文件 → 新包的 postinst
```

旧包的 prerm 里写了 `dsh-ctl stop`。但此时磁盘上的 `dsh-ctl` **还是旧版本**——
而旧版本的 `kill_kernels()` 正是那个「裸 PID kill」。

也就是说：**升级路径上执行了危险代码**。

### 修复

prerm 里**不调用任何外部工具**，自己内联做清理：

```sh
# 这里**故意不调用 dsh-ctl**。
# 升级时 dpkg 先跑旧包的 prerm，而磁盘上的 dsh-ctl 还是旧版本 ——
# .44 那版的 kill_kernels 会读 pidfile 并对裸 PID 执行 kill（root 身份），
# 正是「装包时设备重启」最可疑的那条。
pkill -f "$KERNEL_ARGV" 2>/dev/null || true
pkill -f "$JB/usr/bin/dsh web" 2>/dev/null || true
rm -f "$ROOT/config/kernel.pid" 2>/dev/null || true
```

---

## 7. 三层防护体系

事故之后建立了三道闸，从「写代码时」到「装到设备上」全程拦截。

### 第一层：`verify-payload.sh`（构建期 · 静态检查）

CI 的 `build-cli` 第一个 step 就跑它。检查项：

| 章节 | 内容 |
|---|---|
| 1 | `sh -n` 语法检查 |
| **2** | **维护者脚本红线**（见下节） |
| 2.8 | 运行期脚本：裸 PID kill |
| 2.9 | `set -u` + 未定义变量 |
| 3 | 可能失败的命令（警告，不阻塞） |
| 4 | launchd plist（Label / ProgramArguments / RunAtLast 齐全，目标可执行） |
| 5 | `DEBIAN/control` 字段完整、无 `#` 注释行 |
| 6 | 可执行位 |

**红线清单（出现即构建失败）：**

```sh
set -e                  # 任何失败都会让 dpkg 半配置
set -u                  # 未定义变量同上
pkill -9                # 过于粗暴，可能连带杀掉无关进程
nohup                   # 安装期拉起长期进程
kill $(cat pidfile)     # 裸 PID，可能误杀系统进程
没有以 exit 0 结束
shebang 不是 #!/bin/sh
DEBIAN/preinst 缺失或不可执行
```

> 注释里提到 `nohup`/`kill` 不算违规——检查会先剥掉注释。
> 特殊脚本可用 `verify-allow-patterns` 标记豁免**模式匹配**类检查
> （`set -e` / `exit 0` / shebang 照样查）。

### 第二层：`smoke-maintainer.sh`（构建期 · 真跑一遍）

静态检查证明不了「从头跑到尾会不会中途退出」。所以这一层**真的执行**：

1. 造一个假越狱根（`/var/jb`、`/var/mobile/Media/...` 全用临时目录顶替）
2. 把脚本里的绝对路径改写到假根
3. 给 `launchctl` / `uicache` / `ldid` / `pkill` / `nc` / `sleep` 塞桩
   —— `launchctl` 和 `nc` **故意返回失败**，模拟真机上「job 没起来、端口没监听」
4. 断言：
   - **退出码必须是 0**（非 0 就等于 dpkg 半配置）
   - 关键产物真的生成了（`config/installed.version`、`logs/install.log`）
5. `preinst` 正反两个用例：合规脚本放行、违规脚本拦下

### 第三层：`DEBIAN/preinst`（设备侧 · 解包之前）

这是**最后一道闸**，在 dpkg 解包之前执行：

```
dpkg 流程：
  preinst  ← 在这里检查「即将生效的 postinst/prerm」有没有红线
    ↓ 通过才继续
  解包
    ↓
  postinst
```

发现红线就 `exit 1` → **dpkg 在解包前停下，旧版本保持原样，不会半配置**。

覆盖范围：不管 deb 是谁构建的（CI、本地、别人给的），
只要它带着本 preinst，装之前都会过这一关。

---

## 8. 维护者脚本编写规则（硬性）

### 必须

```sh
#!/bin/sh                    # 不用 bash
                             # 不写 set -e / set -u
<每一条可能失败的命令> || true
exit 0                       # 结尾必须
```

### 禁止

| 写法 | 原因 |
|---|---|
| `set -e` | 任何一步失败 → dpkg 半配置 |
| `set -u` | 未定义变量 → 同上 |
| `kill $(cat pidfile)` | PID 复用 → 可能杀系统进程 → 重启 |
| `pkill -9` | 过于粗暴 |
| `nohup ... &` | 安装期拉起长期进程 |
| `launchctl disable` | 污染禁用表，之后 bootstrap 被拒 |
| 在 prerm 里调用磁盘上的工具 | 升级时那是旧版本 |
| `tail` / `grep` 裸用 | 文件缺失/无匹配会返回非 0 |

### 推荐写法

```sh
# 诊断信息统一进日志，函数结尾 return 0
install_diag() {
    {
        echo "=== $(date) ==="
        launchctl print "system/$LABEL" 2>&1 || true
        nc -z 127.0.0.1 3080 2>&1 || true
    } >>"$INSTALL_LOG" 2>&1
    return 0
}
```

---

## 9. 恢复步骤

### 9.0 先搞清楚数据库在哪（rootless 陷阱）

**rootless 越狱（Dopamine 等）的 dpkg 数据库在 `/var/jb/var/lib/dpkg`，
不是 `/var/lib/dpkg`。**

这是本项目的 `preinst` 早就处理了的事：

```sh
DPKG_DIR=/var/jb/var/lib/dpkg
[ -d "$DPKG_DIR" ] || DPKG_DIR=/var/lib/dpkg
```

但手写恢复脚本时很容易漏掉这一点 —— 在 rootless 设备上查
`/var/lib/dpkg` 会得到「不存在」，于是误判成「数据库被删了」，
实际只是路径不对。

**两个脚本都自动探测**：

```sh
find_dpkg_root() {
    for d in /var/jb/var/lib/dpkg /var/lib/dpkg; do
        [ -d "$d" ] && { printf '%s\n' "$d"; return 0; }
    done
    return 1
}
```

### 9.1 三种损坏，三种对策

| 情况 | 症状 | 对策 |
|---|---|---|
| **A. status 被删** | `status` 不存在，`status-old` 还在 | 自动从 `status-old` 恢复 |
| **B. 本包半配置** | `Status: install ok half-configured` | 只改本包那一行 |
| **C. 数据库整个没了** | `status` 和 `status-old` 都不存在 | **无法本机恢复**，重装越狱环境 |

`fix-dpkg.sh` 是**通用**的，不限某个包。

### 为什么不调用 `dpkg --configure -a`

这是本项目最容易踩错的一个设计点。

`dpkg --configure -a` 正是 **Sileo 修 dpkg 时做的事**。反过来说：

> 你需要跑这个脚本，说明 Sileo 已经用不了了 ——
> 那么 `dpkg --configure -a` 也大概率失败。

而且它可能**卡住不返回**（某个包的 postinst 在等东西）。
在 Filza 里跑脚本没有 Ctrl-C，只能强杀进程。

所以脚本**默认完全不调用任何 dpkg 修复命令**，直接改数据库：

```
① status 被删 → 从 status-old 恢复
② 直接定位所有状态不正常的包
③ 备份 + 一次性把它们的 Status 改成 install ok installed
④ 校验（包数量不变 / 目标状态正确 / 大小变化合理）
⑤ 复查
```

实测：两个坏包的场景，全程 **0.074 秒**，`dpkg` 一次都没被调用。
（对照组：如果跑 `--configure`，假 dpkg 里故意 sleep 3 秒，耗时立刻变成 3 秒以上。）

保留的 dpkg 命令只有一个只读查询 `dpkg --audit`（不执行维护者脚本、
不改任何东西），用于复查。

需要 `--configure` 时显式加：

```sh
sh fix-dpkg.sh --configure
```

脚本会先警告「可能卡住，超时一两分钟就直接强杀，status 已经改好不会回退」。

用法：

```sh
sh fix-dpkg.sh                  # 修所有坏包（不碰 dpkg 命令）
sh fix-dpkg.sh <包名> [<包名>]  # 只修指定的
sh fix-dpkg.sh --dry-run        # 只看会改什么
sh fix-dpkg.sh --configure      # 修完再跑 dpkg --configure -a（可能卡住）
```

安全规则：

- 只改**状态不正常**的包，健康包一个字节都不动
- 一次 awk 遍历改完所有目标包（不是逐个重写文件）
- 校验：包数量不变、每个目标的新状态正确、大小变化在合理范围
- 校验不过就中止，原文件不动

实测（假根，6 个包含 3 个坏：half-configured / half-installed / unpacked）：

```
dry-run          → 列出 3 个目标，文件未动（包数仍 6）✓
全量修复         → 3 个全部改成 installed，2 个健康包原样，包数 6→6 ✓
只修指定包       → 只改 com.halfconf，另两个保持坏状态 ✓
dpkg 自修成功    → 不写数据库，不产生备份 ✓
```

### 9.2 为什么 C 不能自动修

`status` 记录了每个包的名字、版本、文件清单、依赖关系、维护者脚本状态。
这些信息**只有 dpkg 自己写过**，没有它就无法推断「装了什么、装到哪、怎么卸」。

凭空生成一个 status 只会让 dpkg 认为「什么都没装」，
之后卸载/升级全是错的 —— 比坏掉更危险。

所以 C 的唯一正解是重装越狱环境（Dopamine → Settings →
Reinstall Jailbreak Environment）。用户数据在 `/var/mobile/Media`，不受影响。

### 9.2b 移除坏包（`remove-broken-pkg.sh`）

有些包会卡在 `install ok half-configured` 且**修不好**（文件已残缺、
postinst 逻辑本身有 bug）。这时它每次都会阻塞 dpkg，唯一的出路是
把它从数据库里摘掉。

但这操作很危险 —— 摘错一个关键包，包管理器就彻底没救了。
所以脚本设计了三道闸：

| 闸 | 规则 | 为什么 |
|---|---|---|
| 1 | **只允许移除状态不正常的包** | 健康包直接改数据库会留下孤儿文件，比现在更糟；健康包应该用 `dpkg --remove` |
| 2 | **关键包永不删除** | `dpkg`/`apt`/`sileo`/`ellekit`/`firmware` 等删了，连修复工具都装不了 |
| 3 | **默认只预览，必须 `--apply`** | 少打一个参数不会造成损失 |

关键包判定（名字匹配即拒绝）：

```
dpkg  apt  sileo  zebra  cydia  installer  trollstore
firmware  base  bash  zsh  coreutils  shell-cmds  uikittools
diskdev-cmds  file-cmds  system-cmds  sed  grep  findutils
ellekit  libhooker  substrate*  mobilesubstrate  preferenceloader
```

用法：

```sh
sh remove-broken-pkg.sh                    # 列出所有坏包（🔒 标关键包）
sh remove-broken-pkg.sh com.broken.app     # 预览：会做什么
sh remove-broken-pkg.sh com.broken.app --apply          # 执行
sh remove-broken-pkg.sh com.broken.app --apply --purge  # 同时删文件
```

执行时做四件事：

1. 备份 `status` → `status.bak.<时间戳>`
2. 从 `status` 删除该包的整段记录（校验：包数量必须正好少 1）
3. 把 `info/<包名>.*` 归档到 `info/removed.<时间戳>/`
4. **默认不删已安装的文件**（只摘数据库记录）；`--purge` 才删，
   且对 `/`、`/var`、`/var/jb/usr`、`/var/mobile/Media` 等目录做了保护

实测（假根，5 个包其中 2 个半配置、1 个是关键包）：

```
无参数        → 列出 2 个坏包，dpkg-helper 标 🔒
健康包        → 拒绝，提示改用 dpkg --remove
关键包(坏了)  → 拒绝，提示重装越狱环境
坏包          → 预览，文件未动（包数仍 5）
坏包 --apply  → 包数 5→4，目标移除，
                关键包完好保留，其它包未动，
                备份 + info 归档齐全
```

### 9.3 手动恢复步骤（B 情况）

如果已经中招（Sileo 打不开、`dpkg -l` 显示 `iF`）：

### 1. 先确认

```sh
dpkg --audit
dpkg -l | grep -E "^i[^i]"      # 列出所有非正常状态的包
```

### 2. 尝试自动修复

```sh
dpkg --configure -a
```

### 3. 如果还是失败（通常是 postinst 本身有问题）

手动把该包从「待配置」队列里摘出来：

```sh
# 备份
cp /var/lib/dpkg/status /var/lib/dpkg/status.bak

# 找到本包的段落，把 Status 行改成 installed
#   半配置是：  Status: install ok half-configured
#   正常是：    Status: install ok installed
```

用 Filza 编辑 dpkg 的 status 文件（**rootless 在 `/var/jb/var/lib/dpkg/status`**），把

```
Status: install ok half-configured
```

改成

```
Status: install ok installed
```

然后：

```sh
dpkg --configure -a
```

### 4. 实在不行：移除该包记录

```sh
# 注意：这会丢失该包的安装记录（文件还在）
mv /var/lib/dpkg/status /var/lib/dpkg/status.bak
cp /var/lib/dpkg/status-old /var/lib/dpkg/status
```

dpkg 每次成功操作都会写 `status-old`，它是上一份已知良好状态。

---

## 10. 上线前检查清单

发版之前逐条确认：

- [ ] `sh build/scripts/verify-payload.sh` 全绿
- [ ] `sh build/scripts/smoke-maintainer.sh` 全绿
- [ ] `DEBIAN/preinst` 存在且可执行
- [ ] `postinst` / `prerm` 都以 `exit 0` 结尾
- [ ] 三个脚本里搜不到 `set -e` / `set -u`
- [ ] 三个脚本里搜不到 `kill $(` / `pkill -9` / `nohup`
- [ ] 没有 `launchctl disable`
- [ ] prerm 不调用磁盘上的任何 dsh 工具
- [ ] `dpkg-deb -c` 能看到所有必需文件
- [ ] 如果改了 DEBIAN 脚本，先在假环境（`smoke-maintainer.sh`）跑过

---

## 附录：事故时间线

| 版本 | 事故 | 后果 |
|---|---|---|
| `.44` | `set -e` + `tail`/`grep` 失败 | dpkg 半配置，Sileo 打不开 |
| `.48` | `set -u` + 未定义 `$LABEL` | dpkg 再次半配置 |
| 同期 | 裸 PID `kill`（root） | 疑似设备重启 |
| 同期 | `nohup` root node + uicache | 安装期负载剧增 |
| 同期 | `launchctl disable` | 之后 bootstrap 一直被拒 |
| 升级路径 | prerm 调用旧 `dsh-ctl` | 执行了旧版危险代码 |

之后建立三层防护（`verify-payload.sh` + `smoke-maintainer.sh` + `preinst`），
至今未再出现 dpkg 损坏。
