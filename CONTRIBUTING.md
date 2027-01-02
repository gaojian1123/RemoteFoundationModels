# Contributing to RemoteFoundationModels

Thank you for your interest in contributing to `RemoteFoundationModels`!

## Requirements

- **Swift 6.4+** (`swift-tools-version: 6.4`, Swift 6 language mode with `ExistentialAny`, `InternalImportsByDefault`, `MemberImportVisibility`, and `NonisolatedNonsendingByDefault`)
- **Xcode 27.3+ on macOS 27.0+** to build and run the full verification suite (including tvOS platform builds)

## Architectural Invariants

All changes must preserve these package-level invariants (enforced automatically by `./scripts/check.sh`):

1. **Zero UIKit / AppKit imports**: Keep all code strictly cross-platform across iOS, macOS, tvOS, visionOS, and watchOS (use `CoreGraphics` / `ImageIO` for image processing).
2. **Testable-seam discipline**: Keep `package` declarations strictly within the two designated seam targets (`RemoteFoundationModelsCore` and `RemoteFoundationModelsOpenAI`), keep all non-public declarations in leaf targets (`RemoteFoundationModelsGemini`, `RemoteFoundationModels`, and `RemoteFoundationModelsOpenAICompatible`) strictly `internal`, and keep tests on the public interface by default; `@testable import RemoteFoundationModelsCore` is restricted to the explicit 3-file deep-module allowlist enforced by `./scripts/check.sh` (see [ADR 0001](docs/adr/0001-retire-directory-wire-isolation-and-guard-testable-seams.md) and [ADR 0011](docs/adr/0011-split-official-core-and-openai-compatible-dialect-extensions.md)).
3. **Keyless configurations**: Every `Executor.Configuration` must remain an opaque, pure `Hashable & Sendable` value with no secrets or closures.
4. **Privacy & stateless inference**: Apps decide what to send, retain, and log. Keep library diagnostics separate from sensitive replay data and encode images per turn without keeping an in-memory image cache ([ADR 0007](docs/adr/0007-separate-replay-data-from-diagnostics.md)). Built-in transports don't persist cookies, HTTP caches, or credentials and refuse cross-origin redirects. Responses and Gemini Interactions always request `store: false` ([ADR 0004](docs/adr/0004-separate-endpoint-access-from-inference.md)).
5. **Zero compiler warnings**: Debug (`swift test`), Release (`swift build -c release`), Apple platform (`xcodebuild build-for-testing` for iOS, tvOS, visionOS, and watchOS), and DocC (`--warnings-as-errors` on `RemoteFoundationModels`) builds must succeed with zero warnings.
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

By default, `swift test` uses stubs and a local loopback HTTP server. It needs no API keys and doesn't contact external services.

Run the full check suite locally before opening a pull request (static guardrails + self-tests, strict `swift format lint`, offline tests, Release build, DocC `--warnings-as-errors`, and Apple platform test builds for iOS/tvOS/visionOS/watchOS):

```bash
./scripts/check.sh
```

To run only the fast cross-platform static guardrails (including self-tests) and strict `swift format lint` checks:

```bash
./scripts/check.sh --lint
```

Individual stages can also be run with `--self-test`, `--test`, `--release`, `--docc`, or `--platforms` (pass `--clean` to clear cached Xcode derived data under `.build/xcode-check`).

For public reference docs, inspect the page in `RemoteFoundationModels.doccarchive`, not just the defining module's archive. Re-exported symbols can lose their source comments in the public symbol graph. If the public page lacks an abstract, add a [DocC documentation extension](Sources/RemoteFoundationModels/Documentation.docc/OpenAIResponsesModel-support.md) in the public catalog and verify the rendered page.

On pull requests and pushes to `main`, CI skips macOS when changes are limited to root-level Markdown files, Markdown files under `docs/`, `.github/PULL_REQUEST_TEMPLATE.md`, `.github/ISSUE_TEMPLATE/*.yml`, or `.github/instructions/**/*.instructions.md`. If all changes are under `Sources/RemoteFoundationModels/Documentation.docc/`, macOS runs only `./scripts/check.sh --docc`. All other changes, including mixed or unclassified changes, run the full suite.

Scheduled and manual runs always use the full suite. The PR label check runs independently.

### Public API compatibility

After full verification, CI compares the macOS Swift API with GitHub's latest stable release. Release candidates don't move this baseline. The check reports source breaks against `0.x` and fails on them from the first stable `1.0.0` baseline onward. A missing tag, build failure, or unreadable module fails the check in either mode.

To rehearse the `1.x` gate locally, fetch the release tag and use `--strict`:

```bash
git fetch origin tag 0.16.0
python3 scripts/check-api.py --strict 0.16.0
```

The script builds both revisions with the same Xcode toolchain and passes every target in the released library product to `swift-api-digester`, including the modules re-exported by `RemoteFoundationModels`. It checks source declarations, not binary compatibility, behavior, or APIs exclusive to other platforms. Review those separately.

For `1.0.0-rc.1`, run the strict comparison against the latest `0.x` release and try the candidate from a consuming app before freezing the API. Mark the candidate as a **pre-release** on GitHub. Switch both README installation examples to `from: "1.0.0"` and **Up to Next Major Version** for the stable release, not the candidate.

### Live smoke tests

The [live suites](Tests/RemoteFoundationModelsTests/Live/) use `.tags(.liveNetwork)` and run only when `RFM_LIVE_TESTS=1` and the required settings are present. They make real requests and may incur charges. For OpenAI or Gemini, set `RFM_LIVE_OPENAI_API_KEY` or `RFM_LIVE_GEMINI_API_KEY` in your environment, respectively.

```bash
# Chat Completions, Responses, model discovery, and image input
RFM_LIVE_TESTS=1 swift test --filter OpenAILiveSmokeTests

# Four separate requests: a number and a string array on each OpenAI protocol
RFM_LIVE_TESTS=1 swift test --filter OpenAIStructuredOutputLiveTests

# Gemini Interactions, structured output, model discovery, and image input
RFM_LIVE_TESTS=1 swift test --filter GeminiLiveSmokeTests

# OS 27.2+: synthetic text on Chat; synthetic text and a bundled DOCX on Responses and Interactions
RFM_LIVE_TESTS=1 swift test --filter FileAttachmentLiveTests

# Opt-in media checks (OS and Xcode 27.2+). Run each separately; generation and search can incur charges.
RFM_LIVE_TESTS=1 swift test --filter DataEntryLiveTests/liveResponsesImageGenerationAndEdit
RFM_LIVE_TESTS=1 RFM_LIVE_OPENAI_RESPONSES_AUDIO_MODEL="gpt-6.3-astra" swift test --filter DataEntryLiveTests/liveResponsesAudioInput
RFM_LIVE_TESTS=1 RFM_LIVE_OPENAI_AUDIO_MODEL="gpt-audio-1.5" swift test --filter DataEntryLiveTests/liveOpenAIAudioOutputAndInputRoundTrip
RFM_LIVE_TESTS=1 RFM_LIVE_OPENAI_AUDIO_MODEL="gpt-audio-1.5" swift test --filter DataEntryLiveTests/liveChatStreamingAudio
RFM_LIVE_TESTS=1 RFM_LIVE_OPENAI_SEARCH_MODEL="gpt-5-search-api" swift test --filter DataEntryLiveTests/liveChatWebSearch
RFM_LIVE_TESTS=1 swift test --filter DataEntryLiveTests/liveGeminiTTSAndAudioInput
RFM_LIVE_TESTS=1 RFM_LIVE_GEMINI_IMAGE_MODEL="gemini-3.1-flash-image" swift test --filter DataEntryLiveTests/liveGeminiImageGenerationAndStatelessEdit
RFM_LIVE_TESTS=1 RFM_LIVE_GEMINI_GROUNDING_MODEL="gemini-3.1-flash-lite" swift test --filter DataEntryLiveTests/liveGeminiGrounding

# A single stateless Responses prompt on a third-party or local gateway
RFM_LIVE_TESTS=1 \
RFM_LIVE_RESPONSES_BASE_URL="http://localhost:11434/v1" \
RFM_LIVE_RESPONSES_MODEL="qwen3:8b" \
swift test --filter ResponsesGatewayLiveSmokeTests

# OpenRouter (discovery, Chat routing/max_price/fallbacks/metadata, stateless Responses + X-OpenRouter-Metadata, optional reasoning tool replay)
RFM_LIVE_TESTS=1 \
RFM_LIVE_OPENROUTER_API_KEY="$OPENROUTER_API_KEY" \
swift test --filter OpenRouterLiveSmokeTests

# DeepSeek (discovery, Chat Completions, thinking-mode multi-turn tool replay, optional Responses)
RFM_LIVE_TESTS=1 \
RFM_LIVE_DEEPSEEK_API_KEY="$DEEPSEEK_API_KEY" \
swift test --filter DeepSeekLiveSmokeTests

# Azure OpenAI v1 via official RemoteEndpoint.openAI (full .../openai/v1 prefix; API key or Entra ID bearer token)
RFM_LIVE_TESTS=1 \
RFM_LIVE_AZURE_BASE_URL="https://<resource>.openai.azure.com/openai/v1" \
RFM_LIVE_AZURE_DEPLOYMENT="<deployment>" \
RFM_LIVE_AZURE_API_KEY="$AZURE_OPENAI_API_KEY" \
swift test --filter AzureOpenAILiveSmokeTests

# Local Ollama or vLLM presets (discovery, Chat Completions, and stateless Responses)
RFM_LIVE_TESTS=1 RFM_LIVE_OLLAMA_MODEL="qwen3:8b" swift test --filter OllamaLiveSmokeTests
RFM_LIVE_TESTS=1 RFM_LIVE_VLLM_MODEL="Qwen/Qwen3-8B" swift test --filter VLLMLiveSmokeTests
```

- **OpenAI**: The default model is `gpt-6-luna`. Set `RFM_LIVE_OPENAI_MODEL` to override it. Smoke and structured output tests allow 1,024 output tokens on the default model and 16 on other models. Set `RFM_LIVE_OPENAI_BASE_URL` to the full API prefix, including `/v1` if required. The `OpenAILiveSmokeTests` filter excludes the structured output and file attachment suites.
- **Gemini**: Override the model with `RFM_LIVE_GEMINI_MODEL` and the service root or proxy prefix with `RFM_LIVE_GEMINI_BASE_URL`. Omit the API version; the endpoint appends it.
- **File attachments**: The suite checks for reference codes that appear only in the synthetic files. It makes one request per configured adapter, with retries and Gemini continuations disabled and up to 1,024 output tokens. It doesn't read personal files.
- **Responses images**: The default follow-up describes the generated PNG. Set `RFM_LIVE_OPENAI_IMAGE_EDIT=1` to request a second, billable image using a transparent center mask instead. The test checks that the image bytes change, not the visual result.
- **Audio and grounding**: Responses sends a synthetic tone in two separate prompts (WAV and raw PCM). Chat's WAV round-trip and PCM16 streaming tests are independent. Gemini grounding runs Google Search, URL context, and Maps separately. Chat web search and Gemini Google Search require a URL citation that resolves to a nonempty UTF-8 span. A skipped or quota-blocked case is not evidence of endpoint support.
- **Responses gateway**: Both `RFM_LIVE_RESPONSES_BASE_URL` (full API prefix) and `RFM_LIVE_RESPONSES_MODEL` are required. Set `RFM_LIVE_RESPONSES_API_KEY` only if the gateway needs authentication. A missing or blank key selects `.none`; the suite never falls back to `RFM_LIVE_OPENAI_API_KEY`.
- **OpenRouter (`RemoteFoundationModelsOpenAICompatibleTests/Live`)**: Requires `RFM_LIVE_OPENROUTER_API_KEY`. Optional overrides: `RFM_LIVE_OPENROUTER_MODEL` (default `openai/gpt-4o-mini`), `RFM_LIVE_OPENROUTER_FALLBACK_MODEL` (default `google/gemini-2.5-flash`), `RFM_LIVE_OPENROUTER_PROVIDER` (sets `order`/`only` slugs in the full 13-field `provider` test), `RFM_LIVE_OPENROUTER_REGION` (`global` | `eu` | `us`), `RFM_LIVE_OPENROUTER_BASE_URL` (custom proxy prefix), `RFM_LIVE_OPENROUTER_REFERER`, `RFM_LIVE_OPENROUTER_TITLE`, `RFM_LIVE_OPENROUTER_REASONING_MODEL` (enables the pinned `:nitro` multi-turn `reasoning_details` tool replay check), and `RFM_LIVE_OPENROUTER_FAILOVER_PRIMARY_MODEL` (enables the cross-model `models` failover check; set to a valid model ID that fails for your key/region so the test verifies failover to `RFM_LIVE_OPENROUTER_FALLBACK_MODEL`).
- **DeepSeek (`RemoteFoundationModelsOpenAICompatibleTests/Live`)**: Requires `RFM_LIVE_DEEPSEEK_API_KEY`. Optional overrides: `RFM_LIVE_DEEPSEEK_BASE_URL` (default `https://api.deepseek.com`), `RFM_LIVE_DEEPSEEK_MODEL` (default `deepseek-flash`), `RFM_LIVE_DEEPSEEK_REASONER_MODEL` (default `deepseek-flash`), and `RFM_LIVE_DEEPSEEK_RUN_RESPONSES=1` (enables the DeepSeek Responses `reasoning_text` tool loop check).
- **Azure OpenAI v1 (`RemoteFoundationModelsTests/Live`)**: Uses official `RemoteEndpoint.openAI(baseURL:)` directly. Requires `RFM_LIVE_AZURE_BASE_URL` (full `https://<resource>.openai.azure.com/openai/v1` prefix), `RFM_LIVE_AZURE_DEPLOYMENT`, and either `RFM_LIVE_AZURE_API_KEY` (tested with both Bearer `.apiKey` and `.headers(["api-key": ...])`) or `RFM_LIVE_AZURE_BEARER_TOKEN` (Entra ID).
- **Ollama & vLLM (`RemoteFoundationModelsOpenAICompatibleTests/Live`)**: Require `RFM_LIVE_OLLAMA_MODEL` or `RFM_LIVE_VLLM_MODEL`. Optional overrides: `RFM_LIVE_OLLAMA_BASE_URL` / `RFM_LIVE_VLLM_BASE_URL` and `RFM_LIVE_OLLAMA_API_KEY` / `RFM_LIVE_VLLM_API_KEY` (blank selects `.none`). Each suite never falls back to another provider's API key.

## Versioning & API Stability

`RemoteFoundationModels` follows [Semantic Versioning](https://semver.org/). Compare changes against the latest published release, including documented behavior and public Swift signatures.

- **Patch releases** preserve source compatibility and fix bugs without changing the public contract.
- **Before `1.0.0`**, minor releases may introduce breaking changes. Prefer a cohesive API over temporary compatibility shims.
- **Starting with `1.0.0`**, minor releases may add compatible functionality. Keep existing call sites working. When replacing a public declaration, retain and deprecate it with `@available(*, deprecated, renamed: "...")` or a `message:` pointing to the replacement. Reserve removal and other breaking changes for the next major release.

Label breaking pull requests `breaking-change` so [.github/release.yml](.github/release.yml) lists them under **Breaking Changes**. The label does not override the compatibility rules above.

## License

By contributing, you agree that your contributions will be licensed under the [Apache License, Version 2.0](LICENSE).
