# Contributing to RemoteFoundationModels

Thank you for your interest in contributing to `RemoteFoundationModels`!

## Requirements

- **Swift 6.4+** (`swift-tools-version: 6.4`, Swift 6 language mode with `ExistentialAny`, `InternalImportsByDefault`, `MemberImportVisibility`, and `NonisolatedNonsendingByDefault`)
- **Xcode 27.2+ on macOS 27.0+** to build and run the offline test suite

## Architectural Invariants

All changes must preserve these package-level invariants (enforced automatically by `./scripts/check.sh`):

1. **Zero UIKit / AppKit imports**: Keep all code strictly cross-platform across iOS, macOS, visionOS, and watchOS (use `CoreGraphics` / `ImageIO` for image processing).
2. **Testable-seam discipline**: Keep internal production declarations `internal` (zero `package` declarations under `Sources/RemoteFoundationModels/`), and keep tests on the public interface by default; `@testable import RemoteFoundationModels` is restricted to the explicit deep-module allowlist enforced by `./scripts/check.sh` (see `docs/adr/0001-retire-directory-wire-isolation-and-guard-testable-seams.md`).
3. **Keyless configurations**: Every `Executor.Configuration` must remain an opaque, pure `Hashable & Sendable` value with no secrets or closures.
4. **Privacy & stateless inference**: Built-in transports never persist cookies, caches, or credentials and refuse cross-origin redirects. Keep credentials and raw request content out of diagnostics. Responses and Gemini Interactions always request `store: false` (see [ADR 0004](docs/adr/0004-separate-endpoint-access-from-inference.md)).
5. **Zero compiler warnings**: Debug (`swift test`), Release (`swift build -c release`), and DocC (`--warnings-as-errors`) builds must succeed with zero warnings.
6. **Focused files**: Keep non-test source files at or below 800 effective lines of code (excluding comments and blank lines).

## Code Formatting & Linting

This repository uses the Swift toolchain's built-in `swift format` with `.swift-format` at the repository root (2-space indentation, 120-character line width, strict documentation and safety rules) and `Tests/.swift-format` (which relaxes `NeverForceUnwrap`, `NeverUseForceTry`, and `NeverUseImplicitlyUnwrappedOptionals` in test code).

Each `rules` dictionary replaces the built-in rules rather than extending them. Both files include the Swift Format 6.4.4 defaults plus the project overrides. When upgrading the toolchain, compare `swift format dump-configuration` with `swift format dump-configuration --effective` in the root and in `Tests/` to keep both lists current.

Format all Swift files in-place before committing:

```bash
./scripts/format.sh
```

To ignore bulk formatting commits in local `git blame` output:

```bash
git config blame.ignoreRevsFile .git-blame-ignore-revs
```

## Verification

Run the full check suite locally before opening a pull request (static guardrails + self-tests, strict `swift format lint`, offline tests, Release build, and DocC `--warnings-as-errors`):

```bash
./scripts/check.sh
```

To run only the fast cross-platform static guardrails (including self-tests) and strict `swift format lint` checks:

```bash
./scripts/check.sh --lint
```

Individual stages can also be run with `--self-test`, `--test`, `--release`, or `--docc`.

To run optional live smoke tests against real endpoints (skipped by default):

```bash
RFM_LIVE_TESTS=1 RFM_LIVE_OPENAI_API_KEY="..." swift test --filter OpenAILiveSmokeTests
RFM_LIVE_TESTS=1 RFM_LIVE_GEMINI_API_KEY="..." swift test --filter GeminiLiveSmokeTests
```

## Versioning & API Stability

`RemoteFoundationModels` follows [Semantic Versioning](https://semver.org/) and is currently in pre-`1.0` (`0.x`) development:

- **Minor releases (`0.x.0`)** may introduce breaking public API changes as the surface is refined. Prefer clean, cohesive APIs over keeping compatibility shims or deprecated aliases, and label breaking pull requests with `breaking-change` so [.github/release.yml](.github/release.yml) groups them under **Breaking Changes** in release notes.
- **Patch releases (`0.x.y`)** remain source-compatible (bug fixes, documentation, and internal improvements).
- Starting with `1.0.0`, breaking public API changes will require a new major version.

## License

By contributing, you agree that your contributions will be licensed under the [Apache License, Version 2.0](LICENSE).
