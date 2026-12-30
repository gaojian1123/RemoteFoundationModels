---
applyTo: "Sources/RemoteFoundationModelsOpenAI/**/*.swift,Sources/RemoteFoundationModelsOpenAICompatible/**/*.swift,Sources/RemoteFoundationModelsGemini/**/*.swift,Sources/RemoteFoundationModelsCore/Shared/RemoteHTTPClient*.swift,Sources/RemoteFoundationModelsCore/Shared/RemoteEndpoint.swift"
excludeAgent: "cloud-agent"
---

# Wire & Streaming Code Review Guidelines

These rules refine code review for protocol encoders, SSE/unary stream translators, model discovery pagination, and HTTP error decoders. Follow [ADR 0002](../../docs/adr/0002-consolidate-remote-http-client.md), [ADR 0003](../../docs/adr/0003-retire-automatic-compatibility-and-schema-fallbacks.md), [ADR 0005](../../docs/adr/0005-bind-protocol-families-to-opaque-endpoint-prefixes.md), [ADR 0006](../../docs/adr/0006-keep-strict-openai-output-envelopes-on-the-wire.md), and [ADR 0011](../../docs/adr/0011-split-official-core-and-openai-compatible-dialect-extensions.md).

## Ground Every Wire Finding in Real Contracts

Raise wire, framing, pagination, or replay-reconciliation findings only when backed by at least one of:

- A **documented provider contract** (OpenAI Chat Completions / Responses, Gemini Interactions, or a cited compatible gateway specification). Treat auto-generated SDK or OpenAPI shared-schema examples (such as a sibling endpoint's pagination link reused on another response model) as unverified until confirmed against live responses or explicit normative prose.
- A **reproducible real-endpoint behavior** (not an invented synthetic payload). For zero-cost read-only discovery endpoints (such as `GET /models` or `GET /models/user`), probe the live endpoint directly when credentials are present in the environment before proposing or implementing a provider-quirk workaround.
- A **concrete safety or state invariant**:
  - **Committed Output Barrier**: visible text, reasoning, or tool calls emitted to the caller must end pre-commit retry eligibility; unphased or malformed partial output must not prematurely commit or leak.
  - **Cancellation precedence**: cancelled responses and `Task.isCancelled` must take precedence over transient error retries and timeouts.
  - **Tool & output integrity**: validate tool names against advertised definitions and tool/structured arguments against the original schema before dispatch or delivery; keep `Structured Output Envelope` unwrapping schema-driven.
  - **Usage & replay fidelity**: report token usage on parsing errors, exclude failed/cancelled attempts from retry accumulation, and preserve replay item identity, ordering, and signed steps on spec-conformant streams.

## Avoid Synthetic-Stream Heuristic Spirals

- Prefer small, deterministic stream state machines over layered best-effort reconciliation heuristics.
- Treat **protocol-contradictory or contrived synthetic wire sequences** as out of scope. Do not request speculative reconciliation for event permutations that violate provider framing contracts, such as:
  - Mixing indexed and unindexed `content_part` deltas within a single message alongside contradictory completion or annotation indices.
  - Interleaving or mutating an earlier output item's partial JSON token after a later output item has already closed that JSON structure.
  - Combining simultaneous terminal block repartitioning, partial prefix citation rewrites, text truncation/extension, and refusal injection in one terminal snapshot.
- When reviewing follow-up commits that address an earlier review comment, evaluate whether the fix upholds real protocol invariants rather than probing newly added guards with increasingly baroque permutations.

## Embedded Error Sniffing & Wire Equality

- Keep HTTP 200 embedded/flat error detection strict (for example, requiring complete structured validation shapes) so ordinary non-error metadata frames never abort healthy streams. Do not weaken HTTP 200 sniffing for hypothetical malformed keys when non-2xx responses already extract error messages permissively.
- Check for order-independent JSON comparison (`isJSONSchemaEqual(to:)`) whenever comparing constructed wire objects against decoded payloads whose dictionary key order may differ.
