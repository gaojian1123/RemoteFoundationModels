# Pull requests

## Pre-`1.0` (`0.x`) API evolution

- Allow breaking redesigns in minor releases (`CONTRIBUTING.md`).
- Update callers, tests, examples, READMEs, and DocC together so every surface documents only the current API.
- Keep old-to-new mappings, migration notes, compatibility shims, and deprecated aliases out unless the user explicitly asks for them.
- Label breaking PRs `breaking-change`.

## PR descriptions

Use the `/pr` skill to fill out [`.github/PULL_REQUEST_TEMPLATE.md`](../../.github/PULL_REQUEST_TEMPLATE.md), preserving its headings and comments and recording exact verification commands with results.

## Release labels

Select matching release label(s) from [`.github/release.yml`](../../.github/release.yml) for ready PRs and apply or update them via GitHub REST API (`POST` to add, `DELETE .../labels/<label>` to remove stale labels):

```bash
gh api repos/gaojian1123/RemoteFoundationModels/issues/<PR_NUMBER>/labels \
  -X POST -f 'labels[]=<label>'
```

Treat HTTP 403 (missing triage/write access) as advisory: note the suggested label(s) in the PR description or reply for a maintainer and continue.
