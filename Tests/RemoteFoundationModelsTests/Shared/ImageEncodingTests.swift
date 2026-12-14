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

  @Test("Downscales to maxLongEdge, bakes EXIF orientation upright, and strips all EXIF and GPS metadata")
  func downscalesRotatesAndStripsMetadata() throws {
    // Source is 400x200 with EXIF orientation .right (90 deg CW -> visual 200x400)
    let rawCG = try makeTestCGImage(width: 400, height: 200)
    let dirtyJPEG = try makeJPEGWithEXIFAndGPS(image: rawCG, orientation: .right)

    let encoding = ImageEncoding(format: .jpeg(quality: 0.8), maxLongEdge: 160)
    let encoded = try encoding.encode(imageData: dirtyJPEG)

    #expect(encoded.mimeType == "image/jpeg")
    #expect(encoded.pixelWidth == 80)
    #expect(encoded.pixelHeight == 160)
    #expect(encoded.dataURI.hasPrefix("data:image/jpeg;base64,"))

    // Verify output JPEG has zero GPS / EXIF user metadata and upright orientation
    let source = try #require(CGImageSourceCreateWithData(encoded.data as CFData, nil))
    let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    #expect(props?[kCGImagePropertyGPSDictionary] == nil)
    let exif = props?[kCGImagePropertyExifDictionary] as? [CFString: Any]
    #expect(exif?[kCGImagePropertyExifUserComment] == nil)
    if let orientationRaw = props?[kCGImagePropertyOrientation] as? UInt32 {
      #expect(orientationRaw == CGImagePropertyOrientation.up.rawValue)
    }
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

  @Test("Lossless PNG preserves alpha channel by default and strips EXIF/GPS metadata")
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

    // Also verify PNG encoding from dirty JPEG strips EXIF/GPS under default .stripAll.
    let dirtyJPEG = try makeJPEGWithEXIFAndGPS(image: try makeTestCGImage(width: 40, height: 20), orientation: .up)
    let pngFromDirty = try ImageEncoding.losslessPNG.encode(imageData: dirtyJPEG)
    let source = try #require(CGImageSourceCreateWithData(pngFromDirty.data as CFData, nil))
    let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    #expect(props?[kCGImagePropertyGPSDictionary] == nil)
    let exif = props?[kCGImagePropertyExifDictionary] as? [CFString: Any]
    #expect(exif?[kCGImagePropertyExifUserComment] == nil)
  }

  @Test("Custom BackgroundColor flattens transparency onto specified color for both JPEG and PNG")
  func customBackgroundColorFlattensTransparency() throws {
    let transparentImage = try makeTestCGImage(width: 24, height: 24, transparent: true)

    let blackJPEG = try ImageEncoding(format: .jpeg(quality: 0.9, backgroundColor: .black))
      .encode(cgImage: transparentImage)
    let jpegPixel = try decodeSinglePixelRGBA(blackJPEG.data)
    #expect(jpegPixel.r <= 5 && jpegPixel.g <= 5 && jpegPixel.b <= 5 && jpegPixel.a == 255)

    let blackPNG = try ImageEncoding(format: .png(backgroundColor: .black))
      .encode(cgImage: transparentImage)
    #expect(blackPNG.mimeType == "image/png")
    let pngPixel = try decodeSinglePixelRGBA(blackPNG.data)
    #expect(pngPixel.r == 0 && pngPixel.g == 0 && pngPixel.b == 0 && pngPixel.a == 255)
  }

  @Test("maxLongEdge nil disables downscaling while still baking EXIF orientation upright")
  func unscaledEncodingPreservesFullResolutionAndOrientsUpright() throws {
    // 260x100 with EXIF .right -> full-resolution visual 100x260 without downscaling.
    let rawCG = try makeTestCGImage(width: 260, height: 100)
    let dirtyJPEG = try makeJPEGWithEXIFAndGPS(image: rawCG, orientation: .right)

    let unscaled = ImageEncoding(format: .png(), maxLongEdge: nil)
    let encoded = try unscaled.encode(imageData: dirtyJPEG)
    #expect(encoded.mimeType == "image/png")
    #expect(encoded.pixelWidth == 100)
    #expect(encoded.pixelHeight == 260)

    let cgEncoded = try unscaled.encode(cgImage: rawCG, orientation: .right)
    #expect(cgEncoded.pixelWidth == 100)
    #expect(cgEncoded.pixelHeight == 260)
  }

  @Test("MetadataPolicy controls EXIF/GPS retention across JPEG and PNG while normalizing orientation upright")
  func metadataPolicyControlsEXIFAndGPSRetention() throws {
    // Source 160x80 with EXIF .right (visual 80x160), downscaled to maxLongEdge 80 -> 40x80.
    let rawCG = try makeTestCGImage(width: 160, height: 80)
    let dirtyJPEG = try makeJPEGWithEXIFAndGPS(image: rawCG, orientation: .right)

    for format in [ImageEncoding.Format.jpeg(quality: 0.9), ImageEncoding.Format.png()] {
      // 1. .preserveExcludingLocation: keeps EXIF/TIFF, removes GPS, normalizes orientation & dimensions.
      let noGPS = try ImageEncoding(
        format: format,
        maxLongEdge: 80,
        metadataPolicy: .preserveExcludingLocation,
      ).encode(imageData: dirtyJPEG)
      #expect(noGPS.pixelWidth == 40)
      #expect(noGPS.pixelHeight == 80)

      let noGPSSource = try #require(CGImageSourceCreateWithData(noGPS.data as CFData, nil))
      let noGPSProps = try #require(CGImageSourceCopyPropertiesAtIndex(noGPSSource, 0, nil) as? [CFString: Any])
      #expect(noGPSProps[kCGImagePropertyGPSDictionary] == nil)
      let noGPSExif = try #require(noGPSProps[kCGImagePropertyExifDictionary] as? [CFString: Any])
      #expect(noGPSExif[kCGImagePropertyExifUserComment] as? String == "Sensitive EXIF comment")
      #expect((noGPSExif[kCGImagePropertyExifPixelXDimension] as? NSNumber)?.intValue == 40)
      #expect((noGPSExif[kCGImagePropertyExifPixelYDimension] as? NSNumber)?.intValue == 80)
      if let orient = (noGPSProps[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value {
        #expect(orient == CGImagePropertyOrientation.up.rawValue)
      }
      if let tiff = noGPSProps[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
        let tiffOrient = (tiff[kCGImagePropertyTIFFOrientation] as? NSNumber)?.uint32Value
      {
        #expect(tiffOrient == CGImagePropertyOrientation.up.rawValue)
      }
      if let noGPSIPTC = noGPSProps[kCGImagePropertyIPTCDictionary] as? [CFString: Any] {
        #expect(noGPSIPTC[kCGImagePropertyIPTCCity] == nil)
        #expect(noGPSIPTC[kCGImagePropertyIPTCCountryPrimaryLocationName] == nil)
        #expect(noGPSIPTC[kCGImagePropertyIPTCExtLocationCreated] == nil)
        #expect(noGPSIPTC[kCGImagePropertyIPTCExtLocationShown] == nil)
        #expect(noGPSIPTC[kCGImagePropertyIPTCCaptionAbstract] as? String == "Product prototype photo")
      }

      // 2. .preserveAll: keeps EXIF, GPS, and IPTC/IPTCExt location fields, while still normalizing orientation to .up.
      let keepAll = try ImageEncoding(
        format: format,
        maxLongEdge: 80,
        metadataPolicy: .preserveAll,
      ).encode(imageData: dirtyJPEG)
      let keepAllSource = try #require(CGImageSourceCreateWithData(keepAll.data as CFData, nil))
      let keepAllProps = try #require(CGImageSourceCopyPropertiesAtIndex(keepAllSource, 0, nil) as? [CFString: Any])
      let gps = try #require(keepAllProps[kCGImagePropertyGPSDictionary] as? [CFString: Any])
      let lat = try #require((gps[kCGImagePropertyGPSLatitude] as? NSNumber)?.doubleValue)
      #expect(abs(lat - 37.3349) < 0.001)
      let keepAllExif = try #require(keepAllProps[kCGImagePropertyExifDictionary] as? [CFString: Any])
      #expect(keepAllExif[kCGImagePropertyExifUserComment] as? String == "Sensitive EXIF comment")
      if case .jpeg = format {
        let keepAllIPTC = try #require(keepAllProps[kCGImagePropertyIPTCDictionary] as? [CFString: Any])
        #expect(keepAllIPTC[kCGImagePropertyIPTCCity] as? String == "Cupertino")
        #expect(keepAllIPTC[kCGImagePropertyIPTCExtLocationCreated] != nil)
        #expect(keepAllIPTC[kCGImagePropertyIPTCExtLocationShown] != nil)
        #expect(keepAllIPTC[kCGImagePropertyIPTCCaptionAbstract] as? String == "Product prototype photo")
      }
      if let orient = (keepAllProps[kCGImagePropertyOrientation] as? NSNumber)?.uint32Value {
        #expect(orient == CGImagePropertyOrientation.up.rawValue)
      }
    }
  }

  @Test("PNG normalization preserves descriptive PNG text metadata when metadata retention is enabled")
  func pngNormalizationPreservesDescriptiveTextMetadata() throws {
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
    let sourcePNG = sourceData as Data

    for policy in [ImageEncoding.MetadataPolicy.preserveExcludingLocation, .preserveAll] {
      let encoded = try ImageEncoding(format: .png(), maxLongEdge: 32, metadataPolicy: policy)
        .encode(imageData: sourcePNG)
      let outSrc = try #require(CGImageSourceCreateWithData(encoded.data as CFData, nil))
      let outProps = try #require(CGImageSourceCopyPropertiesAtIndex(outSrc, 0, nil) as? [CFString: Any])
      let pngDict = try #require(outProps[kCGImagePropertyPNGDictionary] as? [CFString: Any])
      #expect(pngDict[kCGImagePropertyPNGTitle] as? String == "Dashboard")
      #expect(pngDict[kCGImagePropertyPNGDescription] as? String == "Settings screen capture")
      #expect(pngDict[kCGImagePropertyPNGAuthor] as? String == "Alice")
      #expect(pngDict[kCGImagePropertyPNGCopyright] as? String == "Copyright 2026")
    }

    let stripped = try ImageEncoding(format: .png(), maxLongEdge: 32, metadataPolicy: .stripAll)
      .encode(imageData: sourcePNG)
    let strippedSrc = try #require(CGImageSourceCreateWithData(stripped.data as CFData, nil))
    let strippedProps = CGImageSourceCopyPropertiesAtIndex(strippedSrc, 0, nil) as? [CFString: Any]
    let strippedPNG = strippedProps?[kCGImagePropertyPNGDictionary] as? [CFString: Any]
    #expect(strippedPNG?[kCGImagePropertyPNGDescription] == nil)
    #expect(strippedPNG?[kCGImagePropertyPNGAuthor] == nil)
  }

  @Test("Passthrough forwards allowed container bytes untouched and falls back for CGImage or disallowed formats")
  func passthroughForwardsAllowedBytesAndFallsBackOtherwise() throws {
    let rawCG = try makeTestCGImage(width: 80, height: 40)
    let dirtyJPEG = try makeJPEGWithEXIFAndGPS(image: rawCG, orientation: .right)

    let fileURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("rfm-passthrough-\(UUID().uuidString).jpg")
    try dirtyJPEG.write(to: fileURL)
    defer { try? FileManager.default.removeItem(at: fileURL) }

    let passthrough = ImageEncoding.passthrough(
      allowedFormats: [.jpeg, .png],
      fallback: .init(format: .png(), maxLongEdge: 32, metadataPolicy: .stripAll),
    )

    // Allowed JPEG data passes through byte-for-byte with visual dimensions swapped for EXIF .right.
    let dataResult = try passthrough.encode(imageData: dirtyJPEG)
    #expect(dataResult.data == dirtyJPEG)
    #expect(dataResult.mimeType == "image/jpeg")
    #expect(dataResult.pixelWidth == 40)
    #expect(dataResult.pixelHeight == 80)

    // Allowed JPEG fileURL with matching EXIF orientation passes through byte-for-byte.
    let fileResult = try passthrough.encode(fileURL: fileURL, orientation: .right)
    #expect(fileResult.data == dirtyJPEG)
    #expect(fileResult.mimeType == "image/jpeg")
    #expect(fileResult.pixelWidth == 40)
    #expect(fileResult.pixelHeight == 80)

    // Conflicting explicit orientation override (.up on EXIF .right JPEG) falls back to normalization.
    let conflictingOverride = try passthrough.encode(imageData: dirtyJPEG, orientation: .up)
    #expect(conflictingOverride.mimeType == "image/png")
    #expect(conflictingOverride.pixelWidth == 32)
    #expect(conflictingOverride.pixelHeight == 16)
    #expect(conflictingOverride.data != dirtyJPEG)

    // Disallowed format (JPEG when only PNG is allowed) falls back to normalization.
    let pngOnlyPassthrough = ImageEncoding.passthrough(
      allowedFormats: [.png],
      fallback: .init(format: .png(), maxLongEdge: 32, metadataPolicy: .stripAll),
    )
    let fallbackFromJPEG = try pngOnlyPassthrough.encode(imageData: dirtyJPEG)
    #expect(fallbackFromJPEG.mimeType == "image/png")
    #expect(fallbackFromJPEG.pixelWidth == 16)
    #expect(fallbackFromJPEG.pixelHeight == 32)
    #expect(fallbackFromJPEG.data != dirtyJPEG)

    // CGImage input always falls back to normalization.
    let fallbackFromCG = try passthrough.encode(cgImage: rawCG, orientation: .up)
    #expect(fallbackFromCG.mimeType == "image/png")
    #expect(fallbackFromCG.pixelWidth == 32)
    #expect(fallbackFromCG.pixelHeight == 16)

    // Corrupt bytes still throw unreadableImageData.
    #expect(throws: ImageEncodingError.unreadableImageData) {
      _ = try passthrough.encode(imageData: Data("not-an-image".utf8))
    }

    // Truncated JPEG and PNG (headers intact, missing EOI/IEND) are rejected for both data and file inputs.
    let truncatedJPEG = dirtyJPEG.prefix(dirtyJPEG.count - 16)
    let truncJPEGURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("rfm-trunc-\(UUID().uuidString).jpg")
    try truncatedJPEG.write(to: truncJPEGURL)
    defer { try? FileManager.default.removeItem(at: truncJPEGURL) }

    #expect(throws: ImageEncodingError.unreadableImageData) {
      _ = try passthrough.encode(imageData: truncatedJPEG)
    }
    #expect(throws: ImageEncodingError.unreadableImageData) {
      _ = try passthrough.encode(fileURL: truncJPEGURL)
    }

    let validPNG = try ImageEncoding.losslessPNG.encode(cgImage: rawCG).data
    let truncatedPNG = validPNG.prefix(validPNG.count - 16)
    let truncPNGURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("rfm-trunc-\(UUID().uuidString).png")
    try truncatedPNG.write(to: truncPNGURL)
    defer { try? FileManager.default.removeItem(at: truncPNGURL) }

    #expect(throws: ImageEncodingError.unreadableImageData) {
      _ = try passthrough.encode(imageData: truncatedPNG)
    }
    #expect(throws: ImageEncodingError.unreadableImageData) {
      _ = try passthrough.encode(fileURL: truncPNGURL)
    }

    // HEIC vs generic HEIF containers emit their exact detected MIME types ("image/heic" vs "image/heif").
    let heicBuffer = NSMutableData()
    if let heicDest = CGImageDestinationCreateWithData(heicBuffer, UTType.heic.identifier as CFString, 1, nil) {
      CGImageDestinationAddImage(heicDest, rawCG, nil)
      #expect(CGImageDestinationFinalize(heicDest))
      let heicData = heicBuffer as Data

      let heicPassthrough = ImageEncoding.passthrough(allowedFormats: [.heic])
      let heicEncoded = try heicPassthrough.encode(imageData: heicData)
      #expect(heicEncoded.mimeType == "image/heic")
      #expect(heicEncoded.data == heicData)

      var heifData = heicData
      let ftypSize =
        (Int(heifData[0]) << 24)
        | (Int(heifData[1]) << 16)
        | (Int(heifData[2]) << 8)
        | Int(heifData[3])
      for offset in stride(from: 8, to: ftypSize, by: 4) where offset + 4 <= ftypSize {
        if heifData[offset..<(offset + 4)] == Data("heic".utf8) {
          heifData.replaceSubrange(offset..<(offset + 4), with: Data("mif1".utf8))
        }
      }
      let heifEncoded = try heicPassthrough.encode(imageData: heifData)
      #expect(heifEncoded.mimeType == "image/heif")
      #expect(heifEncoded.data == heifData)
    }
  }

  @Test("ImageEncoding clamps invalid bounds and round-trips cleanly via Codable")
  func clampingAndCodableRoundTrip() throws {
    let unclamped = ImageEncoding(
      format: .jpeg(
        quality: 5.0,
        backgroundColor: .init(red: -1.0, green: .nan, blue: 2.5),
      ),
      maxLongEdge: 0,
      metadataPolicy: .preserveExcludingLocation,
    )
    let expectedNormalized = ImageEncoding(
      format: .jpeg(
        quality: 1.0,
        backgroundColor: .init(red: 0.0, green: 1.0, blue: 1.0),
      ),
      maxLongEdge: 1,
      metadataPolicy: .preserveExcludingLocation,
    )
    #expect(unclamped == expectedNormalized)

    let nanQuality = ImageEncoding(format: .jpeg(quality: .nan))
    #expect(nanQuality == ImageEncoding(format: .jpeg(quality: 0.85)))

    let policies: [ImageEncoding] = [
      .default,
      .losslessPNG,
      expectedNormalized,
      ImageEncoding(format: .png(backgroundColor: .black), maxLongEdge: nil, metadataPolicy: .preserveAll),
      .passthrough(allowedFormats: [.jpeg, .webp, .heic], fallback: .losslessPNG),
    ]
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()
    for policy in policies {
      let encoded = try encoder.encode(policy)
      let decoded = try decoder.decode(ImageEncoding.self, from: encoded)
      #expect(decoded == policy)
    }
  }
}
