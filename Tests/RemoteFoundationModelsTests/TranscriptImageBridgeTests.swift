import CoreGraphics
import Foundation
import FoundationModels
import ImageIO
import Testing
import UniformTypeIdentifiers
import RemoteFoundationModels
import RemoteFoundationModelsWire

@Suite("TranscriptImageBridge")
struct TranscriptImageBridgeTests {
    private func makeCGImage(width: Int, height: Int) throws -> CGImage {
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(red: 0.2, green: 0.7, blue: 0.3, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(ctx.makeImage())
    }

    @Test("Encodes Transcript.AttachmentSegment image and preserves label")
    func encodesTranscriptImageAttachment() throws {
        let cg = try makeCGImage(width: 200, height: 100)
        let attachmentSegment = Transcript.AttachmentSegment(
            content: .image(Transcript.ImageAttachment(cg)),
            label: "Receipt photo"
        )
        let transcript = Transcript(entries: [
            .prompt(Transcript.Prompt(segments: [
                .text(.init(content: "Describe this receipt")),
                .attachment(attachmentSegment),
            ])),
        ])

        guard case .prompt(let promptEntry) = transcript.first else {
            Issue.record("Expected prompt entry")
            return
        }
        let attachmentSegments = promptEntry.segments.compactMap { segment -> Transcript.AttachmentSegment? in
            if case .attachment(let att) = segment { return att }
            return nil
        }
        #expect(attachmentSegments.count == 1)

        let bridged = try TranscriptImageBridge.encode(
            attachmentSegment: attachmentSegments[0],
            encoding: ImageEncoding(maxLongEdge: 120, quality: 0.8),
            sourceEntry: transcript[0]
        )
        #expect(bridged.label == "Receipt photo")
        #expect(bridged.image.mimeType == "image/jpeg")
        #expect(bridged.image.pixelWidth == 120)
        #expect(bridged.image.pixelHeight == 60)
    }

    @Test("File-URL ImageAttachment with EXIF .right rotates once to upright dimensions")
    func fileURLAttachmentWithEXIFRightDoesNotDoubleRotate() throws {
        // Raw 40x20 pixels tagged with EXIF orientation .right (visual 20x40).
        let rawCG = try makeCGImage(width: 40, height: 20)
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("rfm-bridge-exif-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let dest = try #require(CGImageDestinationCreateWithURL(
            fileURL as CFURL,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ))
        CGImageDestinationAddImage(
            dest,
            rawCG,
            [kCGImagePropertyOrientation: CGImagePropertyOrientation.right.rawValue] as CFDictionary
        )
        #expect(CGImageDestinationFinalize(dest))

        let attachmentSegment = Transcript.AttachmentSegment(
            content: .image(Transcript.ImageAttachment(imageURL: fileURL)),
            label: "Rotated receipt"
        )
        let entry = Transcript.Entry.prompt(Transcript.Prompt(segments: [.attachment(attachmentSegment)]))
        let cache = EncodedImageCache(maxBytes: 1_000_000, maxEntries: 8)

        let bridged = try TranscriptImageBridge.encode(
            attachmentSegment: attachmentSegment,
            encoding: ImageEncoding(maxLongEdge: 512, quality: 0.9),
            sourceEntry: entry,
            cache: cache
        )
        #expect(bridged.label == "Rotated receipt")
        #expect(bridged.image.pixelWidth == 20)
        #expect(bridged.image.pixelHeight == 40)

        // Explicit .up orientation override ignores file EXIF and preserves raw 40x20.
        let upSegment = Transcript.AttachmentSegment(
            content: .image(Transcript.ImageAttachment(imageURL: fileURL, orientation: .up))
        )
        let upBridged = try TranscriptImageBridge.encode(
            attachmentSegment: upSegment,
            encoding: ImageEncoding(maxLongEdge: 512, quality: 0.9),
            sourceEntry: entry,
            cache: cache
        )
        #expect(upBridged.image.pixelWidth == 40)
        #expect(upBridged.image.pixelHeight == 20)
    }

    @Test("Rejects attachments inside Transcript.Instructions with unsupportedTranscriptContent")
    func rejectsAttachmentsInInstructions() throws {
        let cg = try makeCGImage(width: 32, height: 32)
        let segments: [Transcript.Segment] = [
            .text(.init(content: "System text")),
            .attachment(Transcript.AttachmentSegment(content: .image(Transcript.ImageAttachment(cg)))),
        ]
        let entry = Transcript.Entry.instructions(
            Transcript.Instructions(segments: segments, toolDefinitions: [])
        )

        do {
            try TranscriptImageBridge.validateNoAttachments(in: segments, sourceEntry: entry)
            Issue.record("Expected LanguageModelError.unsupportedTranscriptContent")
        } catch let error as LanguageModelError {
            if case .unsupportedTranscriptContent = error {
                // expected
            } else {
                Issue.record("Expected unsupportedTranscriptContent, got \(error)")
            }
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    #if canImport(FoundationModels, _version: 2.1.14)
    @Test("Encodes OS 27.2 image DataAttachment and rejects non-image DataAttachment")
    func encodes27_2DataAttachment() throws {
        guard #available(iOS 27.2, macOS 27.2, visionOS 27.2, watchOS 27.2, *) else {
            return
        }
        let cg = try makeCGImage(width: 64, height: 64)
        let pngData = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(pngData, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, cg, nil)
        #expect(CGImageDestinationFinalize(dest))

        let imageDataAttachment = Transcript.AttachmentSegment(
            content: .data(Transcript.DataAttachment(contentType: .png, content: pngData as Data)),
            label: "PNG receipt"
        )
        let dummyEntry = Transcript.Entry.prompt(Transcript.Prompt(segments: [.attachment(imageDataAttachment)]))
        let encoded = try TranscriptImageBridge.encode(
            attachmentSegment: imageDataAttachment,
            encoding: .default,
            sourceEntry: dummyEntry
        )
        #expect(encoded.label == "PNG receipt")
        #expect(encoded.image.mimeType == "image/jpeg")
        #expect(encoded.image.pixelWidth == 64)

        let pdfAttachment = Transcript.AttachmentSegment(
            content: .data(Transcript.DataAttachment(contentType: .pdf, content: Data("%PDF-1.4".utf8)))
        )
        let pdfEntry = Transcript.Entry.prompt(Transcript.Prompt(segments: [.attachment(pdfAttachment)]))
        #expect(throws: LanguageModelError.self) {
            _ = try TranscriptImageBridge.encode(
                attachmentSegment: pdfAttachment,
                encoding: .default,
                sourceEntry: pdfEntry
            )
        }
    }
    #endif
}
