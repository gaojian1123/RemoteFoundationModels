# Keep strict OpenAI output envelopes on the wire

[OpenAI requires an object root](https://developers.openai.com/api/docs/guides/structured-outputs#supported-schemas) for strict structured answers, even when Foundation Models requests a number or an array. [Live calls to both Chat Completions and Responses](https://github.com/gaojian1123/RemoteFoundationModels/issues/33) confirmed that a single required `value` field satisfies this contract. Official OpenAI adapters apply a **Structured Output Envelope** unconditionally for strict answers whose resolved root is a string, number, integer, boolean, or array, with no other fields allowed.

## Considered Options

- **Require callers to opt in, or expose a bare-root escape hatch in official core.** Requiring opt-in leaves default adapters unable to serve strict scalar and array answers on official OpenAI endpoints, while keeping a bare-root toggle on official `OpenAIStructuredOutput` invites misconfiguration on official calls. Third-party gateways that accept bare strict values opt out explicitly via `OpenAICompatibleSchemaOptions(wrapsNonObjectRoots: false)` implemented in `RemoteFoundationModelsOpenAICompatible` ([ADR 0011](0011-split-official-core-and-openai-compatible-dialect-extensions.md)). We neither infer support from the host nor [retry rejected schemas in a different format](0003-retire-automatic-compatibility-and-schema-fallbacks.md).
- **Buffer every enveloped answer.** This would hide invalid partial results, but it would also delay valid output until the entire answer arrived. We forward only the inner JSON fragments as they arrive, leaving snapshot generation to Foundation Models.

## Consequences

- The requested schema, not the shape of a response, determines whether to unwrap. A caller's own object with a `value` field stays intact. Root unions, function parameters, non-strict and prompt-guided answers, and native Gemini keep their existing behavior.
- Responses still holds unphased text until its role is known or the response completes. Even a well-formed envelope can turn out to be commentary, and a fragment already delivered cannot be retracted.
- The original `GenerationSchema` remains authoritative for the inner value. If the envelope proves invalid after partial delivery, stop forwarding answer text, consume the remaining stream for usage and terminal events, and fail rather than return a partial value. Cancellation and the committed output barrier still apply.
- The transcript and subsequent assistant messages contain the logical answer. Same-origin replay must preserve message identity, ordering, and reasoning without reintroducing the envelope from stored provider metadata.
