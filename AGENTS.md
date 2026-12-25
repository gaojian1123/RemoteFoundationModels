# AGENTS.md

`RemoteFoundationModels` — Swift 6.4+, Apple OS 27.0+ `FoundationModels` adapters.

## Verification

- **Format** Swift sources before committing: `./scripts/format.sh`
- **Verify** full suite (static lint + self-tests, strict `swift format`, offline tests, Release, Apple platform test builds, DocC `--warnings-as-errors`): `./scripts/check.sh`
- **Cross-platform fast check** (static lint + self-tests + strict `swift format`): `./scripts/check.sh --lint`

## Context Pointers

- **Architecture, invariants, toolchain, or transport seams** → read [CONTRIBUTING.md](CONTRIBUTING.md) and [docs/adr/](docs/adr/) before editing.
- **Naming domain concepts, options, or protocol terms** → consult [GLOSSARY.md](GLOSSARY.md).
- **Reviewing diffs or code quality** → apply every rule in [CODING_STANDARDS.md](CODING_STANDARDS.md).
- **Pre-`1.0` (`0.x`) API evolution** → allow breaking redesigns in minor releases. Update callers, tests, and examples together. Document only the current API in READMEs, DocC, and PR descriptions. Omit migration notes, old-to-new mappings, compatibility shims, and deprecated aliases unless the user explicitly requests them. Label breaking PRs `breaking-change` (see [CONTRIBUTING.md](CONTRIBUTING.md)).
- **Pull request descriptions** → use the `/pr` skill to fill out [.github/PULL_REQUEST_TEMPLATE.md](.github/PULL_REQUEST_TEMPLATE.md).
- **Ready pull requests** → select matching release label(s) from [.github/release.yml](.github/release.yml) and apply or update them via GitHub REST API (`POST` to add, `DELETE .../labels/<label>` to remove stale labels):
  ```bash
  gh api repos/gaojian1123/RemoteFoundationModels/issues/<PR_NUMBER>/labels \
    -X POST -f 'labels[]=<label>'
  ```
  Treat HTTP 403 (missing triage/write access) as advisory: note the suggested label(s) in the PR description or reply for a maintainer and continue.

## Agent skills

### Issue tracker

Use GitHub Issues for specs, tickets, and dependencies. See [docs/agents/issue-tracker.md](docs/agents/issue-tracker.md).

### Triage labels

Assign one category and one state per triaged issue. See [docs/agents/triage-labels.md](docs/agents/triage-labels.md).

### Domain docs

Use the single-context glossary and ADRs. See [docs/agents/domain.md](docs/agents/domain.md).
