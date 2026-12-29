# Share endpoint access and let callers of the transport consume responses

`RemoteEndpoint` owns the explicit base URL, authentication, extra headers, and transport for both model discovery and inference—and serves as the typed model factory for its destination ([ADR 0012](0012-typed-endpoint-model-factories-and-inout-options.md)). Each model selects an identifier and a wire protocol dialect; its executor configuration contains only the address, identifier, caller-declared model support, and inference options, never credentials, headers, or closures. This lets an application reuse access settings without making discovery mandatory or treating advertised capabilities as verified support.

## Considered Options

- **Configure discovery and each model independently.** This makes a single model slightly shorter to construct, but a catalog and its models can accidentally use different accounts, tenant headers, or transports. Standard catalogs belong on the endpoint; an application with a custom catalog can supply model identifiers directly.
- **Put provider-specific customization in a transport.** Rewriting bytes cannot reliably implement schema validation, reasoning replay, continuation hops, or the committed output barrier. Keep those decisions in the three adapters, use native `FoundationModels` controls where they express the same intent, and keep independent wire variations explicit.
- **Require separate buffered and streaming operations.** `HTTPTransport.send(_:)` returns one cancellable byte stream. The shared HTTP client decides whether to collect a catalog, consume a JSON response, or parse SSE, and limits error bodies to 64 KiB. A custom transport need not implement the same request twice.

## Consequences

- The built-in transports use fixed ephemeral, same-origin settings. `HTTPTransports.shared` is borrowed. `makeDedicated()` returns a transport and a separate `close` closure so only the owner can permanently cancel that instance, including in-flight reads; subsequent sends fail with `CancellationError`.
- Request and event timeouts and retry budgets belong to operations. Backoff mechanics are internal. Token usage remains observable even when client-side validation fails; inspecting raw requests requires a trusted transport that protects credentials and content.
- Model options are not a persistent configuration format. Apps choose what to save. Responses and Interactions request `store: false` unconditionally; this is independent of implicit prefix caching.
