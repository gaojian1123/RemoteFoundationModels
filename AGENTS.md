# AGENTS.md

`RemoteFoundationModels` — Swift 6.4+, Apple OS 27.0+ `FoundationModels` adapters.

## Verification

- **Format** Swift sources before committing: `./scripts/format.sh`
- **Verify** full suite (static lint + self-tests, strict `swift format`, offline tests, Release, DocC `--warnings-as-errors`, Apple platform test builds): `./scripts/check.sh`
- **Cross-platform fast check** (static lint + self-tests + strict `swift format`): `./scripts/check.sh --lint`

## Context Pointers

- **Architecture, invariants, toolchain, or transport seams** → read [CONTRIBUTING.md](CONTRIBUTING.md) and [docs/adr/](docs/adr/) before editing.
- **Naming domain concepts, options, or protocol terms** → consult [GLOSSARY.md](GLOSSARY.md) and [docs/agents/domain.md](docs/agents/domain.md).
- **Reviewing diffs or code quality** → apply every rule in [CODING_STANDARDS.md](CODING_STANDARDS.md).
- **Opening or updating a PR (template, release labels, API compatibility)** → follow [docs/agents/pull-requests.md](docs/agents/pull-requests.md).
- **Filing or updating GitHub issues, specs, or tickets** → follow [docs/agents/issue-tracker.md](docs/agents/issue-tracker.md) and [docs/agents/triage-labels.md](docs/agents/triage-labels.md).
