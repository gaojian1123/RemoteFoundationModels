import CoreGraphics
public import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Errors thrown while decoding, normalizing, or encoding an image attachment.
@nonexhaustive
public enum ImageEncodingError: Error, LocalizedError, CustomStringConvertible, Sendable, Hashable {
  /// The supplied image bytes, file, or `CGImage` could not be decoded.
  case unreadableImageData
  /// Creating the sRGB bitmap graphics context failed.
  case contextCreationFailed
  /// Writing the encoded image representation failed for the given MIME type.
  case encodingFailed(mimeType: String)

  /// Localized human-readable description of the image-encoding failure.
  public var errorDescription: String? { description }

  /// Diagnostic summary of the image-encoding failure.
  public var description: String {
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
package struct EncodedImage: Sendable, Hashable {
  /// Encoded image payload bytes.
  package let data: Data
  /// MIME type of the encoded payload (for example `"image/jpeg"` or `"image/png"`).
  package let mimeType: String
  /// Visual width of the encoded image in pixels.
  package let pixelWidth: Int
  /// Visual height of the encoded image in pixels.
  package let pixelHeight: Int

  package init(data: Data, mimeType: String, pixelWidth: Int, pixelHeight: Int) {
    self.data = data
    self.mimeType = mimeType
    self.pixelWidth = pixelWidth
    self.pixelHeight = pixelHeight
  }

  /// Standard Base64 representation of `data`.
  package var base64String: String {
    data.base64EncodedString()
  }

  /// RFC 2397 `data:` URI embedding `mimeType` and `base64String`.
  package var dataURI: String {
    "data:\(mimeType);base64,\(base64String)"
  }
}

/// Cross-platform (`CoreGraphics`/`ImageIO`, zero UIKit/AppKit) image encoding policy.
///
/// Renders oriented pixels into a new bitmap without copying source metadata or embedding
/// thumbnails. The app is responsible for sensitive content visible in the image.
/// By default (``ImageEncoding/default``), images are downscaled to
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

    private enum CodingKeys: String, CodingKey {
      case jpeg
      case png
    }

    private enum JPEGCodingKeys: String, CodingKey {
      case quality
    }

    private enum EmptyCodingKeys: CodingKey {}

    /// Decodes an image output format while clamping JPEG quality to `0.0...1.0`.
    public init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      guard container.allKeys.count == 1, let key = container.allKeys.first else {
        throw DecodingError.dataCorrupted(
          .init(
            codingPath: decoder.codingPath,
            debugDescription: "Expected exactly one ImageEncoding.Format case key ('jpeg' or 'png').",
          )
        )
      }
      switch key {
      case .jpeg:
        let nested = try container.nestedContainer(keyedBy: JPEGCodingKeys.self, forKey: .jpeg)
        let quality = try nested.decodeIfPresent(Double.self, forKey: .quality) ?? 0.85
        self = .jpeg(quality: quality).normalized
      case .png:
        _ = try container.nestedContainer(keyedBy: EmptyCodingKeys.self, forKey: .png)
        self = .png
      }
    }

    /// Encodes an image output format, clamping JPEG quality to `0.0...1.0`.
    public func encode(to encoder: any Encoder) throws {
      var container = encoder.container(keyedBy: CodingKeys.self)
      switch self {
      case .jpeg(let quality):
        var nested = container.nestedContainer(keyedBy: JPEGCodingKeys.self, forKey: .jpeg)
        try nested.encode(quality.clampedUnitInterval(default: 0.85), forKey: .quality)
      case .png:
        _ = container.nestedContainer(keyedBy: EmptyCodingKeys.self, forKey: .png)
      }
    }

    /// MIME type emitted for this output format.
    public var mimeType: String {
      switch self {
      case .jpeg:
        "image/jpeg"
      case .png:
        "image/png"
      }
    }

    private var utType: UTType {
      switch self {
      case .jpeg:
        .jpeg
      case .png:
        .png
      }
    }

    fileprivate var preservesAlpha: Bool {
      switch self {
      case .jpeg:
        false
      case .png:
        true
      }
    }

    fileprivate var normalized: Format {
      switch self {
      case .jpeg(let quality):
        .jpeg(quality: quality.clampedUnitInterval(default: 0.85))
      case .png:
        .png
      }
    }

    fileprivate func write(_ image: CGImage) throws -> EncodedImage {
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
      if case .jpeg(let quality) = self {
        destinationProps[kCGImageDestinationLossyCompressionQuality as String] = quality
      }

      CGImageDestinationAddImage(destination, image, destinationProps as CFDictionary)
      guard CGImageDestinationFinalize(destination) else {
        throw ImageEncodingError.encodingFailed(mimeType: mimeType)
      }
      return EncodedImage(
        data: output as Data,
        mimeType: mimeType,
        pixelWidth: image.width,
        pixelHeight: image.height,
      )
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

  /// Default sRGB JPEG at quality `0.85`, flattened onto opaque white with `maxLongEdge: 2048`.
  public static let `default` = ImageEncoding()

  /// Lossless alpha-preserving sRGB PNG policy (`maxLongEdge: 2048`).
  public static let losslessPNG = ImageEncoding(format: .png)

  private static let sourceTypeIdentifiers = Set(
    (CGImageSourceCopyTypeIdentifiers() as NSArray).compactMap { $0 as? String }
  )

  static func supportsInputType(_ type: UTType) -> Bool {
    // ImageIO can inspect generic image data, but a declared format needs a decoder.
    type == .image || sourceTypeIdentifiers.contains(type.identifier)
      || type.supertypes.contains { sourceTypeIdentifiers.contains($0.identifier) }
  }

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

  /// Decodes, normalizes, and re-encodes raw image bytes.
  func encode(
    imageData: Data,
    orientation: CGImagePropertyOrientation? = nil,
  ) throws -> EncodedImage {
    guard let source = CGImageSourceCreateWithData(imageData as CFData, nil) else {
      throw ImageEncodingError.unreadableImageData
    }
    return try encode(source: source, orientationOverride: orientation)
  }

  /// Loads an image from disk, normalizes it, and re-encodes it.
  func encode(
    fileURL: URL,
    orientation: CGImagePropertyOrientation? = nil,
  ) throws -> EncodedImage {
    guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else {
      throw ImageEncodingError.unreadableImageData
    }
    return try encode(source: source, orientationOverride: orientation)
  }

  /// Normalizes and encodes a `CGImage`.
  func encode(
    cgImage: CGImage,
    orientation: CGImagePropertyOrientation = .up,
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

    let bitmapInfo =
      format.preservesAlpha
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
    if format.preservesAlpha {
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

    return try format.write(rendered)
  }

  // MARK: - Normalization Helpers

  private func encode(
    source: CGImageSource,
    orientationOverride: CGImagePropertyOrientation?,
  ) throws -> EncodedImage {
    let imageCount = CGImageSourceGetCount(source)
    guard imageCount > 0 else {
      throw ImageEncodingError.unreadableImageData
    }
    let primaryIndex = CGImageSourceGetPrimaryImageIndex(source)
    let index = (0..<imageCount).contains(primaryIndex) ? primaryIndex : 0

    if let maxLongEdge {
      let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        // Avoid double-rotating when an explicit orientation override will be applied below.
        kCGImageSourceCreateThumbnailWithTransform: orientationOverride == nil,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceThumbnailMaxPixelSize: maxLongEdge,
      ]
      guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, index, options as CFDictionary) else {
        throw ImageEncodingError.unreadableImageData
      }
      return try encode(
        cgImage: thumbnail,
        orientation: orientationOverride ?? .up,
      )
    }

    let fullOptions: [CFString: Any] = [
      kCGImageSourceShouldCacheImmediately: true
    ]
    guard let fullImage = CGImageSourceCreateImageAtIndex(source, index, fullOptions as CFDictionary) else {
      throw ImageEncodingError.unreadableImageData
    }
    let effectiveOrientation: CGImagePropertyOrientation
    if let orientationOverride {
      effectiveOrientation = orientationOverride
    } else {
      let sourceProperties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [String: Any]
      effectiveOrientation = Self.sourceOrientation(from: sourceProperties)
    }

    return try encode(
      cgImage: fullImage,
      orientation: effectiveOrientation,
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
    drawWidth: CGFloat,
    drawHeight: CGFloat,
  ) -> CGAffineTransform {
    switch orientation {
    case .up:
      .identity
    case .upMirrored:
      CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: drawWidth, ty: 0)
    case .down:
      CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: drawWidth, ty: drawHeight)
    case .downMirrored:
      CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: drawHeight)
    case .leftMirrored:
      CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: drawHeight, ty: drawWidth)
    case .right:
      CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: drawWidth)
    case .rightMirrored:
      CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
    case .left:
      CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: drawHeight, ty: 0)
    @unknown default:
      .identity
    }
  }
}
