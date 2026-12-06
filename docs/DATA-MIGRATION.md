# 数据迁移：从另一个 dsh-ios 移植版导入会话

> 本文记录「把另一个 dsh-ios 移植版（yitenchen 的 `dev.airdevs.dsh`）的
> 会话/工作区数据搬到本移植版」这件事的完整复盘。
>
> 过程中一共踩了 **6 个坑**，每一个都表现为「数据明明在磁盘上，界面却是空的」。
> 记录在这里，因为其中 4 个是**静默失败**——不报错、不崩溃，只是安静地不生效。

---

## 0. 一句话总结

> **会话能不能显示，取决于三套完全独立的校验同时通过：
> 目录名 == projectKey(header.cwd)、header.cwd 的 realpath == workspace.path、
> sessionId 在 workspace.sessionIds 里。少一条就「未分组」或「空白」。**

而且这三套校验的**路径形态不一样**：目录名用原始路径算，
workspace 匹配用 realpath 后的路径算。iOS 上 `/var` 是指向 `/private/var`
的符号链接，所以这两个形态在设备上**必然不同**——这是最隐蔽的一个坑。

---

## 1. 两边的差异

| | 本移植版 | yitenchen 版 |
|---|---|---|
| 包名 | `com.twoyears.dsh` | `dev.airdevs.dsh` |
| `DSH_HOME` | `/var/mobile/Media/deepseek-harness/data` | `/var/jb/var/mobile/.dsh` |
| 会话压缩 | `zstd`（默认） | `none`（+ios8 改的） |
| 界面 | 内嵌 Gecko | 纯 CLI / 浏览器 |

内核版本两边都是 **dsh 0.2.2-rc.5**，所以**格式本身兼容**，不需要版本转换。

### 内部结构完全一致

因为用的是同一份 dsh 源码，目录布局天然对得上：

```
<DSH_HOME>/
├── sessions/
│   └── <projectKey>/            # 按会话创建时的 cwd 分组
│       └── <sessionId>/
│           └── session.v4.jsonl[.zstd]
├── storages/
│   ├── workspace.json           # 工作区注册表
│   └── session_projcache/
│       └── sessions/<sessionId>.json
├── skills/
└── attachments/
```

### 唯一的实质差异：压缩格式

```js
// dsh-session-persistence-jsonl
function compressionSuffix(compression) {
  return compression === "zstd" ? ".zstd" : "";
}
const DEFAULT_COMPRESSION = "zstd";
```

读取端 `parseGenerationLogFilename(filename, compression)`
**只认配置里那一种后缀**。配置是 `zstd` 时，明文 `.jsonl` 会被
**完全忽略**——不报错，当文件不存在。

所以不能直接拷文件，必须统一编码。

---

## 2. 六个坑

按发现的先后顺序。每个都记「现象 → 根因 → 修法」。

### 坑 1：`storages/session_projcache` 整个丢了

**现象**：会话列表空。

**根因**：我最初为了改写 `workspace.json`，把 storages 的处理写成
「只生成一个过滤后的 workspace.json」，把同目录下的
`session_projcache/`（50 个会话的投影缓存）整个漏掉了。

**修法**：整个 `storages/` 目录先原样复制，再单独覆写 `workspace.json`。

**教训**：改一个目录里的某个文件时，别顺手把整个目录替换成「我生成的那个」。

---

### 坑 2：projcache 里记着 Mac 路径

**现象**：同上（当时还没暴露，是排查时发现的）。

**根因**：每个 `session_projcache/sessions/<id>.json` 里有三个
**结构性路径字段**：

```
record.identity.cwd                    = "/Users/.../vfl"
record.rows.workingDirectory.val       = "/Users/.../vfl"     ← {ver,seq,val:"..."}
record.rows.forgeWorktree.val.cwd      = "/Users/.../vfl"     ← {ver,seq,val:{cwd:"..."}}
```

注意两处**层级不一样**：`workingDirectory` 是 `{ver, seq, val: "/path"}`，
而 `forgeWorktree` 是 `{ver, seq, val: {cwd: "/path"}}`。
我第一次把 `workingDirectory` 的 `val`（字符串）当容器传进去，
导致 50 处没改到——验证时才发现。

**修法**：按字段名精确改写这三个，**不做全文替换**。

**教训**：projcache 里还有 `prompt` / `titleInput` / `title` / `turnOutline`
之类的**对话内容**，里面也会出现 `/Users/...` 路径——那是用户自己说的话，
全文替换等于篡改对话记录。必须按字段名改。

---

### 坑 3：内核没被真正杀掉（静默失败）

**现象**：导入脚本说「已停止内核」，但 App 里还是旧状态。

**证据**（App 日志）：

```
下午1:57:51 内核检测: pidfile=93133 存活=是
下午1:57:51 复用已有内核 1.0.0 pid=93133     ← 关键
```

**根因**：脚本用的是 `pgrep` / `pkill`，那是 **procps** 的工具，
设备上不一定装。命令不存在时返回非 0，而脚本写的是：

```sh
pkill -f "$ARGV" 2>/dev/null || true      # 失败被吞掉
```

看起来「杀过了」其实没杀。

App 每次启动会先看 pidfile：pid 还活着且版本号相同就**直接复用**，
不会重新读数据目录。

**修法**：不依赖 procps，用 `ps` 列进程 + 纯 shell 解析：

```sh
list_procs() { ps ax 2>/dev/null || ps -A 2>/dev/null || ps -e 2>/dev/null || ps; }
PIDS=$(list_procs | grep -F "$KERNEL_ARGV" | grep -v grep | awk '{print $1}')
```

杀之前**二次核对命令行**，只有确实包含本移植版内核路径的才杀。

**安全红线**：绝不对 pidfile 里的裸 PID 发信号——那个 PID 可能过期，
会误伤 SpringBoard 之类的系统进程（本项目曾因此疑似导致设备重启）。

**顺带说明**：`dsh-ctl restart` 在这里也不管用。它的 `cmd_start`
在这台设备上不能真正启动内核（launchd 不 spawn 我们的 job），
只打印「请打开 App」并返回 1；而 `cmd_stop` 还会顺手关掉保活。
所以 `dsh-ctl restart` = 停掉 + 起不来 + 保活被关，比不操作更糟。

**正确做法**：杀进程 → 让用户打开 App，由 `startKernel` 拉起新的。

---

### 坑 4：会话日志 header 里的 cwd 没改（`corrupt session log`）

**现象**：界面空白，工作区列表也空。

**证据**（内核 stderr）：

```
workspace: Error: corrupt session log
  ".../--var-mobile-...-air2--/session-xxx/session.v4.jsonl.zstd":
  header id "session-xxx" and cwd identify
  ".../--Users-ipadbookpro-...-air2--/session-xxx/..."

session-controller:    pending (waiting for service: workspaceRegistry)
workspace-controller:  pending (waiting for service: workspaceRegistry)
```

**根因**：会话日志文件的**第一帧就是一行 header**，里面存着创建时的 cwd：

```json
{"type":"session","version":4,"id":"session-xxx",
 "cwd":"/Users/ipadbookpro/.../vfl","createdAt":...,"isSeeded":false}
```

dsh 读会话时做一致性校验（`assertStoredIdentity`）：用 `header.cwd`
算出 projectKey，要求它**等于文件实际所在的目录名**。

我只改了目录名，header 没改 → 校验失败 → 判定日志损坏 →
`workspaceRegistry` 服务起不来 → 会话/工作区控制器全部 `pending` →
界面空白。**数据一直在磁盘上，只是服务没起来。**

**格式细节**：文件是**多帧 zstd 拼接**（每次追加一帧，实测最大一个
文件 2369 帧）。读取端要求第一帧正好是一行 header：

```js
function assertIndependentHeaderFrame(plaintext) {
  if (plaintext.length === 0 || plaintext.indexOf(10) !== plaintext.length - 1)
    throw new Error("corrupt Zstandard session log: first frame is not exactly one header line");
}
```

**修法**：只替换第一帧，其余内容原样：

```
新文件 = compress(header行) + compress(其余全部明文)
```

验证过事件内容**字节级不变**：抽一个 21 MB 的会话，改前改后 body 的
sha256 完全一致，只有 header 的 cwd 变了。

**副作用（好的）**：原来每个文件几千个小帧，重压成 2 帧后压缩率明显提高，
整包从 57 MB 降到 24 MB。

---

### 坑 5：`sessionIds` 没补全 → 未分组

**现象**：工作区和对话都出来了，但对话全部「未分组」。

**根因**：dsh 判定归属要**同时**满足两条（源码 `dsh-workspace`）：

```js
candidateMatches: (id, path) => this.sessionPaths.get(id) === path
get sessionIds() {
  return this.record.sessionIds.filter(
    (id) => this.host.candidateMatches(id, this.record.path));
}
```

1. sessionId 在 `workspace.sessionIds` 里
2. `header.cwd`（realpath 后）正好等于 `workspace.path`

上一轮只修好了第 2 条。而 Mac 上原来那份 `sessionIds` **只登记了一部分**
（50 个会话只登记 18 个，其余在 Mac 上本来也是未分组）。

**修法**：导出时按目录分组把**每个会话**补登到对应工作区，
不再依赖原来那份残缺的 `sessionIds`。顺序按 `header.createdAt` 降序。

---

### 坑 6：`workspace.path` 必须是 realpath 后的真实路径（最隐蔽）

**现象**：补全了 sessionIds，还是未分组。

**根因**：比较的两边，**一边做了 realpath，一边没做**。

```js
// 左边：解析符号链接
sessionPaths.set(header.id, await realpathNormalize(header.cwd))

// 右边：原字符串
candidateMatches: (id, path) => this.sessionPaths.get(id) === path
```

而工作区创建时（`registry.create`）存的是**规范化后**的路径：

```js
const canonical = await realpathNormalize(path);   // = await realpath(path)
```

iOS 上 `/var` 是指向 `/private/var` 的符号链接，所以：

| | 值 |
|---|---|
| 设备上 dsh 自己建的工作区 | `/private/var/mobile/Media/...` |
| Mac 导出、我写进 workspace.json 的 | `/var/mobile/Media/...` |

**字符串不相等** → `candidateMatches` 返回 false → `sessionIds`
被 filter 掉 → 全部未分组。

Mac 上没有这个符号链接，所以**这个坑只在设备上暴露**——
本地怎么测都是对的。

**修法**：在导入脚本里用 `pwd -P` 让系统自己解析真实路径：

```sh
WSREAL=$(cd "$WS" && pwd -P)
sed "s|$WS|$WSREAL|g" "$DATA/storages/workspace.json"
```

不硬编码 `/private/var`——换设备/换越狱环境可能不同。

**只改 `workspace.json`，不改会话 header 的 cwd**：

- 会话目录名是按 `header.cwd` 的 projectKey 算的，改了 header 目录名就对不上
- workspace 匹配那边本来就会对 `header.cwd` 做 realpath，不用改

即：**header.cwd 保持 `/var/...`，workspace.path 用 `/private/var/...`。**

---

## 3. 最终方案：谁有工具谁干活

最初的架构是「设备上跑 node 做计算」，但设备上的 node 在
`/var/jb/Applications/DSH.app/runtime/node`，**不在 PATH 里**，
脚本很容易找不到（这是坑之外的一个额外失败）。

而导出本来就在 Mac 上跑，node 现成可用。所以把**所有计算前移到导出阶段**：

```
Mac 端（有 node）
  export-mac-to-ipad.sh
    └─ export-prepare.cjs
         1. 剔除归档会话
         2. Mac 路径 → iPad 路径
         3. 会话目录按 iPad 路径的 projectKey 命名
         4. 改写会话 header 的 cwd（两帧重新拼接）
         5. 改写 projcache 的三个结构性路径字段
         6. 孤儿分组补建工作区
         7. 补全 workspace.sessionIds
         8. 预建空的 workspaces/<名字>/
         9. 写过滤后的 workspace.json

设备端（不需要 node）
  import-mac-data.sh
         1. 检查包（拒 profiles / 拒旧包）
         2. 停内核（ps 解析，不用 pgrep）
         3. 直接覆盖 data/ 和 workspaces/
         4. 清 .lock、修属主
         5. pwd -P 规范化 workspace.json 路径   ← 坑 6
         6. 自检输出
```

### 相关脚本

| 脚本 | 运行位置 | 用途 |
|---|---|---|
| `build/scripts/export-mac-to-ipad.sh` | Mac | 打包入口 |
| `build/scripts/export-prepare.cjs` | Mac | 全部数据改写逻辑 |
| `build/scripts/import-mac-data.sh` | 设备 | 解压 + 落地 |
| `build/scripts/dsh-restart-kernel.sh` | 设备 | 单独停内核 |
| `build/scripts/dsh-import-check.sh` | 设备 | 导入后自检 |

### 用法

```sh
# Mac
sh build/scripts/export-mac-to-ipad.sh /path/to/dsh-mac-export.tar.gz

# 把包传到 iPad 的 /var/mobile/Media/deepseek-harness/
# 然后在 Filza 里跑：
sh import-mac-data.sh
# 然后打开 App（App 界面没有重启按钮，只有加载页）
```

本地等价测试（利用 macOS 上 `/tmp` 也指向 `/private/tmp`）：

```sh
DSH_TARGET_WSROOT=/tmp/test/root/workspaces \
  sh build/scripts/export-mac-to-ipad.sh /tmp/t.tar.gz
# 再用 ROOT=/tmp/test/root 跑 import-mac-data.sh
```

### 怎么验证一个包是对的（别只看「数据在磁盘上」）

前几轮我反复犯同一个错：**验证了「文件都在」，就以为导入会成功**。
但 dsh 的校验有三层，文件在 ≠ 会被加载。

正确的验证是**按 dsh 的判定逻辑跑一遍**。这段可以贴进 node 直接跑：

```js
// 假设包已解到 <root>（含 sessions/ 和 storages/）
const fs = require('fs'), path = require('path'), z = require('zlib');

// 1) projectKey 必须与 dsh 源码一致
function projectKey(cwd) { /* 见上一节 */ }

const d = JSON.parse(fs.readFileSync(`${root}/storages/workspace.json`, 'utf8'));

// 2) 逐会话复现 dsh 的归属判定
let ok = 0, bad = 0;
for (const g of fs.readdirSync(`${root}/sessions`)) {
  for (const sid of fs.readdirSync(`${root}/sessions/${g}`)) {
    const dir = path.join(`${root}/sessions`, g, sid);
    const f = fs.readdirSync(dir).find((x) => /^session\.v\d+\.jsonl\.zstd$/.test(x));
    if (!f) continue;
    const plain = z.zstdDecompressSync(fs.readFileSync(path.join(dir, f)));
    const h = JSON.parse(plain.subarray(0, plain.indexOf(10)).toString('utf8'));

    // 校验 A：目录名 == projectKey(header.cwd)          ← 坑 4
    const aOk = projectKey(h.cwd) === g;

    // 校验 B：realpath(header.cwd) == workspace.path     ← 坑 6
    //         且 sessionId ∈ workspace.sessionIds        ← 坑 5
    let real; try { real = fs.realpathSync(h.cwd); } catch { real = null; }
    const ws = Object.values(d.tables.workspaces).find((w) => w.path === real);
    const bOk = !!(ws && ws.sessionIds.includes(h.id));

    if (aOk && bOk) ok++; else { bad++; console.log('✗', g, sid, { aOk, bOk }); }
  }
}
console.log(`${ok} 通过 / ${bad} 失败`);
```

判据：**必须 `bad === 0`**。

注意「校验 B」里的 `fs.realpathSync`——在 macOS 上 `/tmp` 是指向
`/private/tmp` 的符号链接，和 iOS 上 `/var` → `/private/var` 是同一类情况，
所以**在 Mac 上做这个测试能真实复现设备上的路径分歧**。
这也是本地等价测试要用 `/tmp` 而不是其他目录的原因。

补充几条一次性检查：

```sh
# 包里不能有 profiles（provider / API key 配置）
tar tzf pkg.tar.gz | grep -q '^\./profiles' && echo "❌ 含配置" || echo "✅"

# 会话分组名应该全是 iPad 路径
tar tzf pkg.tar.gz | grep '^\./sessions/[^/]*/$' | grep -c 'Users-' # 应为 0

# workspace.json 里不能有 Mac 路径
tar xzOf pkg.tar.gz ./storages/workspace.json | grep -c '/Users/'   # 应为 0
```

---

## 4. 关键算法与校验

### projectKey

会话目录名就是它。**必须和 dsh 完全一致**，否则会话分组对不上。

下面是 `@deepseek-ai/dsh-session-persistence-jsonl` 里的原样实现
（缩进换成了空格，其余逐字未改）：

```js
function projectKey(cwd) {
  if (cwd.length === 0) throw new Error("cannot encode an empty project path");
  let readable = "";
  let separatorRun = false;
  for (let i = 0; i < cwd.length; i++) {
    const code = cwd.charCodeAt(i);
    const ch = String.fromCharCode(code);
    if (ch === "/" || ch === "\\" || ch === ":") {
      if (!separatorRun) readable += "-";
      separatorRun = true;
    } else if (ch !== "~" && /^[A-Za-z0-9._-]$/.test(ch)) {
      readable += ch;
      separatorRun = false;
    } else {
      readable += "~" + code.toString(16).toUpperCase().padStart(4, "0");
      separatorRun = false;
    }
  }
  return `--${(readable.replace(/^-+/, "") || "root").slice(0, 251)}--`;
}
```

例子：

```
/var/mobile/Media/deepseek-harness/workspaces/vfl
  → --var-mobile-Media-deepseek-harness-workspaces-vfl--

/var/mobile/.../amoung us      （空格）
  → --var-mobile-...-amoung~0020us--

/var/mobile/.../乱开            （中文）
  → --var-mobile-...-~4E71~5F00--
```

### 三套校验（缺一不可）

| 校验 | 比较对象 | 路径形态 |
|---|---|---|
| 会话日志完整性 | `projectKey(header.cwd)` == 所在目录名 | **原始** |
| 会话归属（一） | `realpath(header.cwd)` == `workspace.path` | **realpath** |
| 会话归属（二） | `sessionId` ∈ `workspace.sessionIds` | — |

### 环境变量实况

全盘搜过 asar（含 `app.asar.unpacked`）：

| 变量 | 上游命中数 | 说明 |
|---|---|---|
| `DSH_HOME` | **32** | 唯一真正生效的 |
| `DSH_CONFIG_DIR` | 0 | 摆设 |
| `DSH_WORKSPACES_DIR` | 0 | 摆设 |
| `DSH_LOG_DIR` | 0 | 摆设 |
| `DSH_CACHE_DIR` | 0 | 摆设 |
| `DSH_DEFAULT_WORKSPACE` | 0 | **本项目的补丁**在读 |
| `DSH_SYSTEM_LANG` | 0 | **本项目的补丁**在读 |

后两个是 `build/scripts/patch-ios.js` 加的补丁（iOS 上没有 `osascript`，
dsh 自己算不出默认工作区目录），所以在上游代码里搜不到。

摆设那四个留着是为了将来上游支持，以及给看代码的人一个明确意图——
**不要以为改了它们能生效**。

### 一个反直觉的事实：`storages` 这个目录名不在 dsh 的 JS 里

把整个 asar 的 `.js/.mjs/.cjs` 搜一遍 `"storages"` / `/storages` /
`storages/`，**0 命中**（只有 `MetricStorages` 这类词内误匹配）。

但 `<DSH_HOME>/storages/workspace.json` 确实是工作区注册表的实际位置，
而且本移植版实测能正确加载（用户确认「工作区和对话都有了」）。

含义：**别指望 grep 到存储层的位置**。注册表的根目录由宿主侧传入，
不是 dsh 自己拼的字符串。要确认位置，只能看磁盘实际产物。

（同类现象：`dsh-storage-json` 的代码里只有
`<root>/<name>.json` 这种模板，`root` 是外部给的。）

---

## 5. 静默失败的清单

这几个坑的共同点：**不报错、不崩溃，只是安静地不生效**。
排查时不要相信「脚本说成功了」。

| 坑 | 表现 | 为什么静默 |
|---|---|---|
| `pgrep`/`pkill` 不存在 | 「已停止内核」但没杀 | `\|\| true` 吞掉退出码 |
| node 不在 PATH | 跳过工作区修复 | `if [ -f ... ]` 判断失败就走 else |
| projcache 漏拷 | 会话列表空 | 缺缓存不报错 |
| 明文/`zstd` 后缀不匹配 | 会话「不存在」 | `parseGenerationLogFilename` 返回 undefined |
| `workspace.path` 未 realpath | 未分组 | `candidateMatches` 返回 false 而非抛错 |
| artifact 丢权限位 | 脚本不执行 | `isExecutableFileAtPath` 返回 false |

**对策**：每步都往日志里写**可验证的事实**（数字、路径、布尔），
而不是写「完成」。`dsh-import-check.sh` 就是为此存在。

---

## 6. 调试入口

导入后如果不对，跑 `dsh-import-check.sh`，它会输出：

- 内核是否在跑（端口 3080 + 进程 + pidfile）
- `Media` / `data` / `workspaces` 三层目录实况
- 会话分组数、会话数、各分组明细、抽样文件大小
- `workspace.json` 里的 path、有没有 `/Users/` 残留、`unit`/`initialized`
- **全盘搜 `workspace*.json`**（定位注册表真实位置）
- **内核日志最近 60 行**
- 属主检查

结果写进 `Media/dsh-import-check.txt`。

### 内核日志在哪

- App 的日志：`/var/mobile/Media/deepseek-harness/logs/minimal.log`
- **内核的 stderr**（真正有用的）：由 App 重定向到 `app-spawn.log`。
  `corrupt session log`、`pending (waiting for service: ...)` 这些都在这里。

看内核日志比看 App 日志有效得多——服务起不来时，App 只是「空白」，
原因全在内核 stderr 里。

---

## 7. 附：两个网络共享的坑（与本项目无关但会浪费时间）

1. **文件会变成「不可读」**：`ls` 显示正常大小，但 `head -c 1` 读不了。
   删掉重建即可。每次往共享目录放文件后**都要验证一次可读性**。
2. **大文件传输可能损坏**：`tar tzf` 直接报 `Failed to open archive`。
   同上，重建。

验证一行：

```sh
head -c 1 <file> >/dev/null 2>&1 && echo 可读 || echo 读不了
```
