# Issue tracker: GitHub

Track issues, specs, and tickets in `gaojian1123/RemoteFoundationModels`. Before the first write, verify the target with `gh repo view --json nameWithOwner`, especially in a fork.

**PRs as a request surface: no.**

## Issues

- List open work with `gh issue list --state open`. Read the full discussion with `gh issue view <number> --json number,title,body,author,createdAt,updatedAt,state,labels,comments`.
- For bug reports and feature requests, use the [issue forms](../../.github/ISSUE_TEMPLATE/). They apply `bug` or `enhancement` plus `needs-triage`. Report vulnerabilities [privately](../../SECURITY.md).
- For `/to-spec` and `/to-tickets`, use the skill's own format. Apply the appropriate category (`bug` or `enhancement`) and `ready-for-agent` instead of `needs-triage`.
- When publishing with `gh`, set both [triage labels](triage-labels.md) explicitly: `gh issue create --title "..." --body-file <file> --label <category> --label <state>`.
- Change a category or state with `gh issue edit <number> --remove-label <old> --add-label <new>`.
- Post notes with `gh issue comment <number> --body-file <file>`. When closing, post the explanation before `gh issue close <number>`.

## Tickets and dependencies

- Use `--parent` and `--blocked-by` on creation, or `--add-sub-issue` on the parent and `--add-blocked-by` on the blocked ticket with `gh issue edit`.
- Start a ticket only when all blockers are closed. Check `gh api repos/{owner}/{repo}/issues/<number> --jq .issue_dependencies_summary.blocked_by` for the open count.
- If native links are unavailable, record `Part of #<number>` and `Blocked by: #<number>` at the top of the ticket and check those issues directly.
- For `/wayfinder`, use a `wayfinder:map` parent and `wayfinder:<type>` child issues. Claim the first unassigned, unblocked open child in map order.
