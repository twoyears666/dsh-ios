# 看图与工具调用

图片输入是理解图片，工具调用是由客户端执行动作；二者都需要模型能力支持。

## 看图

看图请求使用对话模型，并确认 `supports_images=true`。Chat 使用 `text` 与 `image_url` 内容块，图片值可为上游支持的 HTTP(S) URL 或 data URL；可用格式与大小取决于目标模型。「参考图编辑」章节的上传限制不应直接套用到所有对话模型。

## 工具调用

自定义函数工具通过 `tools` 声明。模型返回 `tool_calls` 后，客户端校验参数、执行函数，再把 assistant 工具调用和 `role=tool` 结果一起放入下一次 `messages`；`tool_call_id` 必须对应，不能遗漏并行调用的结果。

Responses 使用 `function_call` / `function_call_output` 配对，Anthropic 使用 `tool_use` / `tool_result` 配对。协议转换会处理这些格式，但不会替客户端执行自定义函数。上游原生搜索等服务端工具是否可用取决于提供商，不能当成网关统一能力。

内置 AI 助手已有 `generate_images` 与 `edit_images` 工具，可在助手设置中启用并按确认模式执行。外部 API 客户端不会自动获得这些工具；需要由客户端声明并实际调用图片接口。

## 请求与响应示例

示例仅供复制，不会在本页发起请求或消耗额度。

### 对话模型看图请求

```bash
curl -X POST "http://127.0.0.1:3065/v1/chat/completions" \
  -H "Authorization: Bearer YOUR_GATEWAY_KEY" \
  -H "Content-Type: application/json" \
  -d '{
  "model": "CHAT_MODEL_ID",
  "messages": [
    {
      "role": "user",
      "content": [
        {
          "type": "text",
          "text": "Describe this image."
        },
        {
          "type": "image_url",
          "image_url": {
            "url": "https://YOUR_IMAGE_HOST/reference.png"
          }
        }
      ]
    }
  ],
  "stream": false
}'
```

### 声明函数工具的请求体

```json
{
  "model": "CHAT_MODEL_ID",
  "messages": [
    {
      "role": "user",
      "content": "What is the weather in Beijing?"
    }
  ],
  "tools": [
    {
      "type": "function",
      "function": {
        "name": "get_weather",
        "description": "Get the weather for a city.",
        "parameters": {
          "type": "object",
          "properties": {
            "city": {
              "type": "string"
            }
          },
          "required": [
            "city"
          ],
          "additionalProperties": false
        }
      }
    }
  ],
  "tool_choice": "auto",
  "stream": false
}
```

### 执行工具后回传结果的请求体

```json
{
  "model": "CHAT_MODEL_ID",
  "messages": [
    {
      "role": "user",
      "content": "What is the weather in Beijing?"
    },
    {
      "role": "assistant",
      "content": null,
      "tool_calls": [
        {
          "id": "call_EXAMPLE",
          "type": "function",
          "function": {
            "name": "get_weather",
            "arguments": "{\"city\":\"Beijing\"}"
          }
        }
      ]
    },
    {
      "role": "tool",
      "tool_call_id": "call_EXAMPLE",
      "content": "{\"temperature_c\":22}"
    }
  ],
  "stream": false
}
```
