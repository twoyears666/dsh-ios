/**
 * @local/dsh-sandbox-ios —— iOS 上的 bash 命令软沙箱检查器。
 *
 * ## 这个包只做一件事
 *
 * 把命令检查器注册到 `globalThis.__DSH_IOS_SANDBOX__`，供
 * `dsh-tool-bash-persistent` 的补丁在提交命令前调用。
 *
 * ## 为什么不是 sandbox 服务
 *
 * iOS 上没有内核级沙箱（seatbelt 是 macOS 的，landlock 是 Linux 的，
 * bwrap 要 Linux 用户命名空间）。dsh 自带的 `dsh-sandbox-local` 在
 * `process.platform === "ios"` 时会 fail closed，所以那个包的
 * `confine()` 被 patch-ios.js 加了一条 iOS 直通分支。
 *
 * 我最初想写一个替代的 sandbox 服务，但那有**解析风险**：
 * 替代服务靠 `cordis.patch.yml` 按包名加载，一旦模块解析出问题
 * （比如 $DSH_HOME 的解析基准和安装目录不一致），sandbox 服务就整个
 * 缺失 → bash 完全不能用。
 *
 * 现在的结构是安全的降级：
 *   · 服务来自打过补丁的 dsh-sandbox-local —— 不依赖本包
 *   · 本包只注册检查器 —— 加载失败最多损失检查，bash 仍然能用
 *
 * 补丁那边用 `globalThis.__DSH_IOS_SANDBOX__?.check?.(...)` 取值，
 * 取不到就放行。所以这个包是可选的。
 *
 * ## 两层防护的分工
 *
 * | 层 | 覆盖 | 强度 |
 * |---|---|---|
 * | `dsh-fs-sandbox`（dsh 自带） | 文件工具的写入 | 强：实时 realpath + 包含检查，防符号链接 TOCTOU |
 * | 本包 | bash 命令的写入目标 | 弱：静态解析，能绕过 |
 *
 * 弱的那层是「防手滑」而不是「防恶意」。局限写在 `lib/check.js` 顶部
 * 和 AGENTS.md 里，不要当成真沙箱。
 *
 * @module @local/dsh-sandbox-ios
 */

import { writableRoots } from '@deepseek-ai/dsh-sandbox';
import { checkCommand } from './check.js';

/** 桥接键。bash 工具的补丁按这个键取检查器。 */
const BRIDGE_KEY = '__DSH_IOS_SANDBOX__';

export const name = 'sandbox-ios';

/**
 * 只依赖策略服务：检查器要读当前模式和可写根。
 * 用 inject 而不是在 apply 里 try —— 让 cordis 负责等待依赖就绪。
 */
export const inject = ['sandboxPolicy'];

/**
 * @param {import('@deepseek-ai/cordis').Context} ctx
 */
export function apply(ctx) {
  /**
   * 检查一条命令。放行返回 null，拒绝返回面向模型的说明。
   *
   * 任何一步取不到策略都**放行** —— 检查器本身出错不应该让 agent
   * 完全瘫痪。文件工具那条路径仍由 dsh-fs-sandbox 兜着，那层是严格的。
   *
   * @param {string} command
   * @returns {string|null}
   */
  const check = (command) => {
    let policy;
    try {
      policy = ctx.sandboxPolicy.resolve();
    } catch {
      return null;
    }
    if (!policy) return null;

    try {
      return checkCommand(command, {
        mode: policy.mode,
        workspaceRoot: policy.workspaceRoot,
        writableRoots: writableRoots(policy),
      });
    } catch {
      return null;
    }
  };

  globalThis[BRIDGE_KEY] = { check };

  // 卸载时清掉，避免留下指向已销毁 ctx 的闭包。
  // 用 try 包住：ctx.effect 的签名在 cordis 版本间可能变，
  // 但「注册检查器」本身必须成功 —— 清理只是卫生问题，
  // 不该因为它失败而丢掉整个检查器。
  try {
    if (typeof ctx.effect === 'function') {
      ctx.effect(() => () => {
        if (globalThis[BRIDGE_KEY]?.check === check) {
          delete globalThis[BRIDGE_KEY];
        }
      });
    }
  } catch {
    // 清理注册失败不影响检查器工作
  }
}

export default { name, inject, apply };
