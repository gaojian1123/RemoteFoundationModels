# Choosing a Protocol and Configuring Endpoints

Choose an official protocol family, configure the endpoint prefix, declare model capabilities, and discover available models.

## Overview

`RemoteFoundationModels` provides three stateless `LanguageModel` adapters covering official OpenAI and Google Gemini remote inference wire protocols:

| Adapter | Endpoint | Default Auth Header | Typical Targets |
| --- | --- | --- | --- |
| ``OpenAIResponsesModel`` | `POST .../responses` | `Authorization: Bearer` | Official OpenAI Responses API (and reverse proxies serving the official contract) |
| ``OpenAIChatCompletionsModel`` | `POST .../chat/completions` | `Authorization: Bearer` | Official OpenAI Chat Completions API (and reverse proxies serving the official contract) |
| ``GeminiInteractionsModel`` | `POST .../{version}/interactions` | `x-goog-api-key` | Official Google Gemini native Interactions `steps` SSE API |

The generic parameter of ``RemoteEndpoint`` identifies a protocol family (or vendor dialect tag), not an arbitrary host. Swift infers the type from the factory. For stored properties and return types use ``OpenAIEndpoint`` (`RemoteEndpoint<OpenAIAPI>`) or ``GeminiEndpoint`` (`RemoteEndpoint<GeminiAPI>`). Call ``RemoteEndpoint/chatModel(id:support:configure:)-(_,_,(RemoteModelConfiguration<OpenAIChatCompletionsModel.Options>)->Void)`` or ``RemoteEndpoint/responsesModel(id:support:hostedTools:configure:)-(_,_,_,(RemoteModelConfiguration<OpenAIResponsesModel.Options>)->Void)`` on an ``OpenAIEndpoint``, and ``RemoteEndpoint/interactionsModel(id:support:hostedTools:configure:)`` on a ``GeminiEndpoint`` so mismatched protocols fail at compile time.

> Note: For third-party or local OpenAI-compatible gateways—including OpenRouter, DeepSeek, Ollama, vLLM, Meta Responses, and Gemini's OpenAI-compatible route—see <doc:OpenRouterGuide> and <doc:ThirdPartyGateways>. They provide distinct ``OpenAICompatibleAPI`` vendor endpoints (``OpenRouterEndpoint``, ``DeepSeekEndpoint``, ``OllamaEndpoint``, ``VLLMEndpoint``) and explicit wire variations while returning the same concrete ``OpenAIChatCompletionsModel`` and ``OpenAIResponsesModel`` types. Endpoints serving the official OpenAI v1 wire contract (such as Azure OpenAI v1 `https://<resource>.openai.azure.com/openai/v1`) connect directly through ``RemoteEndpoint/openAI(baseURL:authentication:extraHeaders:transport:)``.

```swift
let openAI = RemoteEndpoint.openAI(authentication: .apiKey(openAIKey))
let chat = openAI.chatModel(id: chatID)
let responses = openAI.responsesModel(id: responsesID)

let gemini = RemoteEndpoint.gemini(apiVersion: .v1, authentication: .apiKey(geminiKey))
let interactions = gemini.interactionsModel(id: geminiID)
```

### Declare model capabilities

Each endpoint model factory defaults to its dialect's ``ModelSupport`` preset: ``ModelSupport/openAIChatCompletions``, ``ModelSupport/openAIResponses``, or ``ModelSupport/geminiInteractions``. All three declare `[.vision, .guidedGeneration, .reasoning, .toolCalling]` but use different file inputs. Passing `support` replaces the preset, including both sets. For example, a text model that supports only tool calling and no files can use:

```swift
let textModel = openAI.responsesModel(
  id: textModelID,
  support: .init(capabilities: [.toolCalling])
)
```

`.vision` covers native images and image data. To change capabilities while retaining the preset's ``ModelSupport/fileInputs``, copy the preset and edit its ``ModelSupport/capabilities``. See <doc:ImageAndFileAttachments> for file defaults and tool result restrictions.

Configure protocol options and ``TokenUsageObserver`` inside the single `configure` trailing `inout` closure, which receives a ``RemoteModelConfiguration`` seeded with the dialect's default options and preserves any fields you don't touch. Because ``RemoteModelConfiguration``, ``CompatibleModelConfiguration``, and ``OpenRouter/ModelConfiguration`` all conform to ``RemoteModelConfigurable``, mutable properties on `options` are forwarded via `@dynamicMemberLookup`—allowing direct mutations like `$0.execution` or `$0.imageEncoding` alongside `$0.tokenUsageObserver`, whole-value `$0.options` assignment, and shared generic multi-vendor configuration helpers. This model omits reasoning, accepts UTF-8 files and PDFs on OS 27.2+, encodes images as PNG, and disables automatic retries:

```swift
let support = ModelSupport(
  capabilities: [.vision, .guidedGeneration, .toolCalling],
  fileInputs: [.utf8Text, .document(.pdf)]
)
let execution = ExecutionPolicy(requestTimeout: .seconds(90), retryPolicy: .disabled)
let model = openAI.responsesModel(id: responsesID, support: support) {
  $0.execution = execution
  $0.imageEncoding = .losslessPNG
}
```

The executor captures both `support` and `options` when configured. Supplying another model at execution time cannot override them. Both sets in ``ModelSupport`` participate in executor identity, independent of element order.

### Supply an opaque path prefix

Omit `baseURL` to use the official endpoint without `try`, including when selecting a Gemini version. Passing `baseURL` explicitly selects the throwing overload, even if the URL happens to be the official address. It requires an HTTP(S) address with a host and throws ``RemoteModelError/invalidConfiguration(message:)`` at creation, before credentials are resolved.

The factories join paths at a slash, preserve encoded path components and routing queries, and drop the fragment. They **never** infer a version from a host or path, or remove a version or operation suffix.

- **OpenAI-compatible**: The default prefix is `https://api.openai.com/v1`. Any custom `baseURL` replaces that entire prefix. The adapter appends only `models`, `responses`, or `chat/completions`.
- **Native Gemini**: The default root is `https://generativelanguage.googleapis.com`. Choose a supported ``GeminiAPIVersion`` (`.v1beta` by default or `.v1`) for both discovery and inference. Even for a proxy, the endpoint appends that version to `baseURL`, then `models` or `interactions`.

| Supplied prefix | Operation | Resulting path and query |
| --- | --- | --- |
| `https://example.test` | Chat | `/chat/completions` |
| `https://example.test/team/v1/` | Responses | `/team/v1/responses` |
| `https://example.test/tenant//` | Responses | `/tenant//responses` |
| `https://example.test/v1/responses` | Responses | `/v1/responses/responses` |
| `https://example.test/a%2Fb?tenant=A%2BB` | Gemini discovery, `.v1` | `/a%2Fb/v1/models?tenant=A%2BB&pageSize=1000` |
| `https://example.test/proxy/v1` | Gemini Interactions, `.v1beta` | `/proxy/v1/v1beta/interactions` |

Inspect the model's nonthrowing `baseURL` and `endpointURL` (plus `apiVersion` on ``GeminiInteractionsModel``) before deploying. A prefix ending in `responses`, `models` or `v1` can be a legitimate proxy address and doesn't cause a configuration error.

### Reverse Proxies and Third-Party Gateways

For corporate reverse proxies or OpenAI v1-conformant services (such as Azure OpenAI v1 `https://<resource>.openai.azure.com/openai/v1`) serving the official OpenAI or Gemini wire contract, pass the full API prefix to `baseURL` on ``RemoteEndpoint/openAI(baseURL:authentication:extraHeaders:transport:)`` or ``RemoteEndpoint/gemini(baseURL:apiVersion:authentication:extraHeaders:transport:)``—use `.apiKey(_:)` for Bearer keys, or `.headers(...)` for `api-key` or Microsoft Entra ID tokens. For third-party gateways with non-official wire variations (such as OpenRouter, DeepSeek, Ollama, vLLM, or Meta Responses), use the vendor endpoints and `compatibleChatModel` / `compatibleResponsesModel` factories described in <doc:OpenRouterGuide> and <doc:ThirdPartyGateways>.

```swift
let proxy = try RemoteEndpoint.openAI(baseURL: proxyAPIPrefix, authentication: .apiKey(proxyKey))
let proxyChat = proxy.chatModel(id: chatID) {
  $0.tools.schema.strict = false
}
let proxyResponses = proxy.responsesModel(id: responsesID) {
  $0.tools.schema.strict = false
}
```

Neither OpenAI protocol supports top-K sampling (`.random(top:seed:)`). Omit `samplingMode` or use `.random(probabilityThreshold: 0.9)` for top-P. Only Chat Completions accepts a seed with top-P, up to `Int64.max`. Both adapters reject unsupported requests with ``RemoteModelError/invalidRequest(message:)`` before credential lookup or HTTP. They don't convert top-K to top-P, drop a seed or clamp it to a different value.

Sampling temperatures and probability thresholds must be finite JSON numbers. The official
[Chat Completions](https://developers.openai.com/api/reference/resources/chat/subresources/completions/methods/create)
and [Responses](https://developers.openai.com/api/reference/resources/responses/methods/create)
adapters also require `temperature` in `0...2` and `top_p` in `0...1`. Individual models may
impose tighter limits. Explicit gateway dialects leave numeric ranges to the endpoint.

For proxies requiring a custom authentication header, use ``RemoteAuthentication/headers(provider:)``:

```swift
let customAuth = try RemoteEndpoint.openAI(
  baseURL: proxyAPIPrefix,
  authentication: .headers { ["x-proxy-token": try await secretStore.loadProxyToken()] }
)
let customAuthModel = customAuth.chatModel(id: chatID)
```

``OpenAIResponsesModel`` always sends `"store": false` and never emits `previous_response_id` or `conversation`. [OpenAI](https://developers.openai.com/api/docs/guides/reasoning#preserve-reasoning-without-stored-responses) returns encrypted reasoning items by default in stateless mode, and ``OpenAIResponsesModel/Options/reasoningScope`` selects which same-origin items to replay.

### Gemini Interactions Options

Set reasoning effort for an individual turn with `ContextOptions`. When you omit `reasoningLevel`, the adapter omits `thinking_level`.

```swift
let session = LanguageModelSession(model: interactions)
let response = try await session.respond(
  to: Prompt("Explain structured concurrency in one paragraph."),
  contextOptions: ContextOptions(reasoningLevel: .moderate)
)
```

- ``GeminiInteractionsModel/Options/cacheWrites`` defaults to `.providerDefault`; `.off` requests no new implicit cache writes, not removal of existing entries or disabling cached reads.
- ``GeminiInteractionsModel/Options/thinkingSummaries`` controls summary emission independently of reasoning effort.
- ``GeminiInteractionsModel/Options/functionCallArguments`` defaults to `.providerDefault`. Selecting ``GeminiInteractionsModel/FunctionCallArguments/streaming`` ([argument streaming](https://aistudio.google.com/docs/function-calling#stream-function-call-arguments)) currently requires a `v1beta` Gemini endpoint and a supporting model; selecting it on `v1` fails at executor creation with ``RemoteModelError/invalidConfiguration(message:)``. With no active functions the adapter omits the field, even on `v1beta`.
- ``GeminiInteractionsModel/Options/responseFormats`` controls default output formats. PNG and 8K image output require `.v1beta`, including when requested through [turn controls](doc:DataEntriesAndHostedTools#Override-Gemini-output-formats-for-one-turn).
- ``GeminiInteractionsModel/Options/maxContinuations``: bounds automatic intra-turn `requires_continuation` hops (default `4`; set `0` to disable).

Setting `temperature` or `samplingMode` explicitly, including greedy or random modes, throws ``RemoteModelError/invalidRequest(message:)`` before credential lookup or network I/O. This adapter policy avoids silently changing the caller's intent on models that [ignore or reject sampling parameters](https://aistudio.google.com/docs/whats-new-gemini-3.6#sampling-parameter-deprecation). You can still set `maximumResponseTokens`, `toolCallingMode`, and `ContextOptions.reasoningLevel`.

### Dynamic Model Discovery

For a model picker, call ``RemoteEndpoint/listModels(requestTimeout:retryPolicy:maxPages:)`` on the same endpoint you use for inference. Skip discovery when you already know the model identifier.

```swift
let openAIModels = try await openAI.listModels()
let geminiModels = try await gemini.listModels(maxPages: 5)
```

Each lookup reads up to 20 pages by default. The timeout and retry policy apply per page, independently of inference settings. Relative pagination links resolve against the final page URL after redirects. Only same-origin links are followed. Same-path links retain configured routing parameters that the link does not override.

Pass the selected ``DiscoveredModel/id``, not its display name, to the endpoint's model factory. A `models/` prefix is removed only from native Gemini resource names, not OpenAI-compatible IDs. The directory can also report ownership, context and output limits, and optional support for vision, tools, structured output, and reasoning. Missing capability information stays `nil`, not `false`. These hints never set the model's `support` automatically. For an application-specific directory, supply identifiers from your own catalog.
