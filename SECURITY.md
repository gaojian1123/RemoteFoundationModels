# Security Policy

## Supported Versions

Security fixes are provided for the latest `0.x` minor release of `RemoteFoundationModels`.

| Version | Supported |
| ------- | --------- |
| Latest `0.x` minor | Yes |
| Earlier `0.x` minors | No |

## Reporting a Vulnerability

**Please do not report security vulnerabilities through public GitHub issues, discussions, or pull requests.**

Instead, report vulnerabilities privately through GitHub's Private Vulnerability Reporting:

- Direct link: [Report a security vulnerability](https://github.com/gaojian1123/RemoteFoundationModels/security/advisories/new)
- Or navigate to the **Security** tab of this repository, open **Advisories**, and select **Report a vulnerability**.

### What to Include

To help reproduce and triage the issue quickly, please include:

- The affected package version or commit SHA.
- The affected component or protocol adapter (for example, `OpenAIChatCompletionsModel`, `OpenAIResponsesModel`, `GeminiInteractionsModel`, `ModelDiscoveryClient`, `URLSessionHTTPTransport`, or `ImageEncoding`).
- Minimal reproduction steps, wire payloads, or a proof of concept.
- A brief summary of the security impact.

Please redact all API keys, bearer tokens, cookies, and other sensitive credentials before submitting logs or wire captures.

## Scope

Security reports are particularly relevant for issues affecting `RemoteFoundationModels`'s privacy and transport guarantees, including:

- Credential or authentication header leakage (such as in `OutboundRequestObserver`, diagnostics, or error descriptions).
- Cross-origin redirect handling or authentication header leakage in `URLSessionHTTPTransport`.
- Unintended persistence of credentials, cookies, or response caches in default ephemeral `URLSession` pools.
- Image metadata (`EXIF`, `GPS`, `TIFF`, `IPTC`) leakage in `ImageEncoding`.
- Denial-of-service or unbounded memory growth in SSE framing, HTTP error-body reads, or JSON/schema parsing.

Vulnerabilities in third-party inference providers, gateways, or caller-managed infrastructure should be reported directly to those providers.

## Disclosure Process

Reports submitted via GitHub Private Vulnerability Reporting will be acknowledged and triaged privately in the advisory thread. Once a fix is prepared and verified, a patched release and coordinated security advisory will be published.
