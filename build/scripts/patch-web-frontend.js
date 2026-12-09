#!/usr/bin/env node
/**
 * patch-web-frontend.js —— 把前端产物降级到老 WebKit 能解析的语法
 *
 * 背景（真机现象）：
 *   同一份 dsh web UI，在 Renard（Gecko/Firefox 内核）里能正常显示，
 *   在 Safari / WKWebView 里白屏，且**没有任何 JS 报错**。
 *
 *   原因是 index-*.js 里用了 class static blocks：
 *       class X { static { ... } }
 *   `static {}` 需要 Safari 16.4+，而 Firefox 从 93 就支持。
 *   老 WebKit 解析到这个语法直接抛 SyntaxError —— 是**解析期**错误，
 *   所以 window.onerror 也抓不到，表现就是纯白屏。
 *
 * 做法：
 *   static { BODY }
 *     ↓
 *   static _sbN=(()=>{ BODY })()
 *
 *   两者语义完全一致：都在类定义时执行、`this` 都是类本身、
 *   都能引用外部已定义的绑定。静态字段（static field）从 Safari 14.1
 *   就支持，覆盖范围大得多。
 *
 * 另外给 index.html 注入一小段 polyfill，补上 Object.hasOwn（Safari 15.4+），
 * 有就跳过，没有就补 —— 对老系统是无害的。
 *
 * 用法：node patch-web-frontend.js <dsh-web-frontend/dist 目录>
 */
'use strict';

const fs = require('fs');
const path = require('path');

const DIST = process.argv[2];
if (!DIST) {
  console.error('用法: node patch-web-frontend.js <dsh-web-frontend/dist>');
  process.exit(2);
}
if (!fs.existsSync(DIST)) {
  // 上游可能改目录结构；这种情况下不能静默通过，也不能硬失败
  console.log(`[web] ⚠ 目录不存在，跳过: ${DIST}`);
  process.exit(0);
}

const MARKER = 'dsh-iOS: static block 降级';
let changed = 0;

/** 从 `static{` 的 `{` 开始做花括号配对，返回右括号下标 */
function matchBrace(src, openIdx) {
  let depth = 0;
  let i = openIdx;
  let inStr = null;      // ' " `
  let inTpl = 0;
  while (i < src.length) {
    const c = src[i];
    if (inStr) {
      if (c === '\\') { i += 2; continue; }
      if (c === inStr) inStr = null;
      i++;
      continue;
    }
    if (c === '"' || c === "'" || c === '`') { inStr = c; i++; continue; }
    if (c === '{') depth++;
    else if (c === '}') {
      depth--;
      if (depth === 0) return i;
    }
    i++;
  }
  return -1;
}

/** 把文件里所有 class static block 换成 static field IIFE */
function convertStaticBlocks(src) {
  let out = '';
  let pos = 0;
  let n = 0;
  const re = /static\s*\{/g;
  let m;
  while ((m = re.exec(src)) !== null) {
    const openIdx = m.index + m[0].length - 1;   // `{` 的位置
    const closeIdx = matchBrace(src, openIdx);
    if (closeIdx < 0) continue;                   // 配不上就跳过，绝不硬改
    const body = src.slice(openIdx + 1, closeIdx);
    out += src.slice(pos, m.index);
    // 压缩代码里类成员之间没有分隔符，必须自己补分号，
    // 否则会拼成 `...call(this)constructor(){...}` → 语法错误
    out += `static _sb${n++}=(function(){${body}}).call(this);`;
    pos = closeIdx + 1;
    re.lastIndex = pos;
  }
  out += src.slice(pos);
  return { text: out, count: n };
}

// ---------------------------------------------------------------- 1. JS
const assets = path.join(DIST, 'assets');
const dirs = [DIST, assets].filter((d) => fs.existsSync(d));
const jsFiles = [];
for (const d of dirs) {
  for (const f of fs.readdirSync(d)) {
    if (f.endsWith('.js')) jsFiles.push(path.join(d, f));
  }
}

for (const file of jsFiles) {
  let src = fs.readFileSync(file, 'utf8');
  if (src.includes(MARKER)) {
    console.log(`[web] 已打过: ${path.basename(file)}`);
    continue;
  }
  if (!/static\s*\{/.test(src)) continue;

  const { text, count } = convertStaticBlocks(src);
  if (count === 0) {
    console.log(`[web] ⚠ ${path.basename(file)}: 有 static{ 但没配上花括号，跳过`);
    continue;
  }
  // 头部加标记注释，方便下次判断是否已处理
  fs.writeFileSync(file, `/* ${MARKER} */\n` + text, 'utf8');
  console.log(`[web] ✓ ${path.basename(file)}: 降级 ${count} 处 static block`);
  changed += count;
}

// 读内核版本，注入给 dshDesktop.app.getVersion()
function readKernelVersion(distDir) {
  // 真实布局：
  //   <dsh>/node_modules/@deepseek-ai/dsh-web-frontend/dist
  //   <dsh>/VERSION
  // 从 dist 往上数 4 层才是 <dsh>。
  const candidates = [
    path.join(distDir, '..', '..', '..', '..', 'VERSION'),
    path.join(distDir, '..', '..', '..', 'VERSION'),
    path.join(distDir, '..', '..', 'VERSION'),
  ];
  for (const p of candidates) {
    try {
      const v = fs.readFileSync(p, 'utf8').trim();
      if (v) return v;
    } catch {}
  }
  return '0.0.0';
}

// ---------------------------------------------------------------- 2. index.html polyfill
const indexPath = path.join(DIST, 'index.html');
if (fs.existsSync(indexPath)) {
  let html = fs.readFileSync(indexPath, 'utf8');
  if (!html.includes('dsh-ios-polyfill')) {
    // Object.hasOwn 是 Safari 15.4+；老系统上补一个等价实现
    // 老 WebKit 缺的几个小东西，补上成本极低、对老系统无害：
    //   Object.hasOwn        Safari 15.4+
    //   Array/String .at()   Safari 15.4+
    // 注入两部分：
    //  1) 老 WebKit 缺的小 API（Object.hasOwn / .at）
    //  2) Electron preload 的 bridge 垫片
    //
    // 为什么 bridge 要在服务端注入：
    //   dsh 的界面现在由 Gecko（或 SFSafariViewController）渲染，
    //   这两条路径都**没有**原生 JS 注入通道（GeckoView 封装没暴露
    //   evaluateJS）。而 Web UI 依赖 window.dshDesktop.app.getPath()
    //   等 API 来定位 provider 配置、工作区目录 —— 缺了就会表现为
    //   「内置模型缺失、路径不自动补全、权限状态不可用」。
    //
    //   页面是我们自己内核提供的，直接在 index.html 里定义这些 API
    //   最省事，而且与渲染器无关：Gecko / Safari / Renard 都能用。
    //
    //   用 `if(!window.X)` 保护：将来若有真正的原生 bridge，它会优先。
    const ver = readKernelVersion(DIST);
    const bridge =
      'var __r="/var/mobile/Media/deepseek-harness";' +
      // home 指到 workspaces 而不是 /var/mobile：
      // dsh 的「新建工作区」目录浏览器从 getPath("home") 起步，
      // 指到 /var/mobile 的话用户每次都要从系统目录里翻到 Media 下的
      // workspaces —— 而他 99% 的情况就是要在这里新建。
      // 真正的 home 由内核的 HOME 环境变量决定，跟这个 JS 值无关。
      'var __p={home:__r+"/workspaces",userData:__r+"/data",temp:__r+"/cache/tmp",' +
      'documents:__r+"/workspaces",workspaces:__r+"/workspaces",' +
      'logs:__r+"/logs",config:__r+"/config",cache:__r+"/cache"};' +
      'function __pathFor(k){return __p[k]||__r}' +
      'if(!window.__DSH_HOST_PATHS__)window.__DSH_HOST_PATHS__={pathFor:__pathFor};' +
      // ⚠ read() 必须返回 { languages: string[], preference: string|null }
      //
      // dsh-client-locale 的 parseLocaleBootstrap 会严格校验：
      //     typeof value === 'object' && value !== null
      //     && Array.isArray(value.languages)
      //     && value.languages.every(l => typeof l === 'string')
      //     && 'preference' in value
      //     && (value.preference === null || typeof value.preference === 'string')
      // 不满足就抛 TypeError: locale: invalid native initialization data
      //
      // 我们之前返回的是字符串 "zh-CN" —— 直接触发校验失败，
      // locale 服务起不来，而几乎所有 UI 插件都 inject: ['locale']，
      // 于是 60+ 个插件全部 pending，界面永远停在「Failed to load plugins」。
      //
      // preference 必须是已注册的语言 id（内置：zh / en / ja / es / fr / de / ru / pt）。
      'if(!window.__DSH_LOCALE__)window.__DSH_LOCALE__={' +
      'read:function(){' +
      // navigator.languages 在 iOS 上就是系统语言列表（按偏好排序）
      'var L=(navigator.languages&&navigator.languages.length?' +
      'navigator.languages.slice():[]);' +
      'if(navigator.language)L.push(navigator.language);' +
      'var seen={},out=[];' +
      'for(var i=0;i<L.length;i++){var x=L[i];' +
      'if(x&&!seen[x]){seen[x]=1;out.push(x)}}' +
      // ⚠ 关键：强制语言必须排在 languages 的**最前面**，不能只靠 preference。
      //
      // 为什么（踩过的坑）：
      //   LocaleRuntime 构造完之后会调 adopt(host)：
      //       adopt(host){const section=host.getSnapshot().value;
      //                   if(section===void 0)return;
      //                   this.preference=section.preference; ...}
      //   「设置里没存过语言」时 section.preference 是 undefined，
      //   于是 this.preference 被**覆盖成 undefined** —— 我们传的
      //   preference:"zh" 当场丢失。
      //
      //   之后 resolveActive() 因为 preference===undefined 直接返回
      //   provisional，而 provisional 来自 resolveInitialLocale(locales,
      //   bootstrap.languages)，也就是 navigator.languages。
      //   Gecko 在 iOS 上实测报 en-US → provisional="en" → 界面英文。
      //
      //   这就是「preference 明明给了 zh，界面还是英文」的真正原因。
      //
      // 所以：把强制语言塞进 languages 数组第一位。这样即使 preference
      // 被 adopt() 清掉，provisional 也会算出中文，两条路径都指向 zh。
      'var pref=window.__DSH_FORCED_LANG__||"zh";' +
      'if(out[0]!==pref){' +
      'var rest=[];for(var j=0;j<out.length;j++){if(out[j]!==pref)rest.push(out[j])}' +
      'out=[pref].concat(rest)}' +
      'return {languages:out,preference:pref}},' +
      'onChange:function(){return function(){}}};' +
      'if(!window.dshOnboarding)window.dshOnboarding={' +
      'hasApiKey:function(){return true},setActive:function(){}};' +
      'if(!window.dshDesktop)window.dshDesktop={app:{' +
      'getVersion:function(){return ' + JSON.stringify(ver) + '},' +
      'getPlatform:function(){return "ios"},' +
      'getPath:__pathFor,quit:function(){}}};' +
      'if(!window.dshPlatform)window.dshPlatform={' +
      'open:function(){},close:function(){},setBounds:function(){}};' +
      // ⚠ 千万不要定义 window.dshDesktopBoot！
      //
      // 前端（index-*.js）看到它存在就会走「桌面宿主」分支：
      //     const Ma = globalThis.dshDesktopBoot;
      //     if (Ma !== void 0) {
      //         const r = globalThis.__DSH_BOOT_READY__;   // 服务端会注入
      //         Ma.ready().then(({injections, streamBaseUrl}) => {...})
      //     }
      //     t.run(...)          // ← 上面抛错就永远执行不到
      //
      // 而且它的错误处理是 `Ma.failed(msg).catch(...)` —— 对返回值直接调
      // .catch。我们之前给的 `ready:function(){}, failed:function(){}`
      // 返回 undefined，两个 .then/.catch 都会抛 TypeError，
      // 结果界面永远停在「Loading plugins…」（Gecko / Renard 都一样）。
      //
      // 我们不是桌面宿主，不定义它，前端就会走普通浏览器启动路径
      // （t.run(undefined)），那条路是给 PWA 用的，正合适。
      'if(!window.__DSH_DIRECTORY_PICKER__)window.__DSH_DIRECTORY_PICKER__={' +
      'pick:function(){return new Promise(function(res){' +
      'var d=window.prompt("输入工作区文件夹的完整路径",' +
      '__r+"/workspaces");res(d||null)})}};';

    // 启动状态上报：把前端内部状态写进 document.title，
    // 这样 Gecko 的 onTitleChange 会把它记进 gecko.log ——
    // 设备上没有控制台，这是唯一能拿到前端状态的通道。
    //
    // 判定逻辑：
    //   · 12 秒后 [data-dsh-boot] 还在  → 仍卡在启动遮罩，把遮罩文字带上
    //   · 不在了                        → 启动完成
    //   · 期间捕获到错误                 → 带上第一条错误
    // 把 dsh 实际渲染出来的背景色报给原生 —— 原生用它填键盘弹起后露出来
    // 的那块区域。不这么做的话，dsh 是白底时键盘下方会露出一条黑边
    // （App 自己的背景色写死成黑的）。
    //
    // 通道：给隐藏 iframe 设 src = dshbg://<hex>。webview 会发一次导航请求，
    // 原生在导航回调里拦下并取消。这条路不依赖任何原生注入 API
    // （Gecko 封装没暴露 evaluateJS），Gecko / Safari / 任何 webview 都通用。
    //
    // 颜色解析用 1x1 canvas 兜底：不管 rgb() / rgba() / 新 CSS 语法，
    // 填进 canvas 再读回来就是确定的 RGB，不用手写正则。
    //
    // 用模板字符串而不是逐行拼接：后者一旦在中间夹注释，注释会被当成
    // 字符串内容拼进输出，产生非法 JS（踩过）。
    const bgProbe = `
var __bgLast="";
function __bgHex(css){
  try{
    var cv=document.createElement("canvas");cv.width=cv.height=1;
    var x=cv.getContext("2d");
    x.clearRect(0,0,1,1);
    // 先设哨兵色，再设目标色；还是哨兵色说明这个颜色解析不了
    x.fillStyle="#010203";x.fillStyle=css;
    if(x.fillStyle==="#010203")return null;
    x.fillRect(0,0,1,1);
    var d=x.getImageData(0,0,1,1).data;
    if(d[3]<16)return null;
    var h=function(v){var s=v.toString(16);return s.length<2?"0"+s:s};
    return h(d[0])+h(d[1])+h(d[2]);
  }catch(_){return null}
}
function __bgProbe(){
  try{
    var y=(window.innerHeight||1)-2;
    var el=document.elementFromPoint(2,y)||document.body;
    var hex=null,p=el;
    while(p&&!hex){
      var bg=getComputedStyle(p).backgroundColor;
      if(bg&&bg!=="transparent"&&bg!=="rgba(0, 0, 0, 0)")hex=__bgHex(bg);
      p=p.parentElement;
    }
    if(!hex)hex=__bgHex(getComputedStyle(document.body).backgroundColor);
    if(!hex||hex===__bgLast)return;
    __bgLast=hex;
    var f=document.getElementById("__dsh_bg_frame");
    if(!f){
      f=document.createElement("iframe");f.id="__dsh_bg_frame";
      f.style.cssText="display:none;width:0;height:0;border:0";
      document.documentElement.appendChild(f);
    }
    f.src="dshbg://"+hex;
  }catch(_){}
}
setTimeout(__bgProbe,600);
setTimeout(__bgProbe,2000);
try{
  new MutationObserver(__bgProbe).observe(document.documentElement,
    {attributes:true,attributeFilter:["class","data-theme","style"],subtree:true});
}catch(_){}
window.addEventListener("resize",__bgProbe);
try{matchMedia("(prefers-color-scheme: dark)").addEventListener("change",__bgProbe)}catch(_){}
`;

    const bootProbe = bgProbe +
      'window.__DSH_BOOT_ERROR__=null;' +
      'window.addEventListener("error",function(e){' +
      'if(!window.__DSH_BOOT_ERROR__)window.__DSH_BOOT_ERROR__=' +
      'String(e.message||e.error||"unknown")},true);' +
      'window.addEventListener("unhandledrejection",function(e){' +
      'if(!window.__DSH_BOOT_ERROR__)window.__DSH_BOOT_ERROR__=' +
      '"promise: "+String(e.reason&&e.reason.message||e.reason)},true);' +
      'setTimeout(function(){try{' +
      'var b=document.querySelector("[data-dsh-boot]");' +
      'var err=window.__DSH_BOOT_ERROR__;' +
      'if(err){document.title="DSH-BOOT-ERROR: "+err.slice(0,140)}' +
      'else if(b){' +
      'var t=(b.textContent||"").replace(/\\s+/g," ").trim().slice(0,120);' +
      'document.title="DSH-BOOT-STUCK: "+t}' +
      'else{document.title="DSH-BOOT-OK"}' +
      '}catch(e){}},12000);';

    const polyfill =
      '<script id="dsh-ios-polyfill">' +
      'if(!Object.hasOwn){Object.hasOwn=function(o,k){' +
      'return Object.prototype.hasOwnProperty.call(o,k)}}' +
      'if(!Array.prototype.at){Array.prototype.at=function(i){' +
      'var n=this.length;var k=i<0?n+i:i;return (k<0||k>=n)?undefined:this[k]}}' +
      'if(!String.prototype.at){String.prototype.at=function(i){' +
      'var n=this.length;var k=i<0?n+i:i;return (k<0||k>=n)?undefined:this[k]}}' +
      '(function(){' + bridge + '})();' +
      bootProbe +
      '</script>';
    html = html.replace('<head>', '<head>\n    ' + polyfill);
    fs.writeFileSync(indexPath, html, 'utf8');
    console.log('[web] ✓ index.html 注入 Object.hasOwn polyfill');
  } else {
    console.log('[web] 已打过: index.html polyfill');
  }
}

// ===========================================================================
// 修「状态文字的扫光动画在 Gecko 里抽搐」
//
// 现象（真机）：「执行了命令 / 分析请求中」这类运行中的状态文字有一层
// 扫光装饰，在 Gecko 里会**随机上下错位**，有时整层飞出可视区。
// 每次渲染位置都不一样 —— 说明是合成层的问题，不是布局。
//
// 前端结构（dsh-web-frontend 的 shimmer 组件）：
//
//   <span data-shimmer>                      ← display: inline-grid
//     <span class="_content">真实文字</span>  ← 底层
//     <span class="_decoration">            ← position: absolute; inset: 0
//       <span class="_sweep">               ← 扫光层
//         <span class="_content _highlight">
//           <span class="_text" data-shimmer-text="文字"/>   ← 空 span
//         </span>                            ← 文字由 ::after + content:attr() 生成
//       </span>
//     </span>
//   </span>
//
// ## 根因
//
// `_sweep` 的原始写法是：
//
//     transform: translate(-100%) → translate(100%)
//     + mask-image: linear-gradient(...)
//     + animation-timing-function: steps(48, end)
//
// 三个因素叠加，每一个都会让 WebRender 走**离屏合成**路径：
//
//   1. transform 位移 —— 需要单独的合成层
//   2. mask-image     —— 需要在合成层上再套一次遮罩 pass
//   3. steps(48)      —— 48 帧离散跳变，合成器每帧都要重算 tile 边界
//
// WebRender 对「transform + mask + 离散帧」这个组合的 tile 边界选择
// **不是幂等的** —— 同样的输入，不同帧可能算出不同的 tile 划分，
// 于是遮罩区域和文字区域对不齐。表现就是「每次错位都不一样」。
// Chrome/Blink 走的是不同的合成路径，所以那边恰好正常。
//
// ## 修法：改用 background-position
//
// 关键点：**不用 transform，也不用 mask**。
//
//   · background-position 动画只改绘制参数，**不产生新的合成层**
//   · 渐变直接写进 background-image，不需要额外一层 mask
//   · 线性时间函数，没有离散跳变
//
// 视觉上仍然是「一道光扫过」，和原效果基本一致 —— 不是降级，
// 而是换了一条 WebRender 能稳定处理的实现路径。
//
// 之前的做法是把 transform 和 mask 都关掉、只留 opacity 呼吸 ——
// 那是**掩盖症状**（效果也没了）。这里换成真正等价的效果。

const shimmerFix = [
  '<style id="dsh-ios-shimmer-fix">',
  '/* Gecko(iOS): transform+mask+steps 三者叠加会让 WebRender 的 tile',
  '   边界不稳定 → 扫光层随机错位。改成 background-position 动画：',
  '   不产生合成层、不需要 mask、线性时间函数。视觉效果等价。 */',
  /* 同时覆盖两种命名：CSS Modules 的 _sweep_hash 和裸 _sweep */
  '[data-shimmer] [class*="_sweep_"],',
  '[data-shimmer] [class~="_sweep"]{',
  '  transform:none !important;',
  '  -webkit-mask-image:none !important;',
  '  mask-image:none !important;',
  /* 把原来靠 mask 实现的「只亮中间一段」改成渐变本身带透明两端 */
  '  background-image:linear-gradient(105deg,',
  '    transparent 35%, rgba(255,255,255,.85) 50%, transparent 65%) !important;',
  '  background-repeat:no-repeat !important;',
  '  background-size:60% 100% !important;',
  '  animation:dsh-ios-shimmer-sweep 1.8s linear infinite !important;',
  '  will-change:background-position;',
  '}',
  '@keyframes dsh-ios-shimmer-sweep{',
  '  0%{background-position:-60% 0}',
  '  100%{background-position:160% 0}',
  '}',
  '</style>',
].join('');

const indexForShimmer = path.join(DIST, 'index.html');
if (fs.existsSync(indexForShimmer)) {
  let html = fs.readFileSync(indexForShimmer, 'utf8');
  if (!html.includes('dsh-ios-shimmer-fix')) {
    html = html.replace('</head>', '    ' + shimmerFix + '\n  </head>');
    fs.writeFileSync(indexForShimmer, html, 'utf8');
    console.log('[web] ✓ 已注入扫光动画修复（Gecko transform+mask 错位）');
  } else {
    console.log('[web] 已打过: 扫光动画修复');
  }
}

// ===========================================================================
// 修「卡在 Loading plugins…」
//
// 现象：界面永远停在启动遮罩「Loading plugins…」，Gecko / Renard / Safari
//       全都一样 —— 所以跟前端渲染器无关，是 dsh 前端自己的问题。
//
// 根因（看 dist/assets/index-*.js 的 HJ 函数）：
//     await e.modules.entries.start(n, r);
//     for (...) if (l.fiber === void 0) onEntryState(..., "failed");
//     await n.await();              // ← 等所有插件激活
//     await ZJ(t, e.modules);       // ← 报告「谁没激活」，永远执行不到
//
//   n.await() 会等**所有**插件进入 active。只要有一个卡在 pending
//   （在等一个永远不会出现的服务），它就永不返回；而负责报告
//   「N entries did not activate」的 ZJ 在它后面，所以诊断信息也看不到。
//
// 修法两步：
//   1) 给 n.await() 套一个超时 —— 最多等 15 秒，然后继续往下走，
//      让 ZJ 跑起来、让 UI 挂载。有插件没起来时界面仍能用（功能降级），
//      而不是整个白等。
//   2) 把 ZJ 的警告从 console 搬到屏幕上 —— 设备上没有控制台，
//      不显示出来就永远不知道是哪个插件卡了。
// ===========================================================================

function patchBootWait() {
  const oldWait = 'await n.await(),await ZJ(t,e.modules)';
  const newWait =
    'await Promise.race([n.await(),new Promise(function(r){setTimeout(r,15000)})]),' +
    'await ZJ(t,e.modules)';

  const oldWarn = 'r=i=>{console.warn(i)}';
  const newWarn =
    'r=function(i){console.warn(i);try{' +
    'var d=document.getElementById("dsh-boot-diag");' +
    'if(!d){d=document.createElement("div");d.id="dsh-boot-diag";' +
    'd.style.cssText="position:fixed;left:0;right:0;bottom:0;max-height:45%;' +
    'overflow:auto;background:#3a1212;color:#ffb4b4;' +
    'font:11px/1.45 ui-monospace,monospace;padding:8px;' +
    'z-index:2147483647;white-space:pre-wrap";' +
    'document.body.appendChild(d)}' +
    'd.textContent+=String(i)+"\\n"}catch(e){}}';

  let touched = 0;
  for (const file of jsFiles) {
    let src = fs.readFileSync(file, 'utf8');
    const before = src;
    if (src.includes(oldWait)) {
      src = src.replace(oldWait, newWait);
      console.log(`[web] ✓ ${path.basename(file)}: n.await() 加了 15 秒超时`);
      touched++;
    }
    if (src.includes(oldWarn)) {
      src = src.replace(oldWarn, newWarn);
      console.log(`[web] ✓ ${path.basename(file)}: 启动警告改为屏幕可见`);
      touched++;
    }
    if (src !== before) fs.writeFileSync(file, src, 'utf8');
  }
  if (touched === 0) {
    console.log('[web] 启动遮罩补丁：未命中（上游可能已改结构，或已打过）');
  }
  return touched;
}

patchBootWait();

// 复查：打完补丁后不能还有 class static block，
// 否则老 WebKit 依然白屏 —— 这种情况必须让构建失败，不能静默通过
let leftover = 0;
for (const file of jsFiles) {
  const src = fs.readFileSync(file, 'utf8');
  const m = src.match(/static\s*\{/g);
  if (m) {
    console.error(`[web] ✗ ${path.basename(file)} 仍有 ${m.length} 处 static block`);
    leftover += m.length;
  }
}
console.log(`[web] 汇总: 降级 ${changed} 处 static block，残留 ${leftover} 处`);
process.exit(leftover === 0 ? 0 : 1);
