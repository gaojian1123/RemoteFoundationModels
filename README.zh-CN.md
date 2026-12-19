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
- **隐私优先的传输**：内置传输使用不持久化 Cookie 或磁盘缓存的临时会话，拒绝跨源重定向。图像编码会剥离 EXIF/GPS 元数据。Responses 和 Gemini Interactions 始终发送 `store: false`。
- **确定性的结构化输出与工具调用**：显式配置 `schemaEncoding`（`OpenAISchemaEncoding`：`.strict`、`.portable`、`.jsonObject`；`GeminiInteractionsModel.SchemaEncoding`：`.strict`、`.portable`），对结构化输出与工具调用参数均执行完整客户端 `@Guide` 校验，支持自动工具调用/结果配对与流式推理重放。
- **可复用的端点**：模型发现和推理可以共用一个 `RemoteEndpoint`，复用认证、附加请求头和传输。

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

所有适配器均遵循 `FoundationModels.LanguageModel`，可直接传入 `LanguageModelSession`。创建端点时显式指定地址和认证，再用标识符选择模型。已知模型 ID 时，无需先查询目录。

### OpenAI Responses（`OpenAIResponsesModel`）

```swift
import FoundationModels
import RemoteFoundationModels

let endpoint = RemoteEndpoint(baseURL: RemoteEndpoint.openAIBaseURL, authentication: .apiKey(apiKey))
let model = OpenAIResponsesModel(id: "gpt-5", endpoint: endpoint)

let session = LanguageModelSession(model: model, instructions: "Answer concisely.")
let response = try await session.respond(to: Prompt("Summarize the latest meeting notes."))
```

### OpenAI Chat Completions（`OpenAIChatCompletionsModel`）

```swift
import FoundationModels
import RemoteFoundationModels

let endpoint = RemoteEndpoint(baseURL: RemoteEndpoint.openAIBaseURL, authentication: .apiKey(apiKey))
let model = OpenAIChatCompletionsModel(id: "gpt-4.1", endpoint: endpoint)

let session = LanguageModelSession(model: model)
for try await snapshot in session.streamResponse(to: Prompt("Write a haiku about Swift.")) {
  print(snapshot.content)
}
```

### Google Gemini Interactions（`GeminiInteractionsModel`）

```swift
import FoundationModels
import RemoteFoundationModels

let endpoint = RemoteEndpoint(baseURL: RemoteEndpoint.geminiBaseURL, authentication: .apiKey(geminiKey))
let model = GeminiInteractionsModel(id: "gemini-2.5-flash", endpoint: endpoint)

let session = LanguageModelSession(model: model, instructions: "Answer concisely.")
let response = try await session.respond(
  to: Prompt("Explain structured concurrency in one paragraph."),
  contextOptions: ContextOptions(reasoningLevel: .moderate)
)
```

<details>
<summary>各协议线级行为与高级选项</summary>

- **OpenAI Responses（`OpenAIResponsesModel.Options`）**：
  - 默认在无状态模式下发送 `include: ["reasoning.encrypted_content"]`，以保持跨轮推理连续性。
  - 在 `@Generable` 引导式结构化生成期间自动抑制中间 `commentary` 阶段消息。
- **OpenAI Chat Completions（`OpenAIChatCompletionsModel.Options`）**：
  - 抗冲突的并行工具调用拼装，即使第三方网关复用 `index: 0` 也能准确还原。
  - 仅在缺失结构化推理字段时提取流式 `<think>...</think>` / `<thinking>...</thinking>` 标签块（`extractsTaggedReasoning`），并支持跨多方言端点重放同源推理（`reasoningDialect: OpenAIChatCompletionsModel.ReasoningDialect`，覆盖 `reasoning_content`、`reasoning`、`reasoning_details` 与 Google `thought_signature`）。
- **Google Gemini Interactions（`GeminiInteractionsModel.Options`）**：
  - 智能 URL 归一化，可识别已有 `v1` / `v1beta` / `v1alpha` / `/interactions` / `/openai` 路径后缀而不重复拼接版本段。
  - 采用原生 `steps` SSE 协议（`interaction.created`、`step.start`、`step.delta`、`step.stop`、`interaction.completed`、`requires_action`、`requires_continuation`，续传跳数受 `maxContinuations` 限制，默认 `4`）。
  - 在 `Transcript.Entry.reasoning` 中保留纯签名 `thought` 步骤（即使 `summary` 为空），并在同轮多步工具循环中原样重放当前轮的思考与签名；默认裁剪更早轮次的推理（`replaysPriorTurnReasoning = false`）。
  - 默认省略已弃用的采样参数（`temperature`、`top_p`、`top_k`），仅在为旧版 Gemini 2.5 模型显式开启 `sendsDeprecatedSamplingParameters: true` 时发送。
  - 将 Gemini 独立的思考计数映射到 Apple 包含式输出口径（`output.totalTokenCount = total_output_tokens + total_thought_tokens`，`output.reasoningTokenCount = total_thought_tokens`）；纯工具轮次（`requires_action`）将用量挂载到 `.toolCalls`（必要时回退至 `.reasoning`）。
  - 按配置的 `schemaEncoding`（`GeminiInteractionsModel.SchemaEncoding`：默认 `.strict`，可选 `.portable`）统一序列化结构化输出（`response_format: { "type": "text", "mime_type": "application/json", "schema": ... }`）与工具参数 Schema（`tools[].parameters`）。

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

通过模型选项的 `schemaEncoding` 显式配置线协议 **Schema Encoding**（`OpenAIResponsesModel.Options` / `OpenAIChatCompletionsModel.Options` 使用 `OpenAISchemaEncoding`，`GeminiInteractionsModel.Options` 使用 `GeminiInteractionsModel.SchemaEncoding`），同步作用于结构化输出和工具参数 Schema，不做运行时 HTTP 400 猜测降级：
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

在调用 `Tool.call(arguments:)` 之前，三个适配器都会等待工具轮次成功结束，确认本轮已启用该工具，并在客户端按原始 `@Guide` Schema 校验拼装后的调用参数。仅收到完整参数或 Gemini 的 `step.stop` 事件不会触发工具。工具未启用或参数违反约束时抛出 `GeneratedContent.ParsingError`，OpenAI 工具 JSON 格式损坏时抛出 `RemoteModelError.incompatibleEndpoint`。

每个结果按工具名和 ID 与之前的一次调用配对，编码前自动移除未配对的调用和结果。多轮工具循环保留当前轮推理，默认裁剪更早用户轮次的推理（`replaysPriorTurnReasoning = false`）。

### 原生图像与可选内联 PDF 附件

使用标准 `FoundationModels` 的 `Attachment(cgImage)` / `Attachment(imageURL:)` 传入图像（在 OS 27.2+ 上也支持 `DataAttachmentRepresentable` / `Transcript.DataAttachment`，且三个模型均实现了 `supportsDataAttachmentType(_:)`）：

```swift
let prompt = Prompt {
  "Extract line items from this receipt."
  Attachment(cgImage).label("Receipt photo")
}
let response = try await session.respond(to: prompt)
```

`ImageEncoding` 基于 `CoreGraphics` 和 `ImageIO` 实现（零 `UIKit` / `AppKit`），并内置感知内存压力的 LRU 缓存。它始终对图像执行归一化处理：按 `maxLongEdge` 等比缩放长边（默认 `2048`，设为 `nil` 保留原始分辨率）、按 EXIF 方向旋正、100% 剥离 EXIF/GPS/TIFF/IPTC 元数据并禁用内嵌缩略图。默认策略（`ImageEncoding.default`）将透明通道铺底为不透明 sRGB 白色并以 `quality: 0.85` 编码为 JPEG。可通过模型选项中的 `imageEncoding` 调整 JPEG 压缩质量（`ImageEncoding(format: .jpeg(quality: ...), maxLongEdge: ...)`）、切换为无损保透明 PNG（`ImageEncoding.losslessPNG` 或 `format: .png`），或关闭缩放（`maxLongEdge: nil`）。OpenAI 适配器序列化为 `data:<mimeType>;base64,...` URI；`GeminiInteractionsModel` 序列化为原生内联图像块（纯 Base64、`mime_type` 及可选 `GeminiInteractionsModel.ImageResolution`）。

#### 可选内联 PDF 附件（OS 27.2+）

在 `OpenAIResponsesModel`、`OpenAIChatCompletionsModel` 与 `GeminiInteractionsModel` 中，内联 PDF 提示附件（经由 `Transcript.DataAttachment` / `DataAttachmentRepresentable` 传入的 `UTType.pdf`）**默认禁用**（`pdfAttachments == nil`）。可在包含 `.vision` 能力的模型选项中配置 `PDFAttachmentOptions` 以显式启用：

```swift
let pdfModel = OpenAIResponsesModel(
  id: "gpt-5",
  endpoint: .init(baseURL: RemoteEndpoint.openAIBaseURL, authentication: .apiKey(apiKey)),
  options: .init(
    pdfAttachments: .default // 10 MiB 原始字节总量上限
  )
)
```

核心校验与隐私说明：
- **发送前前置校验**：仅允许出现在用户 `.prompt` 条目中（拒绝系统指令与配对 `.toolOutput` 条目中的 PDF）。每个 PDF 必须非空且以 5 字节 `%PDF-` 文件头开头，单次请求中所有保留 PDF 的原始字节总和不得超过 `maxTotalBytes`（默认 `10 * 1024 * 1024`，在 Base64 编码前校验，允许恰好等于上限）。任意不满足条件都会在发出 HTTP 请求前抛出 `LanguageModelError.unsupportedTranscriptContent`。
- **内联 Base64 线协议编码**：直接内联编码为 `input_file`（`OpenAIResponsesModel`）、`file`（`OpenAIChatCompletionsModel`）或纯 Base64 `document`（`GeminiInteractionsModel`）——不使用 Files API 上传，也不支持远端 PDF URL。
- **隐私注意事项**：与 `ImageEncoding` 不同，原始 PDF 字节会原样发送，不会剥离 PDF 文档元数据或内嵌对象。保留在 `LanguageModelSession` 对话记录中的 PDF 会在该会话后续轮次继续内联重放并计入 `maxTotalBytes`。

### 第三方与本地 OpenAI 兼容端点

适配器严格遵循官方 OpenAI 协议规范，不做运行时自动删参或基于错误文案的能力探测。接入线协议细节略有差异的本地服务或第三方网关时，可通过静态选项显式声明差异：

```swift
// 本地无认证 Chat Completions 服务（Ollama、LM Studio、vLLM）
let localModel = OpenAIChatCompletionsModel(
  id: "qwen3:8b",
  endpoint: .init(baseURL: URL(string: "http://localhost:11434/v1")!, authentication: .none),
  options: .init(
    schemaEncoding: .portable,
    usesStrictToolSchemas: false,
    usesLegacyMaxTokens: true,
    includesStreamUsage: false
  )
)
```

#### 无状态 Responses 网关（OpenRouter、Ollama、vLLM）

`OpenAIResponsesModel` 始终发送 `store: false`，从不发送 `previous_response_id` 或 `conversation`。接入支持 Responses API 的第三方或本地网关时，按需覆盖 `includesEncryptedReasoning`、`replaysItemIDs`、`usesStrictToolSchemas` 或 `schemaEncoding` 等静态协议选项即可：

```swift
// 本地或第三方 Responses 网关（Ollama、vLLM、OpenRouter——需认证时改用 .apiKey(...)）
let gatewayResponses = OpenAIResponsesModel(
  id: "qwen3:8b",
  endpoint: .init(baseURL: URL(string: "http://localhost:11434/v1")!, authentication: .none),
  options: .init(
    includesEncryptedReasoning: false,
    replaysItemIDs: false,
    usesStrictToolSchemas: false
  )
)
```

不同第三方与本地网关的线协议行为存在差异，离线测试并不等同于对在线网关的兼容性认证；请使用下文需显式开启的 `ResponsesGatewayLiveSmokeTests` 针对目标服务实测验证。

### 模型发现

使用与推理相同的端点查询 OpenAI 兼容目录或 Gemini 原生目录。每次查询都可以单独指定请求超时、重试策略和分页上限（默认 20 页）。

```swift
let openAI = RemoteEndpoint(baseURL: RemoteEndpoint.openAIBaseURL, authentication: .apiKey(openAIKey))
let openAIModels = try await openAI.listModels(for: .openAICompatible)

let gemini = RemoteEndpoint(baseURL: RemoteEndpoint.geminiBaseURL, authentication: .apiKey(geminiKey))
let geminiModels = try await gemini.listModels(for: .geminiNative(apiVersion: .v1beta), maxPages: 5)
```

选择模型时传入 `DiscoveredModel.id`，而不是展示名称。OpenAI 兼容目录保留 ID 中的 `models/` 前缀，仅原生 Gemini 资源名称会去掉该前缀。结果包含可选的展示名称、归属、上下文和输出上限，以及**三态 `Bool?` 能力标记**（`supportsVision`、`supportsToolCalling`、`supportsStructuredOutput`、`supportsReasoning`）。服务商未上报的字段保持为 `nil`。查询不会改写模型声明的 `capabilities`。使用自有目录的应用可以直接传入模型 ID。

## 认证、隐私与可观测性

### 认证（`RemoteAuthentication`）与无密钥配置

`RemoteEndpoint` 持有认证凭据、非敏感的 `extraHeaders` 和传输。各模型内嵌的 `Options` 只描述推理行为，不作为设置持久化格式。`Executor.Configuration` 是不透明的 `Hashable & Sendable` 纯值，**不包含认证凭据、请求头或闭包**。URL 的用户信息、查询参数和片段不参与执行器身份。直接调用执行器时，若模型端点不同源，会在解析凭据前拒绝请求。

```swift
// 静态 API Key（自动映射为 `Authorization: Bearer` 或 `x-goog-api-key`）
RemoteAuthentication.apiKey("...")

// 准备推理或查询模型目录时按需异步读取 Keychain / 密钥库
RemoteAuthentication.apiKey {
  try await secretStore.loadAPIKey()
}

// 自定义单个认证请求头（静态或异步，如 Azure OpenAI 的 `api-key`）
RemoteAuthentication.headers(["api-key": key])
RemoteAuthentication.headers { ["api-key": try await secretStore.loadAzureKey()] }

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
> 请通过 `RemoteAuthentication` 提供凭据，`extraHeaders` 只放非敏感的附加信息。自定义传输会收到**未经脱敏**的 URL、请求头、提示词和附件，请勿记录原始请求。

### Token 用量与自定义传输

通过 `tokenUsageObserver` 获取已完成请求的 Token 用量。即使输出随后未通过客户端 `@Guide` 校验，也会上报用量：

```swift
let dedicated = HTTPTransports.makeDedicated()
let endpoint = RemoteEndpoint(
  baseURL: proxyURL,
  authentication: .apiKey(token),
  extraHeaders: ["X-Tenant-ID": tenant],
  transport: dedicated.transport
)
let model = OpenAIResponsesModel(
  id: "gpt-5",
  endpoint: endpoint,
  tokenUsageObserver: { usage in
    print(
      "in=\(usage.inputTokens) out=\(usage.outputTokens)",
      "cached=\(usage.cachedInputTokens) reasoning=\(usage.reasoningTokens)"
    )
  }
)
// 使用端点后，在退出账户时关闭
dedicated.close()
```

端点默认借用 `HTTPTransports.shared`。独立传输提供单独的 `close` 闭包。关闭后，在途请求和正在读取的响应流会被取消，已排队的字节和事件不再交付。此后发送请求也会抛出 `CancellationError`，其他传输不受影响。

自定义传输只需要实现 `HTTPTransport.send(_:)`。例如，添加追踪头后可以直接转交给共享传输，不必缓存流式响应：

```swift
import Foundation
import RemoteFoundationModels

struct TracingTransport: HTTPTransport {
  func send(_ request: HTTPRequest) async throws -> HTTPResponse {
    var traced = request
    traced.headers["X-Request-ID"] = UUID().uuidString
    return try await HTTPTransports.shared.send(traced)
  }
}
```

`HTTPResponse` 提供异步字节流和取消能力。库负责收集模型目录、解析推理事件，最多读取 64 KiB 的 HTTP 错误正文。只有真实 SSE 事件才会重置等待超时（`sseIdleTimeout`，默认 60 秒），`: keep-alive` 注释不会重置计时。

### 默认隐私与安全保障

- **内置传输**：临时会话禁用缓存、Cookie 与凭据存储。同源重定向保留认证头，跨源重定向以 `RemoteModelError.redirectRefused` 拒绝。自行替换网络实现时需自行落实重定向和隐私策略。
- **无元数据图像（可选原始 PDF）**：`ImageEncoding` 上传前始终 100% 剥离 EXIF、GPS、TIFF 与 IPTC 元数据并禁用内嵌缩略图；可选内联 PDF（`PDFAttachmentOptions`）按原字节传输，不剥离原始 PDF 文档元数据。
- **无状态请求**：OpenAI Responses 与 Gemini Interactions 始终发送 `"store": false`。Gemini 隐式前缀缓存单独控制。

如需私密报告安全问题，请参阅 [SECURITY.md](SECURITY.md)。

## 错误处理与重试

推理适配器按 `FoundationModels` 语义或结构化远端诊断信息报告错误。模型发现只抛出 `RemoteModelError`、底层传输错误（如 `URLError`）或 `CancellationError`：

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
