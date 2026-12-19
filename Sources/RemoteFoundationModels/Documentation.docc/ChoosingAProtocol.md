# Choosing a Protocol and Configuring Gateways

Choose a protocol family, migrate custom URL prefixes and configure model-specific behavior.

## Overview

`RemoteFoundationModels` provides three stateless `LanguageModel` adapters covering the major remote inference wire protocols:

| Adapter | Endpoint | Default Auth Header | Typical Targets |
| --- | --- | --- | --- |
| ``OpenAIResponsesModel`` | `POST .../responses` | `Authorization: Bearer` | Modern OpenAI models (`gpt-5`, reasoning models) and Responses-capable gateways |
| ``OpenAIChatCompletionsModel`` | `POST .../chat/completions` | `Authorization: Bearer` | OpenAI-compatible gateways and local servers (OpenRouter, Azure, Ollama, vLLM, LM Studio) |
| ``GeminiInteractionsModel`` | `POST .../{version}/interactions` | `x-goog-api-key` | Google Gemini models via the native Interactions `steps` SSE protocol |

The generic parameter of ``RemoteEndpoint`` identifies a protocol family, not a provider. Swift infers the type from the factory. For stored properties and return types use ``OpenAIEndpoint`` (`RemoteEndpoint<OpenAICompatible>`) or ``GeminiEndpoint`` (`RemoteEndpoint<GeminiNative>`). The two OpenAI models accept the former; native Interactions accepts only the latter. Even a Google-hosted **OpenAI-compatible** route uses the OpenAI factory.

```swift
let openAI = RemoteEndpoint.openAI(authentication: .apiKey(openAIKey))
let chat = OpenAIChatCompletionsModel(id: chatID, endpoint: openAI)
let responses = OpenAIResponsesModel(id: responsesID, endpoint: openAI)

let gemini = RemoteEndpoint.gemini(apiVersion: .v1, authentication: .apiKey(geminiKey))
let interactions = GeminiInteractionsModel(id: geminiID, endpoint: gemini)
```

### Supply an opaque path prefix

Omit `baseURL` to use the official endpoint without `try`, including when selecting a Gemini version. Passing `baseURL` explicitly selects the throwing overload, even if the URL happens to be the official address. It requires an HTTP(S) address with a host and throws ``RemoteModelError/incompatibleEndpoint(statusCode:providerCode:message:)`` at creation, before credentials are resolved.

The factories join paths at a slash, preserve encoded path components and routing queries, and drop the fragment. They **never** infer a version from a host or path, or remove a version or operation suffix.

- **OpenAI-compatible**: The default prefix is `https://api.openai.com/v1`. Any custom `baseURL` replaces that entire prefix. The adapter appends only `models`, `responses`, or `chat/completions`.
- **Native Gemini**: The default root is `https://generativelanguage.googleapis.com`. The endpoint appends the selected ``GeminiAPIVersion`` (`.v1beta` by default or `.v1`), then `models` or `interactions`. The version applies to both operations.

| Supplied prefix | Operation | Resulting path and query |
| --- | --- | --- |
| `https://example.test` | Chat | `/chat/completions` |
| `https://example.test/team/v1/` | Responses | `/team/v1/responses` |
| `https://example.test/tenant//` | Responses | `/tenant//responses` |
| `https://example.test/v1/responses` | Responses | `/v1/responses/responses` |
| `https://example.test/a%2Fb?tenant=A%2BB` | Gemini discovery, `.v1` | `/a%2Fb/v1/models?tenant=A%2BB&pageSize=1000` |
| `https://example.test/proxy/v1` | Gemini Interactions, `.v1beta` | `/proxy/v1/v1beta/interactions` |

Inspect the model's nonthrowing `endpointURL` before deploying. A prefix ending in `responses`, `models` or `v1` can be a legitimate proxy address and doesn't cause a configuration error.

### Migrating existing configurations

Replace `RemoteEndpoint(baseURL:authentication:...)` with `RemoteEndpoint.openAI(authentication:)` or `RemoteEndpoint.gemini(authentication:)` for official addresses. For a custom address, use `try RemoteEndpoint.openAI(baseURL: prefix, authentication: auth)` or `try RemoteEndpoint.gemini(baseURL: root, authentication: auth)`. Remove the operation from a previously complete URL. Include any required OpenAI version in the prefix; move a native Gemini version to the factory argument. For example, to keep `/team/v1/interactions`, pass `/team` and `.v1`.

Only `.v1` and `.v1beta` are supported on native Gemini. There is no replacement for `.v1alpha` or `.custom`. If your app persists URLs, `ModelDiscoveryProtocol` values or encoded enum cases, migrate them explicitly. The library doesn't reinterpret old settings.

| Previous model option | Replacement |
| --- | --- |
| `requestTimeout`, `sseIdleTimeout`, `retryPolicy` | Group under `execution` using ``ExecutionPolicy``. |
| `imageEncoding`, `pdfAttachments` | Group under `attachments` using ``AttachmentPolicy``. |
| `schemaEncoding: .strict` or `.portable` | Use `.normalized` or `.reduced`. OpenAI also supports `.jsonObject`. |
| `usesStrictToolSchemas`, `parallelToolCalls` | Group under `tools` using ``OpenAIToolOptions``. |
| Chat `reasoningDialect`, `replaysPriorTurnReasoning` | Use `reasoningReplay: .replay(scope: .allTurns, dialect: .auto)` for earlier turns or `.disabled` instead of `.notSent`. |
| Chat `extractsTaggedReasoning`, `usesLegacyMaxTokens`, `includesStreamUsage` | Group under `compatibility`. Tag extraction now requires explicit opt-in. |
| Responses `replaysPriorTurnReasoning` | `reasoningScope: .currentTurn` (default) or `.allTurns`. |
| Responses `includesEncryptedReasoning` | Use `requestsEncryptedReasoning: true` to keep sending `include`. The default changes from `true` to `false`. |
| Responses `replaysItemIDs` | Remove it. Same-origin replay preserves returned item IDs. |
| Gemini `apiVersion`, `replaysPriorTurnReasoning` | Select the version on the endpoint. All same-origin thought steps are replayed. |
| Gemini `cacheControl`, `streamsFunctionCallArguments` | Use `cacheWrites` and `functionCallArguments: .streamingPreview` for opt-in streaming. |
| Gemini `sendsDeprecatedSamplingParameters` | Remove it and omit explicit `temperature` and `samplingMode` on turns. |

### Local and OpenAI-compatible servers

Only configure differences your server needs. The adapter doesn't infer capabilities from a model ID or retry HTTP 400 errors with fewer parameters.

Neither OpenAI protocol has a field for a fixed top-K count. Omit `samplingMode` or explicitly choose a different strategy such as `.random(probabilityThreshold: 0.9)` for top-P. Only Chat Completions accepts a seed with top-P, up to `Int64.max`. Both adapters reject unsupported requests with `RemoteModelError.incompatibleEndpoint` before credential lookup or HTTP. They don't convert top-K to top-P, drop a seed or clamp it to a different value.

```swift
let local = try RemoteEndpoint.openAI(baseURL: localAPIPrefix, authentication: .none)
let localModel = OpenAIChatCompletionsModel(
  id: localModelID,
  endpoint: local,
  options: .init(
    schemaEncoding: .reduced,
    tools: .init(usesStrictToolSchemas: false),
    compatibility: .init(extractsTaggedReasoning: true)
  )
)
```

``OpenAIChatCompletionsModel/Compatibility/usesLegacyMaxTokens`` changes only the field name for a requested token limit. ``OpenAIChatCompletionsModel/Compatibility/includesStreamUsage`` requests a final usage frame by default. Disabling it omits `stream_options` but doesn't discard usage a server sends anyway.

For gateways requiring a custom authentication header (such as Azure OpenAI's `api-key`), use ``RemoteAuthentication/headers(provider:)``:

```swift
let azure = try RemoteEndpoint.openAI(
  baseURL: azureDeploymentBaseURL,
  authentication: .headers { ["api-key": try await secretStore.loadAzureKey()] }
)
let azureModel = OpenAIChatCompletionsModel(id: "gpt-4.1", endpoint: azure)
```

``OpenAIResponsesModel`` always sends `"store": false` and never emits `previous_response_id` or `conversation`. [OpenAI](https://developers.openai.com/api/docs/guides/reasoning#preserve-reasoning-without-stored-responses) returns encrypted reasoning items by default in stateless mode. [Meta's Responses API](https://dev.meta.ai/docs/protocols/responses#reasoning-items) requires `include: ["reasoning.encrypted_content"]` to return that state.

Set ``OpenAIResponsesModel/Options/requestsEncryptedReasoning`` to `true` for endpoints that require this selector. The adapter sends it on every request, including tool rounds, without inspecting the host or model ID. ``OpenAIResponsesModel/Options/reasoningScope`` independently selects which returned items to replay.

```swift
let endpoint = try RemoteEndpoint.openAI(baseURL: gatewayPrefix, authentication: .apiKey(key))
let model = OpenAIResponsesModel(
  id: modelID, endpoint: endpoint,
  options: .init(requestsEncryptedReasoning: true)
)
```

### Gemini Interactions Options

- ``GeminiInteractionsModel/Options/cacheWrites`` defaults to `.providerDefault`; `.off` requests no new implicit cache writes, not removal of existing entries or disabling cached reads.
- ``GeminiInteractionsModel/Options/thinkingSummaries`` controls summary emission. Set reasoning strength on each turn with `ContextOptions.reasoningLevel`; when unset, the adapter omits `thinking_level`.
- ``GeminiInteractionsModel/Options/functionCallArguments`` defaults to `.providerDefault`. The [streaming preview](https://aistudio.google.com/docs/function-calling#stream-function-call-arguments) requires `v1beta` and a supporting model. Selecting it on `v1` fails at executor creation. With no active functions the adapter omits the field, even on `v1beta`.
- ``GeminiInteractionsModel/Options/maxContinuations``: bounds automatic intra-turn `requires_continuation` hops (default `4`; set `0` to disable).

Explicit sampling, including greedy or random modes, throws `RemoteModelError.incompatibleEndpoint` before credential lookup or network I/O. This adapter policy avoids silently changing the caller's intent on models that [ignore or reject sampling parameters](https://aistudio.google.com/docs/whats-new-gemini-3.6#sampling-parameter-deprecation). You can still set `maximumResponseTokens`, `toolCallingMode`, and `ContextOptions.reasoningLevel`.

### Dynamic Model Discovery

For a model picker, call ``RemoteEndpoint/listModels(requestTimeout:retryPolicy:maxPages:)`` on the same endpoint you use for inference. The former `for:` selector is gone. Relative pagination links resolve against the final page URL after redirects. Only same-origin links are followed. Same-path links retain configured routing parameters that the link does not override. Skip discovery when you already know the model identifier.

```swift
let openAIModels = try await openAI.listModels()
let geminiModels = try await gemini.listModels(maxPages: 5)
```

Pass the selected ``DiscoveredModel/id``, not its display name, to the model initializer. A `models/` prefix is removed only from native Gemini resource names, not OpenAI-compatible IDs. The directory can also report ownership, context and output limits, and optional support for vision, tools, structured output, and reasoning. Missing capability information stays `nil`, not `false`. These hints never override the `capabilities` you declare when creating a model. For an application-specific directory, supply identifiers from your own catalog.
