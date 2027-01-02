# Image and File Attachments

Declare file inputs, choose an image encoding, and send attachments in prompts and tool results.

## Overview

All three adapters support standard `FoundationModels` image attachments (`Attachment(cgImage)` and `Attachment(imageURL:)`) across iOS, macOS, tvOS, visionOS, and watchOS using `CoreGraphics` and `ImageIO` with zero `UIKit` or `AppKit` imports. On OS 27.2+, you can also pass encoded bytes with `Attachment(data: imageData, contentType: .png)` or read a local file with `try Attachment(fileURL: imageURL)`.

When building a transcript directly, use `Transcript.Attachment.data` with a `Transcript.DataAttachment`. To reuse that value in a `Prompt` without losing its metadata, use `Attachment(PromptFile(attachment))`. Both convenience initializers create a ``PromptFile`` for you. You can also pass your own `DataAttachmentRepresentable` to `Attachment`.

### Choose a file input preset

Omit `support` to use the adapter's preset, even with a custom endpoint. On OS 27.2+, all three presets include `.utf8Text` and the following inline documents:

| Preset | Document formats |
| --- | --- |
| ``ModelSupport/openAIChatCompletions`` | PDF |
| ``ModelSupport/openAIResponses`` | PDF, DOC, DOCX, XLS, XLSX, PPT, PPTX, ODT |
| ``ModelSupport/geminiInteractions`` | PDF, DOC, DOCX, DOTX, XLS, XLSX, PPT, PPTX, ODT, ODS, ODP |

These presets are starting points, not server probes or format restrictions. All adapters can encode every ``ModelSupport/DocumentFormat``. For example, to add DOCX on a Chat Completions endpoint that accepts it, copy and edit the preset:

```swift
var support = ModelSupport.openAIChatCompletions
support.fileInputs.insert(.document(.docx))
let chat = openAI.chatModel(id: modelID, support: support)
```

Passing `support` **replaces the entire preset**. `ModelSupport()` and ``ModelSupport/default`` have an empty ``ModelSupport/fileInputs`` set. Pass `support: .default` to disable non-image files, or declare just the inputs you need:

```swift
let model = openAI.responsesModel(
  id: modelID,
  support: .init(fileInputs: [.utf8Text, .document(.pdf)])
) {
  $0.imageEncoding = .losslessPNG
}
```

`supportsDataAttachmentType(_:)` reports whether the adapter can encode a type in a user prompt given the declared support. It doesn't inspect bytes, contact the endpoint, or guarantee acceptance in other roles. If the server rejects a document, the adapter reports the error rather than dropping the file or converting it to text.

``ModelSupport/capabilities`` includes `.vision` by default. It covers both native images and image data, independently of `fileInputs`. Concrete image formats need a local `ImageIO` decoder. Selecting an image encoding doesn't enable images. Ordinary prompt strings don't require `.utf8Text`.

### Check the message role

User prompts can include images with `.vision` and files declared in ``ModelSupport/fileInputs``. Tool results have a separate role constraint:

- Chat Completions accepts only text in tool results, including files decoded with `.utf8Text`. The adapter rejects tool images and documents rather than moving them to a user prompt.
- [Responses](https://developers.openai.com/api/docs/guides/function-calling?api-mode=responses) and [Gemini Interactions](https://aistudio.google.com/docs/function-calling) can encode the same attachments as a prompt, preserving the tool result's original call ID.

Instructions, assistant responses, and reasoning segments don't accept attachments. Responses messages and Gemini thought summaries can contain separate replay metadata. The adapter checks selected records for unsupported media without rewriting signed steps. The same checks apply to retained history.

### Text and document files (OS 27.2+)

`.utf8Text` accepts `.text` and subtypes of `.plainText`, `.delimitedText`, and `.json`, excluding explicit UTF-16 types. This covers Markdown, source code, JSON, CSV, and TSV. The adapter preserves whitespace and order. CSV and TSV become text, not native spreadsheets. A nonblank attachment label precedes its content as a separate text part.

For example, the Responses preset accepts text and a local DOCX without additional configuration:

```swift
import Foundation
import FoundationModels
import RemoteFoundationModels
import UniformTypeIdentifiers

let model = openAI.responsesModel(id: modelID)
let response = try await LanguageModelSession(model: model).respond {
  "Compare the notes with the report."
  Attachment(data: notesData, contentType: .plainText).label("Notes")
  try Attachment(fileURL: reportURL).label("Report")
}
```

`init(fileURL:)` synchronously reads a regular local file, such as `report.docx`, and uses the content type reported by the system. It balances security-scoped access during the read. Remote URLs, unreadable files, and unknown types throw during construction. The transcript retains the bytes, not the URL or original filename. For large files, read off the main actor or load the bytes yourself and use `init(data:contentType:)`.

Your app controls file selection and size limits. Check sizes before reading files. When budgeting for a request, include retained history, tool results, and Base64 and JSON overhead. An ``HTTPTransport`` can inspect the encoded request body before sending it, but by then it is already in memory.

Files must be nonempty. Text must be valid UTF-8 without NUL bytes. PDFs must start with `%PDF-`. Office and OpenDocument inputs must have the expected ZIP or legacy Office compound-file header. The adapter checks the container signature, not the contents. Undeclared files, unsupported roles or formats, and invalid text or file headers fail with `LanguageModelError.unsupportedTranscriptContent` before authentication and dispatch.

[Chat Completions and Responses](https://developers.openai.com/api/docs/guides/file-inputs) send `file` and `input_file` parts respectively, with a MIME data URI and a generated `document.<extension>` filename. [Gemini Interactions](https://aistudio.google.com/docs/document-processing#office-documents) sends `document` blocks with `mime_type` and raw Base64 `data`. Documents are sent intact, including metadata and embedded objects. Retained attachments are sent again on subsequent turns. The adapters don't upload to a Files API or fetch remote files.

### Audio inputs and generated-media reuse (OS 27.2+)

``ModelSupport/FileInput/audio(_:)`` declares inline audio formats (``ModelSupport/AudioInputFormat``) alongside documents and UTF-8 text files. Pass local audio files with `Attachment(fileURL:)` or `Attachment(data:contentType:)`, pass mono signed 16-bit little-endian PCM with `Attachment(linearPCMData:sampleRate:)`, or reuse previously emitted media entries with `Attachment(generatedImage)` and `Attachment(generatedAudio)` (internal replay metadata is stripped automatically).

Audio attachments require a matching header or a supported MPEG prefix before dispatch.
An Ogg header is compatible with Ogg and Opus, an MP4 header with M4A and AAC, and an ADIF
header with AAC only. These checks do not decode audio. Raw PCM has no header; the adapter
checks sample alignment and metadata instead.

- **OpenAI Chat Completions** encodes `wav` and `mp3` inline as `input_audio` (`data` + `format`) in user prompts only; audio in tool results and unsupported formats fail with `LanguageModelError.unsupportedTranscriptContent` before authentication.
- **OpenAI Responses** encodes inline audio in prompts and tool results as `input_audio` with `audio_url` (and `format: { type: "audio/pcm", sample_rate }` requiring `8000...48000` Hz for linear PCM).
- **Gemini Interactions** encodes inline audio in prompts and tool results as `{ type: "audio", data, mime_type }`.

### Image normalization

All adapters use ``ImageEncoding/default`` unless configured otherwise. Images are encoded when preparing each inference turn without an in-memory cache. This doesn't remove original attachments from the transcript or prevent later turns from sending them again.

``ImageEncoding`` normalizes the image, but it doesn't obscure sensitive information visible in the pixels. Edit or omit the image in your app before attaching it if necessary. The encoder:

- For multi-image HEIF/HEIC files and data, selects the primary image reported by `ImageIO`, or the first image if the primary index is out of range.
- Downscales images so the longer visual edge is at most ``ImageEncoding/maxLongEdge`` pixels (`2048` by default; `nil` disables downscaling).
- Bakes orientation into the rendered pixels. File URL attachments use the orientation supplied by `FoundationModels`, which may default to the first image's orientation rather than the primary image's.
- Flattens transparent pixels onto opaque sRGB white for ``ImageEncoding/Format/jpeg(quality:)``, or preserves alpha for ``ImageEncoding/Format/png``.
- Renders a new bitmap without copying source EXIF, GPS, TIFF, IPTC, or container text metadata, and disables embedded thumbnails.
- Encodes as sRGB JPEG at `quality: 0.85` by default.

```swift
let prompt = Prompt {
  "Extract line items from this receipt."
  Attachment(cgImage).label("Receipt photo")
}
let response = try await session.respond(to: prompt)
```

### Customizing `ImageEncoding`

Set `$0.imageEncoding` inside any adapter's `configure` closure (forwarded to `options.imageEncoding` via `@dynamicMemberLookup` on ``RemoteModelConfiguration``) for alpha preservation, different JPEG compression quality, or full native resolution. This controls the outgoing format, not the input type:

```swift
// Lossless alpha-preserving PNG (still downscaled to 2048px)
let lossless = ImageEncoding.losslessPNG

// Lossless alpha-preserving PNG at native resolution (no downscaling)
let fullResolutionPNG = ImageEncoding(format: .png, maxLongEdge: nil)

// Compact JPEG tuned for lower payload size
let compactJPEG = ImageEncoding(format: .jpeg(quality: 0.75), maxLongEdge: 1536)
let geminiModel = gemini.interactionsModel(id: geminiID) {
  $0.imageEncoding = compactJPEG
  $0.imageResolution = .high
}
```

### Protocol Wire Representation and Gemini Resolution

- ``OpenAIResponsesModel`` and ``OpenAIChatCompletionsModel`` serialize images as RFC 2397 `data:<mimeType>;base64,...` URIs.
- ``GeminiInteractionsModel`` serializes native inline image blocks with raw Base64 (`data`), `mime_type`, and an optional `resolution` controlled by ``GeminiInteractionsModel/Options/imageResolution``. Choose `.low`, `.medium`, `.high`, or `.ultraHigh`, or use `nil` to omit the field. This setting affects input tokenization, not the size or format of a generated image.

Decoding or encoding failures surface as ``ImageEncodingError``.
