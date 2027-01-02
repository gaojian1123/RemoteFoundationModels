# Security Policy

## Supported Versions

Only the minor series containing the [latest release](https://github.com/gaojian1123/RemoteFoundationModels/releases/latest) receives security fixes. Older minor and major series do not receive backports.

## Reporting a Vulnerability

**Please do not report security vulnerabilities through public GitHub issues, discussions, or pull requests.**

Instead, report vulnerabilities privately through GitHub's Private Vulnerability Reporting:

- Direct link: [Report a security vulnerability](https://github.com/gaojian1123/RemoteFoundationModels/security/advisories/new)
- Or navigate to the **Security** tab of this repository, open **Advisories**, and select **Report a vulnerability**.

### What to Include

To help reproduce and triage the issue quickly, please include:

- The affected package version or commit SHA.
- The affected component or protocol adapter (for example, `OpenAIChatCompletionsModel`, `OpenAIResponsesModel`, `GeminiInteractionsModel`, `RemoteEndpoint`, `HTTPTransports`, or `ImageEncoding`).
- Minimal reproduction steps, wire payloads, or a proof of concept.
- A brief summary of the security impact.

Please redact credentials and private content before submitting logs or wire captures. Use synthetic examples instead of real transcripts or error payloads. Replay metadata can include complete URLs with temporary access tokens.

## Scope

Security reports are particularly relevant for issues affecting `RemoteFoundationModels`'s privacy and transport guarantees, including:

- Credentials, prompts, provider text, or generated values appearing in library logs or default error descriptions.
- Cross-origin redirect handling or authentication header leakage in the built-in transports.
- Unintended persistence of credentials, cookies, or response caches in default ephemeral `URLSession` pools.
- Encoded images retained in library caches, or source image metadata (`EXIF`, `GPS`, `TIFF`, `IPTC`) copied by `ImageEncoding`.
- Denial-of-service or unbounded memory growth in SSE framing, HTTP error-body reads, or JSON/schema parsing.

Apps control consent, account isolation, transcript retention, custom transports, and logging of structured error details. [ADR 0007](docs/adr/0007-separate-replay-data-from-diagnostics.md) explains the division of responsibility. Vulnerabilities in third-party inference providers, gateways, or caller-managed infrastructure should be reported directly to those providers.

## Disclosure Process

Reports submitted via GitHub Private Vulnerability Reporting will be acknowledged and triaged privately in the advisory thread. Once a fix is prepared and verified, a patched release and coordinated security advisory will be published.
