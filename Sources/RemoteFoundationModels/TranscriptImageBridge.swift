import Foundation
package import FoundationModels
package import RemoteFoundationModelsWire
import UniformTypeIdentifiers

/// Encoded image extracted from a `Transcript.AttachmentSegment`, paired with its optional label.
package struct BridgedImageAttachment: Sendable, Equatable {
    package var label: String?
    package var image: EncodedImage

    package init(label: String?, image: EncodedImage) {
        self.label = label
        self.image = image
    }
}

/// Bridges native `FoundationModels.Transcript.AttachmentSegment` values to metadata-free sRGB JPEGs.
package enum TranscriptImageBridge {
    /// Rejects attachments inside `Transcript.Instructions`, which remote protocols do not support.
    package static func validateNoAttachments(
        in segments: [Transcript.Segment],
        sourceEntry: Transcript.Entry
    ) throws {
        for segment in segments {
            if case .attachment = segment {
                throw LanguageModelError.unsupportedTranscriptContent(
                    .init(
                        unsupportedContent: [sourceEntry],
                        debugDescription: "Attachments are not supported inside system instructions."
                    )
                )
            }
        }
    }

    package static func encode(
        attachmentSegment: Transcript.AttachmentSegment,
        encoding: ImageEncoding,
        sourceEntry: Transcript.Entry,
        cache: EncodedImageCache = .shared
    ) throws -> BridgedImageAttachment {
        switch attachmentSegment.content {
        case .image(let imageAttachment):
            let encoded: EncodedImage
            if let fileURL = imageAttachment.url, fileURL.isFileURL {
                do {
                    encoded = try cache.encodedImage(
                        forFileURL: fileURL,
                        orientation: imageAttachment.orientation,
                        encoding: encoding
                    )
                } catch {
                    encoded = try cache.encodedImage(
                        forCGImage: imageAttachment.cgImage,
                        orientation: imageAttachment.orientation,
                        encoding: encoding
                    )
                }
            } else {
                encoded = try cache.encodedImage(
                    forCGImage: imageAttachment.cgImage,
                    orientation: imageAttachment.orientation,
                    encoding: encoding
                )
            }
            return BridgedImageAttachment(label: attachmentSegment.label, image: encoded)

        #if canImport(FoundationModels, _version: 2.1.14)
        case .data(let dataAttachment):
            if #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) {
                guard dataAttachment.contentType.conforms(to: .image) else {
                    throw LanguageModelError.unsupportedTranscriptContent(
                        .init(
                            unsupportedContent: [sourceEntry],
                            debugDescription: "Unsupported data attachment type '\(dataAttachment.contentType.identifier)'; only image attachments are supported."
                        )
                    )
                }
                let encoded = try cache.encodedImage(
                    forData: dataAttachment.content,
                    orientation: nil,
                    encoding: encoding
                )
                return BridgedImageAttachment(label: attachmentSegment.label, image: encoded)
            }
            throw LanguageModelError.unsupportedTranscriptContent(
                .init(
                    unsupportedContent: [sourceEntry],
                    debugDescription: "Data attachments require OS 27.2 or later."
                )
            )
        #endif

        @unknown default:
            throw LanguageModelError.unsupportedTranscriptContent(
                .init(
                    unsupportedContent: [sourceEntry],
                    debugDescription: "Unsupported transcript attachment kind."
                )
            )
        }
    }
}
