# Retire directory-level wire isolation and guard `@testable` and `package` seams

After merging `RemoteFoundationModelsWire` into the OS 27+ package (commit `891550e`), enforcing zero `FoundationModels` imports across `Shared/`, `OpenAI/Wire/`, and `Gemini/Wire/` became a hypothetical compile-time seam with no non-`FoundationModels` callers or tests. We retired the directory-level `[wire-no-foundationmodels]` static ban, kept `Bridge/` exclusively for deep cross-protocol `FoundationModels` modules, and guarded testability with an explicit 3-file `@testable` allowlist so the public interface stays the default test surface.

With the extraction of the two-product layered target architecture—`RemoteFoundationModelsCore`, `RemoteFoundationModelsOpenAI`, and `RemoteFoundationModelsGemini` behind the official `RemoteFoundationModels` umbrella product, plus the opt-in `RemoteFoundationModelsOpenAICompatible` product ([ADR 0011](0011-split-official-core-and-openai-compatible-dialect-extensions.md))—we amend the former blanket zero-`package` rule into a **two-target seam allowlist**:

- `package` declarations are permitted exclusively in `RemoteFoundationModelsCore` (the protocol-independent **Runtime Core** seam) and `RemoteFoundationModelsOpenAI` (the OpenAI **Dialect Extension** seam).
- Leaf targets (`RemoteFoundationModelsGemini`, the `RemoteFoundationModels` umbrella, `RemoteFoundationModelsOpenAICompatible`, and any future leaf targets) keep all non-public symbols strictly `internal`.
- The strict 3-file `@testable` allowlist (`BridgedGenerationRequestTests`, `PreparedGenerationSchemaTests`, `RemoteHTTPClientTests`) is retargeted to `@testable import RemoteFoundationModelsCore` with zero new `@testable` test files.

## Considered Options

- **Keep `[wire-no-foundationmodels]` across `Shared/`, `OpenAI/Wire/`, and `Gemini/Wire/`**: Rejected because it forces shallow bridge modules and artificial file splits solely to satisfy a directory ban no target or test exercises without `FoundationModels`.
- **Delete `Bridge/` and fold everything into `Shared/`**: Rejected because deepening turns `Bridge/` into three substantial cross-protocol `FoundationModels` modules (`BridgedGenerationRequest`, `PreparedGenerationSchema`, `GenerationChannelSink`), which deserve separation from `FoundationModels`-independent shared utilities (`HTTPTransport`, `JSONValue`, `ImageEncoding`, `ModelDiscoveryClient`).
- **Delete the runtime `WireErrorClassification` seam**: Rejected because two real adapters cross it at runtime — `ModelDiscoveryClient` maps wire failures to `RemoteModelError`/`URLError`, whereas the `LanguageModelExecutor` adapters map them to `LanguageModelError`.
- **Allow `package` declarations in all targets or promote seams directly to `public` SPI**: Rejected because allowing `package` everywhere erodes module encapsulation in leaf targets, while exposing a versioned `public` SPI before `1.0` would freeze seam details prematurely.

## Consequences

- `InternalImportsByDefault` ensures any `import FoundationModels` added inside `RemoteFoundationModelsCore/Shared/` (for example, `toFoundationModelsError()` in `Shared/RemoteModelError.swift`) remains strictly internal and never leaks into the public interface or DocC output.
- Runtime error isolation for model discovery continues to be enforced by `WireErrorClassification` and verified by `RemoteEndpointTests` and `RemoteHTTPClientTests`.
- `scripts/check.sh` enforces the two-target `package` allowlist (`RemoteFoundationModelsCore` and `RemoteFoundationModelsOpenAI`), strictly `internal` non-public symbols in leaf targets, the 3-file `@testable import RemoteFoundationModelsCore` allowlist (rejecting `@testable` on all other `RemoteFoundationModels*` modules), zero `UIKit`/`AppKit` imports, and the 800 effective-LOC ceiling across all production targets.
