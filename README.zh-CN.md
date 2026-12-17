# RemoteFoundationModels

[![CI](https://github.com/gaojian1123/RemoteFoundationModels/actions/workflows/ci.yml/badge.svg)](https://github.com/gaojian1123/RemoteFoundationModels/actions/workflows/ci.yml)
[![Swift Version Compatibility](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fgaojian1123%2FRemoteFoundationModels%2Fbadge%3Ftype%3Dswift-versions)](https://swiftpackageindex.com/gaojian1123/RemoteFoundationModels)
[![Platform Compatibility](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fgaojian1123%2FRemoteFoundationModels%2Fbadge%3Ftype%3Dplatforms)](https://swiftpackageindex.com/gaojian1123/RemoteFoundationModels)
[![DocC Documentation](https://img.shields.io/badge/DocC-Documentation-blue)](https://swiftpackageindex.com/gaojian1123/RemoteFoundationModels/documentation)
[![Latest Release](https://img.shields.io/github/v/release/gaojian1123/RemoteFoundationModels)](https://github.com/gaojian1123/RemoteFoundationModels/releases)
[![License](https://img.shields.io/github/license/gaojian1123/RemoteFoundationModels)](LICENSE)

[English](README.md) | 简体中文

面向远端 OpenAI、Google Gemini 以及 OpenAI 兼容推理服务的 Apple OS 27 `FoundationModels`（`LanguageModel` 与 `LanguageModelExecutor`）即插即用适配器。

将任意受支持的远端模型直接接入 `LanguageModelSession`，即可复用与端侧 Apple Intelligence 完全一致的 `Prompt`、`@Generable`、`Tool`、流式响应、推理过程（reasoning）及原生图像（以及 OS 27.2+ 可选内联 PDF）附件 API——零外部包依赖，零 `UIKit` / `AppKit` 导入。

## 核心特性

- **原生 `FoundationModels` 开发体验**：仅需单模块 `import RemoteFoundationModels`，即可在 Swift 6 严格并发下使用全部协议适配器、模型发现、图像编码与传输层类型。
- **跨 Apple 全平台 OS 27.0+**：基于 `CoreGraphics` 与 `ImageIO` 实现（无 `UIKit` / `AppKit`），在 iOS、macOS、visionOS 和 watchOS 上行为一致。
- **隐私优先的默认配置（按需可配）**：默认使用无持久化的临时 `URLSession` 连接池（无 Cookie 与磁盘缓存）、拒绝跨源重定向、请求观测器自动脱敏、图像编码剥离 EXIF/GPS 元数据，且默认关闭服务端会话存储。
- **确定性的结构化输出与工具调用**：显式配置 `schemaEncoding`（`OpenAISchemaEncoding`：`.strict`、`.portable`、`.jsonObject`；`GeminiSchemaEncoding`：`.strict`、`.portable`），对结构化输出与工具调用参数均执行完整客户端 `@Guide` 校验，支持自动工具调用/结果配对与流式推理重放。
- **内置模型发现**：`ModelDiscoveryClient` 原生支持 OpenAI 兼容 `/models`、Google Gemini 原生 `/{version}/models` 以及自定义发现端点。

## 协议选型

| 模型 | 端点 | 默认认证头 | 适用场景 |
| --- | --- | --- | --- |
| `OpenAIResponsesModel` | `POST .../responses` | `Authorization: Bearer` | 现代 OpenAI 模型（`gpt-5`、推理模型）及支持 Responses API 的网关 |
| `OpenAIChatCompletionsModel` | `POST .../chat/completions` | `Authorization: Bearer` | OpenAI 兼容网关与本地服务（OpenRouter、Azure、Ollama、vLLM、LM Studio） |
| `GeminiInteractionsModel` | `POST .../{version}/interactions` | `x-goog-api-key` | 通过原生 Interactions API 访问 Google Gemini 模型 |

## 环境要求

- Swift 6.4+
- Xcode 27.2+
- iOS 27.0+ · macOS 27.0+ · visionOS 27.0+ · watchOS 27.0+

## 安装

### Swift Package Manager（`Package.swift`）

将 `<latest-release>` 替换为 [Releases](https://github.com/gaojian1123/RemoteFoundationModels/releases)（或上方徽章）中的最新版本号：

```swift
dependencies: [
  .package(
    url: "https://github.com/gaojian1123/RemoteFoundationModels.git",
    .upToNextMinor(from: "<latest-release>")
  ),
],
targets: [
  .target(
    name: "MyApp",
    dependencies: [
      .product(name: "RemoteFoundationModels", package: "RemoteFoundationModels"),
    ]
  ),
]
```

> [!NOTE]
> `RemoteFoundationModels` 目前处于 `1.0` 之前（`0.x`）阶段。次版本（`0.x.0`）可能包含破坏性公开 API 变更，修订版本（`0.x.y`）保持源码兼容。使用 `.upToNextMinor(from: "<latest-release>")` 可避免意外跨次版本升级；若希望 SwiftPM 在 `0.x` 次版本间解析至 `< 1.0.0`，可使用 `from: "<latest-release>"`。

### Xcode

打开 **File → Add Package Dependencies...** 并输入：

```text
https://github.com/gaojian1123/RemoteFoundationModels.git
```

## 快速开始

所有适配器均直接遵循 `FoundationModels.LanguageModel`，可直接传入 `LanguageModelSession`。

### OpenAI Responses（`OpenAIResponsesModel`）

```swift
import FoundationModels
import RemoteFoundationModels

let model = OpenAIResponsesModel(
  baseURL: OpenAIResponsesModel.defaultBaseURL,
  modelID: "gpt-5",
  authentication: .apiKey(apiKey)
)

let session = LanguageModelSession(model: model, instructions: "Answer concisely.")
let response = try await session.respond(to: Prompt("Summarize the latest meeting notes."))
```

### OpenAI Chat Completions（`OpenAIChatCompletionsModel`）

```swift
import FoundationModels
import RemoteFoundationModels

let model = OpenAIChatCompletionsModel(
  baseURL: OpenAIChatCompletionsModel.defaultBaseURL,
  modelID: "gpt-4.1",
  authentication: .apiKey(apiKey)
)

let session = LanguageModelSession(model: model)
for try await snapshot in session.streamResponse(to: Prompt("Write a haiku about Swift.")) {
  print(snapshot.content)
}
```

### Google Gemini Interactions（`GeminiInteractionsModel`）

```swift
import FoundationModels
import RemoteFoundationModels

let model = GeminiInteractionsModel(
  baseURL: GeminiInteractionsModel.defaultBaseURL,
  modelID: "gemini-2.5-flash",
  authentication: .apiKey(geminiKey)
)

let session = LanguageModelSession(model: model, instructions: "Answer concisely.")
let response = try await session.respond(
  to: Prompt("Explain structured concurrency in one paragraph."),
  contextOptions: ContextOptions(reasoningLevel: .moderate)
)
```

<details>
<summary>各协议线级行为与高级选项</summary>

- **OpenAI Responses（`OpenAIResponsesOptions`）**：
  - 默认在无状态模式下发送 `include: ["reasoning.encrypted_content"]`，以保持跨轮推理连续性。
  - 在 `@Generable` 引导式结构化生成期间自动抑制中间 `commentary` 阶段消息。
- **OpenAI Chat Completions（`OpenAIChatCompletionsOptions`）**：
  - 抗冲突的并行工具调用拼装，即使第三方网关复用 `index: 0` 也能准确还原。
  - 仅在缺失结构化推理字段时提取流式 `<think>...</think>` / `<thinking>...</thinking>` 标签块（`extractsTaggedReasoning`），并支持跨多方言端点重放同源推理（`reasoningDialect: OpenAIChatReasoningDialect`，覆盖 `reasoning_content`、`reasoning`、`reasoning_details` 与 Google `thought_signature`）。
- **Google Gemini Interactions（`GeminiInteractionsOptions`）**：
  - 智能 URL 归一化，可识别已有 `v1` / `v1beta` / `v1alpha` / `/interactions` / `/openai` 路径后缀而不重复拼接版本段。
  - 采用原生 `steps` SSE 协议（`interaction.created`、`step.start`、`step.delta`、`step.stop`、`interaction.completed`、`requires_action`、`requires_continuation`，续传跳数受 `maxContinuations` 限制，默认 `4`）。
  - 在 `Transcript.Entry.reasoning` 中保留纯签名 `thought` 步骤（即使 `summary` 为空），并在同轮多步工具循环中原样重放当前轮的思考与签名；默认裁剪更早轮次的推理（`replaysPriorTurnReasoning = false`）。
  - 默认省略已弃用的采样参数（`temperature`、`top_p`、`top_k`），仅在为旧版 Gemini 2.5 模型显式开启 `sendsDeprecatedSamplingParameters: true` 时发送。
  - 将 Gemini 独立的思考计数映射到 Apple 包含式输出口径（`output.totalTokenCount = total_output_tokens + total_thought_tokens`，`output.reasoningTokenCount = total_thought_tokens`）；纯工具轮次（`requires_action`）将用量挂载到 `.toolCalls`（必要时回退至 `.reasoning`）。
  - 按配置的 `schemaEncoding`（`GeminiSchemaEncoding`：默认 `.strict`，可选 `.portable`）统一序列化结构化输出（`response_format: { "type": "text", "mime_type": "application/json", "schema": ... }`）与工具参数 Schema（`tools[].parameters`）。

</details>

## 使用指南

### 结构化输出（`@Generable` 与 `@Guide`）

直接使用标准 `FoundationModels` 的 `@Generable` 类型和 `@Guide` 约束，搭配 `respond(to:generating:)` 或 `streamResponse(to:generating:)`：

```swift
@Generable
struct ReceiptSummary {
  @Guide(description: "Merchant name")
  var merchant: String

  @Guide(description: "Confidence score from 1 to 10", .range(1...10))
  var confidence: Int
}

let response = try await session.respond(
  to: Prompt("Extract the merchant from: Blue Bottle Coffee, $6.50."),
  generating: ReceiptSummary.self
)
print(response.content.merchant, response.content.confidence)
```

通过模型选项的 `schemaEncoding` 显式配置线协议 **Schema Encoding**（`OpenAIResponsesOptions` / `OpenAIChatCompletionsOptions` 使用 `OpenAISchemaEncoding`，`GeminiInteractionsOptions` 使用 `GeminiSchemaEncoding`），同步作用于结构化输出和工具参数 Schema，不做运行时 HTTP 400 猜测降级：
- **`.strict`（默认）**：发送完整的归一化 JSON Schema（OpenAI 结构化输出采用带 `strict: true` 的 `json_schema`；函数工具的 `"strict"` 标记由 `usesStrictToolSchemas` 单独控制）。
- **`.portable`**：发送 13 个通用关键字的 JSON Schema 子集，将不被远端广泛支持的 `@Guide` 约束折叠为 `description` 文本提示（OpenAI 结构化输出仍以 `json_schema` + `strict: true` 发送）。
- **`.jsonObject`（仅 `OpenAISchemaEncoding`）**：结构化输出使用 `json_object` 格式配合系统提示词 Schema 说明及 Markdown 代码围栏剥离；工具参数使用 13 关键字 `.portable` Schema。

无论选择哪种 `schemaEncoding` 模式，适配器都会在客户端按原始 Schema 执行**完整 `@Guide` 校验**，约束违例或截断 JSON 均抛出 `GeneratedContent.ParsingError`。

### 工具调用（`Tool`）

将任意 `FoundationModels.Tool` 注册到 `LanguageModelSession`：

```swift
struct WeatherTool: Tool {
  let name = "get_weather"
  let description = "Return the current weather for a city."

  @Generable
  struct Arguments {
    @Guide(description: "City name")
    var city: String
  }

  func call(arguments: Arguments) async throws -> String {
    "Sunny, 22°C in \(arguments.city)"
  }
}

let session = LanguageModelSession(model: model, tools: [WeatherTool()])
let response = try await session.respond(to: "What's the weather in Tokyo?")
```

在调用 `Tool.call(arguments:)` 之前，三条协议适配器都会在客户端按工具原始 `@Guide` Schema 校验拼装后的调用参数（约束违例抛出 `GeneratedContent.ParsingError`，OpenAI 格式损坏的工具 JSON 抛出 `RemoteModelError.incompatibleEndpoint`）。编码前会自动裁剪孤立的工具调用与孤立的工具输出（Tool Pairing），并在多轮工具循环内保留当前轮推理、默认裁剪更早用户轮次的推理（`replaysPriorTurnReasoning = false`）。

### 原生图像与可选内联 PDF 附件

使用标准 `FoundationModels` 的 `Attachment(cgImage)` / `Attachment(imageURL:)` 传入图像：

```swift
let prompt = Prompt {
  "Extract line items from this receipt."
  Attachment(cgImage).label("Receipt photo")
}
let response = try await session.respond(to: prompt)
```

> [!NOTE]
> 在 iOS / macOS / visionOS / watchOS 27.2+ 上，三个模型均实现了 `supportsDataAttachmentType(_:)`，支持通过 `DataAttachmentRepresentable` / `Transcript.DataAttachment` 传入图像以及按需启用的内联 PDF。

`ImageEncoding` 基于 `CoreGraphics` 和 `ImageIO` 实现（零 `UIKit` / `AppKit`），并内置感知内存压力的 LRU 缓存。默认策略（`ImageEncoding.default`）将长边等比缩放至 `maxLongEdge: 2048`、按 EXIF 方向旋正、将透明通道铺底为不透明 sRGB 白色、100% 剥离 EXIF/GPS/TIFF 元数据，并以 `quality: 0.85` 编码为 JPEG。可通过模型选项中的 `imageEncoding` 切换为无损保透明 PNG（`ImageEncoding.losslessPNG`，或通过 `ImageEncoding.Format` 配置 `ImageEncoding(format: .png(backgroundColor: ...))`）、自定义铺底色（如 `ImageEncoding.BackgroundColor.black`）、不缩放原分辨率（`maxLongEdge: nil`）、显式元数据策略（`ImageEncoding.MetadataPolicy`：`.stripAll`、`.preserveExcludingLocation`、`.preserveAll`），或原字节直通（`ImageEncoding.passthrough(allowedFormats:fallback:)`）。OpenAI 适配器序列化为 `data:<mimeType>;base64,...` URI；`GeminiInteractionsModel` 序列化为原生内联图像块（纯 Base64、`mime_type` 及可选 `GeminiImageResolution`）。

#### 可选内联 PDF 附件（OS 27.2+）

在 `OpenAIResponsesModel`、`OpenAIChatCompletionsModel` 与 `GeminiInteractionsModel` 中，内联 PDF 提示附件（经由 `Transcript.DataAttachment` / `DataAttachmentRepresentable` 传入的 `UTType.pdf`）**默认禁用**（`pdfAttachments == nil`）。可在包含 `.vision` 能力的模型选项中配置 `PDFAttachmentOptions` 以显式启用：

```swift
let pdfModel = OpenAIResponsesModel(
  baseURL: OpenAIResponsesModel.defaultBaseURL,
  modelID: "gpt-5",
  authentication: .apiKey(apiKey),
  options: OpenAIResponsesOptions(
    pdfAttachments: .default // 10 MiB 原始字节总量上限
  )
)
```

核心校验与隐私说明：
- **发送前前置校验**：仅允许出现在用户 `.prompt` 条目中（拒绝系统指令与配对 `.toolOutput` 条目中的 PDF）。每个 PDF 必须非空且以 5 字节 `%PDF-` 文件头开头，单次请求中所有保留 PDF 的原始字节总和不得超过 `maxTotalBytes`（默认 `10 * 1024 * 1024`，在 Base64 编码前校验，允许恰好等于上限）。任意不满足条件都会在发出 HTTP 请求前抛出 `LanguageModelError.unsupportedTranscriptContent`。
- **内联 Base64 线协议编码**：直接内联编码为 `input_file`（`OpenAIResponsesModel`）、`file`（`OpenAIChatCompletionsModel`）或纯 Base64 `document`（`GeminiInteractionsModel`）——不使用 Files API 上传，也不支持远端 PDF URL。
- **隐私注意事项**：与 `ImageEncoding` 不同，原始 PDF 字节会原样发送，不会剥离 PDF 文档元数据或内嵌对象。由于适配器默认以无状态模式运行（`store: false`），保留在 `LanguageModelSession` 对话记录中的 PDF 会在该会话后续轮次继续内联重放并计入 `maxTotalBytes`。
- **可观测性**：`OutboundRequestSnapshot.hasPDFAttachments` 独立于 `hasImageAttachments` 标识请求是否包含内联 PDF。

### 第三方与本地 OpenAI 兼容端点

适配器严格遵循官方 OpenAI 协议规范，不做运行时自动删参或基于错误文案的能力探测。接入线协议细节略有差异的本地服务或第三方网关时，可通过静态选项显式声明差异：

```swift
// 本地无认证 Chat Completions 服务（Ollama、LM Studio、vLLM）
let localModel = OpenAIChatCompletionsModel(
  baseURL: URL(string: "http://localhost:11434/v1")!,
  modelID: "qwen3:8b",
  authentication: .none,
  options: OpenAIChatCompletionsOptions(
    schemaEncoding: .portable,
    usesStrictToolSchemas: false,
    usesLegacyMaxTokens: true,
    includesStreamUsage: false
  )
)
```

#### 无状态 Responses 网关（OpenRouter、Ollama、vLLM）

`OpenAIResponsesModel` 可在 `storagePolicy: .notStored`（发送 `store: false`，从不发送 `previous_response_id` 或 `conversation`）下接入支持 Responses API 的第三方与本地网关，并配合 `includesEncryptedReasoning`、`replaysItemIDs`、`usesStrictToolSchemas` 与 `schemaEncoding` 等显式静态开关：

```swift
// OpenRouter Responses 网关（需认证）
let openRouterResponses = OpenAIResponsesModel(
  baseURL: URL(string: "https://openrouter.ai/api/v1")!,
  modelID: "openai/gpt-5-mini",
  authentication: .apiKey(openRouterKey),
  options: OpenAIResponsesOptions(
    includesEncryptedReasoning: false,
    replaysItemIDs: false
  )
)

// 本地 Ollama Responses 端点（无认证）
let ollamaResponses = OpenAIResponsesModel(
  baseURL: URL(string: "http://localhost:11434/v1")!,
  modelID: "qwen3:8b",
  authentication: .none,
  options: OpenAIResponsesOptions(
    includesEncryptedReasoning: false,
    replaysItemIDs: false,
    usesStrictToolSchemas: false
  )
)

// 本地 vLLM Responses 端点（无认证）
let vllmResponses = OpenAIResponsesModel(
  baseURL: URL(string: "http://localhost:8000/v1")!,
  modelID: "Qwen/Qwen3-8B",
  authentication: .none,
  options: OpenAIResponsesOptions(
    includesEncryptedReasoning: false,
    replaysItemIDs: false
  )
)
```

> [!NOTE]
> 以上示例及离线测试覆盖了端点解析、无状态 `store: false` 载荷、显式静态选项以及工具 `call_id` 往返，但**并不等同于**对第三方在线网关或完整 Open Responses 规范的认证。请使用下文需显式开启的 `ResponsesGatewayLiveSmokeTests` 针对你的目标服务进行实测验证。

### 模型发现（`ModelDiscoveryClient`）

`ModelDiscoveryClient` 无状态且不绑定特定厂商，支持 OpenAI 兼容 `GET .../models`、Google Gemini 原生 `GET .../{version}/models?pageSize=1000` 以及自定义端点扩展（`ModelDiscoveryCustomEndpoint`）：

```swift
let client = ModelDiscoveryClient()

let openAIModels = try await client.listModels(
  baseURL: OpenAIResponsesModel.defaultBaseURL,
  protocol: .openAICompatible,
  authentication: .apiKey(openAIKey)
)

let geminiModels = try await client.listModels(
  baseURL: GeminiInteractionsModel.defaultBaseURL,
  protocol: .geminiNative(apiVersion: .v1beta),
  authentication: .apiKey(geminiKey)
)
```

每个 `DiscoveredModel` 都提供**三态 `Bool?` 能力标记**（`supportsVision`、`supportsToolCalling`、`supportsStructuredOutput`、`supportsReasoning`），服务商未上报的字段保持为 `nil` 而不猜测为 `false`，同时保留 `rawMetadata: JSONObject?` 便于下游做定制解析。

## 认证、隐私与可观测性

### 认证（`RemoteAuthentication`）与无密钥配置

所有协议的 `Executor.Configuration` 均为不透明的 `Hashable & Sendable` 纯值类型（与 Apple 内置 `SystemLanguageModel.Executor.Configuration` 保持一致），**不包含任何密钥或闭包**；请直接通过各 `Model` 构造器及其支持 `Codable` 的选项结构进行配置，凭据、传输层和观测器均挂载在 `Model` 实例上：

```swift
// 静态 API Key（自动映射为 `Authorization: Bearer` 或 `x-goog-api-key`）
RemoteAuthentication.apiKey("...")

// 每次请求按需异步读取 Keychain / 密钥库
RemoteAuthentication.apiKey {
  try await secretStore.loadAPIKey()
}

// 自定义单个认证请求头（静态或异步，如 Azure OpenAI 的 `api-key`）
RemoteAuthentication.header(name: "api-key", value: "...")
RemoteAuthentication.header(name: "api-key") {
  try await secretStore.loadAzureKey()
}

// 多请求头代理网关认证（静态或异步）
RemoteAuthentication.headers(["X-Gateway-Token": token, "X-Tenant-ID": tenant])
RemoteAuthentication.headers {
  ["X-Gateway-Token": try await secretStore.loadToken(), "X-Tenant-ID": tenant]
}

// 本地无认证服务（Ollama、vLLM、LM Studio）
RemoteAuthentication.none
```

#### 面向分发应用与移动端的短生命周期后端代理令牌

对于对外发布的 iOS、macOS、visionOS 或 watchOS 应用，请将长期有效的上游厂商 API Key 严格保留在你的后端服务中，切勿内置在客户端二进制文件里。可将 `baseURL` 指向你的后端代理，并按用户动态签发短生命周期令牌：
- 若代理接收协议标准凭据头（OpenAI 端点为 `Authorization: Bearer`，Gemini 为 `x-goog-api-key`），请使用 `.apiKey(provider:)`（`.apiKey { ... }`）。
- 若代理要求自定义请求头（例如 `X-Gateway-Token`、`X-Tenant-ID` 或附带追踪信息的自定义认证方案），请使用 `.headers(provider:)`（`.headers { ... }`）。

> [!IMPORTANT]
> `OutboundRequestObserver` 会从 `OutboundRequestSnapshot.headers` 中剥离标准敏感请求头（`Authorization`、`Proxy-Authorization`、`x-goog-api-key`、`x-api-key`、`api-key`、`x-auth-token`、`Cookie`）以及通过 `RemoteAuthentication`（如 `.header` 或 `.headers`）注入的自定义头。请务必通过 `RemoteAuthentication` 而非 `extraHeaders` 传入自定义代理凭据——`extraHeaders` 中的非标准头会对观测器保持可见，且 `snapshot.url` 与 `snapshot.bodyData` 会原样保留以供请求检查。如果你的观测器会记录日志，切勿将凭据放入 `extraHeaders`、URL 查询参数或请求体中。

### Token 用量、请求观测与自定义传输层

挂载 `tokenUsageObserver` 可追踪每次推理尝试的输入、输出、缓存命中输入及推理 Token 用量——即使输出在后续客户端 `@Guide` 校验失败也会上报；挂载 `outboundRequestObserver` 可检查已脱敏的出站请求：

```swift
let model = OpenAIResponsesModel(
  baseURL: OpenAIResponsesModel.defaultBaseURL,
  modelID: "gpt-5",
  authentication: .apiKey(apiKey),
  outboundRequestObserver: { snapshot in
    // 标准敏感头及通过 RemoteAuthentication 提供的头均已剥离（url 与 bodyData 保持原样）。
    print(
      snapshot.method,
      snapshot.url,
      "hasImages:", snapshot.hasImageAttachments,
      "hasPDFs:", snapshot.hasPDFAttachments
    )
  },
  tokenUsageObserver: { usage in
    print(
      "in=\(usage.inputTokens) out=\(usage.outputTokens)",
      "cached=\(usage.cachedInputTokens) reasoning=\(usage.reasoningTokens)"
    )
  }
)
```

所有模型与 `ModelDiscoveryClient` 均接受任意 `HTTPTransport: Sendable`（默认 `URLSessionHTTPTransport.shared`），内置传输与流式保护机制：
- **可配置的 `URLSessionHTTPTransport.Configuration`**：无需重实现 `HTTPTransport`，即可自定义 `URLSessionConfiguration`（通过 `configureSession` 配置代理、`waitsForConnectivity`、TLS 或缓存）、处理 task 级 TLS 证书锁定 / mTLS / HTTP 鉴权挑战（`authenticationChallengeHandler`），以及调整 `redirectPolicy`（`.sameOrigin`、`.followCrossOriginStrippingCredentials`、`.refuseAll`、`.custom`）、`maxRedirects` 与 `maxErrorBodyBytes`。
- **帧级 SSE 空闲看门狗**：在共享流式层中对三个推理模型及任意 `HTTPTransport` 统一生效，基于 `ContinuousClock`（通过模型选项的 `sseIdleTimeout` 配置，默认 `60s`），仅在收到真实 SSE 帧时重置（忽略 `: keep-alive` 注释行）。
- **有界错误体读取**：在普通请求与流式路径上均限制非 2xx 错误响应体读取上限（`maxErrorBodyBytes`，默认 `65_536` 字节），达到上限后立即取消底层传输。

### 默认隐私与安全保障

- **零持久化 `URLSession` 连接池**：按超时分桶复用临时配置，默认 `urlCache = nil` 且禁用 Cookie 与凭据存储（可通过 `URLSessionHTTPTransport.Configuration.configureSession` 定制）。
- **同源重定向守卫**：默认在同源 30x 重定向间保留认证头，跨源重定向直接以 `RemoteModelError.redirectRefused` 拒绝（可通过 `URLSessionHTTPTransport.RedirectPolicy` 定制）。
- **脱敏请求观测**：`OutboundRequestObserver` 在触发回调前自动剥离标准敏感头与经由 `RemoteAuthentication` 注入的自定义头（保留非标准 `extraHeaders`、`url` 与 `bodyData` 供排障检查——自定义凭据请走 `RemoteAuthentication`）。
- **默认无元数据图像（可选原始 PDF）**：`ImageEncoding` 上传前默认 100% 剥离 EXIF、GPS 与 TIFF 元数据（支持显式保留策略或原字节直通）；可选内联 PDF（`PDFAttachmentOptions`）按原字节传输，不剥离原始 PDF 文档元数据。
- **关闭服务端历史存储**：在 OpenAI Responses 与 Gemini Interactions 上默认发送 `"store": false`（`ServerStoragePolicy.notStored`）。

如需私密报告安全问题，请参阅 [SECURITY.md](SECURITY.md)。

## 错误处理与重试

推理适配器将错误划分为两层，便于调用方优先按标准 `FoundationModels` 语义处理，并在需要时查看结构化传输/厂商诊断信息（`ModelDiscoveryClient` 保持 `FoundationModels` 无关，仅抛出 `RemoteModelError`、传输层错误如 `URLError` 或 `CancellationError`）：

| 层级 | 错误类型 | 说明 |
| --- | --- | --- |
| **Apple `FoundationModels`** | `LanguageModelError.rateLimited`、`.timeout`、`.contextSizeExceeded`、`.guardrailViolation`、`.refusal`、`.unsupportedTranscriptContent`、`GeneratedContent.ParsingError`、`CancellationError` | 遵循 `Retry-After`、`retry-after-ms`、`google.rpc.RetryInfo` 与 `x-should-retry`；`CancellationError` 严格透传且永不重试。 |
| **结构化 `RemoteModelError`** | `missingCredentials`、`unauthorized`、`forbidden`、`quotaExceeded`、`incompatibleEndpoint`、`streamInterrupted`、`redirectRefused`、`authenticationChallengeCancelled`、`networkUnavailable`、`serverError`、`httpError` | 提供 `statusCode`、`providerCode`、`retryAfter`、`isRetryable` 与 `isQuotaExhausted`。 |

关键可靠性保证：
- **配额耗尽优先于限流**：`RemoteModelError.quotaExceeded`（HTTP 402、`insufficient_quota`、`RESOURCE_EXHAUSTED`、消费上限等）**始终优先于 HTTP 429 分类**，确保欠费/额度耗尽账户快速失败而不会无效重试。
- **仅在提交屏障前重试**：`RetryPolicy`（默认 `maxRetries: 2`，带指数退避、抖动与 `longestServerWait: .seconds(30)`）**仅在已提交输出屏障（committed output barrier）之前生效**——一旦向调用方产出首个可见文本、推理或工具调用事件，后续错误将立即透传而不再重试。

## 文档与参与贡献

- **API 参考文档（DocC）**：[Swift Package Index Documentation](https://swiftpackageindex.com/gaojian1123/RemoteFoundationModels/documentation)
- **架构与不变式**：[CONTRIBUTING.md](CONTRIBUTING.md) 与 [架构决策记录（ADR）](docs/adr/)
- **领域术语表**：[GLOSSARY.md](GLOSSARY.md)
- **安全政策**：[SECURITY.md](SECURITY.md)
- **行为准则**：[CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)

### 本地验证

运行离线测试套件（100% 离线，零网络请求）或完整门禁验证（静态检查、严格 `swift format`、离线单测、Release 构建及 DocC `--warnings-as-errors`）：

```bash
swift test
./scripts/check.sh
```

<details>
<summary>运行可选的实网冒烟测试（Live Smoke Tests）</summary>

`Tests/RemoteFoundationModelsTests/Live/` 下的实网测试带有 `@Tag(.liveNetwork)` 标记，默认跳过。需显式设置 `RFM_LIVE_TESTS=1` 启用：

```bash
# OpenAI Chat Completions & Responses + listModels + 图像附件
RFM_LIVE_TESTS=1 \
RFM_LIVE_OPENAI_API_KEY="sk-..." \
swift test --filter OpenAILiveSmokeTests

# Google Gemini Interactions + 原生 listModels + 图像附件
RFM_LIVE_TESTS=1 \
RFM_LIVE_GEMINI_API_KEY="AIza..." \
RFM_LIVE_GEMINI_MODEL="gemini-2.5-flash" \
swift test --filter GeminiLiveSmokeTests

# 第三方 / 本地 OpenAI Responses 网关（OpenRouter、Ollama、vLLM）
# 本地无认证服务可省略 RFM_LIVE_RESPONSES_API_KEY（自动使用 .none，绝不会回退到 RFM_LIVE_OPENAI_API_KEY）
RFM_LIVE_TESTS=1 \
RFM_LIVE_RESPONSES_BASE_URL="http://localhost:11434/v1" \
RFM_LIVE_RESPONSES_MODEL="qwen3:8b" \
swift test --filter ResponsesGatewayLiveSmokeTests
```

可选环境变量覆盖：`RFM_LIVE_OPENAI_BASE_URL`、`RFM_LIVE_OPENAI_MODEL`、`RFM_LIVE_GEMINI_BASE_URL`、`RFM_LIVE_GEMINI_MODEL`、`RFM_LIVE_RESPONSES_API_KEY`。

</details>

## 许可证

Copyright 2026 Jian Gao. 基于 [Apache License, Version 2.0](LICENSE) 开源。
