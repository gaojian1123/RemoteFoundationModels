# Coding Standards

Judgment-based review standards for `RemoteFoundationModels` covering defects mechanical linters cannot catch. Apply every rule below when authoring or reviewing code; automated invariants live in `./scripts/check.sh` and [CONTRIBUTING.md](CONTRIBUTING.md).

## 1. Concurrency Waiter Registration

- Check `Task.isCancelled` inside the same `Mutex` lock immediately before registering a `CheckedContinuation` within `withTaskCancellationHandler`.
- Drain any pre-buffered items under that same `Mutex` lock before exposing a continuation or resuming a waiter.

## 2. `JSONObject` Null vs. Missing Fields

- Check `if let value = obj["key"], !value.isNull` (or extract via typed accessors such as `.stringValue` / `.objectValue`) when testing optional or error fields.
- Treat explicit JSON `null` as absent rather than present (`obj["key"] != nil` matches `.null` and misclassifies `"error": null` as an error payload).

## 3. URL Credential Redaction

- Redact URLs by stripping `user`, `password`, `query`, and `fragment` via `URLComponents` before embedding them in error diagnostics or persisted `Transcript` metadata, instead of interpolating raw `URL.absoluteString`.
- Treat the URL, headers, and body passed to `HTTPTransport.send(_:)` as unredacted. Keep authentication and request content out of diagnostics.

## 4. Usage Reporting & Pre-Commit Retry Isolation

- Notify `tokenUsageObserver` before throwing `GeneratedContent.ParsingError` so invalid structured outputs still account for consumed tokens.
- Exclude `"failed"` and `"cancelled"` responses before accumulating token usage across retryable attempts.

## 5. Schema Normalization & Validation Parity

- Keep `normalizeNode` and client-side `validate*` checks aligned whenever retaining or adding structural keywords (such as object-valued `additionalProperties` or root `$ref` sibling `$defs`). Exercise strict objects, declaration-preserving schemas, and Gemini independently.
- Cover every new or preserved schema shape with `assertSchemaInvariants` in `PreparedGenerationSchemaTests`.
