---
applyTo: ".github/workflows/*.yml,.github/workflows/*.yaml,scripts/**/*.sh"
excludeAgent: "cloud-agent"
---

# CI Workflow & Guardrail Script Review Guidelines

## High-Signal Checks

- **External & fork safety**: Flag untrusted PR input injection (`github.event.pull_request.*` interpolated into shell or script blocks), overly broad permissions on untrusted-code triggers, and unpinned or broken action usage.
- **Operational correctness**: Check for stale `GITHUB_EVENT_PATH` payloads on workflow reruns (prefer live API reads when validating mutable PR state such as labels or draft status), concurrency groups cancelling active verification on ignored events, status-check names drifting from branch protection, minimum Xcode/toolchain floors, and path-filter misclassifications in `ci.yml`.
- **Static guardrail soundness (`scripts/check.sh`)**: Flag Swift grammar bypasses in regex checks (`@testable`, `package`, `UIKit`/`AppKit`, `canImport`), including multiline imports, attributes (`@preconcurrency`, `@_spi(...)`), selective import kinds (`import struct ...`), and reordered access or setter modifiers.

## Repository Threat Model

- This is a single-maintainer repository where write-access collaborators are trusted and standard `GITHUB_TOKEN` automation (including Dependabot auto-merge approval paired with required CI checks and stale-review dismissal) is intentional.
- Do not recommend replacing `GITHUB_TOKEN` with custom GitHub App secrets or PATs, and do not request hardening against malicious repository writers performing TOCTOU force-push races or adding rogue workflows.
