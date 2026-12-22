import Foundation
import UniformTypeIdentifiers

/// A prompt document with a protocol-approved format, not a caller-provided filename or MIME string.
struct InlineDocument: Sendable, Equatable {
  enum Format: String, Sendable {
    case pdf, doc, docx, dotx, xls, xlsx, ppt, pptx, odt, ods, odp

    static let responses: Set<Self> = [.pdf, .doc, .docx, .xls, .xlsx, .ppt, .pptx, .odt]
    static let interactions: Set<Self> = [.pdf, .doc, .docx, .dotx, .xls, .xlsx, .ppt, .pptx, .odt, .ods, .odp]

    static func resolve(_ type: UTType, supported: Set<Self>) -> Self? {
      if type.conforms(to: .pdf) { return supported.contains(.pdf) ? .pdf : nil }
      guard let ext = type.preferredFilenameExtension, let format = Self(rawValue: ext),
        format != .pdf, supported.contains(format), UTType(filenameExtension: ext) == type
      else { return nil }
      return format
    }

    var mimeType: String {
      switch self {
      case .pdf: "application/pdf"
      case .doc: "application/msword"
      case .docx: "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
      case .dotx: "application/vnd.openxmlformats-officedocument.wordprocessingml.template"
      case .xls: "application/vnd.ms-excel"
      case .xlsx: "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
      case .ppt: "application/vnd.ms-powerpoint"
      case .pptx: "application/vnd.openxmlformats-officedocument.presentationml.presentation"
      case .odt: "application/vnd.oasis.opendocument.text"
      case .ods: "application/vnd.oasis.opendocument.spreadsheet"
      case .odp: "application/vnd.oasis.opendocument.presentation"
      }
    }

    // Check only the container signature, without unpacking or modifying the original file.
    var header: [UInt8] {
      switch self {
      case .pdf: Array("%PDF-".utf8)
      case .doc, .xls, .ppt: [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]
      case .docx, .dotx, .xlsx, .pptx, .odt, .ods, .odp: [0x50, 0x4B, 0x03, 0x04]
      }
    }
  }

  let format: Format
  let data: Data

  var filename: String { "document.\(format.rawValue)" }
  var dataURI: String { "data:\(format.mimeType);base64,\(data.base64EncodedString())" }
}
