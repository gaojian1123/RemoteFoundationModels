---
applyTo: "**"
excludeAgent: "cloud-agent"
---

# Repository Code Review Guidelines

Review pull requests for correctness, concurrency, privacy, schema, and API-contract defects that `./scripts/check.sh` does not catch. Treat [CODING_STANDARDS.md](../../CODING_STANDARDS.md), [CONTRIBUTING.md](../../CONTRIBUTING.md), [GLOSSARY.md](../../GLOSSARY.md), and [docs/adr/](../../docs/adr/) as the authoritative sources of truth.

## High-Signal Priorities

- **Concurrency & cancellation**: Verify `Task.isCancelled` checks and pre-buffered FIFO draining run under the same `Mutex` lock as continuation registration (`CODING_STANDARDS.md` §1), and that task cancellation never surfaces as normal EOF or triggers a retry.
- **Schema & JSON parity**: Keep `normalizeNode`, client-side `validate*`, and emitted wire schemas aligned (`CODING_STANDARDS.md` §5). Check `allOf` intersection semantics, local `$ref`/`$defs` resolution, object-valued `additionalProperties`, exact integer bounds and canonical numeric equality, opaque `const`/`enum` literals, and explicit JSON `null` vs. absent fields (`CODING_STANDARDS.md` §2).
- **Privacy, transport & error boundaries**: Check **Ephemeral Same-Origin Transport** invariants (no cookies, caches, or credential storage; refusing cross-origin redirects; non-2xx error-body caps), credential-free error diagnostics (`CODING_STANDARDS.md` §3), quota depletion vs. transient throttling, and token usage reporting before throwing parsing errors (`CODING_STANDARDS.md` §4).
- **Platform, docs & test accuracy**: Flag `#available` guards that skip OS 27.0–27.1 coverage unintentionally, mismatched `UTType` or MIME handling, standalone README/DocC Swift snippets that fail to compile, and doc comments or guides that promise stronger guarantees than the implementation or overstate third-party provider defaults (such as catalog filters, modality defaults, or pagination behavior) without confirmation against primary provider docs or a live read-only probe.

## Respect Accepted Architectural Decisions

Before recommending design changes or new public API, verify the suggestion preserves accepted invariants in `CONTRIBUTING.md`, `GLOSSARY.md`, and `docs/adr/`:

- **Keyless `Canonical Origin`** (ADR 0004, ADR 0005): Origins identify `(resolved endpoint, wire protocol dialect, model identifier)` without credentials, query parameters, or tenant tags. Do not request embedding credentials, credential digests, or query discriminators in replay origins; callers keep separate transcripts per tenant or account.
- **Explicit `Wire Variation`, zero automatic fallbacks** (ADR 0003): Gateway differences are configured explicitly up front. Do not propose automatic HTTP 400 option-stripping, schema-downgrade retries, or runtime capability probing.
- **Transport & endpoint seams** (ADR 0002, ADR 0004, ADR 0005): Keep `HTTPTransport` byte-oriented (`RemoteHTTPClient` owns SSE framing, idle timeouts, and pre-commit retries), keep custom credential headers on `RemoteAuthentication` rather than adding duplicate transport switches, treat configured endpoint prefixes as opaque, and preserve unreserved percent-escape and hex-case equivalence on origin comparison rather than requesting bytewise comparison.
- **Schema-driven `Structured Output Envelope`** (ADR 0006): Unwrapping is determined by the requested schema, never by inspecting response JSON shape.
- **Diagnostics & replay boundaries** (`CODING_STANDARDS.md` §3, `docs/adr/`): Enforce the documented boundary between credential- and content-free library diagnostics and persisted transcript replay metadata (including signed-thought handling) rather than proposing ad-hoc redaction or retention rules.

## Public API Compatibility & Review Scope

- **Breaking changes**: Apply the target release's compatibility rules in `CONTRIBUTING.md`. Check existing call sites, including initializer references and exhaustive switches. Starting with `1.0.0`, flag incompatible changes within the same major version even if a replacement exists. Verify breaking PRs carry `breaking-change` and that callers, tests, READMEs, and DocC agree.
- **Deprecations**: For compatible replacements in `1.x` and later, check that the old declaration still works and its deprecation directs callers to the replacement. For intentional pre-1.0 minor redesigns, avoid requesting temporary shims.
- **Stay in scope and skip mechanical checks**: Limit suggestions to behavior introduced or altered by the PR rather than requesting rewrites of untouched public contracts. Skip rules enforced mechanically by `./scripts/check.sh` (Swift formatting, 800 effective-LOC limit, `package` declarations, `UIKit`/`AppKit` imports, `@testable` allowlist, DocC warnings), and avoid speculating about compiler warnings on older toolchains without concrete evidence.
