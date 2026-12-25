# RemoteFoundationModels

[![CI](https://github.com/gaojian1123/RemoteFoundationModels/actions/workflows/ci.yml/badge.svg)](https://github.com/gaojian1123/RemoteFoundationModels/actions/workflows/ci.yml)
[![Swift Version Compatibility](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fgaojian1123%2FRemoteFoundationModels%2Fbadge%3Ftype%3Dswift-versions)](https://swiftpackageindex.com/gaojian1123/RemoteFoundationModels)
[![Platform Compatibility](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fgaojian1123%2FRemoteFoundationModels%2Fbadge%3Ftype%3Dplatforms)](https://swiftpackageindex.com/gaojian1123/RemoteFoundationModels)
[![DocC Documentation](https://img.shields.io/badge/DocC-Documentation-blue)](https://swiftpackageindex.com/gaojian1123/RemoteFoundationModels/documentation)
[![Latest Release](https://img.shields.io/github/v/release/gaojian1123/RemoteFoundationModels)](https://github.com/gaojian1123/RemoteFoundationModels/releases)
[![License](https://img.shields.io/github/license/gaojian1123/RemoteFoundationModels)](LICENSE)

[English](README.md) | 简体中文

用 Apple 的 `LanguageModelSession` 调用 OpenAI、Google Gemini，以及兼容 OpenAI 协议的网关或本地服务。

所有适配器都遵循 `FoundationModels.LanguageModel`，支持流式响应、`@Generable` 结构化输出、工具调用、推理和图像附件。本包无外部依赖，也不导入 `UIKit` 或 `AppKit`。

## 安装

**环境要求**：Swift 6.4+ · Xcode 27.0+（tvOS 需 27.3+）· iOS 27.0+ · macOS 27.0+ · tvOS 27.0+ · visionOS 27.0+ · watchOS 27.0+

**Xcode**：打开 **File → Add Package Dependencies...**，输入 `https://github.com/gaojian1123/RemoteFoundationModels.git`，选择 **Branch**（`main`）。

**Swift Package Manager**：在 `Package.swift` 中添加包依赖，并将产品链接到应用目标：

```swift
dependencies: [
  .package(url: "https://github.com/gaojian1123/RemoteFoundationModels.git", branch: "main"),
],
targets: [
  .target(
    name: "MyApp",
    dependencies: [.product(name: "RemoteFoundationModels", package: "RemoteFoundationModels")]
  ),
]
```

本页示例基于 `main`，可能使用尚未发布的 API。安装[正式版](https://github.com/gaojian1123/RemoteFoundationModels/releases)时，请参考对应标签下的 README。`1.0` 之前的次版本可能包含破坏性变更，建议选择 **Up to Next Minor Version**，或将 `branch: "main"` 换成 `.upToNextMinor(from: "<版本号>")`。

## 快速开始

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

> [!IMPORTANT]
> 提示词、保留的对话历史、工具结果和附件会发送到指定的服务器。应用决定哪些内容可以发送、保存或写入日志。请按账号和租户隔离对话记录，回放元数据中的完整链接可能包含临时令牌。长期有效的 API 密钥应保留在后端，让客户端[通过短期令牌访问代理](Sources/RemoteFoundationModels/Documentation.docc/AuthenticationAndTransport.md#authentication)。

## DocC 指南

[中文进阶指南](Sources/RemoteFoundationModels/Documentation.docc/ChineseGuide.md)：从一张订单出发，配置后端代理、提取结构化数据、调用工具查询库存，并按需发送 PDF。

**英文专题**

- [协议与端点](Sources/RemoteFoundationModels/Documentation.docc/ChoosingAProtocol.md)：本地服务、网关、模型能力与模型发现。
- [结构化输出与工具调用](Sources/RemoteFoundationModels/Documentation.docc/StructuredOutputAndTools.md)：`@Guide` 校验、`Tool` 示例与推理回放。
- [Data Entry、托管工具与多模态输出](Sources/RemoteFoundationModels/Documentation.docc/DataEntriesAndHostedTools.md)：OS 27.2+（Xcode 27.2+）图片/音频生成、引用来源、远端内置工具授权与每轮 `TurnControls`。
- [图像与文件](Sources/RemoteFoundationModels/Documentation.docc/ImageAndFileAttachments.md)：在 OS 27.2+（Xcode 27.2+）上自定义适配器的文件与音频输入预设，或传入 `support: .default` 禁用非图片文件。
- [认证与传输](Sources/RemoteFoundationModels/Documentation.docc/AuthenticationAndTransport.md)：凭据、隐私、Token 用量与自定义网络栈。
- [错误处理与重试](Sources/RemoteFoundationModels/Documentation.docc/ErrorHandlingAndRetries.md)：限流、配额耗尽、超时与流式响应中断。

[在 Swift Package Index 查看英文 API 参考文档](https://swiftpackageindex.com/gaojian1123/RemoteFoundationModels/documentation)。

## 参与贡献

[CONTRIBUTING.md](CONTRIBUTING.md) 介绍了[本地检查](CONTRIBUTING.md#verification)和[需显式启用的实网冒烟测试](CONTRIBUTING.md#live-smoke-tests)。

[架构决策记录](docs/adr/) · [术语表](GLOSSARY.md) · [安全政策](SECURITY.md) · [行为准则](CODE_OF_CONDUCT.md)

## 许可证

Copyright 2026 Jian Gao. 基于 [Apache License, Version 2.0](LICENSE) 开源。
