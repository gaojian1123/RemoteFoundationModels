# Configuring Third-Party Gateways and Presets

Use typed presets for DeepSeek, Ollama, and vLLM, or configure custom OpenAI-compatible gateways with explicit wire and schema variations.

## Overview

All third-party gateway presets and generic `.compatible(...)` factories in `RemoteFoundationModelsOpenAICompatible` return concrete ``OpenAIChatCompletionsModel`` or ``OpenAIResponsesModel`` values. Every wire difference is declared explicitly up front—no adapter sniffs hostnames, strips parameters after HTTP 400, or relaxes local validation against the original `GenerationSchema`.

> Note: Services that already implement the official OpenAI v1 wire contract—such as **Azure OpenAI v1** (`https://<resource>.openai.azure.com/openai/v1`)—work directly with ``RemoteEndpoint/openAI(baseURL:authentication:extraHeaders:transport:)`` and official ``OpenAIResponsesModel`` / ``OpenAIChatCompletionsModel`` (using `.apiKey(_:)` for Bearer keys, or `.headers(...)` for `api-key` or Microsoft Entra ID tokens).

### DeepSeek

Use DeepSeek's default endpoint (``RemoteEndpoint/deepSeekBaseURL`` — `https://api.deepseek.com`, or supply a custom `baseURL` such as `https://api.deepseek.com/v1`, `https://api.deepseek.com/beta`, or a proxy) with ``OpenAIChatCompletionsModel/Options/deepSeek`` and ``OpenAIChatCompletionsModel/CompatibleOptions/deepSeek``:

```swift
// One-shot factory targeting https://api.deepseek.com
let model = OpenAIChatCompletionsModel.deepSeek(
  id: "deepseek-flash",
  authentication: .apiKey(deepSeekKey)
)

// Shared endpoint for discovery + multiple models
let deepSeekEndpoint = RemoteEndpoint.deepSeek(authentication: .apiKey(deepSeekKey))
let available = try await deepSeekEndpoint.listModels()
let pro = OpenAIChatCompletionsModel.deepSeek(id: "deepseek-v4-pro", endpoint: deepSeekEndpoint)
```

`OpenAIChatCompletionsModel.deepSeek(...)` defaults to ``OpenAIChatCompletionsModel/Options/deepSeek`` (`structuredOutput: .jsonObject` and non-strict function tools matching `https://api.deepseek.com`, where strict tool calling is a separate `/beta` feature) and ``OpenAIChatCompletionsModel/CompatibleOptions/deepSeek`` (`usesLegacyMaxTokens: true` and `reasoningReplay: .replay(scope: .allTurns, dialect: .reasoningContent)`), and classifies DeepSeek `insufficient_system_resource` and `aborted` finish reasons as interrupted generations. `OpenAIResponsesModel.deepSeek(...)` defaults to ``OpenAIResponsesModel/Options/deepSeek`` (`.allTurns` reasoning scope and non-strict function tools) and ``OpenAIResponsesModel/CompatibleOptions/deepSeek`` (`replaysUnsignedReasoningText: true`) to replay DeepSeek Responses `reasoning_text` items across tool continuations.

### Ollama and vLLM

Local Ollama (``RemoteEndpoint/ollamaBaseURL`` — `http://localhost:11434/v1`) and vLLM (``RemoteEndpoint/vLLMBaseURL`` — `http://localhost:8000/v1`) factories default to `.none` authentication and pre-select `usesLegacyMaxTokens: true` with `.currentTurn` `.reasoning` replay via ``OpenAIChatCompletionsModel/CompatibleOptions/ollama`` and ``OpenAIChatCompletionsModel/CompatibleOptions/vLLM`` on Chat Completions:

```swift
// Local defaults (no auth required)
let ollamaChat = OpenAIChatCompletionsModel.ollama(id: "qwen3:8b")
let ollamaResponses = OpenAIResponsesModel.ollama(id: "qwen3:8b")
let vllmChat = OpenAIChatCompletionsModel.vLLM(id: "Qwen/Qwen3-8B")

// Authenticated LAN server, Ollama Cloud (https://ollama.com/v1), or vLLM with --api-key
let hostedOllama = try RemoteEndpoint.ollama(
  baseURL: ollamaCloudURL,
  authentication: .apiKey(ollamaCloudKey)
)
let remoteModel = OpenAIChatCompletionsModel.ollama(id: "qwen3:32b", endpoint: hostedOllama)
```

Override `compatible` on any preset factory if a specific model needs `<think>` tag extraction or custom schema options (for example, `var opts = OpenAIChatCompletionsModel.CompatibleOptions.ollama; opts.extractsTaggedReasoning = true`).

### Generic Chat Completions Gateways (`.compatible`)

For custom or legacy Chat Completions gateways—including Groq, LM Studio, or Gemini's OpenAI-compatible route—configure ``OpenAIChatCompletionsModel/CompatibleOptions`` explicitly via `OpenAIChatCompletionsModel.compatible(...)`:

```swift
let gateway = try RemoteEndpoint.openAI(
  baseURL: gatewayAPIPrefix,
  authentication: .apiKey(gatewayKey)
)

let chat = OpenAIChatCompletionsModel.compatible(
  id: "custom-reasoning-model",
  endpoint: gateway,
  compatible: .init(
    usesLegacyMaxTokens: true,
    includesStreamUsage: false,
    extractsTaggedReasoning: true,
    reasoningReplay: .replay(scope: .currentTurn, dialect: .auto),
    schema: .init(
      outputConstraintEncoding: .descriptionHints,
      toolConstraintEncoding: .keywords,
      wrapsNonObjectRoots: false
    )
  )
)
```

| Option | Purpose |
| --- | --- |
| `usesLegacyMaxTokens` | Sends `max_tokens` instead of `max_completion_tokens`. |
| `includesStreamUsage` | Set `false` to omit `stream_options: {"include_usage": true}` on servers that reject it. |
| `extractsTaggedReasoning` | Incrementally splits a leading `<think>...</think>` or `<thinking>...</thinking>` block across arbitrary chunk boundaries when structured reasoning fields are absent. If structured reasoning arrives first, any buffered literal prefix is preserved as normal answer text. |
| `reasoningReplay` | `.disabled` or `.replay(scope:dialect:)`. ``OpenAIChatCompletionsModel/CompatibleOptions/ReasoningDialect`` supports `.auto` (replays the same-origin dialect captured on earlier turns), `.reasoningContent` (DeepSeek), `.reasoning` (Groq/Ollama/vLLM), and `.googleThoughtSignature` (Gemini OpenAI-compatible `extra_content.google.thought_signature`, substituting `"skip_thought_signature_validator"` on foreign-origin tool calls). |
| `schema` | ``OpenAICompatibleSchemaOptions`` controlling wire constraint encoding and non-object root wrapping. |

### Generic Responses Gateways and Meta Encrypted Reasoning

Use ``OpenAIResponsesModel/CompatibleOptions`` via `OpenAIResponsesModel.compatible(...)` for stateless third-party Responses gateways:

```swift
let metaEndpoint = try RemoteEndpoint.openAI(
  baseURL: metaResponsesPrefix,
  authentication: .apiKey(metaKey)
)
let metaModel = OpenAIResponsesModel.compatible(
  id: "llama-4-maverick",
  endpoint: metaEndpoint,
  options: .init(reasoningScope: .allTurns),
  compatible: .init(requestsEncryptedReasoning: true)
)
```

`requestsEncryptedReasoning: true` appends `"reasoning.encrypted_content"` to `include` on every Responses request for stateless gateways that do not emit encrypted reasoning by default under `store: false`.

### Gateway Schema Variations (`OpenAICompatibleSchemaOptions`)

``OpenAICompatibleSchemaOptions`` lets you adapt wire schemas independently for structured outputs and function tool parameters:

- **Constraint encoding**: Set `outputConstraintEncoding` and/or `toolConstraintEncoding` to ``OpenAICompatibleSchemaOptions/ConstraintEncoding/descriptionHints`` for gateways that reject numeric bounds, array counts, lengths, regex `pattern`, or `format` keywords. Constraints move into `description` hints on the wire while local validation still enforces every original `@Guide` constraint.
- **Bare strict non-object roots**: Set `wrapsNonObjectRoots: false` only for gateways that accept bare strict scalar or array JSON schemas without the `{"value": ...}` envelope. This has no effect on object roots, non-strict schemas, `.jsonObject`, or function parameters.

### Mixing Official and Gateway Models

Because every OpenAI model remains concrete ``OpenAIResponsesModel`` or ``OpenAIChatCompletionsModel``, official and gateway instances compose directly in collections, shared sessions, and read-back inspection:

```swift
let chatModels: [OpenAIChatCompletionsModel] = [
  OpenAIChatCompletionsModel(id: "gpt-6-luna", endpoint: openAI),
  OpenAIChatCompletionsModel.openRouter(id: "openai/gpt-6-luna", endpoint: openRouter),
  OpenAIChatCompletionsModel.ollama(id: "qwen3:8b"),
]

for model in chatModels {
  if let compat = model.compatibleOptions {
    print("\(model.id): legacyMaxTokens=\(compat.usesLegacyMaxTokens)")
  }
}
```
