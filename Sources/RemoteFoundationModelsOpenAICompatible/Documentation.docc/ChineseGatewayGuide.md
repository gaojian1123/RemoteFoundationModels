# OpenRouter 与第三方网关中文指南

使用 `RemoteFoundationModelsOpenAICompatible` 在非泛型 `OpenAIResponsesModel` 和 `OpenAIChatCompletionsModel` 上接入 OpenRouter、Azure OpenAI、DeepSeek、Ollama、vLLM 与自定义 OpenAI 兼容网关。

## 概述

`RemoteFoundationModelsOpenAICompatible` 会自动重新导出共享核心类型与官方 OpenAI 模型（不依赖 Gemini），所有网关预设与扩展都返回相同的具体类型 ``OpenAIResponsesModel`` 或 ``OpenAIChatCompletionsModel``。所有线缆变体均在构造时显式声明：不做主机名嗅探，不因 HTTP 400 自动降级，并始终按原始 `GenerationSchema` 在本地严格校验结构化输出与工具参数。

## OpenRouter：路由偏好、回退与元数据观察

使用 `RemoteEndpoint.openRouter(...)` 配置全局（`.global`）、欧盟（`.eu`）或美国（`.us`）区域前缀，或通过 `try RemoteEndpoint.openRouter(baseURL:...)` 指定反向代理地址，并可选附加 `HTTP-Referer` 与 `X-OpenRouter-Title` 来源标头：

```swift
import FoundationModels
import RemoteFoundationModelsOpenAICompatible

let openRouter = RemoteEndpoint.openRouter(
  region: .global,
  authentication: .apiKey(openRouterKey),
  referer: "https://myapp.example",
  title: "MyApp"
)

let routing = OpenRouterOptions(
  provider: OpenRouterProviderPreferences(
    order: ["anthropic", "amazon-bedrock"],
    dataCollection: .deny,
    zdr: true,
    quantizations: [.bf16, .fp8],
    sort: .by(.latency, partition: .model),
    preferredMinThroughput: .percentiles(p50: 40, p90: 25),
    maxPrice: OpenRouterMaxPrice(prompt: 5.0, completion: 15.0)
  ),
  fallbacks: ["openai/gpt-6.2-sol", "google/gemini-3.5-pro"]
)

let model = OpenAIResponsesModel.openRouter(
  id: OpenRouterRoutingVariant.nitro.applying(to: "anthropic/claude-sonnet-4"),
  endpoint: openRouter,
  openRouter: routing,
  responseMetadataObserver: { metadata in
    print("费用: \(metadata.billedCost ?? 0), 供应商: \(metadata.provider ?? "-"), 实际模型: \(metadata.servedModelID ?? "-")")
  }
)
```

- **模型发现**：在同一个 `openRouter` 端点上调用 `try await openRouter.listModels()` 时，请求不会附带仅限推理的路由字段。
- **路由变体与动态路由器**：``OpenRouterRoutingVariant``（`.nitro`、`.floor`、`.exacto`）、``OpenRouterRouter``（`.auto`、`.free`）和 ``OpenRouterModelID`` 可安全拼接模型标识符，不会破坏已有的 `:free` 后缀。
- **跨模型回退校验**：`models` 与 `fallbacks` 互斥；两种配置都会先将主 `id` 发送在 `model` 中，再把回退列表序列化为 OpenRouter 的 `models` 数组（`models` 不设固定条数上限，`fallbacks` 限制 1 到 ``OpenRouterOptions/maxFallbacksCount``（3）条非空模型 ID）。无效配置会在认证与网络请求前抛出 ``RemoteModelError/invalidConfiguration(message:)``。
- **单次解析元数据观察**：``OpenRouterResponseMetadataObserver`` 保存在模型实例上（不进入无密钥的 `Executor.Configuration`），在单次 SSE 或非流式解析中提取费用、实际供应商和实际服务模型；在 `OpenAIResponsesModel.openRouter(...)` 上传入观察者时会自动附带 `X-OpenRouter-Metadata: enabled`（不影响 `listModels()`，且尊重 `extraHeaders` 中的显式覆盖）。即使后续本地 Schema 校验抛出 `GeneratedContent.ParsingError`，回调仍会触发（失败或取消的尝试不触发）。
- **推理回放与实际服务模型源隔离**：``OpenRouterOptions/reasoningReplay`` 默认 `.automatic`。固定单一模型时，Chat Completions 会合并流式 `reasoning_details` 并过滤未签名的 `anthropic-claude-v1` / `google-gemini-v1` 条目后同源回放；启用 `models`/`fallbacks` 或 `openrouter/auto`、`openrouter/free` 时，推荐保持 `.automatic` 以默认关闭跨轮不透明推理签名回放（因为发包前无法预知当次请求是否发生服务端跨模型回退），同时按实际 `servedModelID` 记录规范源以阻止历史异源签名重放。

## Azure OpenAI

同时支持经典部署路由和 Azure OpenAI GA v1（`/openai/v1/...`）路由。`.apiKey(...)` 会自动使用 Azure 的 `api-key` 请求头；使用 Microsoft Entra ID 令牌时改用 `.headers(...)` 或 `.headers(provider:)`：

```swift
// 经典部署路由（Chat Completions）：/openai/deployments/<deployment>/chat/completions?api-version=2024-10-21
let azureChat = try OpenAIChatCompletionsModel.azureOpenAI(
  deployment: "gpt-4o-prod",
  baseURL: azureResourceURL,
  authentication: .apiKey(azureAPIKey)
)

// GA v1 路由（Responses）：/openai/v1/responses
let azureResponses = try OpenAIResponsesModel.azureOpenAI(
  deployment: "gpt-6.2-sol",
  baseURL: azureResourceURL,
  authentication: .apiKey(azureAPIKey)
)

// 共享 GA v1 端点（使用 Entra ID 令牌）
let azureV1 = try RemoteEndpoint.azureOpenAI(
  baseURL: azureResourceURL,
  authentication: .headers {
    ["Authorization": "Bearer \(try await entraTokenProvider.accessToken())"]
  }
)
let v1Models = try await azureV1.listModels()
```

如需经典部署模式的 Responses（`/openai/responses?api-version=...`），先用 `try RemoteEndpoint.azureOpenAI(baseURL:deployment:apiVersion:authentication:)` 构造端点，再传给 `OpenAIResponsesModel.azureOpenAI(deployment:endpoint:)`。

## DeepSeek、Ollama 与 vLLM

```swift
// DeepSeek：默认 https://api.deepseek.com，启用 max_tokens 与全轮 reasoning_content 回放
let deepSeek = OpenAIChatCompletionsModel.deepSeek(
  id: "deepseek-reasoner",
  authentication: .apiKey(deepSeekKey)
)

// 本地 Ollama（http://localhost:11434/v1）与 vLLM（http://localhost:8000/v1），默认无认证
let ollama = OpenAIChatCompletionsModel.ollama(id: "qwen3:8b")
let vllm = OpenAIChatCompletionsModel.vLLM(id: "Qwen/Qwen3-8B")
```

连接需要密钥的远端代理、Ollama Cloud 或带 `--api-key` 的 vLLM 时，传入自定义 `RemoteEndpoint.ollama(baseURL:authentication:)` / `RemoteEndpoint.vLLM(baseURL:authentication:)`。

## 自定义网关（`.compatible`）

对于其他兼容网关，可通过 ``OpenAIChatCompletionsModel/CompatibleOptions``、``OpenAIResponsesModel/CompatibleOptions`` 和 ``OpenAICompatibleSchemaOptions`` 组合所需的显式线缆变体：

```swift
let gateway = try RemoteEndpoint.openAI(baseURL: gatewayURL, authentication: .apiKey(gatewayKey))

let chat = OpenAIChatCompletionsModel.compatible(
  id: "custom-model",
  endpoint: gateway,
  compatible: .init(
    usesLegacyMaxTokens: true,
    includesStreamUsage: false,
    extractsTaggedReasoning: true,
    reasoningReplay: .replay(scope: .currentTurn, dialect: .auto),
    schema: .init(
      outputConstraintEncoding: .descriptionHints,
      toolConstraintEncoding: .keywords,
      wrapsNonObjectRoots: false
    )
  )
)

// Meta 等需要在 store: false 下显式 include 加密推理的 Responses 网关
let responses = OpenAIResponsesModel.compatible(
  id: "llama-4-maverick",
  endpoint: gateway,
  options: .init(reasoningScope: .allTurns),
  compatible: .init(requestsEncryptedReasoning: true)
)
```

可通过 `model.openRouterOptions` 与 `model.compatibleOptions` 读取已附加的扩展配置（官方实例上均为 `nil`）。
