# Structured Output, Tool Calling, and Reasoning

Configure deterministic wire schema encoding, rely on full client-side `@Guide` validation for both structured outputs and tool calls, and understand how transcripts, tool pairing, and reasoning replay work across turns.

## Overview

`RemoteFoundationModels` bridges Apple `FoundationModels`' `@Generable`, `@Guide`, `Tool`, and `Transcript.Reasoning` APIs onto OpenAI Responses, OpenAI Chat Completions, and Google Gemini Interactions without runtime HTTP 400 fallback probing.

### Schema Encoding Strategies

Every adapter exposes an explicit `schemaEncoding` option—``OpenAISchemaEncoding`` on ``OpenAIResponsesModel/Options`` and ``OpenAIChatCompletionsModel/Options``, and ``GeminiInteractionsModel/SchemaEncoding`` on ``GeminiInteractionsModel/Options``—that controls wire serialization for **both** structured output schemas and tool parameter schemas:

| Strategy | Structured Output Wire Format | Tool Parameter Wire Format |
| --- | --- | --- |
| `.normalized` (default) | Full normalized JSON Schema (OpenAI `json_schema` with `strict: true`; Gemini `response_format.schema`) | Full normalized JSON Schema |
| `.reduced` | Smaller set of keywords with hints about selected constraints in `description` (OpenAI still emits `json_schema` with `strict: true`) | Reduced schema |
| `.jsonObject` (``OpenAISchemaEncoding`` only) | `json_object` with prompt-guided schema instructions and Markdown code fence stripping | Reduced schema |

The library's `.reduced` set contains `$defs`, `$ref`, `additionalProperties`, `allOf`, `anyOf`, `const`, `description`, `enum`, `items`, `properties`, `required`, `title`, and `type`. This is not a guarantee of server support. For example, [OpenAI strict output](https://developers.openai.com/api/docs/guides/structured-outputs#supported-schemas) doesn't support `allOf`, and [Gemini](https://aistudio.google.com/docs/structured-output#json-schema-support) doesn't enforce it.

For output and tool schemas, the adapters write `properties` in the order specified by the framework's `x-order` array, followed by any unlisted properties in sorted key order. They omit `x-order` itself from the outgoing schema.

For both OpenAI models, ``OpenAIToolOptions/usesStrictToolSchemas`` controls server enforcement independently of the **shape** of the schema. It defaults to `true`. Disabling it omits `strict` on Chat functions but sends `"strict": false` on Responses functions, because [Responses can normalize an omitted setting to strict](https://developers.openai.com/api/docs/guides/function-calling#strict-mode).

With active tools, ``OpenAIToolOptions/parallelToolCalls`` can allow multiple calls, limit the model to at most one, or leave the decision to the server (`nil`). This doesn't control local scheduling or replace `GenerationOptions.toolCallingMode`. ``GeminiInteractionsModel`` never sends `strict` or `parallel_tool_calls`.

### Client-Side `@Guide` Validation

Regardless of which wire `schemaEncoding` is active, all three adapters retain the original un-downgraded `GenerationSchema` and enforce **full client-side validation**:

- **Structured outputs**: Final JSON text (after stripping an outer Markdown fence in `.jsonObject` mode) is parsed and validated against every original `@Guide` constraint. Truncated JSON, missing required fields, or constraint violations throw `GeneratedContent.ParsingError` after notifying ``TokenUsageObserver`` so consumed tokens remain accounted for.
- **Integer precision**: An integer field accepts `1.0` and `1e3`, but not a fraction that rounds to a whole number. Because `GeneratedContent` stores numbers as `Double`, the adapters reject integers that would change value during delivery. Use a string for identifiers that must preserve every digit.
- **Tool call arguments**: Before any tool call is emitted to `LanguageModelSession` (and before `Tool.call(arguments:)` runs), all three adapters require a tool enabled for this turn and validate the assembled JSON arguments against its original `GenerationSchema`. Disabled or unknown tools and schema violations throw `GeneratedContent.ParsingError`; on OpenAI protocols, structurally malformed tool JSON throws ``RemoteModelError/incompatibleEndpoint(statusCode:providerCode:message:)``.
- **Tool execution**: Failed, cancelled, incomplete, or content-filtered rounds do not dispatch tools. A completed Responses envelope cannot authorize a function item marked `incomplete`. Gemini holds validated calls across continuation hops until the interaction finishes with `requires_action` or `completed`, and discards calls from failed attempts before retrying.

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

- Each tool output (`Transcript.Entry.toolOutput`) consumes one earlier invocation (`Transcript.Entry.toolCalls`) with the same tool name and ID. A result cannot match a future call, and the next prompt starts a new set of pending calls.
- Orphaned outputs, duplicate results, and invocations without matching outputs are pruned before inspecting attachments.

On ``OpenAIChatCompletionsModel``, streaming parallel tool calls are assembled collision-safely even when OpenAI-compatible gateways reuse `index: 0` across distinct tool invocations. On ``OpenAIResponsesModel``, guided generation suppresses intermediate `commentary` messages. In `.normalized` and `.reduced` modes, `final_answer` text streams immediately. If a gateway omits the phase, the adapter holds that text until completion so a late commentary marker cannot send prose to the JSON parser.

All three schema encodings join Responses text fragments without inserting separators, even inside a JSON string. The session receives one validated result. In `.jsonObject` mode, text is held until validation. Same-origin replay preserves separate messages and their IDs in order, including empty messages identified only when added. A displayed response retains its fragments even if all tool calls are pruned. When a tool round has no displayed response, its messages are retained as long as one call remains paired.

### Reasoning Continuity, Pruning, and Origin Isolation

`ContextOptions.reasoningLevel` controls effort for this turn (`.light` → `"low"`, `.moderate` → `"medium"`, `.deep` → `"high"`, `.custom(raw)` → trimmed string). It doesn't select which history to replay.

Opaque reasoning can only return to the same credential-free canonical origin (`resolvedEndpoint|protocol|modelID`). Default ports, escape hex case and percent-encoded unreserved characters compare as equivalent. For example, `/%61` and `/a` match, but `%2F` isn't a path separator. Changing the native Gemini version changes the origin.

**Keep transcripts separate for each account and tenant.** The canonical origin doesn't distinguish credentials, headers or query parameters such as `?tenant=A` and `?tenant=B`. Also keep separate transcripts if a proxy treats equivalent path spellings as different destinations. Supplying a transcript explicitly shares its conversation history, including eligible reasoning.

- **Responses**: ``OpenAIResponsesModel/Options/reasoningScope`` defaults to `.currentTurn`, which includes active tool rounds. `.allTurns` also retains earlier turns. The adapter replays encrypted items in wire order with their original IDs and uses `call_id` to pair tools. ``OpenAIResponsesModel/Options/requestsEncryptedReasoning`` only controls whether to send `include`. Leaving it off doesn't discard encrypted content returned by the server.
- **Chat Completions**: ``OpenAIChatCompletionsModel/Options/reasoningReplay`` defaults to `.replay(scope: .currentTurn, dialect: .auto)`. The scope also applies to signatures on tool calls. Earlier calls and results remain paired without their signatures. Select `.disabled` to suppress all outgoing reasoning fields and signatures, or choose an explicit scope and ``OpenAIChatCompletionsModel/ReasoningDialect``. For example, [DeepSeek thinking with tools](https://api-docs.deepseek.com/guides/thinking_mode/) needs `.replay(scope: .allTurns, dialect: .reasoningContent)`.
- **Gemini Interactions**: [Stateless conversations](https://aistudio.google.com/docs/thinking#stateless-mode) retain all same-origin `thought` steps in their original order, including prior user turns and signatures without summaries. Text is displayed incrementally, while the original text and image summary blocks remain separate for replay. This can increase the amount of history sent on subsequent turns. Setting `thinkingSummaries: .none` doesn't discard signatures.

Chat's inbound tag extraction is independent of replay. Enable `compatibility.extractsTaggedReasoning` only for servers that use leading `<think>` or `<thinking>` blocks. If structured reasoning arrives before any tagged reasoning or answer text has streamed, the buffered prefix (including an empty tag pair) stays in the answer as literal text. Once tagged reasoning has streamed, the adapter finishes matching its closing tag, even across chunks. Within the selected replay scope, `.auto` keeps the captured block in `content` alongside any later structured reasoning fields.

Before saving replay metadata, the adapters strip user information, queries and fragments from URL fields in Responses message content and Gemini thought summaries. If this would alter a signed thought, Gemini throws `RemoteModelError.incompatibleEndpoint` instead of saving the private URL or replaying a modified step. Generated prose and inline image data aren't rewritten.
