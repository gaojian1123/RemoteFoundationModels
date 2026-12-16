# Retire automatic compatibility probing and HTTP 400 schema fallbacks

`RemoteFoundationModels` exists primarily as a deterministic protocol adapter mapping Apple `FoundationModels` semantics onto remote wire protocols rather than a black-box gateway compatibility layer. We retire OpenAI's `.adaptive` runtime compatibility mode (L1/L2/L3 parameter stripping, non-streaming tool fallback, `deferReasoning`, shared mutable `OpenAIAdaptiveStateBox` latches, and `CompatibilityEventObserver`) as well as automatic HTTP 400 structured-output degradation (`PreparedGenerationSchema.classifyRejection`, `allowsPortableSchemaFallback`, and `allowsJSONObjectFallback`), replacing them with explicit, stateless static protocol options (`schemaEncoding`, `usesStrictToolSchemas`, `usesLegacyMaxTokens`, `includesStreamUsage`, and `replaysItemIDs`).

## Considered Options

- **Keep `.adaptive` and HTTP 400 fallback with structured-field-first matching (`error.param`, `error.code`, FastAPI 422 `detail[].loc`)**: Rejected because third-party OpenAI-compatible gateways frequently omit structured error fields and return free-form prose, leaving runtime probing dependent on brittle English substring heuristics that risk silent false positives and permanent capability latching across sessions.
- **Keep only L2 corrupted streaming tool JSON fallback (non-message-based)**: Rejected because automatic mid-turn retries require deferring streamed reasoning output (`deferReasoning`) whenever tools are active and blur the stateless adapter model.
- **Drop all OpenAI-compatible static switches and support official endpoints only**: Rejected because a small set of explicit, positive-named static switches (`schemaEncoding`, `usesStrictToolSchemas`, `usesLegacyMaxTokens`, `includesStreamUsage`, `replaysItemIDs`) cleanly covers common wire differences without runtime guesswork or silent violations of `GenerationOptions`.

## Consequences

- `OpenAIChatCompletionsModel`, `OpenAIResponsesModel`, and `GeminiInteractionsModel` are completely stateless per-turn protocol adapters with zero shared mutable capability latches; every turn executes one `RemoteHTTPClient` stream (preserving pre-commit transient `RetryPolicy` retries and `RemoteHTTPClient` semantic error mapping into `LanguageModelError`).
- `OpenAICompatibilityCapabilities`, `CompatibilityPolicy`, `CompatibilityEvent`, `CompatibilityEventObserver`, `OpenAIAdaptiveStateBox`, `OpenAICompatibilityClassifier`, and `PreparedGenerationSchema+Rejection.swift` are removed.
- `schemaEncoding` (`OpenAISchemaEncoding`: `.strict` / `.portable` / `.jsonObject`; `GeminiSchemaEncoding`: `.strict` / `.portable`) explicitly controls both output and tool parameter schema encoding while always preserving full client-side `@Guide` validation against the original `GenerationSchema`.
- Callers targeting non-conformant OpenAI-compatible gateways configure wire differences explicitly up front (optionally informed by `ModelDiscoveryClient`) rather than relying on automatic HTTP 400 retries; `omitsTemperature`, `avoidsNonAutoToolChoice`, and non-standard `sendsToolStreamParameter` are removed so explicit `GenerationOptions` are never silently altered.
