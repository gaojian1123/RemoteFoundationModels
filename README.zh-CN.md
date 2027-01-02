<div align="center">

<img src="assets/icon.svg" width="128" height="128" alt="RemoteFoundationModels 图标">

# RemoteFoundationModels

[![CI](https://github.com/gaojian1123/RemoteFoundationModels/actions/workflows/ci.yml/badge.svg)](https://github.com/gaojian1123/RemoteFoundationModels/actions/workflows/ci.yml)
[![Swift Version Compatibility](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fgaojian1123%2FRemoteFoundationModels%2Fbadge%3Ftype%3Dswift-versions)](https://swiftpackageindex.com/gaojian1123/RemoteFoundationModels)
[![Platform Compatibility](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fgaojian1123%2FRemoteFoundationModels%2Fbadge%3Ftype%3Dplatforms)](https://swiftpackageindex.com/gaojian1123/RemoteFoundationModels)
[![DocC Documentation](https://img.shields.io/badge/DocC-Documentation-blue)](https://swiftpackageindex.com/gaojian1123/RemoteFoundationModels/documentation)
[![Latest Release](https://img.shields.io/github/v/release/gaojian1123/RemoteFoundationModels)](https://github.com/gaojian1123/RemoteFoundationModels/releases)
[![License](https://img.shields.io/github/license/gaojian1123/RemoteFoundationModels)](LICENSE)

[English](README.md) | 简体中文

</div>

用 Apple 的 `LanguageModelSession` 调用官方 OpenAI（含 Azure OpenAI v1）与 Google Gemini API，以及 OpenRouter、DeepSeek、Ollama、vLLM 等兼容 OpenAI 协议的第三方与本地网关。

所有适配器都遵循 `FoundationModels.LanguageModel`，支持流式响应、`@Generable` 结构化输出、工具调用、推理、图像与文件附件。本包无外部依赖，也不导入 `UIKit` 或 `AppKit`。

## 安装

**环境要求**：Swift 6.4+ · Xcode 27.0+（tvOS 需 27.3+）· iOS 27.0+ · macOS 27.0+ · tvOS 27.0+ · visionOS 27.0+ · watchOS 27.0+

部署目标与构建所用的 SDK 是两个不同的要求。Xcode 27.0 的 tvOS SDK 将 `FoundationModels.Transcript` 标为不可用。要为 tvOS 27.0 构建，请使用 Xcode 27.3 或更高版本。

**Xcode**：打开 **File → Add Package Dependencies...**，输入 `https://github.com/gaojian1123/RemoteFoundationModels.git`，选择 **Up to Next Minor Version**，起始版本填 `0.16.0`，将 `RemoteFoundationModels` 添加到你的目标。

**Swift Package Manager**：在 `Package.swift` 中添加包依赖并链接 `RemoteFoundationModels`：

```swift
dependencies: [
  .package(url: "https://github.com/gaojian1123/RemoteFoundationModels.git", .upToNextMinor(from: "0.16.0")),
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

这个范围会接收 `0.16.x` 的修复，不会自动升级到可能包含破坏性变更的 `0.17.0`。跨次版本升级前，请先查看[发布说明](https://github.com/gaojian1123/RemoteFoundationModels/releases)。`1.0.0` 发布后，在 Xcode 中选择 **Up to Next Major Version**，或在 SwiftPM 中使用 `from: "1.0.0"`，即可接收兼容的 `1.x` 更新。

## 快速开始

### 官方 OpenAI 与 Google Gemini

以 OpenAI Responses 为例，`apiKey` 为你的 API 密钥，模型 ID 请换成当前账号可用的值：

```swift
import FoundationModels
import RemoteFoundationModels

let openAI = RemoteEndpoint.openAI(authentication: .apiKey(apiKey))
let model = openAI.responsesModel(id: "gpt-6.2-sol")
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
let model = openAI.chatModel(id: "gpt-6-luna")
```

使用 **Google Gemini Interactions** 时，将 `openAI` 和 `model` 的声明一起替换为：

```swift
let gemini = RemoteEndpoint.gemini(authentication: .apiKey(geminiKey))
let model = gemini.interactionsModel(id: "gemini-3.5-flash-lite")
```

### OpenRouter 与第三方网关

同样只需 `import RemoteFoundationModels`，即可为 OpenRouter、DeepSeek、Ollama、vLLM 或自定义网关构造类型化端点，返回相同的具体 `OpenAIResponsesModel` 和 `OpenAIChatCompletionsModel` 类型：

```swift
import FoundationModels
import RemoteFoundationModels

// OpenRouter：配置上游路由偏好并观察响应费用/供应商/实际服务模型
let openRouter = RemoteEndpoint.openRouter(
  authentication: .apiKey(openRouterKey),
  referer: "https://myapp.example",
  title: "MyApp"
)
let routedModel = openRouter.responsesModel(
  id: OpenRouter.RoutingVariant.nitro.applying(to: "openai/gpt-6.2-sol")
) {
  $0.openRouter.provider = .init(zdr: true, sort: .latency)
  $0.responseMetadataObserver = { metadata in
    print("Provider: \(metadata.provider ?? "-"), cost: \(metadata.billedCost ?? 0)")
  }
}

// DeepSeek 与本地 Ollama / vLLM 预设
let deepSeek = RemoteEndpoint.deepSeek(authentication: .apiKey(deepSeekKey))
  .chatModel(id: "deepseek-flash")
let ollama = RemoteEndpoint.ollama().chatModel(id: "qwen3:8b")
```

> [!IMPORTANT]
> 提示词、保留的对话历史、工具结果和附件会发送到指定的服务器。应用决定哪些内容可以发送、保存或写入日志。请按账号和租户隔离对话记录，回放元数据中的完整链接可能包含临时令牌。长期有效的 API 密钥应保留在后端，让客户端[通过短期令牌访问代理](Sources/RemoteFoundationModels/Documentation.docc/AuthenticationAndTransport.md#authentication)。

## DocC 指南

**中文指南**

- [中文进阶指南](Sources/RemoteFoundationModels/Documentation.docc/ChineseGuide.md)：从一张订单出发，配置官方端点或后端代理、提取结构化数据、调用工具查询库存，并按需发送 PDF。
- [OpenRouter 与第三方网关中文指南](Sources/RemoteFoundationModels/Documentation.docc/ChineseGatewayGuide.md)：OpenRouter 路由与回退、DeepSeek、Ollama/vLLM 与通用 `compatibleChatModel` / `compatibleResponsesModel` 线缆变体配置。

**英文专题**

- [协议与端点](Sources/RemoteFoundationModels/Documentation.docc/ChoosingAProtocol.md)：官方 OpenAI 与 Gemini 适配器、反向代理、模型能力与模型发现。
- [结构化输出与工具调用](Sources/RemoteFoundationModels/Documentation.docc/StructuredOutputAndTools.md)：`@Guide` 校验、`Tool` 示例、Schema 编码与推理回放。
- [Data Entry、托管工具与多模态输出](Sources/RemoteFoundationModels/Documentation.docc/DataEntriesAndHostedTools.md)：OS 27.2+（Xcode 27.2+）图片/音频生成、引用来源、远端内置工具授权与每轮 `TurnControls`。
- [图像与文件](Sources/RemoteFoundationModels/Documentation.docc/ImageAndFileAttachments.md)：在 OS 27.2+（Xcode 27.2+）上自定义适配器的文件与音频输入预设，或传入 `support: .default` 禁用非图片文件。
- [认证与传输](Sources/RemoteFoundationModels/Documentation.docc/AuthenticationAndTransport.md)：凭据、隐私、Token 用量与自定义网络栈。
- [错误处理与重试](Sources/RemoteFoundationModels/Documentation.docc/ErrorHandlingAndRetries.md)：限流、配额耗尽、超时、传输失败与响应中断。
- [OpenRouter 路由、回退与元数据](Sources/RemoteFoundationModels/Documentation.docc/OpenRouterGuide.md)：区域端点、来源标头、供应商路由偏好、路由变体、跨模型回退、费用/实际服务模型观察与推理回放安全。
- [第三方网关与预设](Sources/RemoteFoundationModels/Documentation.docc/ThirdPartyGateways.md)：DeepSeek、Ollama、vLLM、Meta Responses、Gemini OpenAI 兼容入口与通用 `compatibleChatModel` / `compatibleResponsesModel` 选项。

[在 Swift Package Index 查看完整英文 API 参考文档](https://swiftpackageindex.com/gaojian1123/RemoteFoundationModels/documentation)。

## 参与贡献

[CONTRIBUTING.md](CONTRIBUTING.md) 介绍了[本地检查](CONTRIBUTING.md#verification)和[需显式启用的实网冒烟测试](CONTRIBUTING.md#live-smoke-tests)。

[架构决策记录](docs/adr/) · [术语表](GLOSSARY.md) · [安全政策](SECURITY.md) · [行为准则](CODE_OF_CONDUCT.md)

## 许可证

Copyright 2026 Jian Gao. 基于 [Apache License, Version 2.0](LICENSE) 开源。
