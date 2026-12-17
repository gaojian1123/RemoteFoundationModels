import Foundation

/// Opt-in configuration for inline PDF prompt attachments (`UTType.pdf`) on OS 27.2+.
///
/// Inline PDF attachments are disabled by default (`pdfAttachments == nil`) across all adapters.
/// When enabled with a positive ``maxTotalBytes`` on a model whose capabilities include `.vision`,
/// non-empty PDF bytes beginning with the 5-byte `%PDF-` header from user `.prompt` entries are
/// serialized inline as Base64 without stripping original PDF document metadata or modifying
/// document contents. Violations throw `LanguageModelError.unsupportedTranscriptContent` before any
/// HTTP request is dispatched, and requests carrying inline PDFs are flagged via
/// ``OutboundRequestSnapshot/hasPDFAttachments``.
public struct PDFAttachmentOptions: Sendable, Hashable, Codable {
  /// Maximum aggregate raw byte count across all retained PDF attachments in a single request.
  ///
  /// Must be strictly positive (`> 0`) to accept PDF attachments. Exact-limit payloads
  /// (`totalBytes == maxTotalBytes`) are accepted; payloads exceeding this limit are rejected
  /// before Base64 encoding or dispatching any HTTP request.
  public var maxTotalBytes: Int

  /// Default opt-in PDF attachment configuration (`10 MiB` aggregate raw byte limit).
  public static let `default` = PDFAttachmentOptions()

  /// Creates an inline PDF attachment configuration.
  ///
  /// - Parameter maxTotalBytes: Maximum aggregate raw byte count across all retained PDF
  ///   attachments in a single request. Defaults to `10 * 1024 * 1024` (10 MiB).
  public init(maxTotalBytes: Int = 10 * 1024 * 1024) {
    self.maxTotalBytes = maxTotalBytes
  }
}
