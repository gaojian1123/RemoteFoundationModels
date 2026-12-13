# Remote Foundation Models

The domain of bridging Apple's local language-model session abstraction to stateless remote inference services across multiple provider protocols while preserving privacy, structured constraints, and multi-round tool execution.

## Language

**Inference Turn**:
A single end-to-end model invocation from a prepared conversation history through final assistant output, potentially spanning multiple network attempts or **Continuation Hop** exchanges behind one caller-visible response.
_Avoid_: Request, round-trip, API call

**Wire Protocol Dialect**:
The provider-specific request and streaming response grammar through which an **Inference Turn** is exchanged with a remote service (such as chat-completions, responses, or interactions).
_Avoid_: Provider SDK, API wrapper, client

**Canonical Origin**:
The normalized, credential-free identity combining a resolved endpoint address, **Wire Protocol Dialect**, and model identifier, used to validate whether opaque reasoning state may be safely replayed.
_Avoid_: Base URL, endpoint string, provider tag

**Committed Output Barrier**:
The irreversible point in an **Inference Turn** at which visible assistant output, reasoning, or tool calls have been emitted to the caller, ending eligibility for automatic retries, **Structured Output Tiers** downgrades, or **Adaptive Compatibility Latches**.
_Avoid_: First byte, streaming started, response received

**Tool Pairing**:
The invariant that every tool result sent to a remote model matches a retained tool invocation from an earlier assistant step, dropping orphaned results and dangling invocations before encoding.
_Avoid_: Tool matching, history filtering

**Prior-Turn Reasoning Pruning**:
The default policy of discarding reasoning traces from earlier user turns while preserving current-turn reasoning across multi-round tool execution so intermediate chain-of-thought does not accumulate unboundedly.
_Avoid_: Reasoning truncation, thinking cleanup

**Structured Output Tiers**:
The ordered three-level fallback ladder for enforcing output schemas against remote services—full strict schema, reduced universal-keyword portable schema with constraints folded into prose, and prompt-guided plain JSON mode—always backed by full client-side verification against the original schema.
_Avoid_: Schema modes, fallback levels, JSON mode

**Adaptive Compatibility Latches**:
Runtime capability downgrades learned after rejections before the **Committed Output Barrier** from non-conformant gateways and shared across concurrent sessions for an endpoint, trading strict specification enforcement for gateway interoperability.
_Avoid_: Auto-retry, parameter stripping, quirks mode

**Continuation Hop**:
An additional stateless network exchange within a single **Inference Turn** triggered when a remote service returns a continuation token indicating more work remains before the turn completes, bounded by a fixed hop ceiling.
_Avoid_: Retry, pagination, follow-up turn

**Ephemeral Same-Origin Transport**:
A zero-persistence network transport policy with no cookies, disk cache, or shared credential store that preserves authentication only across same-origin redirects and refuses cross-origin redirects.
_Avoid_: HTTP client, session pool, network layer
