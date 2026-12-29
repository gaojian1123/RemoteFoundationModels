# ``RemoteFoundationModelsOpenAICompatible``

@Metadata {
  @PageImage(
    purpose: icon,
    source: "icon",
    alt: "RemoteFoundationModelsOpenAICompatible icon"
  )
  @PageImage(
    purpose: card,
    source: "icon",
    alt: "RemoteFoundationModelsOpenAICompatible icon"
  )
}

Third-party OpenAI-compatible gateway and OpenRouter extensions for ``OpenAIChatCompletionsModel``, ``OpenAIResponsesModel``, and ``RemoteEndpoint``.

## Overview

`RemoteFoundationModelsOpenAICompatible` is the opt-in library product for connecting Apple's OS 27 `LanguageModelSession` to third-party and local OpenAI-compatible gateways without pulling in Gemini:

- **OpenRouter (``OpenRouterEndpoint``)**: regional endpoints (global, EU, US), `HTTP-Referer` and `X-OpenRouter-Title` attribution headers, typed upstream provider routing preferences, `:nitro` / `:floor` / `:exacto` variant helpers, `openrouter/auto` and `openrouter/free` router aliases, cross-model `models` / `fallbacks`, single-pass cost/provider/served-model metadata observation, and served-model canonical-origin reasoning replay safety.
- **Built-in gateway endpoints and presets**: ``DeepSeekEndpoint``, local or hosted ``OllamaEndpoint``, and ``VLLMEndpoint``.
- **Generic `compatibleChatModel` / `compatibleResponsesModel` gateways on ``OpenAIEndpoint``**: explicit wire variations for legacy `max_tokens`, optional `stream_options`, incremental `<think>` / `<thinking>` splitting, Chat Completions reasoning dialects (`reasoning_content`, `reasoning`, Gemini `extra_content.google.thought_signature`), Meta Responses `requestsEncryptedReasoning`, `descriptionHints` constraint encoding, and bare strict non-object roots—all with zero runtime host sniffing or HTTP 400 fallback, and full local validation against the original `GenerationSchema`.

Instead of introducing separate per-vendor model classes or generic model parameters, `RemoteFoundationModelsOpenAICompatible` binds each vendor to a distinct ``OpenAICompatibleAPI`` tag on ``RemoteEndpoint`` (``OpenRouterEndpoint``, ``DeepSeekEndpoint``, ``OllamaEndpoint``, and ``VLLMEndpoint``) so cross-vendor mismatches fail at compile time, while every endpoint factory returns the exact same concrete ``OpenAIResponsesModel`` or ``OpenAIChatCompletionsModel`` type configured through a single preset-preserving `configure` `inout` closure over `@dynamicMemberLookup` configuration containers (``CompatibleModelConfiguration`` and ``OpenRouterModelConfiguration``). Official and gateway-configured OpenAI models share the same types, transcripts, ``ModelSupport``, `DataEntryRepresentable` payloads, ``RemoteTokenUsage``, and ``RemoteModelError`` taxonomy.

> Tip: For official OpenAI and Google Gemini APIs (including reverse proxies serving official wire contracts), link the `RemoteFoundationModels` library product. You can link both products in the same target with zero friction.

### Quick Start

```swift
import FoundationModels
import RemoteFoundationModelsOpenAICompatible

// OpenRouter with provider routing and single-pass cost/provider observation
let openRouter = RemoteEndpoint.openRouter(
  region: .global,
  authentication: .apiKey(openRouterKey),
  referer: "https://myapp.example",
  title: "MyApp"
)
let openRouterModel = openRouter.responsesModel(
  id: OpenRouterRoutingVariant.nitro.applying(to: "openai/gpt-6.2-sol")
) {
  $0.openRouter.provider = .init(zdr: true, sort: .latency)
  $0.responseMetadataObserver = { metadata in
    print("Served \(metadata.servedModelID ?? "-") via \(metadata.provider ?? "-"): \(metadata.billedCost ?? 0)")
  }
}

// DeepSeek thinking mode & local Ollama
let deepSeek = RemoteEndpoint.deepSeek(authentication: .apiKey(deepSeekKey))
let deepSeekModel = deepSeek.chatModel(id: "deepseek-flash")
let ollamaModel = RemoteEndpoint.ollama().chatModel(id: "qwen3:8b")
```

All three values above have concrete type ``OpenAIResponsesModel`` or ``OpenAIChatCompletionsModel`` and work directly with `LanguageModelSession`.

## Topics

### Guides

- <doc:OpenRouterGuide>
- <doc:ThirdPartyGateways>

### 简体中文

- <doc:ChineseGatewayGuide>

### Vendor Endpoints and API Tags

- ``OpenAICompatibleAPI``
- ``OpenRouterAPI``
- ``OpenRouterEndpoint``
- ``DeepSeekAPI``
- ``DeepSeekEndpoint``
- ``OllamaAPI``
- ``OllamaEndpoint``
- ``VLLMAPI``
- ``VLLMEndpoint``

### OpenRouter Routing and Metadata

- ``OpenRouterModelConfiguration``
- ``OpenRouterRegion``
- ``OpenRouterOptions``
- ``OpenRouterOptions/ReasoningReplay``
- ``OpenRouterProviderPreferences``
- ``OpenRouterProviderPreferences/DataCollection``
- ``OpenRouterProviderPreferences/Quantization``
- ``OpenRouterProviderPreferences/Sort``
- ``OpenRouterProviderPreferences/Sort/Strategy``
- ``OpenRouterProviderPreferences/Sort/Partition``
- ``OpenRouterPerformanceThreshold``
- ``OpenRouterPercentileCutoffs``
- ``OpenRouterMaxPrice``
- ``OpenRouterRoutingVariant``
- ``OpenRouterRouter``
- ``OpenRouterModelID``
- ``OpenRouterResponseMetadata``
- ``OpenRouterResponseMetadataObserver``

### Gateway Options and Presets

- ``CompatibleModelConfiguration``
- ``OpenAICompatibleSchemaOptions``
- ``OpenAICompatibleSchemaOptions/ConstraintEncoding``
- ``OpenAIChatCompletionsModel/CompatibleOptions``
- ``OpenAIChatCompletionsModel/CompatibleOptions/ReasoningDialect``
- ``OpenAIChatCompletionsModel/CompatibleOptions/ReasoningReplay``
- ``OpenAIResponsesModel/CompatibleOptions``

### OpenAI Models and Shared Core Types

- ``OpenAIResponsesModel``
- ``OpenAIResponsesModel/Options``
- ``OpenAIResponsesModel/HostedTool``
- ``OpenAIResponsesModel/TurnControls``
- ``OpenAIChatCompletionsModel``
- ``OpenAIChatCompletionsModel/Options``
- ``OpenAIChatCompletionsModel/TurnControls``
- ``RemoteEndpoint``
- ``OpenAIEndpoint``
- ``OpenAICompatible``
- ``RemoteAuthentication``
- ``DiscoveredModel``
- ``ModelSupport``
- ``RemoteModelConfiguration``
- ``ExecutionPolicy``
- ``ReasoningReplayScope``
- ``OpenAIStructuredOutput``
- ``OpenAIJSONSchemaOptions``
- ``OpenAIToolOptions``
- ``GeneratedImage``
- ``GeneratedAudio``
- ``ResponseCitations``
- ``HostedToolOutput``
- ``DataEntryDecodingError``
- ``ImageEncoding``
- ``PromptFile``
- ``RemoteTokenUsage``
- ``TokenUsageObserver``
- ``RemoteModelError``
- ``RetryPolicy``
- ``HTTPTransport``
- ``HTTPTransports``
- ``HTTPRequest``
- ``HTTPResponse``
- ``HTTPHeaders``
