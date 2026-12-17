public import CoreGraphics
public import Foundation
public import ImageIO
import UniformTypeIdentifiers

/// Errors thrown while decoding, normalizing, or encoding an image attachment.
public enum ImageEncodingError: Error, LocalizedError, Sendable, Hashable {
  /// The supplied image bytes, file, or `CGImage` could not be decoded.
  case unreadableImageData
  /// Creating the sRGB bitmap graphics context failed.
  case contextCreationFailed
  /// Writing the encoded image representation failed for the given MIME type.
  case encodingFailed(mimeType: String)

  /// Localized human-readable description of the image-encoding failure.
  public var errorDescription: String? {
    switch self {
    case .unreadableImageData:
      "Unable to decode image source data."
    case .contextCreationFailed:
      "Unable to create sRGB bitmap context for image encoding."
    case .encodingFailed(let mimeType):
      "Unable to encode image data as \(mimeType)."
    }
  }
}

/// Encoded image payload ready for remote protocol serialization.
public struct EncodedImage: Sendable, Hashable {
  /// Encoded image payload bytes.
  public var data: Data
  /// MIME type of the encoded payload (for example `"image/jpeg"` or `"image/png"`).
  public var mimeType: String
  /// Visual width of the encoded image in pixels.
  public var pixelWidth: Int
  /// Visual height of the encoded image in pixels.
  public var pixelHeight: Int

  /// Creates an encoded image payload descriptor.
  public init(data: Data, mimeType: String, pixelWidth: Int, pixelHeight: Int) {
    self.data = data
    self.mimeType = mimeType
    self.pixelWidth = pixelWidth
    self.pixelHeight = pixelHeight
  }

  /// Standard Base64 representation of `data`.
  public var base64String: String {
    data.base64EncodedString()
  }

  /// RFC 2397 `data:` URI embedding `mimeType` and `base64String`.
  public var dataURI: String {
    "data:\(mimeType);base64,\(base64String)"
  }
}

/// Cross-platform (`CoreGraphics`/`ImageIO`, zero UIKit/AppKit) image encoding policy.
///
/// Always normalizes image attachments by baking EXIF orientation upright, optionally downscaling
/// to `maxLongEdge`, stripping 100% of EXIF, GPS, TIFF, IPTC, and container text metadata, and
/// disabling embedded thumbnails. By default (``ImageEncoding/default``), images are downscaled to
/// `maxLongEdge: 2048`, flattened onto opaque sRGB white, and encoded as sRGB JPEG (`quality: 0.85`).
/// Use ``ImageEncoding/losslessPNG`` (or `format: .png`) for alpha-preserving lossless sRGB PNG,
/// and `maxLongEdge: nil` to disable downscaling.
public struct ImageEncoding: Sendable, Hashable, Codable {
  /// Output image format for normalized re-encoding.
  public enum Format: Sendable, Hashable, Codable {
    /// Lossy sRGB JPEG flattening transparency onto opaque sRGB white, with `quality` clamped to `0.0...1.0`.
    case jpeg(quality: Double = 0.85)
    /// Lossless alpha-preserving sRGB PNG.
    case png

    /// MIME type emitted for this output format.
    public var mimeType: String {
      switch self {
      case .jpeg:
        "image/jpeg"
      case .png:
        "image/png"
      }
    }

    var utType: UTType {
      switch self {
      case .jpeg:
        .jpeg
      case .png:
        .png
      }
    }

    var normalized: Format {
      switch self {
      case .jpeg(let quality):
        .jpeg(quality: quality.clampedUnitInterval(default: 0.85))
      case .png:
        .png
      }
    }
  }

  /// Output encoding format (default: `.jpeg(quality: 0.85)`).
  public var format: Format {
    didSet { format = format.normalized }
  }

  /// Maximum allowed length in pixels for the image's longer visual edge (`nil` disables
  /// downscaling; non-nil values are clamped to `>= 1`).
  public var maxLongEdge: Int? {
    didSet { maxLongEdge = maxLongEdge.map { max(1, $0) } }
  }

  /// Default privacy-first image encoding policy (sRGB JPEG at quality `0.85` flattened onto
  /// opaque white, `maxLongEdge: 2048`, all metadata stripped).
  public static let `default` = ImageEncoding()

  /// Lossless alpha-preserving sRGB PNG policy (`maxLongEdge: 2048`, all metadata stripped).
  public static let losslessPNG = ImageEncoding(format: .png)

  /// Creates an image encoding policy with clamped format quality and pixel bounds.
  public init(
    format: Format = .jpeg(),
    maxLongEdge: Int? = 2048,
  ) {
    self.format = format.normalized
    self.maxLongEdge = maxLongEdge.map { max(1, $0) }
  }

  /// Decodes an image encoding policy, sanitizing decoded quality and pixel bounds.
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.init(
      format: try container.decode(Format.self, forKey: .format),
      maxLongEdge: try container.decodeIfPresent(Int.self, forKey: .maxLongEdge),
    )
  }

  /// Decodes, normalizes, strips metadata from, and encodes raw image bytes.
  public func encode(
    imageData: Data,
    orientation: CGImagePropertyOrientation? = nil,
  ) throws -> EncodedImage {
    guard let source = CGImageSourceCreateWithData(imageData as CFData, nil) else {
      throw ImageEncodingError.unreadableImageData
    }
    return try encode(source: source, orientationOverride: orientation)
  }

  /// Loads an image from disk, normalizes it, strips metadata, and encodes it.
  public func encode(
    fileURL: URL,
    orientation: CGImagePropertyOrientation? = nil,
  ) throws -> EncodedImage {
    guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else {
      throw ImageEncodingError.unreadableImageData
    }
    return try encode(source: source, orientationOverride: orientation)
  }

  /// Normalizes and encodes a `CGImage`.
  public func encode(
    cgImage: CGImage,
    orientation: CGImagePropertyOrientation = .up,
  ) throws -> EncodedImage {
    try encodeNormalized(cgImage: cgImage, orientation: orientation)
  }

  // MARK: - Normalization Helpers

  private func encode(
    source: CGImageSource,
    orientationOverride: CGImagePropertyOrientation?,
  ) throws -> EncodedImage {
    if let maxLongEdge {
      let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        // Avoid double-rotating when an explicit orientation override will be applied below.
        kCGImageSourceCreateThumbnailWithTransform: orientationOverride == nil,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceThumbnailMaxPixelSize: maxLongEdge,
      ]
      guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
        throw ImageEncodingError.unreadableImageData
      }
      return try encodeNormalized(
        cgImage: thumbnail,
        orientation: orientationOverride ?? .up,
      )
    }

    let fullOptions: [CFString: Any] = [
      kCGImageSourceShouldCacheImmediately: true
    ]
    guard let fullImage = CGImageSourceCreateImageAtIndex(source, 0, fullOptions as CFDictionary) else {
      throw ImageEncodingError.unreadableImageData
    }
    let effectiveOrientation: CGImagePropertyOrientation
    if let orientationOverride {
      effectiveOrientation = orientationOverride
    } else {
      let sourceProperties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]
      effectiveOrientation = Self.sourceOrientation(from: sourceProperties)
    }

    return try encodeNormalized(
      cgImage: fullImage,
      orientation: effectiveOrientation,
    )
  }

  private func encodeNormalized(
    cgImage: CGImage,
    orientation: CGImagePropertyOrientation,
  ) throws -> EncodedImage {
    let rawWidth = cgImage.width
    let rawHeight = cgImage.height
    guard rawWidth > 0, rawHeight > 0 else {
      throw ImageEncodingError.unreadableImageData
    }

    let swapsAxes = Self.swapsWidthAndHeight(orientation)
    let visualWidth = swapsAxes ? rawHeight : rawWidth
    let visualHeight = swapsAxes ? rawWidth : rawHeight
    let longEdge = max(visualWidth, visualHeight)
    let scale: Double =
      if let maxLongEdge, longEdge > maxLongEdge {
        Double(maxLongEdge) / Double(longEdge)
      } else {
        1.0
      }

    let outputWidth = max(1, Int((Double(visualWidth) * scale).rounded()))
    let outputHeight = max(1, Int((Double(visualHeight) * scale).rounded()))

    let drawWidth = swapsAxes ? CGFloat(outputHeight) : CGFloat(outputWidth)
    let drawHeight = swapsAxes ? CGFloat(outputWidth) : CGFloat(outputHeight)

    let preservesAlpha =
      switch format {
      case .png:
        true
      case .jpeg:
        false
      }
    let bitmapInfo =
      preservesAlpha
      ? CGImageAlphaInfo.premultipliedLast.rawValue
      : CGImageAlphaInfo.noneSkipLast.rawValue

    guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
      let context = CGContext(
        data: nil,
        width: outputWidth,
        height: outputHeight,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: bitmapInfo,
      )
    else {
      throw ImageEncodingError.contextCreationFailed
    }

    let canvasRect = CGRect(x: 0, y: 0, width: outputWidth, height: outputHeight)
    if preservesAlpha {
      context.clear(canvasRect)
    } else {
      context.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
      context.fill(canvasRect)
    }
    context.interpolationQuality = .high

    let transform = Self.uprightTransform(
      for: orientation,
      drawWidth: drawWidth,
      drawHeight: drawHeight,
    )
    context.concatenate(transform)
    context.draw(cgImage, in: CGRect(x: 0, y: 0, width: drawWidth, height: drawHeight))

    guard let rendered = context.makeImage() else {
      throw ImageEncodingError.contextCreationFailed
    }

    return try writeDestination(rendered, width: outputWidth, height: outputHeight)
  }

  private func writeDestination(
    _ image: CGImage,
    width: Int,
    height: Int,
  ) throws -> EncodedImage {
    let utType = format.utType
    let mimeType = format.mimeType

    let output = NSMutableData()
    guard
      let destination = CGImageDestinationCreateWithData(
        output,
        utType.identifier as CFString,
        1,
        nil,
      )
    else {
      throw ImageEncodingError.encodingFailed(mimeType: mimeType)
    }

    var destinationProps: [String: Any] = [
      kCGImageDestinationEmbedThumbnail as String: false
    ]
    if case .jpeg(let quality) = format {
      destinationProps[kCGImageDestinationLossyCompressionQuality as String] = quality
    }

    CGImageDestinationAddImage(destination, image, destinationProps as CFDictionary)
    guard CGImageDestinationFinalize(destination) else {
      throw ImageEncodingError.encodingFailed(mimeType: mimeType)
    }
    return EncodedImage(
      data: output as Data,
      mimeType: mimeType,
      pixelWidth: width,
      pixelHeight: height,
    )
  }

  // MARK: - Orientation Geometry

  private static func sourceOrientation(from properties: [String: Any]?) -> CGImagePropertyOrientation {
    (properties?[kCGImagePropertyOrientation as String] as? NSNumber)
      .flatMap { CGImagePropertyOrientation(rawValue: $0.uint32Value) } ?? .up
  }

  private static func swapsWidthAndHeight(_ orientation: CGImagePropertyOrientation) -> Bool {
    switch orientation {
    case .leftMirrored, .right, .rightMirrored, .left:
      true
    case .up, .upMirrored, .down, .downMirrored:
      false
    @unknown default:
      false
    }
  }

  private static func uprightTransform(
    for orientation: CGImagePropertyOrientation,
    drawWidth W: CGFloat,
    drawHeight H: CGFloat,
  ) -> CGAffineTransform {
    switch orientation {
    case .up:
      .identity
    case .upMirrored:
      CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: W, ty: 0)
    case .down:
      CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: W, ty: H)
    case .downMirrored:
      CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: H)
    case .leftMirrored:
      CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: H, ty: W)
    case .right:
      CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: W)
    case .rightMirrored:
      CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
    case .left:
      CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: H, ty: 0)
    @unknown default:
      .identity
    }
  }
}
