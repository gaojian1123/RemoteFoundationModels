public import CoreGraphics
public import Foundation
public import ImageIO
import UniformTypeIdentifiers

/// Errors thrown while decoding, normalizing, or JPEG-encoding an image attachment.
public enum ImageEncodingError: Error, LocalizedError, Sendable, Equatable {
  /// The supplied image bytes, file, or `CGImage` could not be decoded.
  case unreadableImageData
  /// Creating the sRGB bitmap graphics context failed.
  case contextCreationFailed
  /// Writing the metadata-free JPEG representation failed.
  case jpegEncodingFailed

  /// Localized human-readable description of the image-encoding failure.
  public var errorDescription: String? {
    switch self {
    case .unreadableImageData:
      return "Unable to decode image source data."
    case .contextCreationFailed:
      return "Unable to create sRGB bitmap context for image encoding."
    case .jpegEncodingFailed:
      return "Unable to encode JPEG image data."
    }
  }
}

/// Upright, metadata-free sRGB JPEG image ready for remote protocol serialization.
public struct EncodedImage: Sendable, Equatable {
  /// Encoded image payload bytes.
  public var data: Data
  /// MIME type of the encoded payload (typically `"image/jpeg"`).
  public var mimeType: String
  /// Encoded image width in pixels.
  public var pixelWidth: Int
  /// Encoded image height in pixels.
  public var pixelHeight: Int

  /// Creates an encoded image payload descriptor.
  public init(data: Data, mimeType: String = "image/jpeg", pixelWidth: Int, pixelHeight: Int) {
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

/// Cross-platform (`CoreGraphics`/`ImageIO`, zero UIKit/AppKit) image encoder that downscales
/// to `maxLongEdge`, bakes EXIF orientation upright, flattens transparency onto opaque white sRGB,
/// and strips all EXIF/GPS/TIFF metadata.
public struct ImageEncoding: Sendable, Hashable, Codable {
  /// Maximum allowed length in pixels for the image's longer edge.
  public var maxLongEdge: Int
  /// JPEG compression quality clamped to `0.0...1.0`.
  public var quality: Double

  /// Default image encoding policy (`maxLongEdge: 2048`, `quality: 0.85`).
  public static let `default` = ImageEncoding()

  /// Creates an image encoding policy with clamped pixel and quality bounds.
  public init(maxLongEdge: Int = 2048, quality: Double = 0.85) {
    self.maxLongEdge = max(1, maxLongEdge)
    self.quality = min(max(0.0, quality), 1.0)
  }

  /// Decodes raw image bytes and encodes them as an upright, metadata-free sRGB JPEG.
  public func encode(
    imageData: Data,
    orientation: CGImagePropertyOrientation? = nil,
  ) throws -> EncodedImage {
    guard let source = CGImageSourceCreateWithData(imageData as CFData, nil) else {
      throw ImageEncodingError.unreadableImageData
    }
    return try encode(source: source, orientationOverride: orientation)
  }

  /// Loads an image from disk and encodes it as an upright, metadata-free sRGB JPEG.
  public func encode(
    fileURL: URL,
    orientation: CGImagePropertyOrientation? = nil,
  ) throws -> EncodedImage {
    guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else {
      throw ImageEncodingError.unreadableImageData
    }
    return try encode(source: source, orientationOverride: orientation)
  }

  /// Downscales, orients upright, flattens alpha, and encodes a `CGImage` as a metadata-free JPEG.
  public func encode(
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
    let scale = longEdge > maxLongEdge ? Double(maxLongEdge) / Double(longEdge) : 1.0

    let outputWidth = max(1, Int((Double(visualWidth) * scale).rounded()))
    let outputHeight = max(1, Int((Double(visualHeight) * scale).rounded()))

    let drawWidth = swapsAxes ? CGFloat(outputHeight) : CGFloat(outputWidth)
    let drawHeight = swapsAxes ? CGFloat(outputWidth) : CGFloat(outputHeight)

    guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
      let context = CGContext(
        data: nil,
        width: outputWidth,
        height: outputHeight,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue,
      )
    else {
      throw ImageEncodingError.contextCreationFailed
    }

    // Fill opaque white so transparent pixels flatten deterministically.
    context.setFillColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
    context.fill(CGRect(x: 0, y: 0, width: outputWidth, height: outputHeight))
    context.interpolationQuality = .high

    let transform = Self.uprightTransform(
      for: orientation,
      drawWidth: drawWidth,
      drawHeight: drawHeight,
    )
    context.concatenate(transform)
    context.draw(cgImage, in: CGRect(x: 0, y: 0, width: drawWidth, height: drawHeight))

    guard let flattened = context.makeImage() else {
      throw ImageEncodingError.contextCreationFailed
    }

    return try encodeMetadataFreeJPEG(flattened, width: outputWidth, height: outputHeight)
  }

  // MARK: - Helpers

  private func encode(
    source: CGImageSource,
    orientationOverride: CGImagePropertyOrientation?,
  ) throws -> EncodedImage {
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
    let effectiveOrientation = orientationOverride ?? .up
    return try encode(cgImage: thumbnail, orientation: effectiveOrientation)
  }

  private func encodeMetadataFreeJPEG(_ image: CGImage, width: Int, height: Int) throws -> EncodedImage {
    let output = NSMutableData()
    guard
      let destination = CGImageDestinationCreateWithData(
        output,
        UTType.jpeg.identifier as CFString,
        1,
        nil,
      )
    else {
      throw ImageEncodingError.jpegEncodingFailed
    }
    let destinationProps: [CFString: Any] = [
      kCGImageDestinationLossyCompressionQuality: quality,
      kCGImageDestinationEmbedThumbnail: false,
    ]
    CGImageDestinationAddImage(destination, image, destinationProps as CFDictionary)
    guard CGImageDestinationFinalize(destination) else {
      throw ImageEncodingError.jpegEncodingFailed
    }
    return EncodedImage(
      data: output as Data,
      mimeType: "image/jpeg",
      pixelWidth: width,
      pixelHeight: height,
    )
  }

  private static func swapsWidthAndHeight(_ orientation: CGImagePropertyOrientation) -> Bool {
    switch orientation {
    case .leftMirrored, .right, .rightMirrored, .left:
      return true
    case .up, .upMirrored, .down, .downMirrored:
      return false
    @unknown default:
      return false
    }
  }

  private static func uprightTransform(
    for orientation: CGImagePropertyOrientation,
    drawWidth W: CGFloat,
    drawHeight H: CGFloat,
  ) -> CGAffineTransform {
    switch orientation {
    case .up:
      return .identity
    case .upMirrored:
      return CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: W, ty: 0)
    case .down:
      return CGAffineTransform(a: -1, b: 0, c: 0, d: -1, tx: W, ty: H)
    case .downMirrored:
      return CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: H)
    case .leftMirrored:
      return CGAffineTransform(a: 0, b: -1, c: -1, d: 0, tx: H, ty: W)
    case .right:
      return CGAffineTransform(a: 0, b: -1, c: 1, d: 0, tx: 0, ty: W)
    case .rightMirrored:
      return CGAffineTransform(a: 0, b: 1, c: 1, d: 0, tx: 0, ty: 0)
    case .left:
      return CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: H, ty: 0)
    @unknown default:
      return .identity
    }
  }
}
