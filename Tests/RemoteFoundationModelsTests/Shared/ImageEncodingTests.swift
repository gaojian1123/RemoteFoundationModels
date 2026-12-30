import CoreGraphics
import Foundation
import FoundationModels
import ImageIO
import RemoteFoundationModels
import RemoteFoundationModelsTestSupport
import Testing
import UniformTypeIdentifiers

@Suite("CoreGraphics/ImageIO ImageEncoding")
struct ImageEncodingTests {
  private struct DecodedOutboundImage {
    let data: Data
    let mimeType: String
    let dataURI: String
    let pixelWidth: Int
    let pixelHeight: Int
  }

  private func makeTestCGImage(width: Int, height: Int, transparent: Bool = false) throws -> CGImage {
    let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
    let context = try #require(
      CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: colorSpace,
        bitmapInfo: bitmapInfo.rawValue,
      ))
    if transparent {
      context.clear(CGRect(x: 0, y: 0, width: width, height: height))
    } else {
      context.setFillColor(red: 0.9, green: 0.1, blue: 0.1, alpha: 1.0)
      context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
      context.setFillColor(red: 0.1, green: 0.2, blue: 0.9, alpha: 1.0)
      context.fill(CGRect(x: width / 2, y: 0, width: width / 2, height: height))
    }
    return try #require(context.makeImage())
  }

  private func makeJPEGWithEXIFAndGPS(image: CGImage, orientation: CGImagePropertyOrientation) throws -> Data {
    let data = NSMutableData()
    let dest = try #require(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
    let props: [CFString: Any] = [
      kCGImageDestinationEmbedThumbnail: true,
      kCGImagePropertyOrientation: orientation.rawValue,
      kCGImagePropertyTIFFDictionary: [
        kCGImagePropertyTIFFOrientation: orientation.rawValue,
        kCGImagePropertyTIFFMake: "AcmeCam",
      ],
      kCGImagePropertyGPSDictionary: [
        kCGImagePropertyGPSLatitude: 37.3349,
        kCGImagePropertyGPSLatitudeRef: "N",
        kCGImagePropertyGPSLongitude: 122.0090,
        kCGImagePropertyGPSLongitudeRef: "W",
      ],
      kCGImagePropertyExifDictionary: [
        kCGImagePropertyExifUserComment: "Sensitive EXIF comment",
        kCGImagePropertyExifPixelXDimension: image.width,
        kCGImagePropertyExifPixelYDimension: image.height,
      ],
      kCGImagePropertyIPTCDictionary: [
        kCGImagePropertyIPTCCity: "Cupertino",
        kCGImagePropertyIPTCCountryPrimaryLocationName: "United States",
        kCGImagePropertyIPTCCaptionAbstract: "Product prototype photo",
        kCGImagePropertyIPTCExtLocationCreated: [
          [
            kCGImagePropertyIPTCExtLocationCity: "Tokyo",
            kCGImagePropertyIPTCExtLocationCountryName: "Japan",
            kCGImagePropertyIPTCExtLocationGPSLatitude: 35.6762,
            kCGImagePropertyIPTCExtLocationGPSLongitude: 139.6503,
          ]
        ],
        kCGImagePropertyIPTCExtLocationShown: [
          [
            kCGImagePropertyIPTCExtLocationCity: "Paris",
            kCGImagePropertyIPTCExtLocationCountryName: "France",
          ]
        ],
      ],
    ]
    CGImageDestinationAddImage(dest, image, props as CFDictionary)
    #expect(CGImageDestinationFinalize(dest))
    return data as Data
  }

  private func makeHEICWithSecondImagePrimary() throws -> Data {
    let strip = try makeTestCGImage(width: 256, height: 64)
    let red = try #require(strip.cropping(to: CGRect(x: 0, y: 0, width: 128, height: 64)))
    let blue = try #require(strip.cropping(to: CGRect(x: 128, y: 0, width: 128, height: 64)))
    let data = NSMutableData()
    let dest = try #require(CGImageDestinationCreateWithData(data, UTType.heic.identifier as CFString, 2, nil))
    CGImageDestinationAddImage(dest, red, [kCGImagePropertyPrimaryImage: false] as CFDictionary)
    let primaryProperties: [CFString: Any] = [
      kCGImagePropertyPrimaryImage: true,
      kCGImagePropertyOrientation: CGImagePropertyOrientation.right.rawValue,
    ]
    CGImageDestinationAddImage(dest, blue, primaryProperties as CFDictionary)
    try #require(CGImageDestinationFinalize(dest))

    let source = try #require(CGImageSourceCreateWithData(data, nil))
    try #require(CGImageSourceGetCount(source) == 2)
    try #require(CGImageSourceGetPrimaryImageIndex(source) == 1)
    let first = try decodeSinglePixelRGBA(data as Data, at: 0)
    let primary = try decodeSinglePixelRGBA(data as Data, at: 1)
    try #require(first.r > 180 && first.b < 80)
    try #require(primary.b > 180 && primary.r < 80)
    return data as Data
  }

  private func captureEncodedImage(
    segment: Transcript.AttachmentSegment,
    encoding: ImageEncoding,
  ) async throws -> DecodedOutboundImage {
    let transport = StubHTTPTransport([
      try .sseFixture(named: "openai-responses-basic-stream.sse", chunking: .whole)
    ])
    let model = RemoteEndpoint.openAI(
      authentication: .apiKey("sk-img-test"), transport: transport,
    ).responsesModel(
      id: "gpt-5",
      configure: { $0.options = .init(imageEncoding: encoding) },
    )
    let transcript = Transcript(entries: [.prompt(.init(segments: [.attachment(segment)]))])
    let session = LanguageModelSession(model: model, transcript: transcript)
    try await session.respond(to: "Inspect")

    let body = try TestJSON.parse(try #require(transport.recordedRequests.first?.body))
    let inputItems = try #require(body["input"]?.arrayValue)
    let contentParts = try #require(inputItems.first?["content"]?.arrayValue)
    let imagePart = try #require(contentParts.first(where: { $0["type"] == .string("input_image") }))
    let dataURI = try #require(imagePart["image_url"]?.stringValue)

    #expect(dataURI.hasPrefix("data:"))
    let afterScheme = dataURI.dropFirst("data:".count)
    let separator = try #require(afterScheme.range(of: ";base64,"))
    let mimeType = String(afterScheme[..<separator.lowerBound])
    let base64 = String(afterScheme[separator.upperBound...])
    let decodedData = try #require(Data(base64Encoded: base64))

    let source = try #require(CGImageSourceCreateWithData(decodedData as CFData, nil))
    let decodedImage = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    return DecodedOutboundImage(
      data: decodedData,
      mimeType: mimeType,
      dataURI: dataURI,
      pixelWidth: decodedImage.width,
      pixelHeight: decodedImage.height,
    )
  }

  private func decodeSinglePixelRGBA(_ imageData: Data, at index: Int = 0) throws -> (
    r: UInt8, g: UInt8, b: UInt8, a: UInt8
  ) {
    let source = try #require(CGImageSourceCreateWithData(imageData as CFData, nil))
    let decoded = try #require(CGImageSourceCreateImageAtIndex(source, index, nil))
    let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    var pixel = [UInt8](repeating: 0, count: 4)
    let ctx = try #require(
      CGContext(
        data: &pixel,
        width: 1,
        height: 1,
        bitsPerComponent: 8,
        bytesPerRow: 4,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
      ))
    ctx.clear(CGRect(x: 0, y: 0, width: 1, height: 1))
    ctx.draw(decoded, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    return (pixel[0], pixel[1], pixel[2], pixel[3])
  }

  private func hasEmbeddedJPEGThumbnail(_ data: Data) -> Bool {
    let bytes = [UInt8](data)
    guard bytes.count >= 4, bytes[0] == 0xFF, bytes[1] == 0xD8 else { return false }
    var offset = 2
    while offset + 3 < bytes.count, bytes[offset] == 0xFF {
      let marker = bytes[offset + 1]
      if marker == 0xDA || marker == 0xD9 { break }
      let segmentLength = (Int(bytes[offset + 2]) << 8) | Int(bytes[offset + 3])
      guard segmentLength >= 2, offset + 2 + segmentLength <= bytes.count else { break }
      if marker == 0xE1 {
        let body = bytes[(offset + 4)..<(offset + 2 + segmentLength)]
        if zip(body, body.dropFirst()).contains(where: { $0 == 0xFF && $1 == 0xD8 }) {
          return true
        }
      }
      offset += 2 + segmentLength
    }
    return false
  }

  private func assertMetadataStripped(from imageData: Data) throws {
    let source = try #require(CGImageSourceCreateWithData(imageData as CFData, nil))
    let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    #expect(props?[kCGImagePropertyGPSDictionary] == nil)
    #expect(props?[kCGImagePropertyIPTCDictionary] == nil)
    let exif = props?[kCGImagePropertyExifDictionary] as? [CFString: Any]
    #expect(exif?[kCGImagePropertyExifUserComment] == nil)
    let tiff = props?[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
    #expect(tiff?[kCGImagePropertyTIFFMake] == nil)
    if let orientationRaw = props?[kCGImagePropertyOrientation] as? UInt32 {
      #expect(orientationRaw == CGImagePropertyOrientation.up.rawValue)
    }
    #expect(hasEmbeddedJPEGThumbnail(imageData) == false)
  }

  private func assertPNGTextMetadataStripped(from imageData: Data) throws {
    let source = try #require(CGImageSourceCreateWithData(imageData as CFData, nil))
    let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    let png = props?[kCGImagePropertyPNGDictionary] as? [CFString: Any]
    #expect(png?[kCGImagePropertyPNGTitle] == nil)
    #expect(png?[kCGImagePropertyPNGDescription] == nil)
    #expect(png?[kCGImagePropertyPNGAuthor] == nil)
    #expect(png?[kCGImagePropertyPNGCopyright] == nil)
  }

  private func withTempImageFile(
    data: Data,
    extension ext: String,
    _ body: (URL) async throws -> Void,
  ) async throws {
    let fileURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("rfm-img-\(UUID().uuidString).\(ext)")
    try data.write(to: fileURL)
    defer { try? FileManager.default.removeItem(at: fileURL) }
    try await body(fileURL)
  }

  @Test(
    "Downscales to maxLongEdge and bakes orientation into pixels without copying source metadata or thumbnails"
  )
  func downscalesRotatesAndStripsMetadata() async throws {
    // Source is 400x200 with EXIF orientation .right (90 deg CW -> visual 200x400) and an embedded thumbnail.
    let rawCG = try makeTestCGImage(width: 400, height: 200)
    let dirtyJPEG = try makeJPEGWithEXIFAndGPS(image: rawCG, orientation: .right)
    #expect(hasEmbeddedJPEGThumbnail(dirtyJPEG) == true)

    let encoding = ImageEncoding(format: .jpeg(quality: 0.8), maxLongEdge: 160)

    // Runs on all supported OS 27.0+ via file-URL image attachment.
    try await withTempImageFile(data: dirtyJPEG, extension: "jpg") { fileURL in
      let encoded = try await captureEncodedImage(
        segment: .init(content: .image(.init(imageURL: fileURL))),
        encoding: encoding,
      )
      #expect(encoded.mimeType == "image/jpeg")
      #expect(encoded.pixelWidth == 80)
      #expect(encoded.pixelHeight == 160)
      #expect(encoded.dataURI.hasPrefix("data:image/jpeg;base64,"))
      try assertMetadataStripped(from: encoded.data)
    }

    // Additional OS 27.2+ coverage via Transcript.DataAttachment.
    #if canImport(FoundationModels, _version: 2.1.14)
      if #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) {
        let encoded = try await captureEncodedImage(
          segment: .init(content: .data(.init(contentType: .jpeg, content: dirtyJPEG))),
          encoding: encoding,
        )
        #expect(encoded.mimeType == "image/jpeg")
        #expect(encoded.pixelWidth == 80)
        #expect(encoded.pixelHeight == 160)
        #expect(encoded.dataURI.hasPrefix("data:image/jpeg;base64,"))
        try assertMetadataStripped(from: encoded.data)
      }
    #endif
  }

  @Test(
    "HEIC attachments use the primary image and respect orientation overrides",
    arguments: [(64, 64, 32), (nil, 128, 64)],
  )
  func encodesPrimaryHEICImage(maxLongEdge: Int?, longEdge: Int, shortEdge: Int) async throws {
    let heic = try makeHEICWithSecondImagePrimary()
    let encoding = ImageEncoding(format: .png, maxLongEdge: maxLongEdge)

    func expectBlueImage(_ segment: Transcript.AttachmentSegment, width: Int, height: Int) async throws {
      let encoded = try await captureEncodedImage(segment: segment, encoding: encoding)
      #expect(encoded.pixelWidth == width)
      #expect(encoded.pixelHeight == height)
      let pixel = try decodeSinglePixelRGBA(encoded.data)
      #expect(pixel.b > 180 && pixel.r < 80)
      try assertMetadataStripped(from: encoded.data)
    }

    try await withTempImageFile(data: heic, extension: "heic") { fileURL in
      let attachment = Transcript.ImageAttachment(imageURL: fileURL)
      let (width, height) = attachment.orientation == .right ? (shortEdge, longEdge) : (longEdge, shortEdge)
      try await expectBlueImage(.init(content: .image(attachment)), width: width, height: height)

      try await expectBlueImage(
        .init(content: .image(.init(imageURL: fileURL, orientation: .up))),
        width: longEdge, height: shortEdge,
      )
    }
    #if canImport(FoundationModels, _version: 2.1.14)
      if #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) {
        try await expectBlueImage(
          .init(content: .data(.init(contentType: .heic, content: heic))),
          width: shortEdge, height: longEdge,
        )
      }
    #endif
  }

  @Test("Flattens transparent CGImage onto opaque white sRGB without upscaling small images")
  func flattensAlphaOntoWhiteAndDoesNotUpscale() async throws {
    let transparentImage = try makeTestCGImage(width: 40, height: 20, transparent: true)
    let encoding = ImageEncoding(format: .jpeg(quality: 0.9), maxLongEdge: 1024)
    let encoded = try await captureEncodedImage(
      segment: .init(content: .image(.init(transparentImage, orientation: .up))),
      encoding: encoding,
    )

    // Never upscaled
    #expect(encoded.pixelWidth == 40)
    #expect(encoded.pixelHeight == 20)

    let pixel = try decodeSinglePixelRGBA(encoded.data)
    #expect(pixel.r >= 250 && pixel.g >= 250 && pixel.b >= 250 && pixel.a == 255)
  }

  @Test("File URL with EXIF .right does not double-rotate when orientation override matches or overrides EXIF")
  func fileURLOrientationOverrideDoesNotDoubleRotate() async throws {
    // Raw 40x20: left half red, right half blue.
    let rawCG = try makeTestCGImage(width: 40, height: 20)
    let jpegData = try makeJPEGWithEXIFAndGPS(image: rawCG, orientation: .right)

    try await withTempImageFile(data: jpegData, extension: "jpg") { fileURL in
      let encoding = ImageEncoding(format: .jpeg(quality: 0.95), maxLongEdge: 512)

      // (a) Default file URL attachment applies EXIF .right once -> upright 20x40.
      let autoEncoded = try await captureEncodedImage(
        segment: .init(content: .image(.init(imageURL: fileURL))),
        encoding: encoding,
      )
      #expect(autoEncoded.pixelWidth == 20)
      #expect(autoEncoded.pixelHeight == 40)

      // (b) Explicit .right override: rotates ONCE to 20x40 (not double-rotated to 40x20).
      let rightOverride = try await captureEncodedImage(
        segment: .init(content: .image(.init(imageURL: fileURL, orientation: .right))),
        encoding: encoding,
      )
      #expect(rightOverride.pixelWidth == 20)
      #expect(rightOverride.pixelHeight == 40)

      // (c) Explicit .up override on an EXIF-.right file: skips EXIF transform -> raw 40x20.
      let upOverride = try await captureEncodedImage(
        segment: .init(content: .image(.init(imageURL: fileURL, orientation: .up))),
        encoding: encoding,
      )
      #expect(upOverride.pixelWidth == 40)
      #expect(upOverride.pixelHeight == 20)

      func topHalfRGB(_ jpeg: Data) throws -> (UInt8, UInt8, UInt8) {
        let src = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
        let img = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
        let cs = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        var pixels = [UInt8](repeating: 0, count: img.width * img.height * 4)
        let ctx = try #require(
          CGContext(
            data: &pixels,
            width: img.width,
            height: img.height,
            bitsPerComponent: 8,
            bytesPerRow: img.width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
          ))
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
        let idx = (5 * img.width + img.width / 2) * 4
        return (pixels[idx], pixels[idx + 1], pixels[idx + 2])
      }

      let autoTop = try topHalfRGB(autoEncoded.data)
      let rightTop = try topHalfRGB(rightOverride.data)
      // Rotating 40x20 (left red, right blue) 90 deg CW (.right) puts red at top.
      #expect(autoTop.0 > 180 && autoTop.2 < 80)
      #expect(rightTop.0 > 180 && rightTop.2 < 80)

      // Explicit .left override rotates 90 deg CCW -> blue at top.
      let leftOverride = try await captureEncodedImage(
        segment: .init(content: .image(.init(imageURL: fileURL, orientation: .left))),
        encoding: encoding,
      )
      #expect(leftOverride.pixelWidth == 20)
      #expect(leftOverride.pixelHeight == 40)
      let leftTop = try topHalfRGB(leftOverride.data)
      #expect(leftTop.2 > 180 && leftTop.0 < 80)
    }
  }

  @Test("Lossless PNG preserves alpha channel and strips EXIF, GPS, TIFF, IPTC, and PNG text metadata")
  func losslessPNGPreservesAlphaAndStripsMetadata() async throws {
    let transparentImage = try makeTestCGImage(width: 32, height: 16, transparent: true)
    let encoded = try await captureEncodedImage(
      segment: .init(content: .image(.init(transparentImage, orientation: .up))),
      encoding: .losslessPNG,
    )

    #expect(encoded.mimeType == "image/png")
    #expect(encoded.dataURI.hasPrefix("data:image/png;base64,"))
    #expect(encoded.data.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))
    #expect(encoded.pixelWidth == 32)
    #expect(encoded.pixelHeight == 16)

    let pixel = try decodeSinglePixelRGBA(encoded.data)
    #expect(pixel.a == 0)

    let dirtyJPEG = try makeJPEGWithEXIFAndGPS(image: try makeTestCGImage(width: 40, height: 20), orientation: .up)
    let rawCG = try makeTestCGImage(width: 48, height: 24)
    let sourceData = NSMutableData()
    let dest = try #require(CGImageDestinationCreateWithData(sourceData, UTType.png.identifier as CFString, 1, nil))
    let sourceProps: [CFString: Any] = [
      kCGImagePropertyPNGDictionary: [
        kCGImagePropertyPNGTitle: "Dashboard",
        kCGImagePropertyPNGDescription: "Settings screen capture",
        kCGImagePropertyPNGAuthor: "Alice",
        kCGImagePropertyPNGCopyright: "Copyright 2026",
      ]
    ]
    CGImageDestinationAddImage(dest, rawCG, sourceProps as CFDictionary)
    #expect(CGImageDestinationFinalize(dest))
    let annotatedPNG = sourceData as Data
    let pngEncoding = ImageEncoding(format: .png, maxLongEdge: 32)

    // Runs on all supported OS 27.0+ via file-URL image attachments.
    try await withTempImageFile(data: dirtyJPEG, extension: "jpg") { fileURL in
      let pngFromDirty = try await captureEncodedImage(
        segment: .init(content: .image(.init(imageURL: fileURL))),
        encoding: .losslessPNG,
      )
      try assertMetadataStripped(from: pngFromDirty.data)
    }
    try await withTempImageFile(data: annotatedPNG, extension: "png") { fileURL in
      let stripped = try await captureEncodedImage(
        segment: .init(content: .image(.init(imageURL: fileURL))),
        encoding: pngEncoding,
      )
      try assertPNGTextMetadataStripped(from: stripped.data)
    }

    // Additional OS 27.2+ coverage via Transcript.DataAttachment.
    #if canImport(FoundationModels, _version: 2.1.14)
      if #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) {
        let pngFromDirty = try await captureEncodedImage(
          segment: .init(content: .data(.init(contentType: .jpeg, content: dirtyJPEG))),
          encoding: .losslessPNG,
        )
        try assertMetadataStripped(from: pngFromDirty.data)

        let stripped = try await captureEncodedImage(
          segment: .init(content: .data(.init(contentType: .png, content: annotatedPNG))),
          encoding: pngEncoding,
        )
        try assertPNGTextMetadataStripped(from: stripped.data)
      }
    #endif
  }

  @Test("maxLongEdge nil disables downscaling while still baking EXIF orientation upright")
  func unscaledEncodingPreservesFullResolutionAndOrientsUpright() async throws {
    // 260x100 with EXIF .right -> full-resolution visual 100x260 without downscaling.
    let rawCG = try makeTestCGImage(width: 260, height: 100)
    let dirtyJPEG = try makeJPEGWithEXIFAndGPS(image: rawCG, orientation: .right)
    let unscaled = ImageEncoding(format: .png, maxLongEdge: nil)

    let cgEncoded = try await captureEncodedImage(
      segment: .init(content: .image(.init(rawCG, orientation: .right))),
      encoding: unscaled,
    )
    #expect(cgEncoded.mimeType == "image/png")
    #expect(cgEncoded.pixelWidth == 100)
    #expect(cgEncoded.pixelHeight == 260)

    try await withTempImageFile(data: dirtyJPEG, extension: "jpg") { fileURL in
      let fileEncoded = try await captureEncodedImage(
        segment: .init(content: .image(.init(imageURL: fileURL))),
        encoding: unscaled,
      )
      #expect(fileEncoded.mimeType == "image/png")
      #expect(fileEncoded.pixelWidth == 100)
      #expect(fileEncoded.pixelHeight == 260)
    }

    #if canImport(FoundationModels, _version: 2.1.14)
      if #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) {
        let dataEncoded = try await captureEncodedImage(
          segment: .init(content: .data(.init(contentType: .jpeg, content: dirtyJPEG))),
          encoding: unscaled,
        )
        #expect(dataEncoded.mimeType == "image/png")
        #expect(dataEncoded.pixelWidth == 100)
        #expect(dataEncoded.pixelHeight == 260)
      }
    #endif
  }

  @Test("ImageEncoding clamps invalid bounds across init, mutation, and Codable")
  func clampingAndCodableRoundTrip() throws {
    #expect(ImageEncoding.Format.jpeg().mimeType == "image/jpeg")
    #expect(ImageEncoding.Format.png.mimeType == "image/png")

    let unclampedHigh = ImageEncoding(format: .jpeg(quality: 5.0), maxLongEdge: 0)
    #expect(unclampedHigh == ImageEncoding(format: .jpeg(quality: 1.0), maxLongEdge: 1))

    let unclampedLow = ImageEncoding(format: .jpeg(quality: -0.5), maxLongEdge: -42)
    #expect(unclampedLow == ImageEncoding(format: .jpeg(quality: 0.0), maxLongEdge: 1))

    let negZero = ImageEncoding(format: .jpeg(quality: -0.0))
    if case .jpeg(let quality) = negZero.format {
      #expect(quality.bitPattern == (0.0).bitPattern)
    } else {
      Issue.record("Expected JPEG format")
    }

    for nonFinite in [Double.nan, .infinity, -.infinity] {
      #expect(ImageEncoding(format: .jpeg(quality: nonFinite)) == ImageEncoding(format: .jpeg(quality: 0.85)))
    }

    // Property mutation clamping via didSet.
    var mutable = ImageEncoding.default
    mutable.format = .jpeg(quality: 2.5)
    mutable.maxLongEdge = 0
    #expect(mutable.format == .jpeg(quality: 1.0))
    #expect(mutable.maxLongEdge == 1)

    mutable.format = .jpeg(quality: .nan)
    mutable.maxLongEdge = -10
    #expect(mutable.format == .jpeg(quality: 0.85))
    #expect(mutable.maxLongEdge == 1)

    mutable.format = .png
    mutable.maxLongEdge = nil
    #expect(mutable == ImageEncoding(format: .png, maxLongEdge: nil))

    let policies: [ImageEncoding] = [
      .default,
      .losslessPNG,
      ImageEncoding(format: .jpeg(quality: 0.72), maxLongEdge: 1024),
      ImageEncoding(format: .png, maxLongEdge: nil),
    ]
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()
    for policy in policies {
      let encoded = try encoder.encode(policy)
      let decoded = try decoder.decode(ImageEncoding.self, from: encoded)
      #expect(decoded == policy)
    }

    // Codable decoding sanitizes out-of-range quality and maxLongEdge.
    let rawHighJSON = Data(#"{"format":{"jpeg":{"quality":5.0}},"maxLongEdge":0}"#.utf8)
    let decodedHigh = try decoder.decode(ImageEncoding.self, from: rawHighJSON)
    #expect(decodedHigh == ImageEncoding(format: .jpeg(quality: 1.0), maxLongEdge: 1))

    let rawLowJSON = Data(#"{"format":{"jpeg":{"quality":-1.0}},"maxLongEdge":-9}"#.utf8)
    let decodedLow = try decoder.decode(ImageEncoding.self, from: rawLowJSON)
    #expect(decodedLow == ImageEncoding(format: .jpeg(quality: 0.0), maxLongEdge: 1))

    // Direct decoding of ImageEncoding.Format also clamps JPEG quality into 0.0...1.0.
    let directHigh = try decoder.decode(ImageEncoding.Format.self, from: Data(#"{"jpeg":{"quality":2.5}}"#.utf8))
    #expect(directHigh == .jpeg(quality: 1.0))
    let directLow = try decoder.decode(ImageEncoding.Format.self, from: Data(#"{"jpeg":{"quality":-0.25}}"#.utf8))
    #expect(directLow == .jpeg(quality: 0.0))
    let directPNG = try decoder.decode(ImageEncoding.Format.self, from: Data(#"{"png":{}}"#.utf8))
    #expect(directPNG == .png)
    #expect(throws: DecodingError.self) {
      _ = try decoder.decode(ImageEncoding.Format.self, from: Data(#"{"jpeg":{"quality":0.5},"png":{}}"#.utf8))
    }
  }

  @Test("ImageEncodingError provides descriptions and surfaces unreadable image attachments before network dispatch")
  func imageEncodingErrorDescriptionsAndSessionPropagation() async throws {
    let errors: Set<ImageEncodingError> = [
      .unreadableImageData,
      .contextCreationFailed,
      .encodingFailed(mimeType: "image/jpeg"),
    ]
    #expect(errors.count == 3)
    for error in errors {
      #expect(error.errorDescription?.isEmpty == false)
      #expect(String(describing: error) == error.errorDescription)
    }

    #if canImport(FoundationModels, _version: 2.1.14)
      if #available(iOS 27.2, macOS 27.2, tvOS 27.2, visionOS 27.2, watchOS 27.2, *) {
        for encoding in [ImageEncoding.default, ImageEncoding(format: .png, maxLongEdge: nil)] {
          for badBytes in [Data(), Data("not-an-image".utf8)] {
            let transport = StubHTTPTransport()
            let model = RemoteEndpoint.openAI(
              authentication: .apiKey("sk-test"), transport: transport,
            ).responsesModel(
              id: "gpt-5",
              configure: { $0.options = .init(imageEncoding: encoding) },
            )
            let session = LanguageModelSession(model: model)
            let badPrompt = Prompt {
              Attachment(data: badBytes, contentType: .jpeg)
            }
            await #expect(throws: ImageEncodingError.unreadableImageData) {
              try await session.respond(to: badPrompt)
            }
            #expect(transport.recordedRequests.isEmpty)
          }
        }
      }
    #endif
  }
}
