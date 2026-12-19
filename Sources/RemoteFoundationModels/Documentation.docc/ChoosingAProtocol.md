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

Create a ``RemoteEndpoint`` with an explicit `baseURL`. Use ``RemoteEndpoint/openAIBaseURL`` or ``RemoteEndpoint/geminiBaseURL`` for an official service. Discovery and inference resolve their own paths from that address without duplicating version or endpoint segments:

- **OpenAI adapters and discovery** recognize existing version or stage segments (`v1`, `v1.0`, `v2`, `v1beta`, `openai`, `beta`, `compatible-mode`) and append `/v1` only when none is present. Passing an already-resolved path ending in `/chat/completions`, `/responses`, or `/models` is also accepted cleanly.
- **Gemini Interactions and native discovery** strip trailing `/interactions`, `/openai`, or `/models` suffixes, reuse an explicit version segment if already present in `baseURL`, and otherwise append ``GeminiInteractionsModel/Options/apiVersion`` (default ``GeminiAPIVersion/v1beta``). Both preserve routing queries. Discovery manages `pageSize` and `pageToken` itself.

Discovery and inference recognize percent-encoded unreserved characters, so `/%76%31/%72esponses` resolves like `/v1/responses`. An encoded slash (`%2F`) stays inside its path segment.

Inspect ``OpenAIResponsesModel/endpointURL``, ``OpenAIChatCompletionsModel/endpointURL``, or ``GeminiInteractionsModel/endpointURL`` to verify the resolved target URL. Invalid non-HTTP(S) or hostless URLs throw ``RemoteModelError/incompatibleEndpoint(statusCode:providerCode:message:)`` when initializing the executor or starting a turn.

### Local and OpenAI-Compatible Chat Completions Servers

Local inference servers and third-party gateways sometimes differ from official OpenAI Chat Completions defaults (for example, rejecting `max_completion_tokens`, `stream_options`, or strict tool schemas). Configure those differences explicitly with ``OpenAIChatCompletionsModel/Options``:

```swift
let local = RemoteEndpoint(baseURL: URL(string: "http://localhost:11434/v1")!, authentication: .none)
let localModel = OpenAIChatCompletionsModel(
  id: "qwen3:8b",
  endpoint: local,
  options: .init(
    schemaEncoding: .portable,
    usesStrictToolSchemas: false,
    usesLegacyMaxTokens: true,
    includesStreamUsage: false
  )
)
```

For gateways requiring a custom authentication header (such as Azure OpenAI's `api-key`), use ``RemoteAuthentication/headers(provider:)``:

```swift
let azure = RemoteEndpoint(
  baseURL: azureDeploymentBaseURL,
  authentication: .headers { ["api-key": try await secretStore.loadAzureKey()] }
)
let azureModel = OpenAIChatCompletionsModel(id: "gpt-4.1", endpoint: azure)
```

### Stateless Responses Gateways (OpenRouter, Ollama, vLLM)

``OpenAIResponsesModel`` always sends `"store": false` and never emits `previous_response_id` or `conversation`. When targeting third-party or local Responses gateways, disable encrypted reasoning inclusion, replayed item IDs, or strict tool schemas as needed via ``OpenAIResponsesModel/Options``:

```swift
let openRouter = OpenAIResponsesModel(
  id: "openai/gpt-5-mini",
  endpoint: .init(baseURL: URL(string: "https://openrouter.ai/api/v1")!, authentication: .apiKey(openRouterKey)),
  options: .init(
    includesEncryptedReasoning: false,
    replaysItemIDs: false
  )
)

let ollama = OpenAIResponsesModel(
  id: "qwen3:8b",
  endpoint: .init(baseURL: URL(string: "http://localhost:11434/v1")!, authentication: .none),
  options: .init(
    includesEncryptedReasoning: false,
    replaysItemIDs: false,
    usesStrictToolSchemas: false
  )
)

let vllm = OpenAIResponsesModel(
  id: "Qwen/Qwen3-8B",
  endpoint: .init(baseURL: URL(string: "http://localhost:8000/v1")!, authentication: .none),
  options: .init(
    includesEncryptedReasoning: false,
    replaysItemIDs: false
  )
)
```

> Note: Offline unit tests verify endpoint resolution, stateless `"store": false` payloads, explicit static wire options, and tool `call_id` round-trips, but do not certify live third-party gateway behavior or full Open Responses conformance. Verify against your live server using the gated `ResponsesGatewayLiveSmokeTests` suite (`RFM_LIVE_TESTS=1`, `RFM_LIVE_RESPONSES_BASE_URL`, `RFM_LIVE_RESPONSES_MODEL`, and optional `RFM_LIVE_RESPONSES_API_KEY`).

### Gemini Interactions Options

Pass ``RemoteEndpoint/geminiBaseURL`` (`https://generativelanguage.googleapis.com`) for Google's official endpoint; ``GeminiInteractionsModel/Options/apiVersion`` defaults to ``GeminiAPIVersion/v1beta``. Key protocol switches on ``GeminiInteractionsModel/Options`` include:

- ``GeminiInteractionsModel/Options/cacheControl`` (``GeminiInteractionsModel/ImplicitCacheControl``): defaults to `.providerDefault`; set `.off` to emit `"cache_control": "off"`.
- ``GeminiInteractionsModel/Options/thinkingSummaries`` controls summary emission. Set reasoning strength on each turn with `ContextOptions.reasoningLevel`; when unset, the adapter omits `thinking_level`.
- ``GeminiInteractionsModel/Options/sendsDeprecatedSamplingParameters``: defaults to `false` (omitting `temperature`, `top_p`, and `top_k`); enable only for legacy Gemini 2.5 models.
- ``GeminiInteractionsModel/Options/maxContinuations``: bounds automatic intra-turn `requires_continuation` hops (default `4`; set `0` to disable).

### Dynamic Model Discovery

If your app needs a model picker, call ``RemoteEndpoint/listModels(for:requestTimeout:retryPolicy:maxPages:)`` on the same endpoint you use for inference. Relative pagination links resolve against the final page URL after redirects. Only same-origin links are followed. Same-path links retain configured routing parameters that the link does not override. Skip discovery when you already know the model identifier.

```swift
let openAI = RemoteEndpoint(baseURL: RemoteEndpoint.openAIBaseURL, authentication: .apiKey(openAIKey))
let openAIModels = try await openAI.listModels(for: .openAICompatible)
let gemini = RemoteEndpoint(baseURL: RemoteEndpoint.geminiBaseURL, authentication: .apiKey(geminiKey))
let geminiModels = try await gemini.listModels(for: .geminiNative(apiVersion: .v1beta), maxPages: 5)
```

Pass the selected ``DiscoveredModel/id``, not its display name, to the model initializer. A `models/` prefix is removed only from native Gemini resource names, not OpenAI-compatible IDs. The directory can also report ownership, context and output limits, and optional support for vision, tools, structured output, and reasoning. Missing capability information stays `nil`, not `false`. These hints never override the `capabilities` you declare when creating a model. For an application-specific directory, supply identifiers from your own catalog.
