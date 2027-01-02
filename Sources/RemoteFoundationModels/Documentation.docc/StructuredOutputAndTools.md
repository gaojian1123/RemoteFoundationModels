# Structured Output, Tool Calling, and Reasoning

Generate typed answers, register Swift tools, and control which reasoning a model can reuse across turns.

## Overview

The examples use `model` and `session` from the ``RemoteFoundationModels`` quick start. The same `FoundationModels` APIs work with OpenAI Responses, OpenAI Chat Completions, and Google Gemini Interactions.

### Generate a structured answer

Pass an `@Generable` type to `respond(to:generating:)` for a complete answer or `streamResponse(to:generating:)` for partial values. All three adapters validate the final answer against the original `@Guide` constraints.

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
print(response.content.merchant, response.content.confidence)
```

### Register a tool

Pass a `FoundationModels.Tool` to `LanguageModelSession` when you create the session. This example returns sample weather data:

```swift
struct WeatherTool: Tool {
  let name = "get_weather"
  let description = "Return the current weather for a city."

  @Generable
  struct Arguments {
    @Guide(description: "City name")
    var city: String
  }

  func call(arguments: Arguments) async throws -> String {
    "Sunny, 22°C in \(arguments.city)"
  }
}

let toolSession = LanguageModelSession(model: model, tools: [WeatherTool()])
let forecast = try await toolSession.respond(to: "What's the weather in Tokyo?")
```

The adapter waits for a successful tool round and validates the arguments before the session calls the tool. Complete arguments or a Gemini `step.stop` event alone don't trigger execution.

### Schema Encoding Strategies

Use ``OpenAIJSONSchemaOptions`` for both ``OpenAIStructuredOutput/jsonSchema(_:)`` and ``OpenAIToolOptions/schema``. The same value can configure both destinations without coupling them. For example, keep strict structured output while letting function tools omit optional fields:

```swift
let model = openAI.responsesModel(id: "gpt-6.2-sol") {
  $0.structuredOutput = .jsonSchema()
  $0.tools.parallelToolCalls = false
  $0.tools.schema.strict = false
}
```

Both ``OpenAIResponsesModel/Options`` and ``OpenAIChatCompletionsModel/Options`` accept ``OpenAIStructuredOutput`` and ``OpenAIToolOptions``. The output format is used only when the session requests structured output. A plain-text turn is unaffected.

| Destination | Wire representation | Optional properties |
| --- | --- | --- |
| `structuredOutput: .jsonSchema()` (default) | `json_schema` with `strict: true` in Chat `response_format` or Responses `text.format` | Required, with `null` for a missing value |
| `structuredOutput: .jsonSchema(.init(strict: false))` | `json_schema` with `strict: false`; the server makes a best effort to follow the schema | May be omitted |
| `structuredOutput: .jsonObject` | `json_object` with the schema in the prompt, not in the format field | May be omitted |
| `tools: .init()` (default) | Strict function `parameters` | Required, with `null` for a missing value |
| `tools: .init(schema: .init(strict: false))` | Non-strict function `parameters` | May be omitted |
| Gemini Interactions | `response_format.schema` and function `parameters` | May be omitted |

Only [strict OpenAI schemas](https://developers.openai.com/api/docs/guides/function-calling#strict-mode) force every object to set `additionalProperties: false` and require every property. Other destinations keep the declared `required` and `additionalProperties`, including in nested definitions. A prompt-guided answer doesn't make tools non-strict.

Both strict and non-strict `json_schema` send a machine-readable schema. The server may reject unsupported keywords even when strict mode is off. In contrast, `.jsonObject` always keeps the constraint keywords in the prompt and takes no strictness arguments. For example, request a JSON object while allowing optional function arguments to be omitted:

```swift
let chat = openAI.chatModel(id: "gpt-6-luna") {
  $0.structuredOutput = .jsonObject
  $0.tools.schema.strict = false
}
```

#### Scalar and array answers

Ask for the Swift type directly. Chat Completions and Responses use a **Structured Output Envelope** to meet OpenAI's strict object-root requirement:

```swift
let answer = try await session.respond(to: "What is 6 times 7?", generating: Double.self)
let colors = try await session.respond(to: "List two colors", generating: [String].self)
```

When the resolved root is a `string`, `number`, `integer`, `boolean`, or `array`, the default `.jsonSchema()` sends a closed object schema with one required `value` field. For example, `{"value":42}` delivers `42` to Swift and subsequent conversation turns. An object you declare yourself, even one with just a `value` property, stays an object.

Responses omits annotations from replayed content parts whose text changes during unwrapping, because citation offsets refer to the original text. Unchanged parts retain their annotations.

Only inner JSON fragments stream to Foundation Models, which controls snapshot timing. Responses holds text without a phase until it can distinguish an answer from commentary or the response completes. Snapshots are provisional: a missing, duplicate or extra field, trailing data, or an invalid inner value can still cause `GeneratedContent.ParsingError` at completion. After detecting a malformed envelope, the adapter stops forwarding answer text but still processes usage and terminal events.

Official OpenAI adapters apply the envelope unconditionally for strict scalar and array roots. The envelope isn't used for non-strict output, `.jsonObject`, function parameters, or native Gemini. For third-party gateways that require bare strict roots or description-hint constraint encoding, configure ``OpenAICompatibleSchemaOptions`` via `compatibleChatModel` / `compatibleResponsesModel` (see <doc:ThirdPartyGateways>).

Local references keep their targets when a schema moves inside `value`. Unsupported subschema positions such as `contains`, `not`, and `patternProperties` fail before dispatch rather than sending potentially dangling references.

#### Value constraints

Official OpenAI adapters always express value constraints as JSON Schema keywords. Gemini uses one mapping for output and tools based on [Interactions structured output](https://aistudio.google.com/docs/structured-output#json-schema-support) and [function calling](https://aistudio.google.com/docs/function-calling#limitations). It keeps inclusive numeric bounds, array counts and the three string formats illustrated in the guide. Sending a keyword doesn't guarantee enforcement in every tool mode.

| Constraint | OpenAI | Gemini |
| --- | --- | --- |
| `enum`, `const` | Enum | Enum |
| `minimum`, `maximum`, `minItems`, `maxItems` | Keyword | Keyword |
| `format` | Keyword | Keyword for `date`, `time`, `date-time`; otherwise hint |
| `exclusiveMinimum`, `exclusiveMaximum`, `multipleOf`, `minLength`, `maxLength`, `pattern`, `uniqueItems: true` | Keyword | Hint |

Gemini hints append to any existing `description` without repeating the corresponding keyword. They guide generation but don't constrain it. For example, an answer that violates `@Guide(/^[a-z]+$/)` fails locally even if `pattern` was only sent as a hint. `format` isn't a separate local validation check.

#### Structural rules

The adapters preserve `type`, `title`, `description`, `properties`, `items`, `enum`, references, and definitions. They use `x-order` to order properties, followed by unlisted properties in sorted key order, and omit `x-order` and `$schema`. They rewrite `definitions` and its references to `$defs` and express `const` as an [equivalent single-value enum](https://json-schema.org/draft/2020-12/json-schema-validation#section-6.1.3). Schema rules apply recursively, not to property names or literal values.

- Put constraints on the referenced schema, not beside `$ref`. A reference retains root definitions, omits sibling annotations, and rejects sibling constraints. Gemini omits annotations such as `default`, `examples`, and `x-` extensions.
- Strict OpenAI output rejects a root union. Function parameters require an object root on both protocols. These checks and the envelope decision follow local `$ref` chains without inlining definitions. Missing or circular root targets fail before dispatch; recursive properties are allowed.
- Strict OpenAI schemas and Gemini reject `allOf` instead of losing whole branches. Gemini also [ignores unions alongside `type`](https://aistudio.google.com/docs/structured-output#combining-schemas), so use a standalone `anyOf`. Strict OpenAI and Gemini schemas express `oneOf` as `anyOf`; local validation still requires exactly one match.
- Strict OpenAI schemas reject `prefixItems` and schema-valued `additionalProperties`. Gemini supports both and applies `items` [after the tuple positions](https://json-schema.org/understanding-json-schema/reference/array#additionalitems). All destinations require a single schema for `items`.

When an adapter detects a shape it can't express, it throws [`LanguageModelError.unsupportedGenerationGuide`](https://developer.apple.com/documentation/foundationmodels/languagemodelerror/unsupportedgenerationguide(_:)) before authentication or HTTP. This isn't a complete server-side schema check. No adapter infers capabilities from model names or retries a rejected schema in a different format.

#### Server-side tool settings

Setting `tools.schema.strict` to `false` omits `strict` on Chat functions but sends `"strict": false` on Responses functions, because [Responses can normalize an omitted setting to strict](https://developers.openai.com/api/docs/guides/function-calling#strict-mode).

With active tools, ``OpenAIToolOptions/parallelToolCalls`` can allow multiple calls, limit the model to at most one, or leave the decision to the server (`nil`). This doesn't control local scheduling or replace `GenerationOptions.toolCallingMode`. ``GeminiInteractionsModel`` never sends `strict` or `parallel_tool_calls`.

### Client-Side `@Guide` Validation

All three adapters check required fields, types, and `@Guide` constraints against the original `GenerationSchema`, independently of the format, constraint encoding, or tool strictness.

For structured answers and tool arguments, `additionalProperties: false` tells the server not to generate extra fields. Local validation tolerates them, including in nested objects. `@Generable` ignores undeclared fields, but they remain in `rawContent`, transcripts, and replay. A schema-valued `additionalProperties` still constrains the extra values. The OpenAI envelope itself still requires exactly one `value` field.

- **Structured outputs**: Final JSON text (after stripping an outer Markdown fence in `.jsonObject` mode) is parsed and validated against every original `@Guide` constraint. Truncated JSON, missing required fields, or constraint violations throw `GeneratedContent.ParsingError` after notifying ``TokenUsageObserver`` so consumed tokens remain accounted for.
- **Integer precision**: An integer field accepts `1.0` and `1e3`, but not a fraction that rounds to a whole number. Because `GeneratedContent` stores numbers as `Double`, the adapters reject integers that would change value during delivery. Use a string for identifiers that must preserve every digit.
- **Tool call arguments**: Before any tool call is emitted to `LanguageModelSession` (and before `Tool.call(arguments:)` runs), all three adapters require a tool enabled for this turn and validate the assembled JSON arguments against its original `GenerationSchema`. Disabled or unknown tools, malformed or non-object JSON arguments, and schema violations throw `GeneratedContent.ParsingError` on all three adapters; structurally corrupted wire tool frames throw ``RemoteModelError/incompatibleEndpoint(statusCode:providerCode:message:)`` (such as a missing or blank tool name on any adapter, a missing or blank `call_id` on OpenAI Responses—Chat Completions and Gemini synthesize missing or blank IDs—non-string argument fragments or final snapshots on OpenAI, non-string `arguments_delta` fragments on Gemini where `step.start` `arguments` may be a JSON object, or conflicting `done` arguments on OpenAI Responses).
- **Tool execution**: Failed, cancelled, incomplete, or content-filtered rounds do not dispatch tools. A completed Responses envelope cannot authorize a function item marked `incomplete`. Gemini holds validated calls across continuation hops until the interaction finishes with `requires_action` or `completed`, and discards calls from failed attempts before retrying.

### Tool Pairing and Parallel Tool Assembly

Before encoding any outbound transcript, the shared bridge performs a pre-scan to enforce **tool pairing**:

- Each tool output (`Transcript.Entry.toolOutput`) consumes one earlier invocation (`Transcript.Entry.toolCalls`) with the same tool name and ID. A result cannot match a future call, and the next prompt starts a new set of pending calls.
- Orphaned outputs, duplicate results, and invocations without matching outputs are pruned before inspecting attachments.

On ``OpenAIChatCompletionsModel``, streaming parallel tool calls are assembled collision-safely even when OpenAI-compatible gateways reuse `index: 0` across distinct tool invocations. On ``OpenAIResponsesModel``, guided generation suppresses intermediate `commentary` messages. With strict or non-strict `.jsonSchema`, the adapter streams `final_answer` text and holds unphased text until its phase is known or the response completes.

For an enveloped answer, `final_answer` identifies a message's role, not its end. The first unfinished answer message streams incrementally. Later messages wait for `response.output_item.done` or response completion so they can't interrupt an earlier JSON fragment. An unphased placeholder can still supply the envelope prefix, even if initially empty.

Both output formats join Responses text fragments without inserting separators, even inside a JSON string. The session receives one validated result. In `.jsonObject` mode, text is held until validation. Same-origin replay preserves separate messages and their IDs in order, including empty messages identified only when added. A displayed response retains its fragments even if all tool calls are pruned. When a tool round has no displayed response, its messages are retained as long as one call remains paired.

If a Responses gateway supplies aggregate `output_text` but no answer beyond whitespace, the adapter validates the aggregate against the requested envelope and original schema before dispatching tools. An aggregate that only repeats held commentary isn't a separate answer.

### Reasoning Continuity, Pruning, and Origin Isolation

`ContextOptions.reasoningLevel` controls effort for this turn (`.light` → `"low"`, `.moderate` → `"medium"`, `.deep` → `"high"`). `.custom(raw)` sends the supplied string without trimming. An empty or whitespace-only identifier throws ``RemoteModelError/invalidRequest(message:)``; use `nil` to omit the field. This setting doesn't select which history to replay.

Opaque reasoning can only return to the same credential-free canonical origin (`resolvedEndpoint|protocol|modelID`). Default ports, escape hex case and percent-encoded unreserved characters compare as equivalent. For example, `/%61` and `/a` match, but `%2F` isn't a path separator. Changing the native Gemini version changes the origin.

**Keep transcripts separate for each account and tenant.** The canonical origin doesn't distinguish credentials, headers or query parameters such as `?tenant=A` and `?tenant=B`. Also keep separate transcripts if a proxy treats equivalent path spellings as different destinations. Supplying a transcript explicitly shares its conversation history, including eligible reasoning.

- **Responses**: ``OpenAIResponsesModel/Options/reasoningScope`` defaults to `.currentTurn`, which includes active tool rounds. `.allTurns` also retains earlier turns. The adapter replays encrypted items in wire order with their original IDs and uses `call_id` to pair tools.
- **Chat Completions**: Official OpenAI Chat Completions doesn't expose reasoning replay fields. For third-party Chat Completions reasoning dialects (`reasoning_content`, `reasoning`, OpenRouter `reasoning_details`, Gemini `thought_signature`, or `<think>` tag extraction), use `OpenRouterEndpoint`, vendor presets (`DeepSeekEndpoint`, `OllamaEndpoint`, `VLLMEndpoint`), or `compatibleChatModel` (see <doc:OpenRouterGuide> and <doc:ThirdPartyGateways>).
- **Gemini Interactions**: [Stateless conversations](https://aistudio.google.com/docs/thinking#stateless-mode) retain all same-origin `thought` steps in their original order, including prior user turns and signatures without summaries. Text is displayed incrementally, while the original text and image summary blocks remain separate for replay. This can increase the amount of history sent on subsequent turns. Setting `thinkingSummaries: .none` doesn't discard signatures.

Replay metadata is conversation content, not a diagnostic. URLs in completed Responses messages, Gemini citations, and Gemini thought summaries retain their queries and fragments. The adapters don't fetch these links. They can contain temporary credentials, so protect the entire transcript when saving or exporting it. The library's own canonical origin tag excludes URL user information, query, and fragment.
