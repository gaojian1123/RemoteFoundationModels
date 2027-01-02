# Pull requests

## Public API compatibility

- Apply [the versioning policy](../../CONTRIBUTING.md#versioning--api-stability) for the target release. From `1.0.0` on, preserve existing call sites throughout the major series and deprecate replaced declarations.
- For pre-1.0 minor releases, omit temporary shims, deprecated aliases, and migration guides unless explicitly requested.
- Update callers, tests, examples, READMEs, and DocC together so every surface documents only the current API.
- Label breaking PRs `breaking-change` and describe the affected call sites in **Merge Danger**.

## PR descriptions

Use the `/pr` skill to fill out [`.github/PULL_REQUEST_TEMPLATE.md`](../../.github/PULL_REQUEST_TEMPLATE.md), preserving its headings and comments and recording exact verification commands with results.

## Release labels

Select matching release label(s) from [`.github/release.yml`](../../.github/release.yml) for ready PRs and apply or update them via GitHub REST API (`POST` to add, `DELETE .../labels/<label>` to remove stale labels):

```bash
gh api repos/gaojian1123/RemoteFoundationModels/issues/<PR_NUMBER>/labels \
  -X POST -f 'labels[]=<label>'
```

Treat HTTP 403 (missing triage/write access) as advisory: note the suggested label(s) in the PR description or reply for a maintainer and continue.
