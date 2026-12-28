# RemoteFoundationModels

[![CI](https://github.com/gaojian1123/RemoteFoundationModels/actions/workflows/ci.yml/badge.svg)](https://github.com/gaojian1123/RemoteFoundationModels/actions/workflows/ci.yml)
[![Swift Version Compatibility](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fgaojian1123%2FRemoteFoundationModels%2Fbadge%3Ftype%3Dswift-versions)](https://swiftpackageindex.com/gaojian1123/RemoteFoundationModels)
[![Platform Compatibility](https://img.shields.io/endpoint?url=https%3A%2F%2Fswiftpackageindex.com%2Fapi%2Fpackages%2Fgaojian1123%2FRemoteFoundationModels%2Fbadge%3Ftype%3Dplatforms)](https://swiftpackageindex.com/gaojian1123/RemoteFoundationModels)
[![DocC Documentation](https://img.shields.io/badge/DocC-Documentation-blue)](https://swiftpackageindex.com/gaojian1123/RemoteFoundationModels/documentation)
[![Latest Release](https://img.shields.io/github/v/release/gaojian1123/RemoteFoundationModels)](https://github.com/gaojian1123/RemoteFoundationModels/releases)
[![License](https://img.shields.io/github/license/gaojian1123/RemoteFoundationModels)](LICENSE)

English | [简体中文](README.zh-CN.md)

Use Apple's `LanguageModelSession` with official OpenAI and Google Gemini APIs, plus OpenRouter, Azure OpenAI, DeepSeek, Ollama, vLLM, and custom OpenAI-compatible gateways.

Each adapter conforms to `FoundationModels.LanguageModel` and supports streaming, `@Generable` structured output, tool calling, reasoning, and image and file attachments. The package has no external dependencies and imports neither `UIKit` nor `AppKit`.

## Products

The package provides two SwiftPM library products built on the same shared core types and non-generic OpenAI model types (`OpenAIResponsesModel` and `OpenAIChatCompletionsModel`):

| Product | Use for |
| --- | --- |
| `RemoteFoundationModels` | Official OpenAI Responses, OpenAI Chat Completions, and Google Gemini Interactions (including reverse proxies serving the official wire contracts). |
| `RemoteFoundationModelsOpenAICompatible` | Third-party and local OpenAI-compatible gateways—OpenRouter, Azure OpenAI, DeepSeek, Ollama, vLLM, Meta Responses, Gemini's OpenAI-compatible route, and custom gateways—without depending on Gemini. |

## Installation

**Requirements:** Swift 6.4+ · Xcode 27.0+ (27.3+ for tvOS) · iOS 27.0+ · macOS 27.0+ · tvOS 27.0+ · visionOS 27.0+ · watchOS 27.0+

**Xcode:** Choose **File → Add Package Dependencies...**, enter `https://github.com/gaojian1123/RemoteFoundationModels.git`, select **Branch** (`main`), and add `RemoteFoundationModels`, `RemoteFoundationModelsOpenAICompatible`, or both to your target.

**Swift Package Manager:** Add the package and link the product(s) your target needs in `Package.swift`:

```swift
dependencies: [
  .package(url: "https://github.com/gaojian1123/RemoteFoundationModels.git", branch: "main"),
],
targets: [
  .target(
    name: "MyApp",
    dependencies: [
      .product(name: "RemoteFoundationModels", package: "RemoteFoundationModels"),
      // Optional: add for OpenRouter, Azure OpenAI, DeepSeek, Ollama, vLLM, and custom gateways.
      .product(name: "RemoteFoundationModelsOpenAICompatible", package: "RemoteFoundationModels"),
    ]
  ),
]
```

These examples track `main` and may use unreleased APIs. For a [release](https://github.com/gaojian1123/RemoteFoundationModels/releases), follow the README at its tag. Before `1.0`, minor releases can break source compatibility, so choose **Up to Next Minor Version** or replace `branch: "main"` with `.upToNextMinor(from: "<version>")`.

## Quick Start

### Official OpenAI & Google Gemini (`RemoteFoundationModels`)

For OpenAI Responses, supply your API key as `apiKey` and choose a model ID available to your account:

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

To stream the answer instead, replace the last two lines with:

```swift
for try await snapshot in session.streamResponse(to: prompt) {
  print(snapshot.content)
}
```

For **OpenAI Chat Completions**, reuse `openAI` and replace just the `model` declaration:

```swift
let model = OpenAIChatCompletionsModel(id: "gpt-6-luna", endpoint: openAI)
```

For **Google Gemini Interactions**, replace both the `openAI` and `model` declarations:

```swift
let model = GeminiInteractionsModel(
  id: "gemini-3.5-flash-lite",
  endpoint: .gemini(authentication: .apiKey(geminiKey))
)
```

### OpenRouter & Third-Party Gateways (`RemoteFoundationModelsOpenAICompatible`)

Import `RemoteFoundationModelsOpenAICompatible` to configure OpenRouter, Azure OpenAI, DeepSeek, Ollama, vLLM, or custom gateways using the exact same concrete `OpenAIResponsesModel` and `OpenAIChatCompletionsModel` types:

```swift
import FoundationModels
import RemoteFoundationModelsOpenAICompatible

// OpenRouter with provider routing preferences and response metadata observation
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

// Azure OpenAI, DeepSeek, and local Ollama / vLLM presets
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
> The configured server receives prompts, retained history, tool results, and attachments. Your app decides what to send, save, and log. Keep transcripts separate by account and tenant; replay metadata can contain full URLs with temporary tokens. Keep long-lived API keys on your backend and [use short-lived proxy tokens](Sources/RemoteFoundationModels/Documentation.docc/AuthenticationAndTransport.md#authentication).

## DocC Guides

### `RemoteFoundationModels` (Official OpenAI & Gemini)

- [Protocols and endpoints](Sources/RemoteFoundationModels/Documentation.docc/ChoosingAProtocol.md): official OpenAI and Gemini adapters, reverse proxies, model capabilities, and discovery.
- [Structured output and tools](Sources/RemoteFoundationModels/Documentation.docc/StructuredOutputAndTools.md): `@Guide` validation, `Tool` examples, schema encoding, and reasoning replay.
- [Data entries and hosted tools](Sources/RemoteFoundationModels/Documentation.docc/DataEntriesAndHostedTools.md): generated images, audio, citations, hosted built-in tools, and per-turn `TurnControls` on OS 27.2+ (Xcode 27.2+).
- [Images and files](Sources/RemoteFoundationModels/Documentation.docc/ImageAndFileAttachments.md): customize the adapter's file and audio input presets on OS 27.2+ (Xcode 27.2+), or pass `support: .default` to disable non-image files.
- [Authentication and transport](Sources/RemoteFoundationModels/Documentation.docc/AuthenticationAndTransport.md): credentials, privacy, token usage, and custom networking.
- [Errors and retries](Sources/RemoteFoundationModels/Documentation.docc/ErrorHandlingAndRetries.md): rate limits, quota exhaustion, timeouts, and interrupted streams.

### `RemoteFoundationModelsOpenAICompatible` (OpenRouter & Third-Party Gateways)

- [OpenRouter routing, fallbacks, and metadata](Sources/RemoteFoundationModelsOpenAICompatible/Documentation.docc/OpenRouterGuide.md): regional endpoints, attribution headers, provider preferences, routing variants, cross-model fallbacks, cost/provider/served-model observation, and reasoning replay safety.
- [Third-party gateways and presets](Sources/RemoteFoundationModelsOpenAICompatible/Documentation.docc/ThirdPartyGateways.md): Azure OpenAI (classic deployment & GA v1), DeepSeek, Ollama, vLLM, Meta Responses, Gemini's OpenAI-compatible endpoint, and generic `.compatible(...)` wire and schema variations.

[Browse the API reference for both products on Swift Package Index](https://swiftpackageindex.com/gaojian1123/RemoteFoundationModels/documentation).

## Contributing

See [CONTRIBUTING.md](CONTRIBUTING.md) for [local checks](CONTRIBUTING.md#verification) and [opt-in live smoke tests](CONTRIBUTING.md#live-smoke-tests).

[Architecture decisions](docs/adr/) · [Glossary](GLOSSARY.md) · [Security policy](SECURITY.md) · [Code of conduct](CODE_OF_CONDUCT.md)

## License

Copyright 2026 Jian Gao. Licensed under the [Apache License, Version 2.0](LICENSE).
