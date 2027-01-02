# Remote Foundation Models

The domain of bridging Apple's language-model sessions to stateless remote inference protocols while preserving structured constraints and multi-round tool execution.

## Language

**Inference Turn**:
A single end-to-end model invocation from a prepared conversation history through final assistant output, potentially spanning multiple network attempts or **Continuation Hop** exchanges behind one caller-visible response.
_Avoid_: Request, round-trip, API call

**Runtime Core**:
The shared, protocol-independent internal target (`RemoteFoundationModelsCore`) that owns caller-facing shared domain types alongside byte-level HTTP execution, SSE framing, idle watchdogs, pre-commit retries, transcript bridging, **Tool Pairing**, **Turn Controls** validation, **Committed Output Barrier** enforcement, `GenerationSchema` normalization and local validation, and **Model Discovery**. All official and gateway targets build on it behind `package`-scoped seams rather than duplicating runtime infrastructure.
_Avoid_: Shared utilities, common helpers, base SDK

**Protocol Family**:
A group of **Wire Protocol Dialects** sharing the same access and **Model Discovery** conventions. OpenAI-compatible and native Gemini are different families even when served by the same provider.
_Avoid_: Provider, vendor, host

**Wire Protocol Dialect**:
The request and streaming response grammar through which an **Inference Turn** is exchanged with a remote service (such as Chat Completions, Responses, or Interactions).
_Avoid_: Provider SDK, API wrapper, client

**Wire Variation**:
A difference in how endpoints using the same **Wire Protocol Dialect** express or accept a feature, such as a token limit, streamed usage reporting, schema **Constraint Encoding**, or vendor reasoning replay. Explicit third-party OpenAI **Wire Variations** live in the internal `RemoteFoundationModelsOpenAICompatible` target through a **Dialect Extension** rather than in `RemoteFoundationModelsOpenAI`'s official protocol options. A change of address or credentials alone is not a **Wire Variation**.
_Avoid_: Compatibility mode, transport customization

**Dialect Extension**:
A pure-value, `package`-scoped hook conformance (`OpenAICompatibleExtension`) attached to a non-generic OpenAI model (`OpenAIChatCompletionsModel` or `OpenAIResponsesModel`) to express explicit third-party **Wire Variations**, provider routing, single-pass stream metadata extraction, and same-origin replay fields without introducing vendor model subclasses, generic model parameters, or direct channel emission.
_Avoid_: Middleware, transport wrapper, vendor model subclass, plugin

**Remote Endpoint**:
A typed destination, access context, and model factory (`RemoteEndpoint<API>`) for one **Protocol Family** or vendor `OpenAICompatibleAPI` dialect tag (`OpenAIEndpoint`, `GeminiEndpoint`, `OpenRouterEndpoint`, `DeepSeekEndpoint`, `OllamaEndpoint`, `VLLMEndpoint`), shared by **Model Discovery** and inference. A single endpoint can serve multiple models and more than one **Wire Protocol Dialect**, so it does not by itself identify a **Canonical Origin**.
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

**Model Support**:
A description of a model's features, **File Inputs**, and **Data Outputs**, supplied by the caller or taken from the **Wire Protocol Dialect**'s preset. It does not grant permission to send attachments, authorize **Hosted Tools**, or verify support at the **Remote Endpoint**.
_Avoid_: Detected support, attachment permissions

**File Input**:
A non-image attachment represented as UTF-8 text, an inline document, or inline audio in a specific format. **Model Support** declares accepted formats; the **Wire Protocol Dialect** determines how they are encoded and which message roles can carry them.
_Avoid_: File permission, source type filter

**Data Output**:
A non-text deliverable a model is declared able to produce as a top-level transcript data entry—such as generated media, citations, or a **Hosted Tool** result. **Model Support** declares accepted **Data Outputs**; it does not verify server support or authorize **Hosted Tools**.
_Avoid_: Output attachment, custom entry, data permission

**Declared Capability**:
A feature a configured model presents to a session from its **Model Support**, independently of any **Advertised Capability**. Vision covers both native images and image data.
_Avoid_: Discovered capability, probed capability

**Canonical Origin**:
The normalized, credential-free identity combining a resolved endpoint address, **Wire Protocol Dialect**, and **Model Identifier** (using the served **Model Identifier** when a router or fallback gateway reports one) that determines eligibility for replay. It does not identify an account or tenant.
_Avoid_: Base URL, endpoint string, provider tag

**Replay Metadata**:
Provider data attached to a conversation entry to reconstruct it for a later **Inference Turn** at the same **Canonical Origin**. It can include complete URLs, reasoning signatures, and tool arguments.
_Avoid_: Diagnostics, log data

**Committed Output Barrier**:
The irreversible point in an **Inference Turn** at which visible assistant output, reasoning, **Data Outputs**, or tool calls have been emitted to the caller—or a side-effect-capable hosted container tool (`shell` or `code_interpreter` using an existing container or allowlist network policy, or observed container tool activity) has committed the attempt—ending eligibility for automatic transient retries.
_Avoid_: First byte, streaming started, response received

**Tool Pairing**:
The invariant that every tool result sent to a remote model matches a retained tool invocation from an earlier assistant step, dropping orphaned results and dangling invocations before encoding.
_Avoid_: Tool matching, history filtering

**Hosted Tool**:
A server-executed built-in tool configured for a **Wire Protocol Dialect** (such as web search, image generation, code execution, or file search), distinct from an application-executed local tool and from a **Native Output Modality**.
_Avoid_: Remote function, proxy tool, built-in callback

**Native Output Modality**:
A non-text output format requested directly through a **Wire Protocol Dialect**'s response format or modality settings (such as Gemini image or audio, or Chat Completions audio), rather than invoked as a **Hosted Tool**.
_Avoid_: Media tool, output tool

**Turn Controls**:
Settings for one **Inference Turn** that can inherit, omit, or replace request defaults or narrow tool selection. Requesting a different **Native Output Modality** does not authorize additional **Hosted Tools** or local tools.
_Avoid_: Dynamic tools, per-turn authorization, runtime tool injection

**Reasoning Replay Scope**:
The span of reasoning history eligible for reuse within a **Canonical Origin**. Current-turn replay includes the active tool loop; all-turn replay also includes earlier user turns, as required by stateless Gemini Interactions.
_Avoid_: Reasoning level, summary visibility

**Structured Output Format**:
How a **Remote Endpoint** is asked to produce a structured answer: a strict or best-effort response schema, or a prompt-guided JSON object. The choice does not affect function parameters.
_Avoid_: JSON mode, schema fallback

**Structured Output Envelope**:
A single-field object that carries a non-object structured answer as a **Wire Variation**—applied unconditionally by official OpenAI adapters for strict scalar and array roots, and configurable via a **Dialect Extension** for third-party gateways. An object requested by the caller is the answer itself, not an envelope, even when its shape is identical.
_Avoid_: Wrapper type, response envelope, schema fallback

**Constraint Encoding**:
How an output or function parameter schema expresses a value constraint to a **Remote Endpoint**: as a schema keyword (always used by official OpenAI adapters) or as a description hint (used by native Gemini for selected constraints and available to third-party OpenAI gateways via a **Dialect Extension**). The original constraints remain the local acceptance criteria.
_Avoid_: Structured output tiers, fallback levels, schema fallback, JSON mode

**Continuation Hop**:
An additional stateless network exchange within a single **Inference Turn** triggered when a remote service returns a continuation token indicating more work remains before the turn completes, bounded by a fixed hop ceiling.
_Avoid_: Retry, pagination, follow-up turn

**Ephemeral Same-Origin Transport**:
A zero-persistence network transport policy with no cookies, disk cache, or shared credential store that preserves authentication only across same-origin redirects and refuses cross-origin redirects.
_Avoid_: HTTP client, session pool, network layer
