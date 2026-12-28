# RemoteFoundationModels

[![CI](https://github.com/gaojian1123/RemoteFoundationModels/actions/workflows/ci.yml/badge.svg)](https://github.com/gaojian1123/RemoteFoundationModels/actions/workflows/ci.yml)
[![Swift Version Compatibility](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fgaojian1123%2FRemoteFoundationModels%2Fbadge%3Ftype%3Dswift-versions)](https://swiftpackageindex.com/gaojian1123/RemoteFoundationModels)
[![Platform Compatibility](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fgaojian1123%2FRemoteFoundationModels%2Fbadge%3Ftype%3Dplatforms)](https://swiftpackageindex.com/gaojian1123/RemoteFoundationModels)
[![DocC Documentation](https://img.shields.io/badge/DocC-Documentation-blue)](https://swiftpackageindex.com/gaojian1123/RemoteFoundationModels/documentation)
[![Latest Release](https://img.shields.io/github/v/release/gaojian1123/RemoteFoundationModels)](https://github.com/gaojian1123/RemoteFoundationModels/releases)
[![License](https://img.shields.io/github/license/gaojian1123/RemoteFoundationModels)](LICENSE)

[English](README.md) | 简体中文

用 Apple 的 `LanguageModelSession` 调用官方 OpenAI 与 Google Gemini API，以及 OpenRouter、Azure OpenAI、DeepSeek、Ollama、vLLM 等兼容 OpenAI 协议的第三方与本地网关。

所有适配器都遵循 `FoundationModels.LanguageModel`，支持流式响应、`@Generable` 结构化输出、工具调用、推理、图像与文件附件。本包无外部依赖，也不导入 `UIKit` 或 `AppKit`。

## 产品架构

本包提供两个 SwiftPM 库产品，共享同一套核心类型与非泛型 OpenAI 模型类型（`OpenAIResponsesModel` 和 `OpenAIChatCompletionsModel`）：

| 产品 | 适用场景 |
| --- | --- |
| `RemoteFoundationModels` | 官方 OpenAI Responses、OpenAI Chat Completions 和 Google Gemini Interactions（以及忠实转发官方协议的反向代理）。 |
| `RemoteFoundationModelsOpenAICompatible` | 第三方与本地 OpenAI 兼容网关——OpenRouter、Azure OpenAI、DeepSeek、Ollama、vLLM、Meta Responses、Gemini 的 OpenAI 兼容入口及自定义网关——不引入 Gemini 依赖。 |

## 安装

**环境要求**：Swift 6.4+ · Xcode 27.0+（tvOS 需 27.3+）· iOS 27.0+ · macOS 27.0+ · tvOS 27.0+ · visionOS 27.0+ · watchOS 27.0+

**Xcode**：打开 **File → Add Package Dependencies...**，输入 `https://github.com/gaojian1123/RemoteFoundationModels.git`，选择 **Branch**（`main`），按需添加 `RemoteFoundationModels`、`RemoteFoundationModelsOpenAICompatible` 或同时添加两者。

**Swift Package Manager**：在 `Package.swift` 中添加包依赖，并链接目标所需的产品：

```swift
dependencies: [
  .package(url: "https://github.com/gaojian1123/RemoteFoundationModels.git", branch: "main"),
],
targets: [
  .target(
    name: "MyApp",
    dependencies: [
      .product(name: "RemoteFoundationModels", package: "RemoteFoundationModels"),
      // 可选：接入 OpenRouter、Azure OpenAI、DeepSeek、Ollama、vLLM 或自定义网关时添加。
      .product(name: "RemoteFoundationModelsOpenAICompatible", package: "RemoteFoundationModels"),
    ]
  ),
]
```

本页示例基于 `main`，可能使用尚未发布的 API。安装[正式版](https://github.com/gaojian1123/RemoteFoundationModels/releases)时，请参考对应标签下的 README。`1.0` 之前的次版本可能包含破坏性变更，建议选择 **Up to Next Minor Version**，或将 `branch: "main"` 换成 `.upToNextMinor(from: "<版本号>")`。

## 快速开始

### 官方 OpenAI 与 Google Gemini（`RemoteFoundationModels`）

以 OpenAI Responses 为例，`apiKey` 为你的 API 密钥，模型 ID 请换成当前账号可用的值：

```swift
import FoundationModels
import RemoteFoundationModels

let openAI = RemoteEndpoint.openAI(authentication: .apiKey(apiKey))
let model = OpenAIResponsesModel(id: "gpt-6.2-sol", endpoint: openAI)
let session = LanguageModelSession(model: model)

let prompt = Prompt("Explain Swift structured concurrency in one paragraph.")
let response = try await session.respond(to: prompt)
print(response.content)
```

如需流式响应，将最后两行替换为：

```swift
for try await snapshot in session.streamResponse(to: prompt) {
  print(snapshot.content)
}
```

使用 **OpenAI Chat Completions** 时，复用 `openAI`，只替换 `model` 的声明：

```swift
let model = OpenAIChatCompletionsModel(id: "gpt-6-luna", endpoint: openAI)
```

使用 **Google Gemini Interactions** 时，将 `openAI` 和 `model` 的声明一起替换为：

```swift
let model = GeminiInteractionsModel(
  id: "gemini-3.5-flash-lite",
  endpoint: .gemini(authentication: .apiKey(geminiKey))
)
```

### OpenRouter 与第三方网关（`RemoteFoundationModelsOpenAICompatible`）

导入 `RemoteFoundationModelsOpenAICompatible` 后，直接在相同的非泛型 `OpenAIResponsesModel` 和 `OpenAIChatCompletionsModel` 上配置 OpenRouter、Azure OpenAI、DeepSeek、Ollama、vLLM 或自定义网关：

```swift
import FoundationModels
import RemoteFoundationModelsOpenAICompatible

// OpenRouter：配置上游路由偏好并观察响应费用/供应商/实际服务模型
let openRouter = RemoteEndpoint.openRouter(
  authentication: .apiKey(openRouterKey),
  referer: "https://myapp.example",
  title: "MyApp"
)
let routedModel = OpenAIResponsesModel.openRouter(
  id: OpenRouterRoutingVariant.nitro.applying(to: "openai/gpt-6.2-sol"),
  endpoint: openRouter,
  openRouter: .init(provider: .init(zdr: true, sort: .latency)),
  responseMetadataObserver: { metadata in
    print("Provider: \(metadata.provider ?? "-"), cost: \(metadata.billedCost ?? 0)")
  }
)

// Azure OpenAI、DeepSeek 与本地 Ollama / vLLM 预设
let azureChat = try OpenAIChatCompletionsModel.azureOpenAI(
  deployment: "my-deployment",
  baseURL: azureResourceURL,
  authentication: .apiKey(azureKey)
)
let deepSeek = OpenAIChatCompletionsModel.deepSeek(
  id: "deepseek-reasoner",
  authentication: .apiKey(deepSeekKey)
)
let ollama = OpenAIChatCompletionsModel.ollama(id: "qwen3:8b")
```

> [!IMPORTANT]
> 提示词、保留的对话历史、工具结果和附件会发送到指定的服务器。应用决定哪些内容可以发送、保存或写入日志。请按账号和租户隔离对话记录，回放元数据中的完整链接可能包含临时令牌。长期有效的 API 密钥应保留在后端，让客户端[通过短期令牌访问代理](Sources/RemoteFoundationModels/Documentation.docc/AuthenticationAndTransport.md#authentication)。

## DocC 指南

**中文指南**

- [官方核心中文进阶指南（`RemoteFoundationModels`）](Sources/RemoteFoundationModels/Documentation.docc/ChineseGuide.md)：从一张订单出发，配置官方端点或后端代理、提取结构化数据、调用工具查询库存，并按需发送 PDF。
- [OpenRouter 与第三方网关中文指南（`RemoteFoundationModelsOpenAICompatible`）](Sources/RemoteFoundationModelsOpenAICompatible/Documentation.docc/ChineseGatewayGuide.md)：OpenRouter 路由与回退、Azure OpenAI、DeepSeek、Ollama/vLLM 与通用 `.compatible(...)` 线缆变体配置。

**英文专题（`RemoteFoundationModels`）**

- [协议与端点](Sources/RemoteFoundationModels/Documentation.docc/ChoosingAProtocol.md)：官方 OpenAI 与 Gemini 适配器、反向代理、模型能力与模型发现。
- [结构化输出与工具调用](Sources/RemoteFoundationModels/Documentation.docc/StructuredOutputAndTools.md)：`@Guide` 校验、`Tool` 示例、Schema 编码与推理回放。
- [Data Entry、托管工具与多模态输出](Sources/RemoteFoundationModels/Documentation.docc/DataEntriesAndHostedTools.md)：OS 27.2+（Xcode 27.2+）图片/音频生成、引用来源、远端内置工具授权与每轮 `TurnControls`。
- [图像与文件](Sources/RemoteFoundationModels/Documentation.docc/ImageAndFileAttachments.md)：在 OS 27.2+（Xcode 27.2+）上自定义适配器的文件与音频输入预设，或传入 `support: .default` 禁用非图片文件。
- [认证与传输](Sources/RemoteFoundationModels/Documentation.docc/AuthenticationAndTransport.md)：凭据、隐私、Token 用量与自定义网络栈。
- [错误处理与重试](Sources/RemoteFoundationModels/Documentation.docc/ErrorHandlingAndRetries.md)：限流、配额耗尽、超时与流式响应中断。

**英文专题（`RemoteFoundationModelsOpenAICompatible`）**

- [OpenRouter 路由、回退与元数据](Sources/RemoteFoundationModelsOpenAICompatible/Documentation.docc/OpenRouterGuide.md)：区域端点、来源标头、供应商路由偏好、路由变体、跨模型回退、费用/实际服务模型观察与推理回放安全。
- [第三方网关与预设](Sources/RemoteFoundationModelsOpenAICompatible/Documentation.docc/ThirdPartyGateways.md)：Azure OpenAI（经典部署与 GA v1）、DeepSeek、Ollama、vLLM、Meta Responses、Gemini OpenAI 兼容入口与通用 `.compatible(...)` 选项。

[在 Swift Package Index 查看两个产品的英文 API 参考文档](https://swiftpackageindex.com/gaojian1123/RemoteFoundationModels/documentation)。

## 参与贡献

[CONTRIBUTING.md](CONTRIBUTING.md) 介绍了[本地检查](CONTRIBUTING.md#verification)和[需显式启用的实网冒烟测试](CONTRIBUTING.md#live-smoke-tests)。

[架构决策记录](docs/adr/) · [术语表](GLOSSARY.md) · [安全政策](SECURITY.md) · [行为准则](CODE_OF_CONDUCT.md)

## 许可证

Copyright 2026 Jian Gao. 基于 [Apache License, Version 2.0](LICENSE) 开源。
