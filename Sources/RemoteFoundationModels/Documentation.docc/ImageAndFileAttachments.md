# Image and File Attachments

Normalize images and opt into UTF-8 text files, PDFs, and supported Office and OpenDocument files on Apple OS 27.2+.

## Overview

All three adapters support standard `FoundationModels` image attachments (`Attachment(cgImage)` and `Attachment(imageURL:)`) across iOS, macOS, visionOS, and watchOS using `CoreGraphics` and `ImageIO` with zero `UIKit` or `AppKit` imports. On OS 27.2+, you can also pass encoded bytes with `Attachment(data: imageData, contentType: .png)` or read a local file with `try Attachment(fileURL: imageURL)`.

When building a transcript directly, use `Transcript.Attachment.data` with a `Transcript.DataAttachment`. To reuse that value in a `Prompt` without losing its metadata, use `Attachment(PromptFile(attachment))`. Both convenience initializers create a ``PromptFile`` for you. You can also pass your own `DataAttachmentRepresentable` to `Attachment`.

### Control attachment types

Use ``AttachmentPolicy/disabled`` to disable all attachments, or set any individual policy to `nil` to disable that category. `supportsDataAttachmentType(_:)` reports local acceptance, not the result of a remote capability probe. Ordinary prompt strings don't require file opt-in.

```swift
let imagesOnly = AttachmentPolicy.default
let pdfsOnly = AttachmentPolicy(image: nil, pdf: .default)
let filesOnly = AttachmentPolicy(image: nil, pdf: .default, text: .default, document: .default)
let neither = AttachmentPolicy.disabled
```

Images require `.vision` in ``ModelSupport/capabilities`` and an enabled image encoder. The adapters apply this rule to native images and image data in retained prompts and paired tool results. Instructions, assistant responses, and reasoning segments can't contain attachments.

Responses messages and Gemini thought summaries can also carry content in replay metadata. The adapters check the records selected for replay before authentication. If replay would resend a disabled image or a file outside a user prompt, the request fails rather than silently changing the history or editing a signed step.

### Restrict data attachments by input type

``ModelSupport/dataAttachmentTypes`` applies to `Transcript.DataAttachment`, including inputs created with `Attachment(data:contentType:)` and `Attachment(fileURL:)`. The default `nil` adds no restriction. An empty set rejects all data attachments without changing `.vision` or blocking native `Attachment(cgImage)` and `Attachment(imageURL:)`.

The set matches the **exact input type**, before any conversion. For example, `[.image]` doesn't admit `.png`, and `[.png]` allows PNG input even when ``ImageEncoding`` produces JPEG. Both `supportsDataAttachmentType(_:)` and request encoding enforce the filter. A listed type must still be supported by the wire protocol and enabled in ``AttachmentPolicy``. Concrete image formats also need a local `ImageIO` decoder.

```swift
import UniformTypeIdentifiers

let support = ModelSupport(dataAttachmentTypes: [.json, .pdf])
let attachments = AttachmentPolicy(image: nil, pdf: .default, text: .default)
let model = OpenAIResponsesModel(
  id: modelID, endpoint: endpoint, support: support,
  options: .init(attachments: attachments)
)
```

This configuration accepts JSON and PDF data attachments but not other text formats, such as CSV.

### Text and document files (OS 27.2+)

``AttachmentPolicy/text``, ``AttachmentPolicy/document``, and ``AttachmentPolicy/pdf`` are independent, disabled by default, and limited to user prompts. They don't require `.vision`.

| Policy | Chat Completions | Responses | Gemini Interactions |
| --- | --- | --- | --- |
| `text` | UTF-8 text | UTF-8 text | UTF-8 text |
| `document` | Not supported | DOC, DOCX, XLS, XLSX, PPT, PPTX, ODT | Same as Responses, plus DOTX, ODS, ODP |
| `pdf` | PDF | PDF | PDF |

Text inputs include plain text, Markdown, JSON, CSV, TSV, and source code identified by `UTType`. The adapters accept subtypes of `.plainText`, `.delimitedText`, and `.json` unless the type specifies UTF-16 or the exact input filter excludes it. Each becomes a text part in its original position, preserving whitespace. A nonblank attachment label precedes its content as a separate text part. CSV and TSV are sent as text, not as native spreadsheets.

```swift
import Foundation
import FoundationModels
import RemoteFoundationModels
import UniformTypeIdentifiers

let files = AttachmentPolicy(image: nil, text: .init(maxTotalBytes: 64 * 1024), document: .default)
let model = OpenAIResponsesModel(id: modelID, endpoint: endpoint, options: .init(attachments: files))
let response = try await LanguageModelSession(model: model).respond {
  "Compare the notes with the report."
  Attachment(data: notesData, contentType: .plainText).label("Notes")
  try Attachment(fileURL: reportURL).label("Report")
}
```

`init(fileURL:)` synchronously reads a regular local file, such as `report.docx`, and uses the content type reported by the system. It balances security-scoped access during the read. Remote URLs, unreadable files, and unknown types throw during construction. The transcript retains the bytes, not the URL or original filename. For large files, read off the main actor or load the bytes yourself and use `init(data:contentType:)`.

Each enabled file category has its own aggregate raw byte limit (10 MiB by default), even when you reuse the same ``FileAttachmentOptions`` value. ``FileAttachmentOptions/maxTotalBytes`` counts retained files across the entire request, including history, before decoding or Base64 encoding. An exact fit is allowed. A byte limit isn't a token limit.

Files must be nonempty. Text must be valid UTF-8 without NUL bytes. Office and OpenDocument inputs must have the expected ZIP or legacy Office compound-file header. The adapter checks the container signature, not the contents. Disabled, unsupported, malformed, or oversized inputs fail with `LanguageModelError.unsupportedTranscriptContent` before the affected request is sent.

[Responses](https://developers.openai.com/api/docs/guides/file-inputs) sends documents as `input_file` with a MIME data URI and a generated `document.<extension>` filename. [Gemini Interactions](https://aistudio.google.com/docs/document-processing#office-documents) sends `document` blocks with `mime_type` and raw Base64 `data`. Documents are sent intact, including metadata and embedded objects, and replayed on subsequent turns while retained. Only opt in for trusted files and endpoints that support the format.

### Image Normalization and Privacy Defaults

By default, every model option struct uses ``ImageEncoding/default`` backed by a memory-pressure-aware LRU cache. Every image encoded through ``ImageEncoding`` is normalized:

- For multi-image HEIF/HEIC files and data, selects the primary image reported by `ImageIO`, or the first image if the primary index is out of range.
- Downscales images so the longer visual edge is at most ``ImageEncoding/maxLongEdge`` pixels (`2048` by default; `nil` disables downscaling).
- Bakes orientation into the rendered pixels. File URL attachments use the orientation supplied by `FoundationModels`, which may default to the first image's orientation rather than the primary image's.
- Flattens transparent pixels onto opaque sRGB white for ``ImageEncoding/Format/jpeg(quality:)``, or preserves alpha for ``ImageEncoding/Format/png``.
- Strips 100% of EXIF, GPS, TIFF, IPTC, and container text metadata, and disables embedded thumbnails.
- Encodes as sRGB JPEG at `quality: 0.85` by default.

```swift
let prompt = Prompt {
  "Extract line items from this receipt."
  Attachment(cgImage).label("Receipt photo")
}
let response = try await session.respond(to: prompt)
```

### Customizing `ImageEncoding`

Set ``AttachmentPolicy/image`` through `options.attachments` on any adapter for alpha preservation, different JPEG compression quality, or full native resolution:

```swift
// Lossless alpha-preserving PNG (still downscaled to 2048px and stripped of metadata)
let lossless = ImageEncoding.losslessPNG

// Lossless alpha-preserving PNG at native resolution (no downscaling)
let fullResolutionPNG = ImageEncoding(format: .png, maxLongEdge: nil)

// Compact JPEG tuned for lower payload size
let compactJPEG = ImageEncoding(format: .jpeg(quality: 0.75), maxLongEdge: 1536)
let attachments = AttachmentPolicy(image: compactJPEG)
let options = GeminiInteractionsModel.Options(attachments: attachments, imageResolution: .high)
```

### Protocol Wire Representation and Gemini Resolution

- ``OpenAIResponsesModel`` and ``OpenAIChatCompletionsModel`` serialize images as RFC 2397 `data:<mimeType>;base64,...` URIs.
- ``GeminiInteractionsModel`` serializes native inline image blocks with raw Base64 (`data`), `mime_type`, and an optional `resolution` controlled by ``GeminiInteractionsModel/Options/imageResolution`` (``GeminiInteractionsModel/ImageResolution``: `.providerDefault`, `.low`, `.medium`, `.high`, `.ultraHigh`).

Decoding or encoding failures surface as ``ImageEncodingError``.

### Opt-In Inline PDF Attachments (OS 27.2+)

Inline PDF prompt attachments (`Attachment(data: pdfData, contentType: .pdf)`) are **disabled by default** and independent of `.vision`. Enable them only if the remote model accepts PDFs. Set ``AttachmentPolicy/pdf`` to a ``FileAttachmentOptions`` value or use `.default` for a 10 MiB PDF budget:

```swift
let model = OpenAIResponsesModel(
  id: "gpt-6.2-sol",
  endpoint: .openAI(authentication: .apiKey(apiKey)),
  options: .init(attachments: .init(pdf: .default))
)
```

#### Validation Rules

Before any HTTP request is dispatched, every inline PDF attachment is validated:

1. **Prompt-only scope**: Accepted only inside user `.prompt` entries; rejected inside system instructions and paired `.toolOutput` entries.
2. **PDF opt-in and minimum budget**: `supportsDataAttachmentType(.pdf)` requires the input type filter to permit `.pdf` and the configured `attachments.pdf` budget to fit the 5-byte `%PDF-` header.
3. **Format header**: Each attachment must be non-empty and begin with the 5-byte `%PDF-` header.
4. **Aggregate byte budget**: The sum of raw bytes across all retained PDFs in the outbound request must not exceed `maxTotalBytes` (measured before Base64 encoding; exact-limit payloads are accepted).

Any violation throws `LanguageModelError.unsupportedTranscriptContent` before touching the network.

#### Wire Format, Privacy, and Observability

- **Inline Base64 only**: Serialized inline as `input_file` (``OpenAIResponsesModel``), `file` (``OpenAIChatCompletionsModel``), or raw-Base64 `document` (``GeminiInteractionsModel``)—no Files API uploads or remote URLs.
- **Verbatim bytes & stateless replay**: Unlike ``ImageEncoding``, original PDF bytes are sent verbatim without stripping PDF document metadata or embedded objects. PDFs retained in a `LanguageModelSession` transcript are replayed inline on subsequent turns in that session and continue counting toward `maxTotalBytes`.
