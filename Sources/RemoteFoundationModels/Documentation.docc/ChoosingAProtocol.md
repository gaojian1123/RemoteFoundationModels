# Choosing a Protocol and Configuring Gateways

Select the right wire protocol adapter, understand smart endpoint URL normalization, configure explicit static options for third-party or local servers, and discover remote models dynamically.

## Overview

`RemoteFoundationModels` provides three stateless `LanguageModel` adapters covering the major remote inference wire protocols:

| Adapter | Endpoint | Default Auth Header | Typical Targets |
| --- | --- | --- | --- |
| ``OpenAIResponsesModel`` | `POST .../responses` | `Authorization: Bearer` | Modern OpenAI models (`gpt-5`, reasoning models) and Responses-capable gateways |
| ``OpenAIChatCompletionsModel`` | `POST .../chat/completions` | `Authorization: Bearer` | OpenAI-compatible gateways and local servers (OpenRouter, Azure, Ollama, vLLM, LM Studio) |
| ``GeminiInteractionsModel`` | `POST .../{version}/interactions` | `x-goog-api-key` | Google Gemini models via the native Interactions `steps` SSE protocol |

Each adapter defaults strictly to its official specification without runtime HTTP 400 error-probing or shared mutable capability latches. When targeting non-standard gateways or local servers, configure wire differences explicitly up front via pure-value options.

### Endpoint URL Normalization

All three adapters require an explicit `baseURL` at initialization and expose official endpoint constants (``OpenAIResponsesModel/defaultBaseURL``, ``OpenAIChatCompletionsModel/defaultBaseURL``, and ``GeminiInteractionsModel/defaultBaseURL``). All adapters and ``ModelDiscoveryClient`` normalize `baseURL` without duplicating version or endpoint path segments:

- **OpenAI adapters and discovery** recognize existing version or stage segments (`v1`, `v1.0`, `v2`, `v1beta`, `openai`, `beta`, `compatible-mode`) and append `/v1` only when none is present. Passing an already-resolved path ending in `/chat/completions`, `/responses`, or `/models` is also accepted cleanly.
- **Gemini Interactions and native discovery** strip trailing `/interactions`, `/openai`, or `/models` suffixes, reuse an explicit version segment if already present in `baseURL`, and otherwise append ``GeminiInteractionsOptions/apiVersion`` (default ``GeminiAPIVersion/v1beta``).

Inspect ``OpenAIResponsesModel/endpointURL``, ``OpenAIChatCompletionsModel/endpointURL``, or ``GeminiInteractionsModel/endpointURL`` to verify the resolved target URL. Invalid non-HTTP(S) or hostless URLs throw ``RemoteModelError/incompatibleEndpoint(statusCode:providerCode:message:)`` when initializing the executor or starting a turn.

### Local and OpenAI-Compatible Chat Completions Servers

Local inference servers and third-party gateways sometimes differ from official OpenAI Chat Completions defaults (for example, rejecting `max_completion_tokens`, `stream_options`, or strict tool schemas). Configure those differences explicitly with ``OpenAIChatCompletionsOptions``:

```swift
let localModel = OpenAIChatCompletionsModel(
  baseURL: URL(string: "http://localhost:11434/v1")!,
  modelID: "qwen3:8b",
  authentication: .none,
  options: OpenAIChatCompletionsOptions(
    schemaEncoding: .portable,
    usesStrictToolSchemas: false,
    usesLegacyMaxTokens: true,
    includesStreamUsage: false
  )
)
```

For gateways requiring a custom authentication header (such as Azure OpenAI's `api-key`), pair the adapter with ``RemoteAuthentication/header(name:valueProvider:)``:

```swift
let azureModel = OpenAIChatCompletionsModel(
  baseURL: azureDeploymentBaseURL,
  modelID: "gpt-4.1",
  authentication: .header(name: "api-key") {
    try await secretStore.loadAzureKey()
  }
)
```

### Stateless Responses Gateways (OpenRouter, Ollama, vLLM)

``OpenAIResponsesModel`` defaults to ``ServerStoragePolicy/notStored`` (`"store": false`) and never emits `previous_response_id` or `conversation`. When targeting third-party or local Responses gateways, disable encrypted reasoning inclusion, replayed item IDs, or strict tool schemas as needed via ``OpenAIResponsesOptions``:

```swift
let openRouter = OpenAIResponsesModel(
  baseURL: URL(string: "https://openrouter.ai/api/v1")!,
  modelID: "openai/gpt-5-mini",
  authentication: .apiKey(openRouterKey),
  options: OpenAIResponsesOptions(
    includesEncryptedReasoning: false,
    replaysItemIDs: false
  )
)

let ollama = OpenAIResponsesModel(
  baseURL: URL(string: "http://localhost:11434/v1")!,
  modelID: "qwen3:8b",
  authentication: .none,
  options: OpenAIResponsesOptions(
    includesEncryptedReasoning: false,
    replaysItemIDs: false,
    usesStrictToolSchemas: false
  )
)

let vllm = OpenAIResponsesModel(
  baseURL: URL(string: "http://localhost:8000/v1")!,
  modelID: "Qwen/Qwen3-8B",
  authentication: .none,
  options: OpenAIResponsesOptions(
    includesEncryptedReasoning: false,
    replaysItemIDs: false
  )
)
```

> Note: Offline unit tests verify endpoint resolution, stateless `"store": false` payloads, explicit static wire options, and tool `call_id` round-trips, but do not certify live third-party gateway behavior or full Open Responses conformance. Verify against your live server using the gated `ResponsesGatewayLiveSmokeTests` suite (`RFM_LIVE_TESTS=1`, `RFM_LIVE_RESPONSES_BASE_URL`, `RFM_LIVE_RESPONSES_MODEL`, and optional `RFM_LIVE_RESPONSES_API_KEY`).

### Gemini Interactions Options

Pass ``GeminiInteractionsModel/defaultBaseURL`` (`https://generativelanguage.googleapis.com`) for Google's official endpoint; ``GeminiInteractionsOptions/apiVersion`` defaults to ``GeminiAPIVersion/v1beta``. Key protocol switches on ``GeminiInteractionsOptions`` include:

- ``GeminiInteractionsOptions/cacheControl`` (``ImplicitCacheControl``): defaults to `.providerDefault`; set `.off` to emit `"cache_control": "off"`.
- ``GeminiInteractionsOptions/thinkingLevel`` (``GeminiThinkingLevel``) and ``GeminiInteractionsOptions/thinkingSummaries`` (``GeminiThinkingSummaries``): provide a fallback thinking budget when `ContextOptions.reasoningLevel` is unset and control summary emission.
- ``GeminiInteractionsOptions/sendsDeprecatedSamplingParameters``: defaults to `false` (omitting `temperature`, `top_p`, and `top_k`); enable only for legacy Gemini 2.5 models.
- ``GeminiInteractionsOptions/maxContinuations``: bounds automatic intra-turn `requires_continuation` hops (default `4`; set `0` to disable).

### Dynamic Model Discovery

Use ``ModelDiscoveryClient`` to enumerate models from OpenAI-compatible or Gemini native endpoints without hard-coding model catalogs:

```swift
let client = ModelDiscoveryClient()

let openAIModels = try await client.listModels(
  baseURL: OpenAIResponsesModel.defaultBaseURL,
  protocol: .openAICompatible,
  authentication: .apiKey(openAIKey)
)

let geminiModels = try await client.listModels(
  baseURL: GeminiInteractionsModel.defaultBaseURL,
  protocol: .geminiNative(apiVersion: .v1beta),
  authentication: .apiKey(geminiKey)
)
```

Every ``DiscoveredModel`` reports tri-state `Bool?` capability flags (``DiscoveredModel/supportsVision``, ``DiscoveredModel/supportsToolCalling``, ``DiscoveredModel/supportsStructuredOutput``, ``DiscoveredModel/supportsReasoning``) so absent provider metadata stays `nil` rather than guessing `false`, alongside ``DiscoveredModel/rawMetadata`` for vendor-specific inspection. For non-standard catalogs, supply a ``ModelDiscoveryCustomEndpoint`` with custom headers, ``ModelDiscoveryAuthStyle``, and an optional ``ModelDiscoveryPage`` parser.
