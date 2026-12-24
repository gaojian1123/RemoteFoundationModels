# Data Entries, Hosted Tools, and Native Media Outputs

Receive model-generated images, audio, citations, and hosted-tool outputs through Apple's native
`Transcript.DataEntry` mechanism on OS 27.2+, and control remote tools per turn.

## Overview

On OS 27.2 and later, `FoundationModels` delivers non-text model outputs as top-level
`Transcript.DataEntry` items validated against `LanguageModel.supportsDataEntryType(_:)`.
`RemoteFoundationModels` keeps its OS 27.0 minimum deployment target and exposes four
`DataEntryRepresentable` types on OS 27.2+:

- ``GeneratedImage`` — verbatim image bytes under standard image `UTType`s (`.png`, `.jpeg`, `.webP`, `.gif`, `.svg`).
- ``GeneratedAudio`` — verbatim audio bytes under standard audio `UTType`s or `UTType.remoteLinearPCM`, with ``GeneratedAudio/wavData()`` for lossless PCM-to-WAV wrapping.
- ``ResponseCitations`` — aggregated citations for a response under `UTType.remoteResponseCitations`, with lossless UTF-8 byte ranges and ``ResponseCitations/Citation/range(in:)``.
- ``HostedToolOutput`` — server-executed tool activity and results (`.webSearch`, `.urlContext`, `.codeExecution`, `.fileSearch`, `.googleMaps`) under `UTType.remoteHostedToolOutput`.

### Declare accepted data outputs

``ModelSupport/dataOutputs`` drives `supportsDataEntryType(_:)` symmetrically with
``ModelSupport/fileInputs``. Each adapter's preset declares its native outputs while
``ModelSupport/default`` stays empty:

| Preset | Default `dataOutputs` |
| --- | --- |
| ``ModelSupport/openAIResponses`` | All image formats (`.png`, `.jpeg`, `.webp`, `.gif`, `.svg`), `.citations`, `.hostedToolOutputs` |
| ``ModelSupport/openAIChatCompletions`` | Audio (`.wav`, `.mp3`, `.flac`, `.opus`, `.aac`, `.linearPCM`), `.citations` |
| ``ModelSupport/geminiInteractions`` | Images (`.png`, `.jpeg`, `.webp`), all audio formats, `.citations`, `.hostedToolOutputs` |

### Authorize hosted tools and control each turn

Authorize server-executed **Hosted Tools** directly on ``OpenAIResponsesModel/hostedTools`` and
``GeminiInteractionsModel/hostedTools`` (keeping `LanguageModelSession(tools:)` strictly for local
Swift `Tool` types), and configure **Native Output Modalities** (such as Gemini `responseFormats`
or Chat Completions `audio`) in each dialect's `Options`. Then pass dialect-specific `TurnControls`
through native `session.respond(..., metadata:)` or `streamResponse(..., metadata:)` to narrow or
direct tool selection within the authorized set:

```swift
let model = OpenAIResponsesModel(
  id: "gpt-6.2-sol",
  endpoint: endpoint,
  hostedTools: [
    .webSearch(.init(allowedDomains: ["apple.com"])),
    .imageGeneration(.init(quality: .high, background: .transparent, partialImages: 2)),
  ],
  options: .init(imageEncoding: .losslessPNG)
)

let session = LanguageModelSession(model: model, tools: [WeatherTool()])

let controls = OpenAIResponsesModel.TurnControls(
  toolChoice: .hostedTool(.imageGeneration)
)
let response = try await session.respond(
  to: "Draw a minimalist glass icon of a weather station.",
  metadata: controls.requestMetadata
)
```

Referencing an unauthorized hosted tool or contradicting an explicit
`GenerationOptions.toolCallingMode` fails before authentication and network dispatch.

### Progressive previews and pure-media turns

- **Progressive image previews**: OpenAI Responses `partial_images` update the same `Transcript.DataEntry` in place (`isPartial == true` → `isPartial == false`). Observe `session.transcript` (`@Observable`) for live preview frames; on OS 27.3+, `DynamicProfile.onDataEntry` fires when each entry finalizes.
- **Pure-media turns**: When a free-text turn produces data entries without assistant text, the adapter emits an empty response text entry so `LanguageModelSession` completes cleanly with `response.content == ""` and accurate `response.usage`. Structured-output (`@Generable`) turns still enforce schema validation strictly.
- **Streaming audio**: Audio chunks buffer within the turn and emit one complete ``GeneratedAudio`` entry. On Chat Completions, when `delta.content` is absent, `delta.audio.transcript` streams live into the response text while remaining stored in ``GeneratedAudio/transcript``.

### Stateless multi-turn media replay and reuse

- **Gemini Interactions (`store: false`)**: Replays same-origin historical `model_output` media steps by reading bytes directly from `Transcript.DataEntry.content` without duplicating multi-megabyte media inside response metadata. Control replay with ``GeminiInteractionsModel/Options/mediaReplay`` (default `.allTurns`).
- **OpenAI Responses (`store: false`)**: Does not fabricate synthetic `user` messages from historical assistant images. Reuse any generated image or audio explicitly on a later turn—including across dialects—with `Attachment(generatedImage)` or `Attachment(generatedAudio)`:

```swift
let reply = try await session.respond {
  "Change the background to a rainy Tokyo night."
  Attachment(previousImage)
}
```

- **OpenAI Chat Completions audio**: Defaults to stateless ``OpenAIChatCompletionsModel/AudioReplay/transcriptOnly`` replay, with opt-in ``OpenAIChatCompletionsModel/AudioReplay/serverIDWhenUnexpired``.
