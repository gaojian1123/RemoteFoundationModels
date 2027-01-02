# 中文进阶指南

从订单文本或 PDF 中提取商品编号和数量，让模型按需调用 Swift 工具查询库存。

## 连接官方端点或后端代理

先确认服务器提供哪种官方 API，再选择适配器。下面以转发官方 OpenAI Responses 协议的后端代理为例。应用提供代理地址 `proxyURL`（`URL`）、模型标识符 `modelID`（`String`）和负责获取当前用户短期令牌的 `tokenStore`。

```swift
import Foundation
import FoundationModels
import RemoteFoundationModels

let endpoint = try RemoteEndpoint.openAI(
  baseURL: proxyURL,
  authentication: .apiKey { try await tokenStore.currentToken() }
)
let model = endpoint.responsesModel(id: modelID)
let session = LanguageModelSession(model: model)
```

如果 `proxyURL` 是 `https://example.com/v1`，模型会请求 `/v1/responses`。不要再把 `/responses` 写进 `baseURL`。

- **官方 OpenAI Chat Completions**：复用同一个 `OpenAIEndpoint`，改为调用 `endpoint.chatModel(id: modelID)`。
- **官方原生 Gemini Interactions**：使用 `RemoteEndpoint.gemini(...)` 并调用 `gemini.interactionsModel(id: modelID)`。自定义地址只填服务根地址或代理前缀，版本由 `apiVersion` 指定。
- **Azure OpenAI v1 与官方协议反向代理**：直接将完整前缀（如 `https://<resource>.openai.azure.com/openai/v1`）传给 `RemoteEndpoint.openAI(baseURL:authentication:)`，使用 `.apiKey(...)` 或 `.headers(...)`（如 Entra ID 令牌或 `api-key` 请求头），再调用 `chatModel` 或 `responsesModel`。
- **OpenRouter 与第三方/本地兼容网关**：直接在对应的类型化端点（`RemoteEndpoint.openRouter(...)`、`.deepSeek(...)`、`.ollama(...)`、`.vLLM(...)`）上调用 `chatModel` / `responsesModel`，或在通用 `OpenAIEndpoint` 上调用 `compatibleChatModel` / `compatibleResponsesModel`，详见[OpenRouter 与第三方网关中文指南](doc:ChineseGatewayGuide)。

不知道模型 ID 时，可用 `try await endpoint.listModels()` 查询，选用结果的 `id` 而非显示名称。查询结果不会自动配置模型。用 ``ModelSupport`` 声明模型支持的能力，下面的示例分别需要 `.guidedGeneration` 和 `.toolCalling`。详见[协议选择与模型发现](doc:ChoosingAProtocol)。

发布应用时，长期密钥应留在后端。上例的闭包只返回令牌，适配器会添加 `Bearer` 前缀。每轮推理或每次模型查询都会获取一次令牌，同一次操作的重试会复用它。获取令牌失败时，模型查询会抛出原始错误；推理则会抛出 `RemoteModelError.missingCredentials`，不会引用闭包的错误描述。取消操作仍会抛出 `CancellationError`。

应用负责取得用户授权，并决定发送、保存、导出和记录哪些数据。请按账号和租户隔离对话，切换令牌不会清除历史。模型返回的引用链接和签名推理步骤会保留完整 URL，可能含临时访问令牌。详见[认证、隐私与传输](doc:AuthenticationAndTransport)。

## 从文本中提取订单明细

假设每笔订单只含一种商品，一次最多订购 99 件。用 `@Generable` 声明返回类型，应用就不必从模型生成的文本中解析数字：

```swift
@Generable
struct OrderLine {
  @Guide(description: "商品编号，保留连字符")
  var sku: String

  @Guide(description: "订购数量", .range(1...99))
  var quantity: Int
}

let order = try await session.respond(
  to: Prompt("提取订单明细：商品 A-42，共 3 件。"),
  generating: OrderLine.self
)
```

从 `order.content.sku` 和 `order.content.quantity` 读取结果。适配器会按原始 `@Guide` 约束校验最终答案，但不会核实商品是否存在。

## 让模型按需查询库存

如果只想核对上一步的结果，应用可以直接查库存。要让模型在对话中自行发起查询，可以把 `OrderLine` 复用为工具参数。下面用本地字典模拟库存，只把查询结论返回给模型。

```swift
struct CheckStock: Tool {
  let name = "check_stock"
  let description = "检查指定商品的库存是否满足订购数量。"
  let stock: [String: Int]

  func call(arguments: OrderLine) async throws -> String {
    guard let count = stock[arguments.sku] else { return "未找到该商品" }
    return count >= arguments.quantity ? "库存充足" : "库存不足"
  }
}

let tool = CheckStock(stock: ["A-42": 5])
let toolSession = LanguageModelSession(model: model, tools: [tool])
let answer = try await toolSession.respond(to: "请查一下库存，A-42 够买 3 件吗？")
```

只有在工具轮次成功结束、工具已启用且参数通过校验后，会话才会调用工具。详见[结构化输出、工具调用与推理回放](doc:StructuredOutputAndTools)。

## 从 PDF 提取相同字段（OS 27.2+）

省略 `support` 时，三个适配器分别使用 ``ModelSupport/openAIChatCompletions``、``ModelSupport/openAIResponses`` 和 ``ModelSupport/geminiInteractions``。这些预设都包含 UTF-8 文本文件和 PDF。下面复用开头的 Responses 模型，为用户选取的 PDF 内容 `pdfData`（`Data`）新建会话：

```swift
import UniformTypeIdentifiers

let pdfSession = LanguageModelSession(model: model)
let prompt = Prompt {
  "提取订单中的商品编号和订购数量。"
  Attachment(data: pdfData, contentType: .pdf)
}
let pdfOrder = try await pdfSession.respond(to: prompt, generating: OrderLine.self)
```

应用应在读取文件前检查大小。PDF 会连同元数据原样发送。只要文件还在会话历史中，后续请求就会再次发送该文件。处理无关订单时，新建会话可以避免重发前一份文件。

显式传入的 `support` 会完整替换预设。`ModelSupport()` 和 `support: .default` 都不启用非图片文件。要保留预设并增加格式，可以复制后修改。例如，当端点在 Chat Completions 中额外支持 DOCX 时：

```swift
var support = ModelSupport.openAIChatCompletions
support.fileInputs.insert(.document(.docx))
let chat = endpoint.chatModel(id: modelID, support: support)
```

`supportsDataAttachmentType(_:)` 只根据本地声明和编码能力判断，不探测服务器。图像由 ``ModelSupport/capabilities`` 中的 `.vision` 控制，在 `configure` 闭包中通过 `@dynamicMemberLookup` 转发的 `$0.imageEncoding`（对应 `options.imageEncoding`）只决定如何编码。

工具返回的附件也要符合消息角色的要求。Chat Completions 的工具结果只能包含文本（包括用 `.utf8Text` 声明的文本文件）。Responses 和 Gemini Interactions 还可以接收模型支持的图像及已声明的文档和音频。详见[图像与文件附件](doc:ImageAndFileAttachments)。

模型生成的图片、音频、引用和托管工具结果通过 `Transcript.DataEntry` 交付。``ModelSupport/dataOutputs`` 声明模型可以交付哪些类型，不会授权托管工具，也不决定这一轮要生成什么。详见[数据输出与托管工具](doc:DataEntriesAndHostedTools)。

## 判断失败后是否重试

`RemoteModelError` 的默认描述只包含错误类别和可用的 HTTP 状态码。关联的服务端消息和错误码、模型拒答解释、`rawContent` 和 `unsupportedContent` 都可能含有敏感数据。应用应选择需要记录的字段，不要直接上报整个错误对象。

- **返回值或工具参数不符合约束**：遇到 `GeneratedContent.ParsingError` 时，先检查输入和 `@Guide`，例如订单数量是否超出允许范围。
- **收到 HTTP 429**：推理时，临时限流和配额耗尽都可能返回这个状态码。临时限流可以按策略退避重试；遇到 `RemoteModelError.quotaExceeded` 则需要先处理额度问题。
- **传输失败**：推理时，临时断网等 `RemoteModelError.networkUnavailable` 错误可以按策略重试。`RemoteModelError.transportFailure` 不会自动重试，应先检查 TLS、证书或自定义传输实现。
- **服务端返回错误但没有失败状态码**：即使 HTTP 请求成功，响应正文或流式事件也可能包含错误。无法归入已知类别且没有对应 HTTP 错误状态码时，适配器会抛出 `RemoteModelError.providerError`。此时 `statusCode` 为 `nil`，不会自动重试。
- **流式响应中断**：一旦调用方收到文本、推理、数据输出或工具调用（或发起有副作用的托管容器执行），适配器就不再自动重试。不要无条件重发整轮请求，以免重复输出或重复执行工具。

如果应用要自行管理重试，在模型工厂的 `configure` 闭包中设置 `$0.execution.retryPolicy = .disabled`（``RemoteModelConfiguration`` 通过 `@dynamicMemberLookup` 将协议 `options` 的可变属性直接转发到 `$0`，并可在同一闭包中设置 `$0.tokenUsageObserver`）。模型发现使用独立的重试策略，可用 `try await endpoint.listModels(retryPolicy: .disabled)` 关闭。详见[错误处理与重试](doc:ErrorHandlingAndRetries)。
