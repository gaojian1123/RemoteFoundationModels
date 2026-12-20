# Image and PDF Attachments

Normalize and encode cross-platform image attachments with privacy-first defaults, and opt into inline PDF prompt attachments on Apple OS 27.2+.

## Overview

All three adapters support standard `FoundationModels` image attachments (`Attachment(cgImage)` and `Attachment(imageURL:)`) across iOS, macOS, visionOS, and watchOS using `CoreGraphics` and `ImageIO` with zero `UIKit` or `AppKit` imports. On OS 27.2+, all three models also implement `supportsDataAttachmentType(_:)` for `Transcript.DataAttachment` / `DataAttachmentRepresentable` image and opt-in PDF inputs.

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

Set ``AttachmentPolicy/imageEncoding`` through `options.attachments` on any adapter for alpha preservation, different JPEG compression quality, or full native resolution:

```swift
// Lossless alpha-preserving PNG (still downscaled to 2048px and stripped of metadata)
let lossless = ImageEncoding.losslessPNG

// Lossless alpha-preserving PNG at native resolution (no downscaling)
let fullResolutionPNG = ImageEncoding(format: .png, maxLongEdge: nil)

// Compact JPEG tuned for lower payload size
let compactJPEG = ImageEncoding(format: .jpeg(quality: 0.75), maxLongEdge: 1536)
let attachments = AttachmentPolicy(imageEncoding: compactJPEG)
let options = GeminiInteractionsModel.Options(attachments: attachments, imageResolution: .high)
```

### Protocol Wire Representation and Gemini Resolution

- ``OpenAIResponsesModel`` and ``OpenAIChatCompletionsModel`` serialize images as RFC 2397 `data:<mimeType>;base64,...` URIs.
- ``GeminiInteractionsModel`` serializes native inline image blocks with raw Base64 (`data`), `mime_type`, and an optional `resolution` controlled by ``GeminiInteractionsModel/Options/imageResolution`` (``GeminiInteractionsModel/ImageResolution``: `.providerDefault`, `.low`, `.medium`, `.high`, `.ultraHigh`).

Decoding or encoding failures surface as ``ImageEncodingError``.

### Opt-In Inline PDF Attachments (OS 27.2+)

Inline PDF prompt attachments (`UTType.pdf` via `Transcript.DataAttachment`) are **disabled by default** across all three adapters. Opt in by setting ``AttachmentPolicy/pdfAttachments`` to a ``PDFAttachmentOptions`` value (``PDFAttachmentOptions/maxTotalBytes`` defaults to `10 MiB`, clamped to `>= 1`) on a model whose `capabilities` include `.vision`:

```swift
let model = OpenAIResponsesModel(
  id: "gpt-6.2-sol",
  endpoint: .openAI(authentication: .apiKey(apiKey)),
  options: .init(attachments: .init(pdfAttachments: .default))
)
```

#### Validation Rules

Before any HTTP request is dispatched, every inline PDF attachment is validated:

1. **Prompt-only scope**: Accepted only inside user `.prompt` entries; rejected inside system instructions and paired `.toolOutput` entries.
2. **Model opt-in and capability**: Requires `attachments.pdfAttachments != nil` (with `maxTotalBytes >= 5` to fit the `%PDF-` header; `supportsDataAttachmentType(.pdf)` returns `false` for limits below `5` bytes) and `capabilities.contains(.vision)`.
3. **Format header**: Each attachment must be non-empty and begin with the 5-byte `%PDF-` header.
4. **Aggregate byte budget**: The sum of raw bytes across all retained PDFs in the outbound request must not exceed `maxTotalBytes` (measured before Base64 encoding; exact-limit payloads are accepted).

Any violation throws `LanguageModelError.unsupportedTranscriptContent` before touching the network.

#### Wire Format, Privacy, and Observability

- **Inline Base64 only**: Serialized inline as `input_file` (``OpenAIResponsesModel``), `file` (``OpenAIChatCompletionsModel``), or raw-Base64 `document` (``GeminiInteractionsModel``)—no Files API uploads or remote URLs.
- **Verbatim bytes & stateless replay**: Unlike ``ImageEncoding``, original PDF bytes are sent verbatim without stripping PDF document metadata or embedded objects. PDFs retained in a `LanguageModelSession` transcript are replayed inline on subsequent turns in that session and continue counting toward `maxTotalBytes`.
