# Structured Output, Tool Calling, and Reasoning

Configure deterministic wire schema encoding, rely on full client-side `@Guide` validation for both structured outputs and tool calls, and understand how transcripts, tool pairing, and reasoning replay work across turns.

## Overview

`RemoteFoundationModels` bridges Apple `FoundationModels`' `@Generable`, `@Guide`, `Tool`, and `Transcript.Reasoning` APIs onto OpenAI Responses, OpenAI Chat Completions, and Google Gemini Interactions without runtime HTTP 400 fallback probing.

### Schema Encoding Strategies

Every adapter exposes an explicit `schemaEncoding` option—``OpenAISchemaEncoding`` on ``OpenAIResponsesOptions`` and ``OpenAIChatCompletionsOptions``, and ``GeminiSchemaEncoding`` on ``GeminiInteractionsOptions``—that controls wire serialization for **both** structured output schemas and tool parameter schemas:

| Strategy | Structured Output Wire Format | Tool Parameter Wire Format |
| --- | --- | --- |
| `.strict` (default) | Full normalized JSON Schema (OpenAI `json_schema` with `strict: true`; Gemini `response_format.schema`) | Full normalized JSON Schema |
| `.portable` | 13-keyword universal JSON Schema subset with unsupported `@Guide` constraints folded into `description` prose (OpenAI still emits `json_schema` with `strict: true`) | 13-keyword universal JSON Schema subset |
| `.jsonObject` (``OpenAISchemaEncoding`` only) | `json_object` with prompt-guided schema instructions and Markdown code fence stripping | 13-keyword universal JSON Schema subset |

The 13 universal structural keywords retained in `.portable` mode are `$defs`, `$ref`, `additionalProperties`, `allOf`, `anyOf`, `const`, `description`, `enum`, `items`, `properties`, `required`, `title`, and `type`.

For OpenAI function tools, `schemaEncoding` controls the **shape** of each tool's parameter schema, whereas ``OpenAIChatCompletionsOptions/usesStrictToolSchemas`` and ``OpenAIResponsesOptions/usesStrictToolSchemas`` independently control whether `"strict": true` is emitted on function definitions. Note that OpenAI Responses defaults an omitted `strict` field to `true`, so setting ``OpenAIResponsesOptions/usesStrictToolSchemas`` to `false` explicitly emits `"strict": false`. ``GeminiInteractionsModel`` never emits `strict` or `parallel_tool_calls`.

### Client-Side `@Guide` Validation

Regardless of which wire `schemaEncoding` is active, all three adapters retain the original un-downgraded `GenerationSchema` and enforce **full client-side validation**:

- **Structured outputs**: Final JSON text (after stripping an outer Markdown fence in `.jsonObject` mode) is parsed and validated against every original `@Guide` constraint. Truncated JSON, missing required fields, or constraint violations throw `GeneratedContent.ParsingError` after notifying ``TokenUsageObserver`` so consumed tokens remain accounted for.
- **Tool call arguments**: Before any tool call is emitted to `LanguageModelSession` (and before `Tool.call(arguments:)` runs), all three adapters validate the assembled JSON arguments against each tool's original `GenerationSchema`. Schema or `@Guide` violations throw `GeneratedContent.ParsingError`; on OpenAI protocols, structurally malformed tool JSON throws ``RemoteModelError/incompatibleEndpoint(statusCode:providerCode:message:)``.

```swift
@Generable
struct ReceiptSummary {
  @Guide(description: "Merchant name")
  var merchant: String

  @Guide(description: "Confidence score from 1 to 10", .range(1...10))
  var confidence: Int
}

let response = try await session.respond(
  to: Prompt("Extract the merchant from: Blue Bottle Coffee, $6.50."),
  generating: ReceiptSummary.self
)
```

### Tool Pairing and Parallel Tool Assembly

Before encoding any outbound transcript, the shared bridge performs a pre-scan to enforce **tool pairing**:

- Every tool output (`Transcript.Entry.toolOutput`) sent to a remote model must correspond to a retained tool invocation (`Transcript.Entry.toolCalls`) from an earlier assistant step.
- Orphaned tool outputs and dangling tool invocations without matching outputs are pruned automatically so partially cancelled or edited transcripts do not fail remote API validation.

On ``OpenAIChatCompletionsModel``, streaming parallel tool calls are assembled collision-safely even when OpenAI-compatible gateways reuse `index: 0` across distinct tool invocations. On ``OpenAIResponsesModel``, intermediate `commentary`-phase assistant messages are suppressed during `@Generable` guided generation so only the structured payload is parsed.

### Reasoning Continuity, Pruning, and Origin Isolation

All three adapters map `ContextOptions.reasoningLevel` (`.light` → `"low"`, `.moderate` → `"medium"`, `.deep` → `"high"`, `.custom(raw)` → trimmed string) and manage reasoning history with two invariants:

1. **Prior-turn reasoning pruning**: By default (`replaysPriorTurnReasoning == false`), reasoning traces preceding the last user prompt are pruned so chain-of-thought does not grow unboundedly across multi-turn conversations, while **current-turn reasoning is always preserved** across multi-round tool loops. Set `replaysPriorTurnReasoning = true` on model options to replay earlier turns' reasoning as well.
2. **Canonical origin isolation**: Opaque reasoning state is tagged with a credential-free canonical origin (`resolvedEndpoint|protocol|modelID`) and is only replayed to the exact same origin:
   - **OpenAI Responses**: Requests `include: ["reasoning.encrypted_content"]` by default when `storagePolicy == .notStored` (``OpenAIResponsesOptions/includesEncryptedReasoning``) and replays same-origin reasoning items in original wire order.
   - **OpenAI Chat Completions**: Controlled by ``OpenAIChatCompletionsOptions/reasoningDialect`` (``OpenAIChatReasoningDialect``: `.auto`, `.notSent`, `.reasoningContent`, `.reasoning`, `.googleThoughtSignature`). When structured reasoning fields are absent, ``OpenAIChatCompletionsOptions/extractsTaggedReasoning`` (default `true`) extracts streaming `<think>...</think>` and `<thinking>...</thinking>` blocks incrementally across chunk boundaries.
   - **Gemini Interactions**: Preserves pure-signature `thought` steps (even when `summary` is empty) in `Transcript.Entry.reasoning` and replays current-turn thoughts and signatures verbatim in wire step order across tool rounds.
