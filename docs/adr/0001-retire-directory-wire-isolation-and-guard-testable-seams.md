# Retire directory-level wire isolation and guard `@testable` seams

After merging `RemoteFoundationModelsWire` into the single OS 27+ `RemoteFoundationModels` target (commit `891550e`), enforcing zero `FoundationModels` imports across `Shared/`, `OpenAI/Wire/`, and `Gemini/Wire/` became a hypothetical compile-time seam with no non-`FoundationModels` callers or tests. We retired the directory-level `[wire-no-foundationmodels]` static ban, flattened `OpenAI/Wire/` and `Gemini/Wire/` into their parent protocol directories, kept `Bridge/` exclusively for deep cross-protocol `FoundationModels` modules, and replaced the retired guardrail with an explicit `@testable import RemoteFoundationModels` allowlist (locked in after legacy shallow modules are retired) so the public interface stays the default test surface while all legacy `package` declarations tighten to `internal`.

## Considered Options

- **Keep `[wire-no-foundationmodels]` across `Shared/`, `OpenAI/Wire/`, and `Gemini/Wire/`**: Rejected because it forces shallow bridge modules and artificial file splits solely to satisfy a directory ban no target or test exercises without `FoundationModels`.
- **Delete `Bridge/` and fold everything into `Shared/`**: Rejected because deepening turns `Bridge/` into three substantial cross-protocol `FoundationModels` modules (`BridgedGenerationRequest`, `PreparedGenerationSchema`, `GenerationChannelSink`), which deserve separation from `FoundationModels`-independent shared utilities (`HTTPTransport`, `JSONValue`, `ImageEncoding`, `ModelDiscoveryClient`).
- **Delete the runtime `WireErrorClassification` seam**: Rejected because two real adapters cross it at runtime — `ModelDiscoveryClient` maps wire failures to `RemoteModelError`/`URLError`, whereas the three `LanguageModelExecutor` adapters map them to `LanguageModelError`.

## Consequences

- `InternalImportsByDefault` ensures any `import FoundationModels` added inside `Shared/` (for example, folding `toFoundationModelsError()` into `Shared/RemoteModelError.swift`) remains strictly internal and never leaks into the public interface or DocC output.
- Runtime error isolation for `ModelDiscoveryClient` continues to be enforced by `WireErrorClassification` and verified by `ModelDiscoveryClientTests`.
- Once the legacy shallow modules and tests are removed, `scripts/check.sh` enforces a strict 4-file `@testable` allowlist (`RemoteHTTPClientTests`, `EncodedImageCacheTests`, `BridgedGenerationRequestTests`, `PreparedGenerationSchemaTests`) and zero leftover `package` declarations.
