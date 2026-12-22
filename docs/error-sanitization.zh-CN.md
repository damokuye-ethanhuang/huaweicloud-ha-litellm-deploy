> [English](error-sanitization.md) | **中文**

# 从响应中去除 LiteLLM 特征

本网关的调用方是其他团队的应用。他们会记录 `error.message`，有时还展示给自己的用户，迟早会有人问为什么一个 400 写着 `litellm.BadRequestError: OpenAIException`。本文说明泄露了什么、为什么显而易见的修法不管用、管用的两个补丁是什么，以及覆盖 Gateway API 路径的 Envoy 响应头白名单。

在 chart values 中设 `errorShield.enabled=true` 启用。默认关闭，因为它修改了固定版本镜像的内部实现，见[局限](#局限)。

## 泄露了什么（在 1.106.3 上实测）

请求：一个提示词里带 11 张图片，上游返回 OpenAI 的 400。

修改前：

```http
HTTP/1.1 400 Bad Request
x-litellm-call-id: 9f1c...
x-litellm-response-cost: 0
x-litellm-key-spend: 0.0
x-litellm-timeout: 6000.0
```

```json
{"error":{"message":"litellm.BadRequestError: OpenAIException - At most 10 image(s) may be provided in one prompt. (parameter=image)\n\nLiteLLM: model group 'gpt-4o-mini' failed with the error above. No fallback was attempted.","type":"invalid_request_error","param":"image","code":"400"}}
```

修改后：

```http
HTTP/1.1 400 Bad Request
x-request-id: 9f1c...
```

```json
{"error":{"message":"upstream_error - At most 10 image(s) may be provided in one prompt. (parameter=image)","type":"invalid_request_error","param":"image","code":"400"}}
```

一共三处独立的泄露，所以一条正则解决不了：

| 泄露内容 | 来源 |
|---|---|
| 每条消息的 `litellm.<Class>:` 前缀 | `litellm/exceptions.py`，每个异常都设置 `self.message = f"litellm.X: {message}"` |
| Provider SDK 类名（`OpenAIException`、`APIConnectionError`）和路由尾注（`LiteLLM: model group ... Retried: 2 times`） | 异常文本经路由器向外传递 |
| `x-litellm-*` 响应头，包括 `x-litellm-model-api-base`（内部上游 URL）和 `x-litellm-version` | `ProxyBaseLLMRequestProcessing.get_custom_headers` |

## 为什么 CustomLogger 失败钩子不管用

文档给出的扩展点是：

```python
class Sanitizer(CustomLogger):
    async def async_post_call_failure_hook(self, request_data, original_exception, user_api_key_dict=None, **kwargs):
        raise ProxyException(message=clean, type="invalid_request_error", param=None, code=400)
```

它会被调用，但是以*非阻塞*方式调用。在里面抛异常，代理日志会出现下面这行，而客户端仍收到原始消息：

```
[Non-Blocking] Error in async_post_call_failure_hook callback: ...
```

所以这个钩子适合做指标和告警，不适合改写响应。

## 两个补丁

`charts/litellm/files/error_shield.py`，挂载到 `/app/callbacks`，通过 `litellm_settings.callbacks: error_shield.handler` 导入（这条 callback 配置的唯一作用是让它在加载配置时、第一个请求之前就被导入）。

1. **`ProxyException.__init__`**：所有面向客户端的错误体都由 `ProxyException` 构造，清洗它的消息可以保留状态码和 OpenAI 格式的外层结构，同时去掉前缀、类名和尾注。
2. **`ProxyBaseLLMRequestProcessing.get_custom_headers`**：组装 `x-litellm-*` 头块的唯一位置。补丁只返回 `x-request-id`，携带同一个 call id，客户反馈仍能和 LTS 日志行对上。

服务端日志不受影响：完整异常在构造响应体之前已写入日志。

## 验证

`scripts/verify-error-shield.sh` 通过堡垒机访问网关，断言三件事：没有 `x-litellm-*` 响应头、没有 `litellm.` 前缀、错误消息非空。开关打开时，在 `deploy-app` 之后运行：

```bash
./scripts/deploy.sh verify          # baseline: the gateway answers
./scripts/verify-error-shield.sh    # signature: gone
```

脚本发送一个故意无效的请求和那个 11 张图片的请求，净化器缺失时会明确失败，而不是等客户发现。

在 Gateway API 路径上，改用 `scripts/verify-headers.sh` 检查响应头白名单：没有 `x-litellm-*`、没有 `llm_provider-*`、存在 `x-hwc-call-id`、保留 `Content-Type`，且 SSE 响应仍以分块数据到达。它使用同样的 `GATEWAY_URL` / `LITELLM_API_KEY` 环境变量：

```bash
GATEWAY_URL=https://<elb-private-ip> LITELLM_API_KEY=sk-... ./scripts/verify-headers.sh
```

## Envoy 层的响应头

`get_custom_headers` 补丁只处理一组指名的响应头，未来 LiteLLM 版本新增的头会一直泄露，直到有人更新补丁。Gateway API 路径正相反：Envoy 用 Lua 执行**白名单**（`charts/litellm/files/response_headers.lua`），不在名单上的一律在响应离开网关前丢弃。

| 响应头 | 处理 |
|---|---|
| `x-litellm-call-id` | 改名为 `x-hwc-call-id`；原头删除 |
| `x-litellm-model-id`、`-model-api-base`、`-version`、`-response-cost-*`、`-key-spend`、`-response-duration-ms`、`-overhead-duration-ms`、`-callback-duration-ms`、`-model-group`、`-attempted-*` | 丢弃（不在名单上） |
| `llm_provider-*`（上游透传） | 丢弃 |
| `Content-Type`、`Content-Length`、`Transfer-Encoding`、`Connection`、`Content-Encoding`、`Date`、`Cache-Control`、`ETag`、`Last-Modified`、`Vary`、`Location`、`Retry-After`、`WWW-Authenticate` | 保留（HTTP 分帧 / 重定向 / 限流语义） |
| `Access-Control-*` | 保留（浏览器客户端） |
| `x-content-type-options` | 保留 |
| `Set-Cookie`、`x-frame-options`、`content-security-policy` | 仅在 `/ui`、`/login`、`/sso` 上保留；API 路径上丢弃 |

`Content-Length`/`Transfer-Encoding` 是有意保留的：流式 chat completion 是分块传输，丢掉任一个都会截断流。同样的道理保留 `Location`（UI 重定向）和 `Content-Encoding`（gzip 响应）。

用 `gateway.enabled=true`（Gateway API 路径）加 `gateway.responseHeaderWhitelist.enabled=true`（默认值）启用。chart 渲染一个指向该 Gateway 的 `EnvoyExtensionPolicy`；CCE 的 Envoy Gateway 插件和自管理的 Envoy Gateway 都接受它。

如果同时设置了 `errorShield.enabled`，应用补丁会先把 call id 改名为 `x-request-id`；Lua 脚本把它作为回退来源读取，所以客户端看到的 `x-hwc-call-id` 仍然恰好一个。Envoy 层就位后，`get_custom_headers` 补丁就是多余的，可以关闭。

## 局限

- **版本固定。** 该模块修改了两处内部实现。每次升级 LiteLLM 后都要重新验证；补丁无法应用时，模块记录 `error_shield: patch failed; responses stay unsanitised`，网关继续服务。这个取舍（可用性优先于净化）是有意的；上面的脚本负责把它变成 CI 失败。
- **`/v1/messages`** 返回 Anthropic 格式的错误结构，不带 LiteLLM 前缀，因此两种情况下都不受影响。但请求体格式错误时它会回显原始 Python 异常文本（`string indices must be integers`），本模块不改写它。
- **流中途的失败**（SSE 响应里的错误事件）在状态行之后发出，`ProxyException` 补丁覆盖不到。
- 补丁去掉了 `x-litellm-model-api-base`，这是一个小的安全收益：该响应头暴露了内部上游端点。

## 回滚

设 `errorShield.enabled=false` 并重新部署 chart；其他什么都不变。
