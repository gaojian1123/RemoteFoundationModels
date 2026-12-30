package import Foundation
import UniformTypeIdentifiers

extension ModelSupport {
  /// A document format the adapter can send without converting the file to text.
  @nonexhaustive
  public enum DocumentFormat: String, Sendable, Hashable, Codable, CaseIterable {
    /// Portable Document Format.
    case pdf
    /// Word document.
    case doc
    /// Office Open XML word processing document.
    case docx
    /// Office Open XML word processing template.
    case dotx
    /// Excel workbook.
    case xls
    /// Office Open XML spreadsheet.
    case xlsx
    /// PowerPoint presentation.
    case ppt
    /// Office Open XML presentation.
    case pptx
    /// OpenDocument text.
    case odt
    /// OpenDocument spreadsheet.
    case ods
    /// OpenDocument presentation.
    case odp

    static func resolve(_ type: UTType) -> Self? {
      if type.conforms(to: .pdf) { return .pdf }
      guard let ext = type.preferredFilenameExtension, let format = Self(rawValue: ext),
        format != .pdf, UTType(filenameExtension: ext) == type
      else { return nil }
      return format
    }

    package var mimeType: String {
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
}

/// An inline document with a generated filename and a format-specific MIME type.
package struct InlineDocument: Sendable, Equatable {
  package let format: ModelSupport.DocumentFormat
  package let data: Data

  package init(format: ModelSupport.DocumentFormat, data: Data) {
    self.format = format
    self.data = data
  }

  package var filename: String { "document.\(format.rawValue)" }
  package var dataURI: String { "data:\(format.mimeType);base64,\(data.base64EncodedString())" }
}
