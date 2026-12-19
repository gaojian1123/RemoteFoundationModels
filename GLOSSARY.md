# Remote Foundation Models

The domain of bridging Apple's local language-model session abstraction to stateless remote inference services across multiple provider protocols while preserving privacy, structured constraints, and multi-round tool execution.

## Language

**Inference Turn**:
A single end-to-end model invocation from a prepared conversation history through final assistant output, potentially spanning multiple network attempts or **Continuation Hop** exchanges behind one caller-visible response.
_Avoid_: Request, round-trip, API call

**Wire Protocol Dialect**:
The provider-specific request and streaming response grammar through which an **Inference Turn** is exchanged with a remote service (such as chat-completions, responses, or interactions).
_Avoid_: Provider SDK, API wrapper, client

**Wire Variation**:
A difference in how endpoints using the same **Wire Protocol Dialect** express or accept a feature, such as a token limit or streamed usage reporting. A change of address or credentials alone is not a **Wire Variation**.
_Avoid_: Compatibility mode, transport customization

**Remote Endpoint**:
A destination and the access context used to reach it for **Model Discovery** or an **Inference Turn**. A single endpoint can serve multiple models and more than one **Wire Protocol Dialect**, so it does not by itself identify a **Canonical Origin**.
_Avoid_: Base URL, model, canonical origin

**Model Identifier**:
The value that selects a model at a **Remote Endpoint**. Different endpoints can use the same identifier for different models.
_Avoid_: Display name, model name, global model ID

**Model Discovery**:
The enumeration of models advertised by a **Remote Endpoint**. A listing alone does not establish that a model supports a particular **Wire Protocol Dialect** or feature.
_Avoid_: Capability probing, model selection

**Advertised Capability**:
An indication from **Model Discovery** that a model supports or lacks a feature. Missing information means support is unknown, not that the feature is unsupported.
_Avoid_: Verified capability, detected capability

**Declared Capability**:
A feature a configured model presents to a session as available for an **Inference Turn**, independently of any **Advertised Capability**.
_Avoid_: Discovered capability, probed capability

**Canonical Origin**:
The normalized, credential-free identity combining a resolved endpoint address, **Wire Protocol Dialect**, and **Model Identifier**, used to validate whether opaque reasoning state may be safely replayed.
_Avoid_: Base URL, endpoint string, provider tag

**Committed Output Barrier**:
The irreversible point in an **Inference Turn** at which visible assistant output, reasoning, or tool calls have been emitted to the caller, ending eligibility for automatic transient retries.
_Avoid_: First byte, streaming started, response received

**Tool Pairing**:
The invariant that every tool result sent to a remote model matches a retained tool invocation from an earlier assistant step, dropping orphaned results and dangling invocations before encoding.
_Avoid_: Tool matching, history filtering

**Prior-Turn Reasoning Pruning**:
The default policy of discarding reasoning traces from earlier user turns while preserving current-turn reasoning across multi-round tool execution so intermediate chain-of-thought does not accumulate unboundedly.
_Avoid_: Reasoning truncation, thinking cleanup

**Schema Encoding**:
The caller-selected wire strategy for serializing output and tool parameter schemas against a remote service—full strict schema, reduced universal-keyword portable schema with constraints folded into descriptions, or (for OpenAI protocols) prompt-guided plain JSON mode—always backed by full client-side verification against the original schema.
_Avoid_: Structured output tiers, fallback levels, schema fallback, JSON mode

**Continuation Hop**:
An additional stateless network exchange within a single **Inference Turn** triggered when a remote service returns a continuation token indicating more work remains before the turn completes, bounded by a fixed hop ceiling.
_Avoid_: Retry, pagination, follow-up turn

**Ephemeral Same-Origin Transport**:
A zero-persistence network transport policy with no cookies, disk cache, or shared credential store that preserves authentication only across same-origin redirects and refuses cross-origin redirects.
_Avoid_: HTTP client, session pool, network layer
