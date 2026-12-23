# Bind protocol families to opaque endpoint prefixes

We keep [explicit wire variations](0003-retire-automatic-compatibility-and-schema-fallbacks.md) and [shared endpoint access](0004-separate-endpoint-access-from-inference.md), but select the protocol family once, when constructing `RemoteEndpoint<API>`. Conditional factories and the `OpenAIEndpoint` and `GeminiEndpoint` aliases make a mismatched model a compile-time error without duplicating authentication, transport, or pagination. The OpenAI-compatible family includes both Chat Completions and Responses, regardless of who runs the server.

## Considered Options

- **Select the directory per lookup and the Gemini version per model.** This let discovery and inference disagree even when passed the same endpoint. Both operations now use the endpoint's version.
- **Use one throwing factory per family with a default URL.** This requires `try` even when the library supplies the address. Only the overloads with an explicit `baseURL` expose address errors to callers. Both forms defer credential resolution until use.
- **Recognize versions and operation suffixes in the URL.** A proxy prefix can legitimately end in `models`, `v1`, or `responses`. Interpreting it could silently route a request elsewhere. Both factories check the address, not its path semantics. Only the default OpenAI prefix supplies `/v1`; native Gemini always appends the selected version.
- **Retain all flat model switches.** Execution budgets and local image encoding have the same meaning on all adapters, but [attachment wire representations and roles](0008-declare-file-inputs-by-representation.md), replay, and schema capabilities differ. Keep independent settings composable and use a protocol's own options for behavior that cannot be shared.

## Consequences

- Canonical origin comparison remains separate from request path construction.
- Neither OpenAI dialect has a field for a top-K count. Only Chat can send a seed, and the wire encoder requires a signed 64-bit integer. Reject unsupported sampling before authentication rather than silently changing the request.
- [Stateless Gemini](https://aistudio.google.com/docs/thinking#stateless-mode) replays all same-origin thought steps. Explicit sampling is rejected rather than silently ignored; [argument streaming](https://aistudio.google.com/docs/function-calling#stream-function-call-arguments) requires an explicit preview selection on `v1beta` and active functions.
- Chat tag extraction is opt-in because tags can be literal output. Replay scope applies to both reasoning and tool signatures, not to the underlying tool pairs.
- [OpenAI](https://developers.openai.com/api/docs/guides/reasoning#preserve-reasoning-without-stored-responses) returns encrypted reasoning by default with `store: false`, but [Meta](https://dev.meta.ai/docs/protocols/responses#reasoning-items) requires an explicit `include`. Responses therefore offers `requestsEncryptedReasoning` as an opt-in, independent of replay scope. We preserve returned item IDs and tool pairing rather than assuming all stateless gateways reject IDs. New exceptions need a documented contract or a reproducible endpoint-specific difference.
- The canonical origin excludes private URL components. Provider URLs inside [replay metadata](0007-separate-replay-data-from-diagnostics.md) are conversation data, not part of that identity.
