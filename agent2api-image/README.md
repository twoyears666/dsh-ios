# Agent2Api 生图

通过本机的 Agent2Api 网关生成图片，或用参考图做编辑。接口与参数依据 Agent2Api 的「图片生成与共用参数」「参考图编辑」「图片响应与下载」章节。

## 配置

**通常不需要配置。** 插件默认直接复用 DSH 当前 provider 的 Key（`WORKBUDDY_API_KEY`，存于 DSH 凭据库，就是 Agent2Api 的 `sk-a2a-*` 网关 Key）。该 Key 每轮请求都会重新解析，换 Key 无需重启插件。

只有当你想用另一把 Key 或另一个网关时才需要覆盖，任选其一：

1. 环境变量 `AGENT2API_KEY`（也可写 `AGENT2API_GATEWAY_KEY` 或 `GATEWAY_KEY`）；
2. 设置文件 `~/.config/agent2api-image.json`，内容如 `{"apiKey": "你的网关Key"}`。若设置了 `XDG_CONFIG_HOME`，则路径为 `$XDG_CONFIG_HOME/agent2api-image.json`。

设置文件还可覆盖 `baseUrl`（默认 `http://127.0.0.1:3065`）、`timeoutMs`（默认 300000）和 `model`（默认由网关选择）。每次调用都会重新读取设置文件，改完无需重启。

没有 Key 时工具仍然可见，但调用会直接报错并说明如何配置——不会静默失败。

## 两个工具

**`image_models`** 列出当前 Key 可用的图片模型，以及每个模型是否支持生成（`supportsGeneration`）和参考图编辑（`supportsEditing`）。不确定用哪个模型时先调它：文档明确要求以网关的 `/v1/models` 为准，不要照抄上游官方默认模型名。

**`image_generate`** 用提示词生成图片；传了 `images` 就变成参考图编辑。结果会写入会话目录并直接显示。

主要参数：`prompt`（必填，最多 32000 字符）、`images`（1–16 张参考图）、`model`、`n`（1–4）、`size`（`auto` 或 `WIDTHxHEIGHT`）、`quality`、`background`、`output_format`（`png` / `jpeg` / `webp`）、`output_dir`。

## 限制与注意事项

- **关于“当前模型”。** DSH 当前对话模型（如 `deepseek-v4.1-flash-sg`）是 chat 模型，`supports_image_generation=false`，本身不能生图。同一把 Key 下支持生图的是 `hy-image-3.5`（`kind=image`，生成与编辑均可）。省略 `model` 时网关会从当前 Key 可用的目录中自动选图片模型，所以通常不用手填。
- **没有遮罩。** 参考图编辑是重绘与合成，不是精确修补；要保留的主体、文字和布局都得写进提示词。多图有顺序意义，请说明“第 1 张是主体，第 2 张是风格”。
- **参考图格式。** 只接受 PNG/JPEG/WebP，单张最多 10 MiB。本地文件会转成 data URL 内联发送，所以整个请求还受 14 MiB 上限约束；多张各小于 10 MiB 也可能超限。
- **不自动重试。** 文档明确提醒：超时或结果不确定时不要重复提交，因为可能已经消耗额度。本插件同样从不重试，遇到超时会提示你先看请求日志。
- **临时链接会过期。** 网关的 `/v1/images/files/{id}` 链接只保存在内存里，生成后 1 小时失效，网关重启立即失效；拿到链接的人都能下载。本插件始终向网关请求 `b64_json` 并直接落盘，不依赖临时链接。如果上游仍返回链接，下载失败时会提示先看请求日志，而不是盲目重新生成。
- **能力因提供商而异。** `quality`、`background`、`size` 的可用取值取决于具体模型；例如有的提供商只接受 `auto`/`standard`，有的只支持 `n=1`。被上游拒绝时错误信息会带上网关返回的原因。
- **图片过大时的降级。** 如果生成的图超出本部署的内嵌显示上限，文件仍会保存到磁盘，结果里会说明原因和尺寸上限。

## 关闭插件

停用后两个工具立即消失，不修改任何其他设置，也不影响已有的图片文件。

---

## English summary

Generates images and edits reference images through a local Agent2Api gateway. This plugin follows the Agent2Api docs for images generations, edits, and responses.

**Setup.** Create or enable a gateway key on the Agent2Api "Gateway key" page, then either export `AGENT2API_KEY` (aliases: `AGENT2API_GATEWAY_KEY`, `GATEWAY_KEY`) or write `{"apiKey": "..."}` to `~/.config/agent2api-image.json` (`$XDG_CONFIG_HOME/agent2api-image.json` when set). The optional `baseUrl` (default `http://127.0.0.1:3065`), `timeoutMs` (default 300000), and `model` keys are read on every call, so edits need no restart. Without a key, the tools stay visible and fail with an actionable message.

**Tools.** `image_models` lists image models available to the current key and flags generation/edit support. `image_generate` draws from a prompt, or edits when `images` is supplied; results are saved into the session directory and returned for viewing when the deployment permits images. Key parameters: `prompt` (required, up to 32000 chars), `images` (1–16 references), `model`, `n` (1–4), `size`, `quality`, `background`, `output_format`, `output_dir`.

**Limits.** There is no mask: describe what to keep and what to change in the prompt. Reference images must be PNG/JPEG/WebP, at most 10 MiB each; inline JSON has a 14 MiB ceiling. Requests are never retried because a timeout or uncertain result may already have consumed quota. The tool always requests `b64_json` and saves bytes directly, avoiding gateway temporary links that expire one hour after generation. Capability values vary by provider; upstream rejections include the gateway's reason. If an image exceeds this deployment's inline display limits, the file is still saved and the result explains why. Disabling the plugin removes both tools and changes nothing else.
