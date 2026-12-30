# Configuring Third-Party Gateways and Presets

Use typed presets for DeepSeek, Ollama, and vLLM, or configure custom OpenAI-compatible gateways with explicit wire and schema variations.

## Overview

All third-party vendor endpoints (``DeepSeekEndpoint``, ``OllamaEndpoint``, ``VLLMEndpoint``) and generic ``OpenAIEndpoint`` gateway factories (`compatibleChatModel(...)` and `compatibleResponsesModel(...)`) return concrete ``OpenAIChatCompletionsModel`` or ``OpenAIResponsesModel`` values. Each factory accepts a single preset-preserving `configure` trailing `inout` closure over ``CompatibleModelConfiguration``, letting you override individual fields without replacing vendor defaults: mutable properties on ``CompatibleModelConfiguration/options`` are forwarded directly onto `$0` via `@dynamicMemberLookup`, while gateway wire variations stay under the explicit `$0.compatible` namespace alongside `$0.tokenUsageObserver`. Every wire difference is declared explicitly up front—no adapter sniffs hostnames, strips parameters after HTTP 400, or relaxes local validation against the original `GenerationSchema`.

> Note: Services that already implement the official OpenAI v1 wire contract—such as **Azure OpenAI v1** (`https://<resource>.openai.azure.com/openai/v1`)—work directly with ``RemoteEndpoint/openAI(baseURL:authentication:extraHeaders:transport:)`` and its official `chatModel(...)` / `responsesModel(...)` factories (using `.apiKey(_:)` for Bearer keys, or `.headers(...)` for `api-key` or Microsoft Entra ID tokens).

### DeepSeek

Construct a ``DeepSeekEndpoint`` using DeepSeek's default prefix (``RemoteEndpoint/deepSeekBaseURL`` — `https://api.deepseek.com`, or supply a custom `baseURL` such as `https://api.deepseek.com/v1`, `https://api.deepseek.com/beta`, or a proxy) and call `chatModel(...)` or `responsesModel(...)`:

```swift
let deepSeek = RemoteEndpoint.deepSeek(authentication: .apiKey(deepSeekKey))
let available = try await deepSeek.listModels()
let model = deepSeek.chatModel(id: "deepseek-flash")
let pro = deepSeek.responsesModel(id: "deepseek-v4-pro")

// Override a single option while keeping DeepSeek's presets intact
let noRetry = deepSeek.chatModel(id: "deepseek-flash") {
  $0.execution.retryPolicy = .disabled
}
```

`DeepSeekEndpoint.chatModel(...)` seeds `options` from ``OpenAIChatCompletionsModel/Options/deepSeek`` (`structuredOutput: .jsonObject` and non-strict function tools matching `https://api.deepseek.com`, where strict tool calling is a separate `/beta` feature) and `compatible` from ``OpenAIChatCompletionsModel/CompatibleOptions/deepSeek`` (`usesLegacyMaxTokens: true` and `reasoningReplay: .replay(scope: .allTurns, dialect: .reasoningContent)`), and classifies DeepSeek `insufficient_system_resource` and `aborted` finish reasons as interrupted generations. `DeepSeekEndpoint.responsesModel(...)` seeds `options` from ``OpenAIResponsesModel/Options/deepSeek`` (`.allTurns` reasoning scope and non-strict function tools) and `compatible` from ``OpenAIResponsesModel/CompatibleOptions/deepSeek`` (`replaysUnsignedReasoningText: true`) to replay DeepSeek Responses `reasoning_text` items across tool continuations.

### Ollama and vLLM

Local ``OllamaEndpoint`` (``RemoteEndpoint/ollamaBaseURL`` — `http://localhost:11434/v1`) and ``VLLMEndpoint`` (``RemoteEndpoint/vLLMBaseURL`` — `http://localhost:8000/v1`) factories default to `.none` authentication and seed Chat Completions `compatible` options from ``OpenAIChatCompletionsModel/CompatibleOptions/ollama`` and ``OpenAIChatCompletionsModel/CompatibleOptions/vLLM`` (`usesLegacyMaxTokens: true` with `.currentTurn` `.reasoning` replay):

```swift
// Local defaults (no auth required)
let ollama = RemoteEndpoint.ollama()
let ollamaChat = ollama.chatModel(id: "qwen3:8b")
let ollamaResponses = ollama.responsesModel(id: "qwen3:8b")
let vllmChat = RemoteEndpoint.vLLM().chatModel(id: "Qwen/Qwen3-8B")

// Authenticated LAN server, Ollama Cloud (https://ollama.com/v1), or vLLM with --api-key
let hostedOllama = try RemoteEndpoint.ollama(
  baseURL: ollamaCloudURL,
  authentication: .apiKey(ollamaCloudKey)
)
let remoteModel = hostedOllama.chatModel(id: "qwen3:32b")
```

Mutate `$0.compatible` in place inside `configure` on any vendor endpoint factory if a specific model needs `<think>` tag extraction or custom schema options without disturbing the preset's other fields (for example, `ollama.chatModel(id: "qwen3:8b") { $0.compatible.extractsTaggedReasoning = true }`).

### Generic Chat Completions Gateways (`compatibleChatModel`)

For custom or legacy Chat Completions gateways—including Groq, LM Studio, or Gemini's OpenAI-compatible route—configure ``OpenAIChatCompletionsModel/CompatibleOptions`` explicitly via ``RemoteEndpoint/compatibleChatModel(id:support:configure:)`` on an ``OpenAIEndpoint``:

```swift
let gateway = try RemoteEndpoint.openAI(
  baseURL: gatewayAPIPrefix,
  authentication: .apiKey(gatewayKey)
)

let chat = gateway.compatibleChatModel(id: "custom-reasoning-model") {
  $0.compatible.usesLegacyMaxTokens = true
  $0.compatible.includesStreamUsage = false
  $0.compatible.extractsTaggedReasoning = true
  $0.compatible.reasoningReplay = .replay(scope: .currentTurn, dialect: .auto)
  $0.compatible.schema = .init(
    outputConstraintEncoding: .descriptionHints,
    toolConstraintEncoding: .keywords,
    wrapsNonObjectRoots: false
  )
}
```

| Option | Purpose |
| --- | --- |
| `usesLegacyMaxTokens` | Sends `max_tokens` instead of `max_completion_tokens`. |
| `includesStreamUsage` | Set `false` to omit `stream_options: {"include_usage": true}` on servers that reject it. |
| `extractsTaggedReasoning` | Incrementally splits a leading `<think>...</think>` or `<thinking>...</thinking>` block across arbitrary chunk boundaries when structured reasoning fields are absent. If structured reasoning arrives first, any buffered literal prefix is preserved as normal answer text. |
| `reasoningReplay` | `.disabled` or `.replay(scope:dialect:)`. ``OpenAIChatCompletionsModel/CompatibleOptions/ReasoningDialect`` supports `.auto` (replays the same-origin dialect captured on earlier turns), `.reasoningContent` (DeepSeek), `.reasoning` (Groq/Ollama/vLLM), and `.googleThoughtSignature` (Gemini OpenAI-compatible `extra_content.google.thought_signature`, substituting `"skip_thought_signature_validator"` on foreign-origin tool calls). |
| `schema` | ``OpenAICompatibleSchemaOptions`` controlling wire constraint encoding and non-object root wrapping. |

### Generic Responses Gateways (`compatibleResponsesModel`) and Meta Encrypted Reasoning

Use ``OpenAIResponsesModel/CompatibleOptions`` via ``RemoteEndpoint/compatibleResponsesModel(id:support:hostedTools:configure:)`` for stateless third-party Responses gateways:

```swift
let metaEndpoint = try RemoteEndpoint.openAI(
  baseURL: metaResponsesPrefix,
  authentication: .apiKey(metaKey)
)
let metaModel = metaEndpoint.compatibleResponsesModel(id: "llama-4-maverick") {
  $0.reasoningScope = .allTurns
  $0.compatible.requestsEncryptedReasoning = true
}
```

`requestsEncryptedReasoning: true` appends `"reasoning.encrypted_content"` to `include` on every Responses request for stateless gateways that do not emit encrypted reasoning by default under `store: false`.

### Gateway Schema Variations (`OpenAICompatibleSchemaOptions`)

``OpenAICompatibleSchemaOptions`` lets you adapt wire schemas independently for structured outputs and function tool parameters:

- **Constraint encoding**: Set `outputConstraintEncoding` and/or `toolConstraintEncoding` to ``OpenAICompatibleSchemaOptions/ConstraintEncoding/descriptionHints`` for gateways that reject numeric bounds, array counts, lengths, regex `pattern`, or `format` keywords. Constraints move into `description` hints on the wire while local validation still enforces every original `@Guide` constraint.
- **Bare strict non-object roots**: Set `wrapsNonObjectRoots: false` only for gateways that accept bare strict scalar or array JSON schemas without the `{"value": ...}` envelope. This has no effect on object roots, non-strict schemas, `.jsonObject`, or function parameters.

### Mixing Official and Gateway Models

Because every OpenAI model remains concrete ``OpenAIResponsesModel`` or ``OpenAIChatCompletionsModel``, all three configuration containers conform to ``RemoteModelConfigurable``, and both OpenAI options types conform to ``OpenAIModelOptions`` (extending ``RemoteModelOptions``), official and gateway instances share generic configuration helpers across both Chat Completions and Responses alongside collections, sessions, and read-back inspection:

```swift
func applyCommonOpenAI<C: RemoteModelConfigurable>(
  _ config: inout C
) where C.Options: OpenAIModelOptions {
  config.execution.retryPolicy = .disabled
  config.structuredOutput = .jsonSchema(.init(strict: false))
  config.tools.schema.strict = false
  config.tokenUsageObserver = usageObserver
}

let chatModels: [OpenAIChatCompletionsModel] = [
  openAI.chatModel(id: "gpt-6-luna", configure: applyCommonOpenAI),
  openRouter.chatModel(id: "openai/gpt-6-luna", configure: applyCommonOpenAI),
  RemoteEndpoint.ollama().chatModel(id: "qwen3:8b", configure: applyCommonOpenAI),
]
let responsesModel = openRouter.responsesModel(id: "openai/gpt-6.2-sol", configure: applyCommonOpenAI)

for model in chatModels {
  if let compat = model.compatibleOptions {
    print("\(model.id): legacyMaxTokens=\(compat.usesLegacyMaxTokens)")
  }
}
```
