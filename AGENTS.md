# AGENTS.md

Repository instructions for coding agents working in `RemoteFoundationModels` (Swift 6.2+, Apple OS 27.0+ `FoundationModels` adapters).

Read [CONTRIBUTING.md](CONTRIBUTING.md) before changing package rules or toolchain setup, and check [docs/adr/](docs/adr/) before modifying module boundaries or HTTP transport seams.

## Architectural Invariants

Preserve all six invariants on every change (enforced automatically by `./scripts/check.sh`):

1. **Cross-platform frameworks only**: Use `CoreGraphics` / `ImageIO` for image work; keep the entire package free of `UIKit` and `AppKit` imports or `canImport(UIKit|AppKit)` checks.
2. **Testable-seam discipline**: Keep internal declarations under `Sources/RemoteFoundationModels/` `internal` (zero `package` declarations). Target the public API in tests; `@testable import RemoteFoundationModels` is restricted to the 4-file deep-module allowlist in `scripts/check.sh`.
3. **Keyless configurations**: Keep every `Executor.Configuration` a pure `Hashable & Sendable` value with zero secrets and zero closures. Credentials, transports, and observers live on the `Model`.
4. **Privacy & stateless defaults**: Use ephemeral `URLSession` pools (no cookies or disk cache), default to stateless server storage (`ServerStoragePolicy.notStored`), strip authentication headers before invoking `OutboundRequestObserver`, and refuse cross-origin redirects.
5. **Zero warnings**: Debug (`swift test`), Release (`swift build -c release`), and DocC (`--warnings-as-errors`) builds must all complete with zero warnings.
6. **Focused source files**: Keep every non-test Swift file under `Sources/RemoteFoundationModels/` at or below 800 effective lines of code (excluding comments and blank lines).

## Verification

Run the applicable checks before committing or opening a pull request:

- **Format Swift code** (in-place via toolchain `swift format`):
  ```bash
  ./scripts/format.sh
  ```
- **Fast static guardrails and strict `swift format lint`** (cross-platform):
  ```bash
  ./scripts/check.sh --lint
  ```
- **Full local verification** (static lint, strict `swift format lint`, offline test suite, and zero-warning Release build on macOS 27+ / Xcode 27+):
  ```bash
  ./scripts/check.sh
  ```
- **DocC zero-warning check** (required when modifying public APIs or documentation comments):
  ```bash
  xcodebuild docbuild \
    -scheme RemoteFoundationModels \
    -destination 'platform=macOS' \
    -derivedDataPath /tmp/rfm-docc \
    -quiet \
    OTHER_DOCC_FLAGS="--warnings-as-errors"
  ```

## Pull Request Labels

`.github/workflows/pr-label-check.yml` enforces that every ready (non-draft) PR carries at least one valid release label from [.github/release.yml](.github/release.yml) (source of truth).

Apply matching labels immediately after creating a PR, and update them (add with `POST`, remove stale labels with `DELETE .../labels/<label>`) whenever subsequent commits expand or change the PR's scope. Use the GitHub REST API rather than `gh pr edit` to avoid GraphQL dependencies:

```bash
gh api repos/gaojian1123/RemoteFoundationModels/issues/<PR_NUMBER>/labels \
  -X POST -f 'labels[]=<label>'
```

Repeat `-f 'labels[]=<label>'` when a PR spans multiple categories (for example, `breaking-change` and `chore`). If the active account lacks triage or write permissions (for example, an external fork PR receiving HTTP 403 from the labels endpoint), note the suggested label(s) in the PR description or final response for a maintainer to apply before merge instead of retrying or treating it as a failure. Fill out [.github/PULL_REQUEST_TEMPLATE.md](.github/PULL_REQUEST_TEMPLATE.md) when writing PR descriptions.

| Label | When to apply |
|---|---|
| `breaking-change` | Public API or observable behavior incompatibility |
| `enhancement` | New user-facing feature or capability |
| `compatibility` | Provider protocol or third-party gateway compatibility |
| `bug` | Defect fix |
| `security` | Security hardening or vulnerability fix |
| `documentation` | Docs, README, ADR, or DocC updates |
| `ci` | CI workflows, scripts, or repo automation |
| `chore` | Internal maintenance or refactoring |
| `dependencies` | Dependency or GitHub Actions version updates |
| `ignore-for-release` | Explicitly exclude PR from auto-generated release notes |
