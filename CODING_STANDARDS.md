# Coding Standards

Judgment-based review standards for `RemoteFoundationModels` covering defects mechanical linters cannot catch. Apply every rule below when authoring or reviewing code; automated invariants live in `./scripts/check.sh` and [CONTRIBUTING.md](CONTRIBUTING.md).

## 1. Concurrency Waiter Registration

- Check `Task.isCancelled` inside the same `Mutex` lock immediately before registering a `CheckedContinuation` within `withTaskCancellationHandler`.
- Drain any pre-buffered items under that same `Mutex` lock before exposing a continuation or resuming a waiter.

## 2. `JSONObject` Null vs. Missing Fields

- Check `if let value = obj["key"], !value.isNull` (or extract via typed accessors such as `.stringValue` / `.objectValue`) when testing optional or error fields.
- Treat explicit JSON `null` as absent rather than present (`obj["key"] != nil` matches `.null` and misclassifies `"error": null` as an error payload).

## 3. Diagnostics and Replay Metadata

- Keep logs and default error descriptions independent of request and response content. Use the error category, HTTP status, declared field path, byte offset, or violated rule, not provider text, tool identifiers, generated values, or an app error's description.
- Strip `user`, `password`, `query`, and `fragment` via `URLComponents` from library-generated origin tags, executor addresses, and diagnostic URLs. Keep authentication values out of provider error details.
- Treat requests, transcripts (including provider URLs and signed steps), and structured error details as sensitive data, not log messages. Preserve replay fields without applying diagnostic redaction. Never reconstruct an app-defined error to edit its description.

## 4. Usage Reporting & Pre-Commit Retry Isolation

- Notify `tokenUsageObserver` before throwing `GeneratedContent.ParsingError` so invalid structured outputs still account for consumed tokens.
- Exclude `"failed"` and `"cancelled"` responses before accumulating token usage across retryable attempts.

## 5. Schema Normalization & Validation Parity

- Keep `normalizeNode` and client-side `validate*` checks aligned whenever retaining or adding structural keywords (such as object-valued `additionalProperties` or root `$ref` sibling `$defs`). Exercise strict objects, declaration-preserving schemas, and Gemini independently.
- Cover every new or preserved schema shape with `assertSchemaInvariants` in `PreparedGenerationSchemaTests`.
