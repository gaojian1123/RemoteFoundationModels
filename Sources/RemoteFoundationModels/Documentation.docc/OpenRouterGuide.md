# Configuring OpenRouter Routing, Fallbacks, and Metadata

Configure regional OpenRouter endpoints, attribution headers, provider routing preferences, cross-model fallbacks, cost and provider observation, and safe reasoning replay.

## Overview

`RemoteFoundationModels` supports OpenRouter on both ``OpenAIResponsesModel`` and ``OpenAIChatCompletionsModel`` through an isolated dialect extension, with OpenRouter-specific configuration, routing, and metadata types grouped under the ``OpenRouter`` namespace. Routing fields are inserted directly into the structured request payload before JSON serialization, so large image, audio, or document attachments are serialized only once per inference turn.

### Regional Endpoints, Attribution Headers, and Model Discovery

Use `RemoteEndpoint.openRouter(...)` to construct an ``OpenRouterEndpoint`` (`RemoteEndpoint<OpenRouterAPI>`) targeting OpenRouter's official v1 API prefix without `try`, or pass a custom proxy `baseURL` with `try`:

```swift
import FoundationModels
import RemoteFoundationModels

// Official global, EU, or US in-region routing
let global = RemoteEndpoint.openRouter(
  region: .global,
  authentication: .apiKey(openRouterKey),
  referer: "https://myapp.example",
  title: "MyApp"
)
let eu = RemoteEndpoint.openRouter(
  region: .eu,
  authentication: .apiKey(openRouterKey)
)

// Custom reverse proxy prefix (throws RemoteModelError.invalidConfiguration for invalid URLs)
let proxy = try RemoteEndpoint.openRouter(
  baseURL: proxyAPIPrefix,
  authentication: .apiKey { try await tokenStore.currentToken() },
  referer: "https://myapp.example",
  title: "MyApp"
)
```

``OpenRouter/Region`` provides ``OpenRouter/Region/global`` (`https://openrouter.ai/api/v1`), ``OpenRouter/Region/eu`` (`https://eu.openrouter.ai/api/v1`), and ``OpenRouter/Region/us`` (`https://us.openrouter.ai/api/v1`). Non-blank `referer` and `title` values are attached as `HTTP-Referer` and `X-OpenRouter-Title` headers. Supplying a conflicting value in `extraHeaders` fails before dispatch with ``RemoteModelError/invalidConfiguration(message:)``.

Call ``RemoteEndpoint/listModels(requestTimeout:retryPolicy:maxPages:)`` on the same ``OpenRouterEndpoint`` for public catalog discovery (`GET .../models`, which OpenRouter filters to text-output models by default—pass `output_modalities=all` in the query string of a dedicated discovery `baseURL` if you need non-text modalities such as image-only, embedding, speech, or decision models), or ``RemoteEndpoint/listUserModels(requestTimeout:retryPolicy:maxPages:)`` to list models filtered by the authenticated user's OpenRouter provider preferences (`GET .../models/user`). Both discovery methods carry your authentication and attribution headers without injecting inference-only routing fields.

### Upstream Provider Routing Preferences

Configure OpenRouter routing, protocol options, and observers inside the single `configure` trailing `inout` closure on ``OpenRouterEndpoint``'s `responsesModel(id:support:hostedTools:configure:)` or `chatModel(id:support:configure:)` factory. The closure receives an ``OpenRouter/ModelConfiguration`` seeded with the dialect's default `Options` and ``OpenRouter/Options/default``: mutable properties on ``OpenRouter/ModelConfiguration/options`` are forwarded directly onto `$0` via `@dynamicMemberLookup` (for example `$0.execution.retryPolicy = .disabled`), while OpenRouter-specific routing, fallback, and replay preferences live under the explicit `$0.openRouter` namespace (``OpenRouter/Options`` / ``OpenRouter/ProviderPreferences``).

Leave `provider` as `nil` to omit it. Setting it to `.init()` sends `{}`. Explicitly empty `order`, `only`, `ignore`, and `quantizations` lists send `[]`; empty percentile and price settings send `{}`. Nonblank identifiers are sent without trimming.

```swift
let model = global.responsesModel(id: "anthropic/claude-sonnet-4") {
  $0.openRouter.provider = OpenRouter.ProviderPreferences(
    order: ["anthropic", "amazon-bedrock"],
    allowFallbacks: true,
    requireParameters: true,
    dataCollection: .deny,
    zdr: true,
    quantizations: [.bf16, .fp8],
    sort: .by(.latency, partition: .model),
    preferredMinThroughput: .percentiles(p50: 40, p90: 25),
    preferredMaxLatency: .scalar(2.0),
    maxPrice: OpenRouter.MaxPrice(prompt: 5.0, completion: 15.0)
  )
}
```

Key routing controls:

- **Provider selection**: `order`, `only`, `ignore`, `allowFallbacks`, and `requireParameters`.
- **Privacy & compliance**: `dataCollection` (``OpenRouter/ProviderPreferences/DataCollection/allow`` or `.deny`), `zdr` (Zero Data Retention), and `enforceDistillableText`.
- **Quantization filtering**: `quantizations` using ``OpenRouter/ProviderPreferences/Quantization`` presets (`.fp8`, `.bf16`, `.int4`, `.mxfp4`, etc.) or string literals.
- **Sorting**: ``OpenRouter/ProviderPreferences/Sort`` supports shorthand strings (`.price`, `.throughput`, `.latency`, `.exacto`) and object forms (`.by(_:)`, `.by(_:partition:)`, `.partition(_:)`) with open ``OpenRouter/ProviderPreferences/Sort/Strategy`` string literals.
- **Performance & price**: ``OpenRouter/PerformanceThreshold`` accepts either `.scalar(_:)` or per-percentile ``OpenRouter/PercentileCutoffs`` (`p50`, `p75`, `p90`, `p99`), and ``OpenRouter/MaxPrice`` sets USD caps (`prompt`, `completion`, `image`, `audio`, `request`).

Negative, `NaN`, or infinite numbers and blank provider slugs or sort strategies fail locally before authentication with ``RemoteModelError/invalidConfiguration(message:)``.

### Routing Variants and Dynamic Routers

Use ``OpenRouter/RoutingVariant`` and ``OpenRouter/Router`` to compose OpenRouter model identifiers without typo-prone string concatenation:

```swift
// Append :nitro, :floor, or :exacto while preserving existing suffixes such as :free
let fast = OpenRouter.RoutingVariant.nitro.applying(to: "meta-llama/llama-4-maverick")
let exacto = OpenRouter.RoutingVariant.exacto.applying(to: "deepseek/deepseek-r1:free")
let chained = OpenRouter.RoutingVariant.applying([.floor, .exacto], to: "openai/gpt-6.2-sol")

// Dynamic router aliases
let autoModel = global.chatModel(id: OpenRouter.Router.auto.modelID)
let fastFree = OpenRouter.Router.free.with(.nitro)
let exactoFree = OpenRouter.Router.free.with([.floor, .exacto])
```

### Cross-Model Fallbacks

Configure cross-model failover using ``OpenRouter/Options/fallbackModels``:

```swift
let failover = global.chatModel(id: "anthropic/claude-sonnet-4") {
  $0.openRouter.fallbackModels = ["openai/gpt-6.2-sol", "google/gemini-3.5-pro"]
}
```

- The model's primary `id` is sent in `model` (tried first), and `fallbackModels` is serialized to OpenRouter's `models` failover array on OpenAI Chat Completions and Responses endpoints.
- `fallbackModels: nil` omits `models`; `fallbackModels: []` sends `"models": []` and does not by itself trigger cross-model replay suppression.
- Blank model identifiers fail locally at executor initialization before authentication or network I/O with ``RemoteModelError/invalidConfiguration(message:)``.

### Observing Cost, Upstream Provider, and Served Model

Set ``OpenRouter/ModelConfiguration/responseMetadataObserver`` (an ``OpenRouter/ResponseMetadataObserver``) inside the `configure` closure on ``OpenRouterEndpoint``'s `responsesModel(...)` or `chatModel(...)` factory to receive ``OpenRouter/ResponseMetadata`` (`billedCost`, `provider`, and `servedModelID`) decoded in the exact same SSE or unary pass as the response stream:

```swift
let model = global.chatModel(id: OpenRouter.Router.auto.modelID) {
  $0.tokenUsageObserver = { usage in
    print("Tokens: \(usage.inputTokens) in / \(usage.outputTokens) out")
  }
  $0.responseMetadataObserver = { metadata in
    print("Cost: \(metadata.billedCost ?? 0), provider: \(metadata.provider ?? "-"), model: \(metadata.servedModelID ?? "-")")
  }
}
```

- The observer is stored on the model alongside ``TokenUsageObserver``, **outside** keyless `Executor.Configuration`, so closures never affect executor identity.
- On `OpenRouterEndpoint.responsesModel(...)`, setting `$0.responseMetadataObserver` inside `configure` automatically sends `X-OpenRouter-Metadata: enabled` on inference requests so OpenRouter includes upstream provider metadata (unless `X-OpenRouter-Metadata` is already set in `extraHeaders`; `listModels()` is unchanged).
- Like ``TokenUsageObserver``, it fires before client-side structured-output or tool-argument validation throws `GeneratedContent.ParsingError`, so consumed spend is still recorded on invalid generations.
- Failed and cancelled attempts never invoke the observer.

### Reasoning Replay and Served-Model Origin Safety

Control cross-turn reasoning replay with ``OpenRouter/Options/reasoningReplay`` (``OpenRouter/Options/ReasoningReplay``), which defaults to ``OpenRouter/Options/ReasoningReplay/automatic``:

- **Pinned single models** (including same-model `provider` routing): `.automatic` replays same-origin reasoning using the dialect's configured scope (defaulting to `.currentTurn`). On Chat Completions, streaming `reasoning_details` chunks are merged across frames and filtered to drop unsigned `reasoning.text` entries for `anthropic-claude-v1` and `google-gemini-v1` formats before replay. On Responses, signed reasoning items are replayed in order.
- **Cross-model fallbacks and dynamic routers**: Whenever `fallbackModels`, `openrouter/auto`, or `openrouter/free` is active, `.automatic` suppresses opaque reasoning signature replay across turns so a server-side failover to another model cannot trigger signature verification errors—while keeping logical text, tool calls/results, and media replay intact.
- **Served-model canonical origin**: Whenever OpenRouter reports a served model identifier (`model` / `response.model`), the adapter records that served model in the turn's canonical origin tag rather than the requested alias, blocking signatures emitted by a prior mismatched model from replaying on later turns. Because server-side failover during an upcoming request cannot be predicted before dispatch, prefer `.automatic` whenever `fallbackModels` or dynamic routers are active instead of forcing `.replay(scope:)`.
- Use `.disabled` to turn off all opaque reasoning replay on OpenRouter unconditionally.

### Inspecting Attached Configuration

Both concrete model types expose an optional ``OpenAIChatCompletionsModel/openRouterOptions`` / ``OpenAIResponsesModel/openRouterOptions`` read-back property (returning `nil` on official instances or models created with `compatibleChatModel(...)` / `compatibleResponsesModel(...)`):

```swift
if let routing = model.openRouterOptions {
  print("ZDR enabled: \(routing.provider?.zdr == true)")
}
```
