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
- **确定性的结构化输出与工具调用**：可选 `.normalized` 或 `.reduced`，OpenAI 兼容协议还支持 `.jsonObject`。客户端始终按原始 `@Guide` 约束校验结果和工具参数。
- **强类型端点**：`RemoteEndpoint<API>` 让同一协议族的模型发现和推理共用认证、请求头和传输。模型和端点类型不匹配时，编译器会直接报错。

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

所有适配器均遵循 `FoundationModels.LanguageModel`，可直接传入 `LanguageModelSession`。通过工厂方法选择协议族，再传入模型 ID，无需先查询目录。省略 `baseURL` 即使用官方端点，不需要 `try`。Swift 自动推断泛型；需要显式声明类型时，用 `OpenAIEndpoint` 或 `GeminiEndpoint`。

### OpenAI Responses（`OpenAIResponsesModel`）

```swift
import FoundationModels
import RemoteFoundationModels

let endpoint = RemoteEndpoint.openAI(authentication: .apiKey(apiKey))
let model = OpenAIResponsesModel(id: "gpt-5", endpoint: endpoint)

let session = LanguageModelSession(model: model, instructions: "Answer concisely.")
let response = try await session.respond(to: Prompt("Summarize the latest meeting notes."))
```

### OpenAI Chat Completions（`OpenAIChatCompletionsModel`）

```swift
import FoundationModels
import RemoteFoundationModels

let endpoint = RemoteEndpoint.openAI(authentication: .apiKey(apiKey))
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

let endpoint = RemoteEndpoint.gemini(authentication: .apiKey(geminiKey))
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
  - 回放同源加密推理和服务端返回的条目 ID。对于 [Meta](https://dev.meta.ai/docs/protocols/responses#reasoning-items) 等要求显式请求加密推理的服务，设置 `requestsEncryptedReasoning: true` 即可发送 `include: ["reasoning.encrypted_content"]`。三种 Schema 编码均将结构化输出合并为一份结果，回放时保留各条原始消息及其顺序。
  - 在 `@Generable` 引导式结构化生成期间自动抑制中间 `commentary` 阶段消息。
- **OpenAI Chat Completions（`OpenAIChatCompletionsModel.Options`）**：
  - 抗冲突的并行工具调用拼装，即使第三方网关复用 `index: 0` 也能准确还原。
  - 默认将 `<think>` 和 `<thinking>` 当作正文。开启 `compatibility.extractsTaggedReasoning` 后，仅在缺失结构化推理字段时拆分开头的标签块。出站的 `reasoning_content`、`reasoning`、`reasoning_details` 和 Google 思考签名由 `reasoningReplay` 单独控制。
- **Google Gemini Interactions（`GeminiInteractionsModel.Options`）**：
  - 模型发现和推理共享端点指定的版本，默认 `.v1beta`，也可选 `.v1`。
  - 采用原生 `steps` SSE 协议（`interaction.created`、`step.start`、`step.delta`、`step.stop`、`interaction.completed`、`requires_action`、`requires_continuation`，续传跳数受 `maxContinuations` 限制，默认 `4`）。
  - 回放所有同源 `thought` 步骤，包括前几轮的记录、独立的文本与图片摘要块，以及没有摘要的签名。`thinkingSummaries` 控制摘要，`ContextOptions.reasoningLevel` 控制推理强度。
  - 显式传入 `temperature` 或 `samplingMode` 会在读取凭据前抛错。仍可设置 token 上限、工具调用模式和推理强度。
  - `functionCallArguments: .streamingPreview` 仅适用于 `.v1beta` 和支持该预览功能的模型。只有本轮启用函数才请求参数分片；仍需参数通过校验且本轮成功才交付工具。
  - 将 Gemini 独立的思考计数映射到 Apple 包含式输出口径（`output.totalTokenCount = total_output_tokens + total_thought_tokens`，`output.reasoningTokenCount = total_thought_tokens`）；纯工具轮次（`requires_action`）将用量挂载到 `.toolCalls`（必要时回退至 `.reasoning`）。
  - `cacheWrites: .off` 请求本轮不新增隐式前缀缓存，不阻止读取已有缓存。

</details>

## 端点与选项迁移

这是一次不保留兼容层的破坏性变更。把 `RemoteEndpoint(...)` 替换为 `RemoteEndpoint.openAI(...)` 或 `RemoteEndpoint.gemini(...)`，仅在显式传入 `baseURL` 时使用 `try`。按**协议族**而非服务商选择工厂：即使由 Google 托管，OpenAI 兼容路径也应选 `.openAI(...)`。把 `listModels(for: ...)` 改为 `listModels()`。

**迁移时请核对模型的 `endpointURL`。** 两种工厂在创建时校验传入的 HTTP(S) 地址，但都不解释、拒绝或去重路径后缀。代理前缀和路由查询参数会保留，应用需自行迁移旧地址：

| 目标请求 | `baseURL` | 工厂 |
| --- | --- | --- |
| `https://api.openai.com/v1/responses` | 省略，默认已含 `/v1` | `.openAI` |
| `https://proxy.example/team/v1/chat/completions` | `https://proxy.example/team/v1` | `.openAI` |
| `https://proxy.example/team/v1/interactions` | `https://proxy.example/team` | `.gemini(apiVersion: .v1, …)` |

OpenAI 自定义地址**不会自动补 `/v1`**，只追加操作路径。若前缀已含 `/v1/responses`，实际路径会是 `/v1/responses/responses`。Gemini 始终追加所选版本，前缀末尾的 `/v1` 加 `.v1beta` 会得到 `/v1/v1beta/interactions`，不会触发版本冲突错误。

把 `requestTimeout`、`sseIdleTimeout`、`retryPolicy` 移入 `execution`，把 `imageEncoding`、`pdfAttachments` 移入 `attachments`，把 OpenAI 工具配置移入 `tools`。原 `.strict` 和 `.portable` 分别改为 `.normalized` 和 `.reduced`：

```swift
let execution = ExecutionPolicy(requestTimeout: .seconds(90), retryPolicy: .disabled)
let attachments = AttachmentPolicy(pdfAttachments: .default)
let options = OpenAIResponsesModel.Options(
  execution: execution, attachments: attachments, schemaEncoding: .reduced
)
```

Responses 的 `includesEncryptedReasoning` 改为 `requestsEncryptedReasoning`，默认值从 `true` 改为 `false`。如需继续发送 `include`，请显式设为 `true`。此选项不改变 `reasoningScope` 或 `store: false`。

移除 Responses 的 `replaysItemIDs` 和 Gemini 的 `sendsDeprecatedSamplingParameters`。原生 Gemini 仅支持 `.v1` 和 `.v1beta`，不再接受 `.v1alpha` 或 `.custom`。应用保存的旧配置需要自行转换，见[完整迁移对照表](Sources/RemoteFoundationModels/Documentation.docc/ChoosingAProtocol.md#migrating-existing-configurations)。

两个 OpenAI 模型都不支持 Top-K 采样（`.random(top:seed:)`），均支持 Top-P。只有 Chat 接受种子，且数值不能超过 `Int64.max`。不支持的组合会在读取凭据前抛出 `RemoteModelError.incompatibleEndpoint`，不会忽略 K、改用 Top-P 或擅自修改种子。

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
- **`.normalized`（默认）**：发送归一化 JSON Schema。OpenAI 结构化输出采用带 `strict: true` 的 `json_schema`，函数参数严格模式由 `tools.usesStrictToolSchemas` 单独控制。
- **`.reduced`**：保留 13 个结构关键字，将部分约束折叠为 `description` 文本提示。各服务器支持的关键字可能不同；OpenAI 结构化输出仍使用 `json_schema` 和 `strict: true`。
- **`.jsonObject`（仅 `OpenAISchemaEncoding`）**：结构化输出使用 `json_object`，配合提示词中的 Schema 说明并剥离外层 Markdown 代码围栏；工具参数使用精简版 Schema。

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

每个结果按工具名和 ID 与之前的一次调用配对，编码前自动移除未配对的调用和结果。两个 OpenAI 模型默认保留当前轮推理，包括本轮的多次工具调用。Chat 的回放范围也适用于工具签名，不会因此删除此前的工具调用或结果。要回放之前的用户轮次，Chat 设置 `reasoningReplay: .replay(scope: .allTurns)`，Responses 设置 `reasoningScope: .allTurns`。原生 Gemini 始终回放所有同源思考步骤。

请为不同账号和租户分别保存对话记录。回放身份不包含凭据、请求头或 URL 查询参数，并将 `/a` 与 `/%61` 这样的等价路径视为同一路由。

### 原生图像与可选内联 PDF 附件

使用标准 `FoundationModels` 的 `Attachment(cgImage)` / `Attachment(imageURL:)` 传入图像（在 OS 27.2+ 上也支持 `DataAttachmentRepresentable` / `Transcript.DataAttachment`，且三个模型均实现了 `supportsDataAttachmentType(_:)`）：

```swift
let prompt = Prompt {
  "Extract line items from this receipt."
  Attachment(cgImage).label("Receipt photo")
}
let response = try await session.respond(to: prompt)
```

`ImageEncoding` 基于 `CoreGraphics` 和 `ImageIO`，内置感知内存压力的 LRU 缓存。它按 EXIF 方向旋正图像，剥离 EXIF/GPS/TIFF/IPTC 元数据并禁用内嵌缩略图。默认长边上限为 2048 像素，透明区域铺白，并以质量 0.85 编码为 sRGB JPEG。将 `attachments.imageEncoding` 设为 `.losslessPNG` 可保留透明度；用 `ImageEncoding(format: .png, maxLongEdge: nil)` 可同时禁用缩放。Gemini 的 `imageResolution` 控制服务端的图像处理精度，不控制本地编码。

#### 可选内联 PDF 附件（OS 27.2+）

三种模型均**默认禁用**内联 PDF 提示附件（`attachments.pdfAttachments == nil`）。可在包含 `.vision` 能力的模型上显式启用，使用 `Transcript.DataAttachment` 或 `DataAttachmentRepresentable` 传入 `UTType.pdf`：

```swift
let pdfModel = OpenAIResponsesModel(
  id: "gpt-5",
  endpoint: .openAI(authentication: .apiKey(apiKey)),
  options: .init(attachments: .init(pdfAttachments: .default)) // 10 MiB 原始字节总量上限
)
```

核心校验与隐私说明：
- **发送前前置校验**：仅允许出现在用户 `.prompt` 条目中（拒绝系统指令与配对 `.toolOutput` 条目中的 PDF）。每个 PDF 必须非空且以 5 字节 `%PDF-` 文件头开头，单次请求中所有保留 PDF 的原始字节总和不得超过 `maxTotalBytes`（默认 `10 * 1024 * 1024`，在 Base64 编码前校验，允许恰好等于上限）。任意不满足条件都会在发出 HTTP 请求前抛出 `LanguageModelError.unsupportedTranscriptContent`。
- **内联 Base64 线协议编码**：直接内联编码为 `input_file`（`OpenAIResponsesModel`）、`file`（`OpenAIChatCompletionsModel`）或纯 Base64 `document`（`GeminiInteractionsModel`）——不使用 Files API 上传，也不支持远端 PDF URL。
- **隐私注意事项**：与 `ImageEncoding` 不同，原始 PDF 字节会原样发送，不会剥离 PDF 文档元数据或内嵌对象。保留在 `LanguageModelSession` 对话记录中的 PDF 会在该会话后续轮次继续内联重放并计入 `maxTotalBytes`。

### 第三方与本地 OpenAI 兼容端点

只配置目标服务实际需要的差异。例如，服务器在正文中输出思考标签，且不强制执行工具参数 Schema：

```swift
let local = try RemoteEndpoint.openAI(baseURL: URL(string: "http://localhost:11434/v1")!, authentication: .none)
let localModel = OpenAIChatCompletionsModel(
  id: "qwen3:8b",
  endpoint: local,
  options: .init(
    schemaEncoding: .reduced,
    tools: .init(usesStrictToolSchemas: false),
    compatibility: .init(extractsTaggedReasoning: true)
  )
)
```

#### 无状态 Responses 网关（OpenRouter、Ollama、vLLM）

`OpenAIResponsesModel` 始终发送 `store: false`，从不发送 `previous_response_id` 或 `conversation`，分别保留条目 ID 和工具配对的 `call_id`。若同一台本地服务器也支持 Responses，可以复用端点：

```swift
let gatewayResponses = OpenAIResponsesModel(
  id: "qwen3:8b", endpoint: local, options: .init(tools: .init(usesStrictToolSchemas: false))
)
```

下文的 `ResponsesGatewayLiveSmokeTests` 只覆盖单次文本请求。请在目标网关上单独确认多轮推理和工具回放行为。

### 模型发现

使用与推理相同的端点查询 OpenAI 兼容目录或 Gemini 原生目录。每次查询都可以单独指定请求超时、重试策略和分页上限（默认 20 页）。

```swift
let openAI = RemoteEndpoint.openAI(authentication: .apiKey(openAIKey))
let openAIModels = try await openAI.listModels()

let gemini = RemoteEndpoint.gemini(apiVersion: .v1beta, authentication: .apiKey(geminiKey))
let geminiModels = try await gemini.listModels(maxPages: 5)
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
let endpoint = try RemoteEndpoint.openAI(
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

`HTTPResponse` 提供异步字节流和取消能力。库负责收集模型目录、解析推理事件，最多读取 64 KiB 的 HTTP 错误正文。只有真实 SSE 事件才会重置等待超时（`execution.sseIdleTimeout`，默认 60 秒），`: keep-alive` 注释不会重置计时。

### 默认隐私与安全保障

- **内置传输**：临时会话禁用缓存、Cookie 与凭据存储。同源重定向保留认证头，跨源重定向以 `RemoteModelError.redirectRefused` 拒绝。自行替换网络实现时需自行落实重定向和隐私策略。
- **回放元数据**：Responses 引用和 Gemini 摘要中的链接会移除 URL 用户信息、查询参数和片段。如果脱敏会改动已签名的 Gemini 思考步骤，适配器会拒绝该响应，既不保存敏感链接，也不篡改签名内容。这项处理不适用于生成的正文。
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

OpenAI 和 Responses 的自定义地址需包含完整 API 前缀（包括所需的 `/v1`）。Gemini 请传入不带 API 版本的服务根地址或代理前缀。

</details>

## 许可证

Copyright 2026 Jian Gao. 基于 [Apache License, Version 2.0](LICENSE) 开源。
