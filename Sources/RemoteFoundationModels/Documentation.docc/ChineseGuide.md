# 中文进阶指南

从订单文本或 PDF 中提取商品编号和数量，让模型按需调用 Swift 工具查询库存。

## 连接后端代理或本地服务

先确认服务器提供哪种 API，再选择适配器。下面以支持 OpenAI Responses 的后端代理为例。应用提供代理地址 `proxyURL`（`URL`）、模型标识符 `modelID`（`String`）和负责获取当前用户短期令牌的 `tokenStore`。

```swift
import Foundation
import FoundationModels
import RemoteFoundationModels

let endpoint = try RemoteEndpoint.openAI(
  baseURL: proxyURL,
  authentication: .apiKey { try await tokenStore.currentToken() }
)
let model = OpenAIResponsesModel(id: modelID, endpoint: endpoint)
let session = LanguageModelSession(model: model)
```

如果 `proxyURL` 是 `https://example.com/v1`，模型会请求 `/v1/responses`。不要再把 `/responses` 写进 `baseURL`。

- **本地 Chat Completions 服务**：用 `OpenAIChatCompletionsModel`，地址填完整的 API 前缀，例如 `http://localhost:11434/v1`。只有服务不要求认证时才用 `.none`。
- **原生 Gemini Interactions**：用 `GeminiInteractionsModel` 和 `RemoteEndpoint.gemini`。自定义地址只填服务根地址或代理前缀，版本由 `apiVersion` 指定。

不知道模型 ID 时，可用 `try await endpoint.listModels()` 查询，选用结果的 `id` 而非显示名称。查询结果不会自动配置模型。用 ``ModelSupport`` 声明模型支持的能力，下面的示例分别需要 `.guidedGeneration` 和 `.toolCalling`。详见[协议选择与模型发现](doc:ChoosingAProtocol)。

发布应用时，长期密钥应留在后端。上例的闭包只返回令牌，适配器会添加 `Bearer` 前缀。每轮推理或每次模型查询都会获取一次令牌，同一次操作的重试会复用它。不同账号和租户应分别保存对话记录。详见[认证、隐私与传输](doc:AuthenticationAndTransport)。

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

默认只启用图像附件。若服务支持 PDF，可以用 ``AttachmentPolicy`` 只允许 PDF，继续使用 `OrderLine`。这里的 `pdfData` 是用户选取的 PDF 文件内容，类型为 `Data`。

```swift
import UniformTypeIdentifiers

let files = AttachmentPolicy(image: nil, pdf: .default)
let pdfModel = OpenAIResponsesModel(id: modelID, endpoint: endpoint, options: .init(attachments: files))
let pdfSession = LanguageModelSession(model: pdfModel)
let prompt = Prompt {
  "提取订单中的商品编号和订购数量。"
  Attachment(data: pdfData, contentType: .pdf)
}
let pdfOrder = try await pdfSession.respond(to: prompt, generating: OrderLine.self)
```

PDF 会连同元数据原样发送。只要文件还在会话历史中，后续请求就会再次发送该文件，并计入每次请求的 PDF 总量上限（默认 10 MiB）。处理无关订单时，新建会话可以避免重发前一份文件。详见[图像与文件附件](doc:ImageAndFileAttachments)。

## 判断失败后是否重试

- **返回值或工具参数不符合约束**：遇到 `GeneratedContent.ParsingError` 时，先检查输入和 `@Guide`，例如订单数量是否超出允许范围。
- **收到 HTTP 429**：推理时，临时限流和配额耗尽都可能返回这个状态码。临时限流可以按策略退避重试；遇到 `RemoteModelError.quotaExceeded` 则需要先处理额度问题。
- **流式响应中断**：一旦调用方收到文本、推理或工具调用，适配器就不再自动重试。不要无条件重发整轮请求，以免重复输出或重复执行工具。

如果应用要自行管理重试，构造模型时将 `options.execution.retryPolicy` 设为 `.disabled`。模型发现使用独立的重试策略，可用 `try await endpoint.listModels(retryPolicy: .disabled)` 关闭。详见[错误处理与重试](doc:ErrorHandlingAndRetries)。
