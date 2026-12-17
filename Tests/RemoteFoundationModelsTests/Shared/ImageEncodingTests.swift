import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
import RemoteFoundationModels

@Suite("CoreGraphics/ImageIO ImageEncoding")
struct ImageEncodingTests {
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

  private func decodeSinglePixelRGBA(_ imageData: Data) throws -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8) {
    let source = try #require(CGImageSourceCreateWithData(imageData as CFData, nil))
    let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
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

  @Test(
    "Downscales to maxLongEdge, bakes EXIF orientation upright, and strips all EXIF, GPS, TIFF, IPTC, and thumbnail metadata"
  )
  func downscalesRotatesAndStripsMetadata() throws {
    // Source is 400x200 with EXIF orientation .right (90 deg CW -> visual 200x400) and an embedded thumbnail.
    let rawCG = try makeTestCGImage(width: 400, height: 200)
    let dirtyJPEG = try makeJPEGWithEXIFAndGPS(image: rawCG, orientation: .right)
    #expect(hasEmbeddedJPEGThumbnail(dirtyJPEG) == true)

    let encoding = ImageEncoding(format: .jpeg(quality: 0.8), maxLongEdge: 160)
    let encoded = try encoding.encode(imageData: dirtyJPEG)

    #expect(encoded.mimeType == "image/jpeg")
    #expect(encoded.pixelWidth == 80)
    #expect(encoded.pixelHeight == 160)
    #expect(encoded.dataURI.hasPrefix("data:image/jpeg;base64,"))

    try assertMetadataStripped(from: encoded.data)
  }

  @Test("Flattens transparent CGImage onto opaque white sRGB without upscaling small images")
  func flattensAlphaOntoWhiteAndDoesNotUpscale() throws {
    let transparentImage = try makeTestCGImage(width: 40, height: 20, transparent: true)
    let encoding = ImageEncoding(format: .jpeg(quality: 0.9), maxLongEdge: 1024)
    let encoded = try encoding.encode(cgImage: transparentImage, orientation: .up)

    // Never upscaled
    #expect(encoded.pixelWidth == 40)
    #expect(encoded.pixelHeight == 20)

    let pixel = try decodeSinglePixelRGBA(encoded.data)
    #expect(pixel.r >= 250 && pixel.g >= 250 && pixel.b >= 250 && pixel.a == 255)
  }

  @Test("File URL with EXIF .right does not double-rotate when orientation override matches or overrides EXIF")
  func fileURLOrientationOverrideDoesNotDoubleRotate() throws {
    // Raw 40x20: left half red, right half blue.
    let rawCG = try makeTestCGImage(width: 40, height: 20)
    let jpegData = try makeJPEGWithEXIFAndGPS(image: rawCG, orientation: .right)

    let fileURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("rfm-exif-\(UUID().uuidString).jpg")
    try jpegData.write(to: fileURL)
    defer { try? FileManager.default.removeItem(at: fileURL) }

    let encoding = ImageEncoding(format: .jpeg(quality: 0.95), maxLongEdge: 512)

    // (a) No override: ImageIO applies EXIF .right once -> upright 20x40.
    let autoEncoded = try encoding.encode(fileURL: fileURL)
    #expect(autoEncoded.pixelWidth == 20)
    #expect(autoEncoded.pixelHeight == 40)

    // (b) Explicit .right override: must rotate ONCE to 20x40 (not double-rotate to 40x20).
    let rightOverride = try encoding.encode(fileURL: fileURL, orientation: .right)
    #expect(rightOverride.pixelWidth == 20)
    #expect(rightOverride.pixelHeight == 40)

    // (c) Explicit .up override on an EXIF-.right file: skips EXIF transform -> raw 40x20.
    let upOverride = try encoding.encode(fileURL: fileURL, orientation: .up)
    #expect(upOverride.pixelWidth == 40)
    #expect(upOverride.pixelHeight == 20)

    // Verify top-half pixel color matches between auto EXIF .right and explicit .right override.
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
      // Row 5 (near top in CGImage top-down memory buffer) at center column
      let idx = (5 * img.width + img.width / 2) * 4
      return (pixels[idx], pixels[idx + 1], pixels[idx + 2])
    }

    let autoTop = try topHalfRGB(autoEncoded.data)
    let rightTop = try topHalfRGB(rightOverride.data)
    // Rotating 40x20 (left red, right blue) 90 deg CW (.right) puts red at top.
    #expect(autoTop.0 > 180 && autoTop.2 < 80)
    #expect(rightTop.0 > 180 && rightTop.2 < 80)

    // Explicit .left override rotates 90 deg CCW -> blue at top.
    let leftOverride = try encoding.encode(fileURL: fileURL, orientation: .left)
    #expect(leftOverride.pixelWidth == 20)
    #expect(leftOverride.pixelHeight == 40)
    let leftTop = try topHalfRGB(leftOverride.data)
    #expect(leftTop.2 > 180 && leftTop.0 < 80)
  }

  @Test("Lossless PNG preserves alpha channel and strips EXIF, GPS, TIFF, IPTC, and PNG text metadata")
  func losslessPNGPreservesAlphaAndStripsMetadata() throws {
    let transparentImage = try makeTestCGImage(width: 32, height: 16, transparent: true)
    let encoded = try ImageEncoding.losslessPNG.encode(cgImage: transparentImage, orientation: .up)

    #expect(encoded.mimeType == "image/png")
    #expect(encoded.dataURI.hasPrefix("data:image/png;base64,"))
    #expect(encoded.data.prefix(4) == Data([0x89, 0x50, 0x4E, 0x47]))
    #expect(encoded.pixelWidth == 32)
    #expect(encoded.pixelHeight == 16)

    let pixel = try decodeSinglePixelRGBA(encoded.data)
    #expect(pixel.a == 0)

    // Verify PNG encoding from dirty JPEG strips EXIF, GPS, TIFF, IPTC, and embedded thumbnail metadata.
    let dirtyJPEG = try makeJPEGWithEXIFAndGPS(image: try makeTestCGImage(width: 40, height: 20), orientation: .up)
    let pngFromDirty = try ImageEncoding.losslessPNG.encode(imageData: dirtyJPEG)
    try assertMetadataStripped(from: pngFromDirty.data)

    // Verify PNG encoding strips descriptive PNG text chunks.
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

    let stripped = try ImageEncoding(format: .png, maxLongEdge: 32).encode(imageData: sourceData as Data)
    let strippedSrc = try #require(CGImageSourceCreateWithData(stripped.data as CFData, nil))
    let strippedProps = CGImageSourceCopyPropertiesAtIndex(strippedSrc, 0, nil) as? [CFString: Any]
    let strippedPNG = strippedProps?[kCGImagePropertyPNGDictionary] as? [CFString: Any]
    #expect(strippedPNG?[kCGImagePropertyPNGTitle] == nil)
    #expect(strippedPNG?[kCGImagePropertyPNGDescription] == nil)
    #expect(strippedPNG?[kCGImagePropertyPNGAuthor] == nil)
    #expect(strippedPNG?[kCGImagePropertyPNGCopyright] == nil)
  }

  @Test("maxLongEdge nil disables downscaling while still baking EXIF orientation upright")
  func unscaledEncodingPreservesFullResolutionAndOrientsUpright() throws {
    // 260x100 with EXIF .right -> full-resolution visual 100x260 without downscaling.
    let rawCG = try makeTestCGImage(width: 260, height: 100)
    let dirtyJPEG = try makeJPEGWithEXIFAndGPS(image: rawCG, orientation: .right)

    let unscaled = ImageEncoding(format: .png, maxLongEdge: nil)
    let encoded = try unscaled.encode(imageData: dirtyJPEG)
    #expect(encoded.mimeType == "image/png")
    #expect(encoded.pixelWidth == 100)
    #expect(encoded.pixelHeight == 260)

    let upOverride = try unscaled.encode(imageData: dirtyJPEG, orientation: .up)
    #expect(upOverride.pixelWidth == 260)
    #expect(upOverride.pixelHeight == 100)

    let cgEncoded = try unscaled.encode(cgImage: rawCG, orientation: .right)
    #expect(cgEncoded.pixelWidth == 100)
    #expect(cgEncoded.pixelHeight == 260)
  }

  @Test("Unreadable image bytes and missing files throw ImageEncodingError.unreadableImageData")
  func unreadableInputsThrowUnreadableImageData() {
    let missingURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("rfm-missing-\(UUID().uuidString).jpg")

    for encoding in [ImageEncoding.default, ImageEncoding(format: .png, maxLongEdge: nil)] {
      #expect(throws: ImageEncodingError.unreadableImageData) {
        _ = try encoding.encode(imageData: Data())
      }
      #expect(throws: ImageEncodingError.unreadableImageData) {
        _ = try encoding.encode(imageData: Data("not-an-image".utf8))
      }
      #expect(throws: ImageEncodingError.unreadableImageData) {
        _ = try encoding.encode(fileURL: missingURL)
      }
    }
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
  }
}
