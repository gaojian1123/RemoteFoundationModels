## Summary

<!-- Briefly describe what this PR changes and why. -->

## Related Issue

<!-- Link related issue(s), e.g. `Closes #123` or `Relates to #123`. -->

## Architectural Invariants

Confirm all applicable package invariants from [CONTRIBUTING.md](https://github.com/gaojian1123/RemoteFoundationModels/blob/main/CONTRIBUTING.md) are preserved:

- [ ] **Zero external runtime dependencies**: Apple system frameworks only.
- [ ] **Zero `UIKit` / `AppKit` imports**: Strictly cross-platform across iOS, macOS, visionOS, and watchOS.
- [ ] **Target isolation**: `Sources/RemoteFoundationModelsWire/` contains zero `FoundationModels` imports.
- [ ] **Keyless configurations**: Every `Executor.Configuration` remains a pure `Hashable & Sendable` value with no secrets or closures.
- [ ] **Privacy & stateless defaults**: Ephemeral `URLSession` pools (no cookies/disk cache), stateless server-storage defaults, stripped auth headers in `OutboundRequestObserver`, and cross-origin redirect refusal.
- [ ] **Zero warnings & focused files**: Debug and Release builds succeed with zero warnings, and non-test Swift files stay within the 800-line ceiling.

## Verification

- [ ] Ran `./scripts/check.sh` locally on macOS 27+ / Xcode 27+ (or `./scripts/check.sh --lint` if OS 27 toolchain is unavailable, noting what remains unverified).
- [ ] Formatted Swift changes with `./scripts/format.sh` (once PR #1 / `swift-format` setup lands).
- [ ] Added or updated deterministic offline tests for new or fixed behavior.
- [ ] *(Optional — wire/provider changes)* Ran gated live smoke tests (`RFM_LIVE_TESTS=1`) against affected provider(s).

### Test Notes

<!-- Summarize verification output or note any skipped checks / live smoke results (redact all API keys). -->
