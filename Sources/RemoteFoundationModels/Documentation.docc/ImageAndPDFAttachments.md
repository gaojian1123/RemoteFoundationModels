# Image and PDF Attachments

Normalize and encode cross-platform image attachments with privacy-first defaults, and opt into inline PDF prompt attachments on Apple OS 27.2+.

## Overview

All three adapters support standard `FoundationModels` image attachments (`Attachment(cgImage)` and `Attachment(imageURL:)`) across iOS, macOS, visionOS, and watchOS using `CoreGraphics` and `ImageIO` with zero `UIKit` or `AppKit` imports. On OS 27.2+ (built with Xcode 27.2+), all three models also implement `supportsDataAttachmentType(_:)` for `Transcript.DataAttachment` / `DataAttachmentRepresentable` image and opt-in PDF inputs.

### Image Normalization and Privacy Defaults

By default, every model option struct uses ``ImageEncoding/default`` backed by a memory-pressure-aware LRU cache:

- Downscales images so the longer visual edge is at most `2048` pixels (`maxLongEdge: 2048`).
- Bakes EXIF orientation upright into the rendered pixels.
- Flattens transparent pixels onto opaque sRGB white (``ImageEncoding/BackgroundColor/white``).
- Strips 100% of EXIF, GPS, TIFF, and IPTC metadata (``ImageEncoding/MetadataPolicy/stripAll``).
- Encodes as sRGB JPEG at `quality: 0.85`.

```swift
let prompt = Prompt {
  "Extract line items from this receipt."
  Attachment(cgImage).label("Receipt photo")
}
let response = try await session.respond(to: prompt)
```

### Customizing `ImageEncoding`

Override `imageEncoding` on ``OpenAIResponsesOptions``, ``OpenAIChatCompletionsOptions``, or ``GeminiInteractionsOptions`` when your workflow requires alpha preservation, higher resolution, custom metadata retention, or zero-reencode passthrough:

```swift
// Lossless alpha-preserving PNG (still downscaled to 2048px and stripped of metadata)
let lossless = ImageEncoding.losslessPNG

// PNG flattened onto opaque black at native resolution, preserving non-location metadata
let customPNG = ImageEncoding(
  format: .png(backgroundColor: .black),
  maxLongEdge: nil,
  metadataPolicy: .preserveExcludingLocation
)

// Forward raw JPEG/PNG/WebP bytes untouched; normalize other formats (e.g. HEIC) or CGImage inputs
let passthrough = ImageEncoding.passthrough(
  allowedFormats: [.jpeg, .png, .webp],
  fallback: .default
)
```

> Important: ``ImageEncoding/Mode/passthrough(allowedFormats:fallback:)`` forwards raw container bytes untouched for matching `imageData` and `fileURL` inputs—bypassing downscaling, orientation baking, and EXIF/GPS metadata stripping. It automatically falls back to `fallback` normalization for `CGImage` inputs, conflicting orientation overrides, or disallowed container formats.

### Protocol Wire Representation and Gemini Resolution

- ``OpenAIResponsesModel`` and ``OpenAIChatCompletionsModel`` serialize images as RFC 2397 `data:<mimeType>;base64,...` URIs (``EncodedImage/dataURI``).
- ``GeminiInteractionsModel`` serializes native inline image blocks with raw Base64 (`data`), `mime_type`, and an optional `resolution` controlled by ``GeminiInteractionsOptions/imageResolution`` (``GeminiImageResolution``: `.providerDefault`, `.low`, `.medium`, `.high`, `.ultraHigh`).

Decoding or encoding failures surface as ``ImageEncodingError``.

### Opt-In Inline PDF Attachments (OS 27.2+)

Inline PDF prompt attachments (`UTType.pdf` via `Transcript.DataAttachment`) are **disabled by default** (`pdfAttachments == nil`) across all three adapters. Opt in by setting `pdfAttachments` to a ``PDFAttachmentOptions`` value (``PDFAttachmentOptions/maxTotalBytes`` defaults to `10 MiB`, clamped to `>= 1`) on a model whose `capabilities` include `.vision`:

```swift
let model = OpenAIResponsesModel(
  baseURL: OpenAIResponsesModel.defaultBaseURL,
  modelID: "gpt-5",
  authentication: .apiKey(apiKey),
  options: OpenAIResponsesOptions(pdfAttachments: .default)
)
```

#### Validation Rules

Before any HTTP request is dispatched, every inline PDF attachment is validated:

1. **Prompt-only scope**: Accepted only inside user `.prompt` entries; rejected inside system instructions and paired `.toolOutput` entries.
2. **Model opt-in and capability**: Requires `pdfAttachments != nil` (with `maxTotalBytes >= 5` to fit the `%PDF-` header; `supportsDataAttachmentType(.pdf)` returns `false` for limits below `5` bytes) and `capabilities.contains(.vision)`.
3. **Format header**: Each attachment must be non-empty and begin with the 5-byte `%PDF-` header.
4. **Aggregate byte budget**: The sum of raw bytes across all retained PDFs in the outbound request must not exceed `maxTotalBytes` (measured before Base64 encoding; exact-limit payloads are accepted).

Any violation throws `LanguageModelError.unsupportedTranscriptContent` before touching the network.

#### Wire Format, Privacy, and Observability

- **Inline Base64 only**: Serialized inline as `input_file` (``OpenAIResponsesModel``), `file` (``OpenAIChatCompletionsModel``), or raw-Base64 `document` (``GeminiInteractionsModel``)—no Files API uploads or remote URLs.
- **Verbatim bytes & stateless replay**: Unlike ``ImageEncoding``, original PDF bytes are sent verbatim without stripping PDF document metadata or embedded objects. Because adapters run statelessly (`"store": false` by default), PDFs retained in a `LanguageModelSession` transcript are replayed inline on subsequent turns in that session and continue counting toward `maxTotalBytes`.
- **Independent observability**: ``OutboundRequestSnapshot/hasPDFAttachments`` flags requests containing inline PDFs independently of ``OutboundRequestSnapshot/hasImageAttachments``.
