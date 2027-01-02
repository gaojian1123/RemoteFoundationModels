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
- ``HostedToolOutput`` — server-executed tool activity and results (`.webSearch`, `.urlContext`, `.codeExecution`, `.fileSearch`, `.shell`, `.googleMaps`) under `UTType.remoteHostedToolOutput`.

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
let model = openAI.responsesModel(
  id: "gpt-6.2-sol",
  hostedTools: [
    .webSearch(.init(allowedDomains: ["apple.com"])),
    .imageGeneration(.init(quality: .high, background: .transparent, partialImages: 2)),
  ]
) {
  $0.imageEncoding = .losslessPNG
}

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
`GenerationOptions.toolCallingMode` fails before authentication and network dispatch with
``RemoteModelError/invalidRequest(message:)`` (while invalid static hosted-tool settings fail with
``RemoteModelError/invalidConfiguration(message:)``). Delivering final generated media entries on
OS < 27.2 or builds compiled with an Xcode SDK earlier than 27.2 throws
``RemoteModelError/unsupportedEnvironment(message:)``. If the provider completed the request
and reported usage, `tokenUsageObserver` still receives it.

### Choose a Responses web search tool

Use ``OpenAIResponsesModel/HostedTool/WebSearch`` for new integrations. It supports domain
filters, `externalWebAccess`, image search, `searchContentTypes`, and `returnTokenBudget`.
``OpenAIResponsesModel/HostedTool/WebSearchPreview`` is a separate [legacy search tool](https://developers.openai.com/api/docs/guides/tools-web-search)
with just `searchContextSize` and `userLocation` as search parameters.

```swift
let standard = openAI.responsesModel(
  id: modelID,
  hostedTools: [.webSearch(.init(allowedDomains: ["apple.com"]))]
)
let preview = openAI.responsesModel(
  id: modelID,
  hostedTools: [.webSearchPreview(.init(searchContextSize: .low))]
)
let controls = OpenAIResponsesModel.TurnControls(toolChoice: .hostedTool(.webSearchPreview))
try await LanguageModelSession(model: preview).respond(to: "Find recent news.", metadata: controls.requestMetadata)
```

`.webSearch()` and `.webSearchPreview()` use `web_search` and `web_search_preview`, respectively.
To pin a [documented snapshot](https://developers.openai.com/api/reference/resources/responses/methods/create),
pass `wireType: .webSearch20250826` for standard search or `wireType: .webSearchPreview20250311`
for preview. Each version belongs to exactly one tool. Authorizing, selecting, or disabling
one does not authorize, select, or disable the other.

Both tools return `web_search_call` items, decoded as ``HostedToolOutput/Kind/webSearch(_:)``.
`includesSources` and `includesResults` control the response's top-level `include` list, not the
search parameters. Both tools request sources by default.

### Validate model options and turn controls

Static settings are checked when the executor is created, before credentials are requested.
For optional request fields, use `nil` to leave a value unspecified. An explicit empty list or
object is sent as `[]` or `{}` unless the field requires a nonempty value. The endpoint decides
how to interpret it. Local policy collections such as `hostedTools` and `disabledHostedTools`
remain nonoptional: `[]` authorizes no hosted tools or disables none, respectively.

- **Web search**: `allowedDomains: []` sends `"filters": {"allowed_domains": []}`. The same rule applies to `blockedDomains`. Omit both to omit `filters`. Neither list accepts blank entries. The standard [`web_search` tool](https://developers.openai.com/api/docs/guides/tools-web-search#domain-filtering) accepts up to 100 domains per list, without `http://` or `https://` prefixes. Don't rely on an empty list to disable search; use `disabledHostedTools: [.webSearch]`. Unlike these filters, `searchContentTypes` and the container network policy `.allowlist(allowedDomains:)` require at least one entry. Gemini `GoogleSearch.searchTypes` preserves `[]`.
- **Search settings**: An explicit `imageSettings: .init()` or `rankingOptions: .init()` sends an empty object. File search requires `maxNumResults` in `1...50` and a finite `scoreThreshold` in `0...1` when specified.
- **Responses images**: `model` and `size` must be nonblank when supplied. Transparent backgrounds require PNG or WebP output. The [Responses image generation tool](https://developers.openai.com/api/reference/resources/responses/methods/create) accepts `frameCount` (`2...16`) and `frameDurationMs` (`20...2000`) only with `outputFormat: .gif`. GIF output allows streaming the response but not positive `partialImages`, custom `outputCompression`, or a per-turn `imageGenerationMask`.
- **Speech**: Chat audio requires a nonblank `voice`. Gemini preserves empty `voices` and `speakers` arrays and requires nonblank names in each supplied entry.
- **Gemini Maps**: Google Maps coordinates are independently optional and must be finite and in range (latitude `-90...90`, longitude `-180...180`).

Gemini's `allowedTools` selects tools by name. Use `GeminiInteractionsModel.HostedToolKind.googleSearch.rawValue`
for Google Search, for example. If a selected name matches both an enabled local function and an active
hosted tool, rename the function or disable the hosted tool for that turn to select the local function.
An explicit `GenerationOptions.toolCallingMode` of `.required` needs at least one enabled local
function or active hosted tool after applying `disabledHostedTools`. On Responses, a mask requires
image generation to be permitted by `toolChoice`, not just listed in `hostedTools`. Supply a
nonblank file ID or an [inline PNG with an alpha channel](https://developers.openai.com/api/docs/guides/image-generation#mask-requirements).
Include an input image and leave `action` automatic or use `.edit`. The mask applies to the first
input image. For inline masks, set `imageEncoding` to `.losslessPNG` and match the pixel dimensions
**after** scaling, or use `ImageEncoding(format: .png, maxLongEdge: nil)` to preserve the original size.
The encoded input and mask must each be smaller than 50 MB. The adapter checks inline PNG metadata
without changing the mask; the endpoint checks uploaded files.
Violations of these turn controls, impossible tool requirements, ambiguous selections, and
unrecognized `GenerationOptions.toolCallingMode` values throw ``RemoteModelError/invalidRequest(message:)``
before authentication. The adapters never interpret an unknown mode as permission to use tools.

### Override model defaults for one turn

``TurnOverride`` applies to Chat Completions `audio` and `webSearch`, and to Gemini `responseFormats`
and `speechConfig`. Use `.inherit` (the default) to use the model's value, `.omit` to leave the
setting unspecified, or `.set(value)` to replace the whole value without merging its fields.
These choices apply to `respond` and `streamResponse` for one turn, including retries.
The next turn starts with the model defaults.

```swift
let chat = openAI.chatModel(id: audioModelID) {
  $0.audio = .init(voice: "alloy", format: .wav)
}
let conversation = LanguageModelSession(model: chat)
let textOnly = OpenAIChatCompletionsModel.TurnControls(audio: .omit)
let narrate = OpenAIChatCompletionsModel.TurnControls(
  audio: .set(.init(voice: "nova", format: .pcm16))
)
try await conversation.respond(to: "Draft a greeting.", metadata: textOnly.requestMetadata)
try await conversation.respond(to: "Read it aloud.", metadata: narrate.requestMetadata)
try await conversation.respond(to: "Say goodbye.") // Back to alloy and WAV.
```

Chat uses the effective audio setting both to select streaming (`pcm16` or no audio) and to
interpret returned audio bytes. Unexpected audio on a turn without audio output raises
``RemoteModelError/incompatibleEndpoint(statusCode:providerCode:message:)`` rather than guessing
the voice or format. Omitting output audio does not change the model's `audioReplay` policy.

For Chat search, `webSearch: .set(.init())` sends `"web_search_options": {}` without inheriting
a location. `webSearch: .omit` omits that field; it does **not** prevent a
[search model](https://developers.openai.com/api/docs/guides/tools-web-search) from searching.

On Gemini, `speechConfig` selects voices, not output modalities. Request audio with `responseFormats`:

```swift
let speak = GeminiInteractionsModel.TurnControls(
  responseFormats: .set([.audio]),
  speechConfig: .set(.voices([.init(voice: "Kore", language: "en-US")]))
)
```

`speechConfig: .omit` leaves `speech_config` out without removing audio. When the effective
formats exclude audio, the adapter omits inherited speech settings and rejects an explicit
speech replacement before authentication. With no specified format, a structured request
implicitly uses text; an unstructured request can pass speech settings to the endpoint.

### Override Gemini output formats for one turn

``GeminiInteractionsModel/Options/responseFormats`` sets the default for ordinary calls.
``GeminiInteractionsModel/TurnControls/responseFormats`` can replace the entire list for one turn,
even when the model defaults omit the requested image or audio format. For example, on a model
that supports text and image generation:

```swift
let model = gemini.interactionsModel(id: modelID) { $0.responseFormats = [.text] }
let session = LanguageModelSession(model: model)
let draw = GeminiInteractionsModel.TurnControls(
  responseFormats: .set([.text, .image(.init(aspectRatio: .ratio16x9, imageSize: .size2K, mimeType: .jpeg))])
)

try await session.respond(to: "Describe a lighthouse.")
try await session.respond(to: "Illustrate it.", metadata: draw.requestMetadata)
try await session.respond(to: "Give it a name.") // Back to text.
```

`.inherit` uses the model's optional format list. `.omit` ignores that list even when the model
specifies one. With `.omit` or an inherited `nil`, the adapter leaves out `response_format` for
plain text but still sends the required text schema for structured output. `.set([])` sends
`"response_format": []` for an unstructured turn. For structured output, an explicit selection
must include `.text`.

For image output, ``GeminiInteractionsModel/ResponseFormat/ImageConfig`` accepts an optional
``GeminiInteractionsModel/ResponseFormat/AspectRatio``, ``GeminiInteractionsModel/ResponseFormat/ImageSize``,
and ``GeminiInteractionsModel/ResponseFormat/ImageMIMEType``. Leave a field `nil` to omit it.
[Gemini v1](https://aistudio.google.com/api-reference/interactions-api/create-interaction?api-version=v1)
supports explicit JPEG output and sizes through 4K. [Gemini v1beta](https://aistudio.google.com/api-reference/interactions-api/create-interaction)
also supports `.png` and `.size8K`. Individual models may support fewer combinations.
On `.v1`, requesting either beta-only option throws ``RemoteModelError/invalidConfiguration(message:)``
at executor creation for a model default, or ``RemoteModelError/invalidRequest(message:)`` before
authentication for a turn override. These restrictions do not apply to image attachments.

Format defaults are not permission checks. An override does not change ``ModelSupport/dataOutputs``
or authorize hosted tools. Enforce any restrictions on media generation or spending in your app
or backend, not by setting a text-only default.

### OpenAI Responses hosted shell and fine-grained tool options

For [automatic containers](https://developers.openai.com/api/reference/resources/responses/methods/create),
Code Interpreter and Shell accept up to 50 `fileIDs` each. Shell also accepts up to 200 `skills`.
The lists are independent: `.auto()` omits both fields, while `.auto(fileIDs: [], skills: [])`
on Shell sends `"file_ids": []` and `"skills": []`. Oversized lists fail at executor creation
rather than being truncated.

Select a container memory tier with `.oneGB`, `.fourGB`, `.sixteenGB`, or `.sixtyFourGB`.
Use ``OpenAIResponsesModel/HostedTool/FileSearch/Ranker`` (`.auto` or `.default20241115`) for file
search and ``OpenAIResponsesModel/HostedTool/ImageGeneration/Quality`` (`.auto`, `.low`, `.medium`,
`.high`, `.xhigh`, or `.max`) for image generation. Omitting a setting leaves it out of the
request; explicitly choosing `.auto` sends `"auto"`. Image dimensions remain a string so models
that accept custom sizes can receive values such as `"1536x864"`.

- **Hosted `shell`**: Authorize `.shell(.init(environment: .auto(fileIDs:memoryLimit:networkPolicy:skills:)))` for auto-provisioned Linux containers (`container_auto`) or `.shell(.init(environment: .existing(containerID)))` to reuse a container (`container_reference`). Both `shell` and `code_interpreter` share ``OpenAIResponsesModel/HostedTool/ContainerMemoryLimit`` and keyless ``OpenAIResponsesModel/HostedTool/ContainerNetworkPolicy`` (`.disabled` or `.allowlist(allowedDomains:)`). Paired `shell_call` and `shell_call_output` items merge into one ``HostedToolOutput/Kind/shell(_:)`` entry, and artifacts written under `/mnt/data` appear as ``ResponseCitations/Citation/Kind/containerFile(containerID:fileID:filename:)`` citations.
- **File search filters and ranking**: Narrow vector-store matches with ``OpenAIResponsesModel/HostedTool/FileSearch/Filter`` (comparison operators and recursive `.and` / `.or` groups) and tune scoring with ``OpenAIResponsesModel/HostedTool/FileSearch/RankingOptions`` (`ranker`, `scoreThreshold`, and `hybridSearch` weights). Matched file attributes decode into ``HostedToolOutput/FileSearch/Result/attributes``.
- **Web image search and token budget**: Enable image results with `searchContentTypes: [.image, .text]` and ``OpenAIResponsesModel/HostedTool/WebSearch/ImageSettings``, or request extended reasoning research runs with ``OpenAIResponsesModel/HostedTool/WebSearch/ReturnTokenBudget/unlimited``. When `.image` is selected or `imageSettings` specifies `maxResults` or `caption`, `"web_search_call.results"` is automatically included (override with `includesResults`), and raw text/image results decode into ``HostedToolOutput/WebSearch/results`` without hidden downloads.
- **Built-in tool call cap**: Set ``OpenAIResponsesModel/Options/maxToolCalls`` (`max_tool_calls`) to cap total server-executed tool calls across all built-in tools in one response.

### Progressive previews and pure-media turns

- **Progressive image previews**: OpenAI Responses `partial_images` update the same `Transcript.DataEntry` in place (`isPartial == true` → `isPartial == false`). Observe `session.transcript` (`@Observable`) for live preview frames; on OS 27.3+, `DynamicProfile.onDataEntry` fires when each entry finalizes.
- **Pure-media turns**: When a free-text turn produces data entries without assistant text, the adapter emits an empty response text entry so `LanguageModelSession` completes cleanly with `response.content == ""` and accurate `response.usage`. Structured-output (`@Generable`) turns still enforce schema validation strictly.
- **Streaming audio**: Audio chunks buffer within the turn and emit one complete ``GeneratedAudio`` entry. On Chat Completions, when `delta.content` is absent, `delta.audio.transcript` streams live into the response text while remaining stored in ``GeneratedAudio/transcript``.

A completed response with malformed Base64 in an inline image, preview, or audio stream raises
``RemoteModelError/incompatibleEndpoint(statusCode:providerCode:message:)`` even if the response
also includes text. Audio may span Base64 groups, contain independently padded frames, or end in
a two- or three-character unpadded group. Unused bits in the final group must be zero.
If the provider reports truncation while audio is still being generated, the adapter reports
``RemoteModelError/responseInterrupted(message:)`` rather than delivering the partial audio.
The same error applies to a Responses image generation call without a final result.

The adapters preserve the original media bytes, not transcoded copies. If the response omits the
format or sends `null`, Responses uses the requested image format (PNG by default), and Gemini
uses PNG for images. Gemini buffers audio without assuming an encoding until a chunk declares
one. If the entire entry omits the format, it defaults to linear PCM. Gemini preserves the
declared sample rate and channel count across chunks and delivers `audio/ogg_opus` as Ogg Opus.
For replay, Gemini keeps the first explicit Opus `codec` or `codecs` parameter even if it
arrives on a later chunk. It doesn't add a codec parameter when none was supplied.

The generated image or audio `contentType` reflects the protocol's format declaration or
default, not an inspection of the file header. The adapter doesn't verify that the bytes can
be displayed or played. For example, if Gemini labels WAV bytes as `audio/mpeg`, you receive
the original bytes with content type `.mp3`. An explicit non-Opus Ogg codec is unsupported.
Unsupported formats and conflicting audio formats, sample rates, or channel counts within one entry
throw ``RemoteModelError/incompatibleEndpoint(statusCode:providerCode:message:)``. An unsupported
Responses preview is not published. If the stream completes with usage, the adapter reports it
before throwing a media error. Premature EOF instead reports an interrupted response without
publishing provisional usage or routing metadata.

### Stateless multi-turn media replay and reuse

Gemini's automatic media replay preserves the model's original bytes. Explicitly creating
an `Attachment` from generated media instead creates a new input subject to the destination's
[image encoding and audio attachment checks](doc:ImageAndFileAttachments). A generated image
may be re-encoded, and mislabeled audio may be rejected before dispatch.

- **Gemini Interactions (`store: false`)**: Replays same-origin historical `model_output` media steps by reading bytes directly from `Transcript.DataEntry.content` without duplicating multi-megabyte media inside response metadata. Control replay with ``GeminiInteractionsModel/Options/mediaReplay`` (default `.allTurns`).
- **OpenAI Responses (`store: false`)**: Does not fabricate synthetic `user` messages from historical assistant images. Reuse any generated image or audio explicitly on a later turn—including across dialects—with `Attachment(generatedImage)` or `Attachment(generatedAudio)`:

```swift
let reply = try await session.respond {
  "Change the background to a rainy Tokyo night."
  Attachment(previousImage)
}
```

- **OpenAI Chat Completions audio**: Defaults to stateless ``OpenAIChatCompletionsModel/AudioReplay/transcriptOnly`` replay, with opt-in ``OpenAIChatCompletionsModel/AudioReplay/serverIDWhenUnexpired``.
