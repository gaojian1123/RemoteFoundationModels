# OpenRouter 与第三方网关中文指南

使用 `RemoteFoundationModels` 在 `OpenAIResponsesModel` 和 `OpenAIChatCompletionsModel` 上接入 OpenRouter、DeepSeek、Ollama、vLLM 与自定义 OpenAI 兼容网关。

## 概述

`RemoteFoundationModels` 为 OpenRouter、DeepSeek、Ollama、vLLM 提供独立的类型化端点（``OpenRouterEndpoint``、``DeepSeekEndpoint``、``OllamaEndpoint``、``VLLMEndpoint``），并将 OpenRouter 专有配置、路由与元数据类统一收口在 ``OpenRouter`` 命名空间下。所有端点工厂均使用统一的保留预设 `configure` 尾随 `inout` 闭包（``RemoteModelConfiguration``、``CompatibleModelConfiguration`` 和 ``OpenRouter/ModelConfiguration`` 均遵循 ``RemoteModelConfigurable``：协议 `options` 的可变属性通过 `@dynamicMemberLookup` 直接转发到 `$0`，可在多厂商间复用泛型配置辅助函数；网关线缆变体与路由偏好则保持在显式的 `$0.compatible` / `$0.openRouter` 命名空间下，观测回调也在同一闭包内设置），并返回相同的具体类型 ``OpenAIResponsesModel`` 或 ``OpenAIChatCompletionsModel``。所有线缆变体均在构造时显式声明：不做主机名嗅探，不因 HTTP 400 自动降级，并始终按原始 `GenerationSchema` 在本地严格校验结构化输出与工具参数。

> Note: Azure OpenAI v1（`https://<resource>.openai.azure.com/openai/v1`）等已遵循官方 OpenAI v1 协议的服务，可直接通过 ``RemoteEndpoint/openAI(baseURL:authentication:extraHeaders:transport:)`` 及其 `chatModel` / `responsesModel` 工厂接入（支持 `.apiKey(...)` 或 `.headers(...)` 传入 `api-key` / Entra ID 令牌），无需专用网关预设。

## OpenRouter：路由偏好、回退与元数据观察

使用 `RemoteEndpoint.openRouter(...)` 构造 ``OpenRouterEndpoint``，配置全局（`.global`）、欧盟（`.eu`）或美国（`.us`）区域前缀，或通过 `try RemoteEndpoint.openRouter(baseURL:...)` 指定反向代理地址，并可选附加 `HTTP-Referer` 与 `X-OpenRouter-Title` 来源标头：

```swift
import FoundationModels
import RemoteFoundationModels

let openRouter = RemoteEndpoint.openRouter(
  region: .global,
  authentication: .apiKey(openRouterKey),
  referer: "https://myapp.example",
  title: "MyApp"
)

let model = openRouter.responsesModel(
  id: OpenRouter.RoutingVariant.nitro.applying(to: "anthropic/claude-sonnet-4")
) {
  $0.openRouter.provider = OpenRouter.ProviderPreferences(
    order: ["anthropic", "amazon-bedrock"],
    dataCollection: .deny,
    zdr: true,
    quantizations: [.bf16, .fp8],
    sort: .by(.latency, partition: .model),
    preferredMinThroughput: .percentiles(p50: 40, p90: 25),
    maxPrice: OpenRouter.MaxPrice(prompt: 5.0, completion: 15.0)
  )
  $0.openRouter.fallbackModels = ["openai/gpt-6.2-sol", "google/gemini-3.5-pro"]
  $0.responseMetadataObserver = { metadata in
    print("费用: \(metadata.billedCost ?? 0), 供应商: \(metadata.provider ?? "-"), 实际模型: \(metadata.servedModelID ?? "-")")
  }
}
```

- **模型发现**：在同一个 `openRouter` 端点上可调用 `try await openRouter.listModels()`（`GET .../models`）或 `try await openRouter.listUserModels()`（按当前账号供应商偏好过滤的 `GET .../models/user`），均不会附带仅限推理的路由字段。
- **路由变体与动态路由器**：``OpenRouter/RoutingVariant``（`.nitro`、`.floor`、`.exacto` 及 `RoutingVariant.applying(_:to:)`）与 ``OpenRouter/Router``（`.auto`、`.free` 及 `.with(_:)`）可安全拼接模型标识符，不会破坏已有的 `:free` 后缀。
- **路由和回退参数**：主模型 `id` 放在 `model` 中。``OpenRouter/Options/fallbackModels`` 为 `nil` 时省略 `models`，传入 `[]` 时发送 `"models": []`。只有非空的备用列表才会触发跨模型回退的回放限制。`provider` 同样区分 `nil` 与 `.init()`，后者发送 `{}`。显式设置的空列表、空价格或百分位对象会原样发送。模型和供应商标识符不会自动去除首尾空白；空白标识符会在认证前抛出 ``RemoteModelError/invalidConfiguration(message:)``。
- **单次解析元数据观察**：``OpenRouter/ResponseMetadataObserver`` 保存在模型实例上（不进入无密钥的 `Executor.Configuration`），在单次 SSE 或非流式解析中提取费用、实际供应商和实际服务模型；在 `OpenRouterEndpoint.responsesModel(...)` 的 `configure` 闭包中设置 `responseMetadataObserver` 时会自动附带 `X-OpenRouter-Metadata: enabled`（不影响 `listModels()`，且尊重 `extraHeaders` 中的显式覆盖）。即使后续本地 Schema 校验抛出 `GeneratedContent.ParsingError`，回调仍会触发（失败或取消的尝试不触发）。
- **推理回放与实际服务模型源隔离**：``OpenRouter/Options/reasoningReplay`` 默认 `.automatic`。固定单一模型时，Chat Completions 会合并流式 `reasoning_details` 并过滤未签名的 `anthropic-claude-v1` / `google-gemini-v1` 条目后同源回放；启用 `fallbackModels` 或 `openrouter/auto`、`openrouter/free` 时，推荐保持 `.automatic` 以默认关闭跨轮不透明推理签名回放（因为发包前无法预知当次请求是否发生服务端跨模型回退），同时按实际 `servedModelID` 记录规范源以阻止历史异源签名重放。

## DeepSeek、Ollama 与 vLLM

```swift
// DeepSeek：默认 https://api.deepseek.com，Chat 默认使用 json_object、非 strict 工具、max_tokens 与全轮 reasoning_content 回放
let deepSeekEndpoint = RemoteEndpoint.deepSeek(authentication: .apiKey(deepSeekKey))
let deepSeek = deepSeekEndpoint.chatModel(id: "deepseek-flash")

// 单字段修改会保留 DeepSeek 预设的其余默认值（协议 options 属性经 @dynamicMemberLookup 转发到 $0）
let deepSeekNoRetry = deepSeekEndpoint.chatModel(id: "deepseek-flash") {
  $0.execution.retryPolicy = .disabled
}

// 本地 Ollama（http://localhost:11434/v1）与 vLLM（http://localhost:8000/v1），默认无认证
let ollama = RemoteEndpoint.ollama().chatModel(id: "qwen3:8b")
let vllm = RemoteEndpoint.vLLM().chatModel(id: "Qwen/Qwen3-8B")
```

连接需要密钥的远端代理、Ollama Cloud 或带 `--api-key` 的 vLLM 时，传入自定义 `RemoteEndpoint.ollama(baseURL:authentication:)` / `RemoteEndpoint.vLLM(baseURL:authentication:)`。

## 自定义网关（`compatibleChatModel` / `compatibleResponsesModel`）

对于其他兼容网关，可在通用 ``OpenAIEndpoint`` 上通过 ``OpenAIChatCompletionsModel/CompatibleOptions``、``OpenAIResponsesModel/CompatibleOptions`` 和 ``OpenAICompatibleSchemaOptions`` 组合所需的显式线缆变体：

```swift
let gateway = try RemoteEndpoint.openAI(baseURL: gatewayURL, authentication: .apiKey(gatewayKey))

let chat = gateway.compatibleChatModel(id: "custom-model") {
  $0.compatible.usesLegacyMaxTokens = true
  $0.compatible.includesStreamUsage = false
  $0.compatible.extractsTaggedReasoning = true
  $0.compatible.reasoningReplay = .replay(scope: .currentTurn, dialect: .auto)
  $0.compatible.schema = .init(
    outputConstraintEncoding: .descriptionHints,
    toolConstraintEncoding: .keywords,
    wrapsNonObjectRoots: false
  )
}

// Meta 等需要在 store: false 下显式 include 加密推理的 Responses 网关
let responses = gateway.compatibleResponsesModel(id: "llama-4-maverick") {
  $0.reasoningScope = .allTurns
  $0.compatible.requestsEncryptedReasoning = true
}
```

可通过 `model.openRouterOptions` 与 `model.compatibleOptions` 读取已附加的扩展配置（官方实例上均为 `nil`）。
