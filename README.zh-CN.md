# RemoteFoundationModels

[![CI](https://github.com/gaojian1123/RemoteFoundationModels/actions/workflows/ci.yml/badge.svg)](https://github.com/gaojian1123/RemoteFoundationModels/actions/workflows/ci.yml)
[![Swift Version Compatibility](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fgaojian1123%2FRemoteFoundationModels%2Fbadge%3Ftype%3Dswift-versions)](https://swiftpackageindex.com/gaojian1123/RemoteFoundationModels)
[![Platform Compatibility](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fgaojian1123%2FRemoteFoundationModels%2Fbadge%3Ftype%3Dplatforms)](https://swiftpackageindex.com/gaojian1123/RemoteFoundationModels)
[![DocC Documentation](https://img.shields.io/badge/DocC-Documentation-blue)](https://swiftpackageindex.com/gaojian1123/RemoteFoundationModels/documentation)
[![Latest Release](https://img.shields.io/github/v/release/gaojian1123/RemoteFoundationModels)](https://github.com/gaojian1123/RemoteFoundationModels/releases)
[![License](https://img.shields.io/github/license/gaojian1123/RemoteFoundationModels)](LICENSE)

[English](README.md) | 简体中文

面向远端 OpenAI、Google Gemini 以及 OpenAI 兼容推理服务的 Apple OS 27 `FoundationModels`（`LanguageModel` 与 `LanguageModelExecutor`）即插即用适配器。

将任意受支持的远端模型接入 `LanguageModelSession`，即可使用 `Prompt`、`@Generable`、`Tool`、流式响应、推理过程（reasoning）及原生图像附件，零外部包依赖，零 `UIKit` / `AppKit` 导入。OS 27.2+ 还可按需启用文本、PDF 及受支持的 Office 和 OpenDocument 文件。

## 核心特性

- **原生 `FoundationModels` 开发体验**：仅需单模块 `import RemoteFoundationModels`，即可在 Swift 6 严格并发下使用全部协议适配器、模型发现、图像编码与传输层类型。
- **跨 Apple 全平台 OS 27.0+**：基于 `CoreGraphics` 与 `ImageIO` 实现（无 `UIKit` / `AppKit`），在 iOS、macOS、visionOS 和 watchOS 上行为一致。
- **隐私优先的传输**：内置传输使用不持久化 Cookie 或磁盘缓存的临时会话，拒绝跨源重定向。图像编码会剥离 EXIF/GPS 元数据。Responses 和 Gemini Interactions 始终发送 `store: false`。
- **结构化输出与工具调用**：OpenAI 兼容协议可独立配置输出和工具参数的约束，Gemini 采用原生 Schema 规则。所有适配器都按原始 `@Guide` 在客户端校验结果和工具参数。
- **强类型端点**：`RemoteEndpoint<API>` 让同一协议族的模型发现和推理共用认证、请求头和传输。模型和端点类型不匹配时，编译器会直接报错。

## 协议选型

| 模型 | 端点 | 默认认证头 | 适用场景 |
| --- | --- | --- | --- |
| `OpenAIResponsesModel` | `POST .../responses` | `Authorization: Bearer` | OpenAI 推理模型及支持 Responses API 的网关 |
| `OpenAIChatCompletionsModel` | `POST .../chat/completions` | `Authorization: Bearer` | OpenAI 兼容网关与本地服务（OpenRouter、Azure、Ollama、vLLM、LM Studio） |
| `GeminiInteractionsModel` | `POST .../{version}/interactions` | `x-goog-api-key` | 通过原生 Interactions API 访问 Google Gemini 模型 |

## 环境要求

- Swift 6.4+
- Xcode 27.2+
- iOS 27.0+ · macOS 27.0+ · visionOS 27.0+ · watchOS 27.0+

## 安装

`main` 分支的示例可能使用尚未发布的 API。如果安装的是[正式版](https://github.com/gaojian1123/RemoteFoundationModels/releases)，请在 GitHub 上切换到对应标签，按该版本的 README 操作。

### Swift Package Manager（`Package.swift`）

要运行 `main` 分支上的示例，请使用以下配置：

```swift
dependencies: [
  .package(
    url: "https://github.com/gaojian1123/RemoteFoundationModels.git",
    branch: "main"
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
> 安装正式版时，将 `branch: "main"` 换成 `.upToNextMinor(from: "<release-tag>")`，并填入所选版本号。`1.0` 之前的次版本可能包含破坏性 API 变更，修订版本保持源码兼容。

### Xcode

打开 **File → Add Package Dependencies...** 并输入：

```text
https://github.com/gaojian1123/RemoteFoundationModels.git
```

运行开发版示例时选择 **Branch**（`main`）；安装正式版时选择 **Up to Next Minor Version**，填入所选版本号。

## 快速开始

所有适配器均遵循 `FoundationModels.LanguageModel`，可直接传入 `LanguageModelSession`。创建模型时，指定当前账号可用的模型 ID，并在 `endpoint:` 参数中直接传入 `.openAI(...)` 或 `.gemini(...)`，无需先查询目录。省略 `baseURL` 即使用官方端点，不需要 `try`。Swift 会根据模型推断端点类型；需要显式声明类型时，用 `OpenAIEndpoint` 或 `GeminiEndpoint`。

### OpenAI Responses（`OpenAIResponsesModel`）

```swift
import FoundationModels
import RemoteFoundationModels

let model = OpenAIResponsesModel(
  id: "gpt-6.2-sol",
  endpoint: .openAI(authentication: .apiKey(apiKey))
)

let session = LanguageModelSession(model: model, instructions: "Answer concisely.")
let response = try await session.respond(to: Prompt("Summarize the latest meeting notes."))
```

### OpenAI Chat Completions（`OpenAIChatCompletionsModel`）

```swift
import FoundationModels
import RemoteFoundationModels

let model = OpenAIChatCompletionsModel(
  id: "gpt-6-luna",
  endpoint: .openAI(authentication: .apiKey(apiKey))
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
  id: "gemini-3.5-flash-lite",
  endpoint: .gemini(authentication: .apiKey(geminiKey))
)

let session = LanguageModelSession(model: model, instructions: "Answer concisely.")
let response = try await session.respond(
  to: Prompt("Explain structured concurrency in one paragraph."),
  contextOptions: ContextOptions(reasoningLevel: .moderate)
)
```

各协议的差异详见[网关与 Gemini 选项](Sources/RemoteFoundationModels/Documentation.docc/ChoosingAProtocol.md)、[工具调用与推理回放](Sources/RemoteFoundationModels/Documentation.docc/StructuredOutputAndTools.md)和 [Token 用量](Sources/RemoteFoundationModels/Documentation.docc/AuthenticationAndTransport.md#usage-and-privacy)。

## 使用指南

### 端点与模型选项

按协议族而非服务商选择工厂。显式传入 HTTP(S) `baseURL` 时需要 `try`。`.openAI` 接受完整的 API 路径前缀，包括服务要求的版本号。`.gemini` 接受服务根地址或代理前缀，版本由 `apiVersion` 单独指定。详见 [URL 示例](Sources/RemoteFoundationModels/Documentation.docc/ChoosingAProtocol.md#supply-an-opaque-path-prefix)。

三个适配器都分别接收 `support` 和 `options`。`support` 声明模型支持的能力和输入类型；`options.execution` 配置超时和重试，`options.attachments` 决定应用允许发送哪些附件、如何编码以及大小限制。使用同一适配器的不同模型即使能力不同，也可以共用一份 `Options`。

Chat Completions 和 Responses 共用 `structuredOutput`（`OpenAIStructuredOutput`）和 `tools`（`OpenAIToolOptions`）两组选项。

`ModelSupport` 默认包含 `.vision`、`.guidedGeneration`、`.reasoning` 和 `.toolCalling`。传入 `capabilities` 会替换整个默认集合。只读属性 `model.capabilities` 表示结合附件策略后向会话声明的实际能力。

下面的示例不声明推理能力，只接受 PNG 和 PDF 数据附件，并将每次请求的 PDF 总大小限制为 20 MiB：

```swift
import UniformTypeIdentifiers

let support = ModelSupport(
  capabilities: [.vision, .guidedGeneration, .toolCalling],
  dataAttachmentTypes: [.png, .pdf]
)
let execution = ExecutionPolicy(requestTimeout: .seconds(90), retryPolicy: .disabled)
let attachments = AttachmentPolicy(image: .losslessPNG, pdf: .init(maxTotalBytes: 20 * 1024 * 1024))
let options = OpenAIResponsesModel.Options(execution: execution, attachments: attachments)
let model = OpenAIResponsesModel(id: modelID, endpoint: endpoint, support: support, options: options)
```

在 OS 27.2+ 上，`support.dataAttachmentTypes` **精确匹配**原始 `UTType`，例如 `.image` 不会放行 `.png`。`nil` 表示不额外限制，`[]` 拒绝所有数据附件，包括通过 `Attachment(fileURL:)` 创建的附件。该限制不影响原生 `Attachment(cgImage)` 或 `Attachment(imageURL:)`。列出某个类型不能启用已禁用的附件类别，也不能突破协议支持范围。

两个 OpenAI 适配器都不支持 Top-K 采样（`.random(top:seed:)`），均支持 Top-P。只有 Chat 接受种子，且数值不能超过 `Int64.max`。Gemini Interactions 不接受显式设置的 `temperature` 和 `samplingMode`。不支持的组合会在读取凭据前抛出 `RemoteModelError.incompatibleEndpoint`。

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

**OpenAI 兼容协议**的 `.jsonSchema()` 输出和工具参数都使用 `OpenAIJSONSchemaOptions`，各自默认为 `strict: true` 和 `constraintEncoding: .keywords`。只有严格模式才要求可选字段也必须出现，无值时用 `null`。`.jsonSchema(.init(strict: false))` 仍发送 Schema，但不要求服务端严格执行。`.jsonObject` 则把保留约束关键字的 Schema 放进提示词。两者都不改变工具配置。

可以直接用 `generating: Double.self` 或 `generating: [String].self` 请求标量或数组。严格模式下，两个 OpenAI 适配器默认只在传输时[用单个 `value` 字段包装标量和数组](Sources/RemoteFoundationModels/Documentation.docc/StructuredOutputAndTools.md#scalar-and-array-answers)，Swift 和对话历史中保留原值。对于支持直接传递这些根类型的网关，可设置 `structuredOutput: .jsonSchema(wrapsNonObjectRoots: false)`。

如果服务端需要把范围约束改写为 `description` 提示，可以复用同一个配置值。输出和工具各持有一份副本，因此修改 `options.tools.schema.strict` 只会影响工具参数：

```swift
let schema = OpenAIJSONSchemaOptions(constraintEncoding: .descriptionHints)
var options = OpenAIResponsesModel.Options(
  structuredOutput: .jsonSchema(schema),
  tools: .init(schema: schema)
)
options.tools.schema.strict = false
```

**Gemini Interactions** 自动保留可选字段、数值范围和数组长度，将正则表达式等约束写入描述提示。

所有适配器都会在本地[校验结构化输出和工具参数的必填字段、类型及原始 `@Guide` 约束](Sources/RemoteFoundationModels/Documentation.docc/StructuredOutputAndTools.md#client-side-guide-validation)。即使要求服务端严格生成，`@Generable` 解码时也会忽略额外字段，但 `rawContent`、对话记录和回放仍会保留这些字段。

发送前发现无法表达的 Schema 结构时抛出 `LanguageModelError.unsupportedGenerationGuide`；返回值或工具参数违反约束时抛出 `GeneratedContent.ParsingError`。收到 HTTP 400 后不会改用其他 Schema 重试。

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

### 原生图像与可选文件附件

传入 `attachments: .disabled` 可禁用所有附件。发送图像需要 `support.capabilities` 包含 `.vision`，且 `options.attachments.image` 不为 `nil`。设置 `image: nil` 会从 `model.capabilities` 中移除 `.vision`，不影响其他能力。适配器会拒绝提示、已配对工具结果和回放历史中的禁用图像，包括 Responses 消息和 Gemini 推理摘要中的图像。

使用 `FoundationModels` 原生的 `Attachment(cgImage)` 或 `Attachment(imageURL:)` 传入图像。OS 27.2+ 还可用 `Attachment(data: imageData, contentType: .png)` 传入已编码的图像数据：

```swift
let prompt = Prompt {
  "Extract line items from this receipt."
  Attachment(cgImage).label("Receipt photo")
}
let response = try await session.respond(to: prompt)
```

`ImageEncoding` 基于 `CoreGraphics` 和 `ImageIO`，内置感知内存压力的 LRU 缓存。它按 EXIF 方向旋正图像，剥离 EXIF/GPS/TIFF/IPTC 元数据并禁用内嵌缩略图。默认长边上限为 2048 像素，透明区域铺白，并以质量 0.85 编码为 sRGB JPEG。将 `attachments.image` 设为 `.losslessPNG` 可保留透明度；用 `ImageEncoding(format: .png, maxLongEdge: nil)` 可同时禁用缩放。Gemini 的 `imageResolution` 控制服务端的图像处理精度，不控制本地编码。

#### 文本与文档（OS 27.2+）

使用 `Attachment(data:contentType:)` 传入内存中的数据，或用 `try Attachment(fileURL:)` 读取本地文件。以下类别均需独立启用，不依赖 `.vision`：

- `text`：三个适配器均将 UTF-8 纯文本、Markdown、JSON、分隔符文本（包括 CSV 和 TSV）和系统识别的源码作为文本片段发送，保留空白和顺序。
- `document`：Responses 和 Gemini Interactions 支持 DOC、DOCX、XLS、XLSX、PPT、PPTX、ODT。Gemini 另支持 DOTX、ODS、ODP。Chat Completions 在本地拒绝这些文档。
- `pdf`：三个适配器均支持显式启用 PDF，开关独立于 `document`。

```swift
import UniformTypeIdentifiers

let files = AttachmentPolicy(image: nil, text: .init(maxTotalBytes: 64 * 1024), document: .default)
let model = OpenAIResponsesModel(id: modelID, endpoint: endpoint, options: .init(attachments: files))
let response = try await LanguageModelSession(model: model).respond {
  "Compare the notes with the report."
  Attachment(data: notesData, contentType: .plainText).label("Notes")
  try Attachment(fileURL: reportURL).label("Report")
}
```

`reportURL` 指向 `report.docx` 等本地文件。初始化器会推断文件类型并同步读取内容，支持安全作用域 URL，不会发送本地路径或原始文件名。大文件请在主线程之外读取；模型的大小限制在发送前生效，不限制本地读取量。

文件仅限用户提示。`pdf`、`text` 和 `document` 均使用 `FileAttachmentOptions`，按类别分别累计 `maxTotalBytes`（默认各 10 MiB），包括保留的历史附件。文本必须是非空且不含 NUL 的 UTF-8。文档连同元数据原样发送，适配器只校验类型和容器文件头，不解析文件内容，也不探测远端模型是否支持。详见[文件校验和传输格式](Sources/RemoteFoundationModels/Documentation.docc/ImageAndFileAttachments.md)。

#### 可选内联 PDF 附件（OS 27.2+）

三种模型均**默认禁用**内联 PDF 提示附件（`attachments.pdf == nil`），与 `.vision` 相互独立。仅在确认远端模型接受 PDF 后启用，使用 `Attachment(data: pdfData, contentType: .pdf)` 传入 PDF。可用 `AttachmentPolicy(pdf: .default)` 保留图像编码，也可以只允许 PDF：

```swift
let pdfModel = OpenAIResponsesModel(
  id: "gpt-6.2-sol",
  endpoint: .openAI(authentication: .apiKey(apiKey)),
  options: .init(attachments: .init(image: nil, pdf: .default)) // 10 MiB 原始字节总量上限
)
```

核心校验与隐私说明：
- **发送前前置校验**：仅允许出现在用户 `.prompt` 条目中（拒绝系统指令与配对 `.toolOutput` 条目中的 PDF）。每个 PDF 必须非空且以 5 字节 `%PDF-` 文件头开头，单次请求中所有保留 PDF 的原始字节总和不得超过 `maxTotalBytes`（默认 `10 * 1024 * 1024`，在 Base64 编码前校验，允许恰好等于上限）。任意不满足条件都会在发出 HTTP 请求前抛出 `LanguageModelError.unsupportedTranscriptContent`。
- **内联 Base64 线协议编码**：直接内联编码为 `input_file`（`OpenAIResponsesModel`）、`file`（`OpenAIChatCompletionsModel`）或纯 Base64 `document`（`GeminiInteractionsModel`）——不使用 Files API 上传，也不支持远端 PDF URL。
- **隐私注意事项**：与 `ImageEncoding` 不同，原始 PDF 字节会原样发送，不会剥离 PDF 文档元数据或内嵌对象。保留在 `LanguageModelSession` 对话记录中的 PDF 会在该会话后续轮次继续内联重放并计入 `maxTotalBytes`。

### 第三方与本地 OpenAI 兼容端点

只配置目标服务实际需要的差异。下面的服务器在正文中输出思考标签，输出约束需要写入描述，并使用非严格工具参数：

```swift
import Foundation
import RemoteFoundationModels

let local = try RemoteEndpoint.openAI(baseURL: URL(string: "http://localhost:11434/v1")!, authentication: .none)
let localModel = OpenAIChatCompletionsModel(
  id: "qwen3:8b",
  endpoint: local,
  options: .init(
    structuredOutput: .jsonSchema(.init(constraintEncoding: .descriptionHints)),
    tools: .init(schema: .init(strict: false)),
    compatibility: .init(extractsTaggedReasoning: true)
  )
)
```

#### 无状态 Responses 网关（OpenRouter、Ollama、vLLM）

`OpenAIResponsesModel` 始终发送 `store: false`，从不发送 `previous_response_id` 或 `conversation`，分别保留条目 ID 和工具配对的 `call_id`。若同一台本地服务器也支持 Responses，可以复用端点：

```swift
let gatewayResponses = OpenAIResponsesModel(
  id: "qwen3:8b", endpoint: local, options: .init(tools: .init(schema: .init(strict: false)))
)
```

[Responses 网关冒烟测试](CONTRIBUTING.md#live-smoke-tests)只覆盖单次文本请求。请在目标网关上单独确认多轮推理和工具回放行为。

### 模型发现

使用与推理相同的端点查询 OpenAI 兼容目录或 Gemini 原生目录。每次查询都可以单独指定请求超时、重试策略和分页上限（默认 20 页）。

```swift
let openAI = RemoteEndpoint.openAI(authentication: .apiKey(openAIKey))
let openAIModels = try await openAI.listModels()

let gemini = RemoteEndpoint.gemini(apiVersion: .v1beta, authentication: .apiKey(geminiKey))
let geminiModels = try await gemini.listModels(maxPages: 5)
```

选择模型时传入 `DiscoveredModel.id`，而不是展示名称。OpenAI 兼容目录保留 ID 中的 `models/` 前缀，仅原生 Gemini 资源名称会去掉该前缀。结果包含可选的展示名称、归属、上下文和输出上限，以及**三态 `Bool?` 能力标记**（`supportsVision`、`supportsToolCalling`、`supportsStructuredOutput`、`supportsReasoning`）。服务商未上报的字段保持为 `nil`。查询不会自动设置模型的 `support`。使用自有目录的应用可以直接传入模型 ID。

## 认证、隐私与可观测性

### 认证（`RemoteAuthentication`）与无密钥配置

`RemoteEndpoint` 持有认证凭据、非敏感的 `extraHeaders` 和传输。各模型内嵌的 `Options` 只描述推理行为，不作为设置持久化格式。`Executor.Configuration` 是不透明的 `Hashable & Sendable` 纯值，**不包含认证凭据、请求头或闭包**。URL 的用户信息、查询参数和片段不参与执行器身份。直接调用执行器时，若模型端点不同源，会在解析凭据前拒绝请求。

静态密钥、动态令牌、自定义请求头及本地免认证服务的用法见[认证示例](Sources/RemoteFoundationModels/Documentation.docc/AuthenticationAndTransport.md#authentication)。

使用 `.apiKey(provider:)` 或 `.headers(provider:)` 时，每次目录查询或每轮推理只读取一次凭据。翻页、重试和 Gemini 续传会复用本次凭据，下一次查询或推理时再重新读取。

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
  id: "gpt-6.2-sol",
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

实现 `HTTPTransport.send(_:)` 即可[添加请求追踪或接入自定义网络栈](Sources/RemoteFoundationModels/Documentation.docc/AuthenticationAndTransport.md#custom-transport)。

`HTTPResponse` 提供异步字节流和取消能力。库负责收集模型目录、解析推理事件，最多读取 64 KiB 的 HTTP 错误正文。只有真实 SSE 事件才会重置等待超时（`execution.sseIdleTimeout`，默认 60 秒），`: keep-alive` 注释不会重置计时。

### 默认隐私与安全保障

- **内置传输**：临时会话禁用缓存、Cookie 与凭据存储。同源重定向保留认证头，跨源重定向以 `RemoteModelError.redirectRefused` 拒绝。自行替换网络实现时需自行落实重定向和隐私策略。
- **回放元数据**：Responses 引用和 Gemini 摘要中的链接会移除 URL 用户信息、查询参数和片段。如果脱敏会改动已签名的 Gemini 思考步骤，适配器会拒绝该响应，既不保存敏感链接，也不篡改签名内容。这项处理不适用于生成的正文。
- **图像与文件隐私**：`ImageEncoding` 会剥离 EXIF、GPS、TIFF 与 IPTC 元数据并禁用内嵌缩略图。显式启用的文档和 PDF 保留原始元数据和内嵌对象，文本文件则作为提示文本发送。
- **无状态请求**：OpenAI Responses 与 Gemini Interactions 始终发送 `"store": false`。Gemini 隐式前缀缓存单独控制。

如需私密报告安全问题，请参阅 [SECURITY.md](SECURITY.md)。

## 错误处理与重试

推理适配器将远端错误映射为下表中的类型。模型发现直接抛出 `RemoteModelError`、底层传输错误（如 `URLError`）或 `CancellationError`。如果凭据提供方抛出错误，推理和模型发现都会将其原样传递给调用方。

| 层级 | 错误类型 | 说明 |
| --- | --- | --- |
| **Apple `FoundationModels`** | `LanguageModelError.rateLimited`、`.timeout`、`.contextSizeExceeded`、`.guardrailViolation`、`.refusal`、`.unsupportedCapability`、`.unsupportedTranscriptContent`、`.unsupportedGenerationGuide`、`GeneratedContent.ParsingError`、`CancellationError` | 遵循 `Retry-After`、`retry-after-ms`、`google.rpc.RetryInfo` 与 `x-should-retry`；`CancellationError` 严格透传且永不重试。 |
| **结构化 `RemoteModelError`** | `missingCredentials`、`unauthorized`、`forbidden`、`quotaExceeded`、`incompatibleEndpoint`、`streamInterrupted`、`redirectRefused`、`authenticationChallengeCancelled`、`networkUnavailable`、`serverError`、`httpError` | 提供 `statusCode`、`providerCode`、`retryAfter`、`isRetryable` 与 `isQuotaExhausted`。 |

关键可靠性保证：
- **配额耗尽优先于限流**：遇到 HTTP 402、`insufficient_quota` 或消费上限等配额耗尽信号时，立即抛出 `RemoteModelError.quotaExceeded`。如果 HTTP 429 仅表示临时限流，适配器仍可自动重试。详见[配额与限流的判定规则](Sources/RemoteFoundationModels/Documentation.docc/ErrorHandlingAndRetries.md#quota-exhaustion-precedence)。
- **仅在提交屏障前重试**：`RetryPolicy`（默认 `maxRetries: 2`，带指数退避、抖动与 `longestServerWait: .seconds(30)`）**仅在已提交输出屏障（committed output barrier）之前生效**——一旦向调用方产出首个可见文本、推理或工具调用事件，后续错误将立即透传而不再重试。

## 文档与参与贡献

- **API 参考文档（DocC）**：[Swift Package Index Documentation](https://swiftpackageindex.com/gaojian1123/RemoteFoundationModels/documentation)
- **验证**：[本地检查](CONTRIBUTING.md#verification)默认不访问外部服务。[实网冒烟测试](CONTRIBUTING.md#live-smoke-tests)需显式启用。
- **架构与不变式**：[CONTRIBUTING.md](CONTRIBUTING.md) 与 [架构决策记录（ADR）](docs/adr/)
- **领域术语表**：[GLOSSARY.md](GLOSSARY.md)
- **安全政策**：[SECURITY.md](SECURITY.md)
- **行为准则**：[CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)

## 许可证

Copyright 2026 Jian Gao. 基于 [Apache License, Version 2.0](LICENSE) 开源。
