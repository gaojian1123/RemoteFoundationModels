public import CoreGraphics
public import Foundation
public import ImageIO
import UniformTypeIdentifiers

/// Errors thrown while decoding, normalizing, or encoding an image attachment.
public enum ImageEncodingError: Error, LocalizedError, Sendable, Equatable {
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
public struct EncodedImage: Sendable, Equatable {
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
/// By default (`ImageEncoding.default`), images are downscaled to `maxLongEdge: 2048`, oriented
/// upright, flattened onto opaque sRGB white, stripped of all EXIF/GPS/TIFF metadata, and encoded
/// as sRGB JPEG (`quality: 0.85`). Callers may opt into lossless alpha-preserving PNG, custom
/// flattening backgrounds, unscaled full-resolution encoding (`maxLongEdge: nil`), explicit
/// metadata preservation, or raw-byte passthrough for already-encoded formats.
public struct ImageEncoding: Sendable, Hashable, Codable {
  /// Opaque sRGB color used when flattening transparent pixels onto a solid background.
  public struct BackgroundColor: Sendable, Hashable, Codable {
    /// Red channel in sRGB, clamped to `0.0...1.0`.
    public var red: Double {
      didSet { red = Self.clampChannel(red, default: 1.0) }
    }
    /// Green channel in sRGB, clamped to `0.0...1.0`.
    public var green: Double {
      didSet { green = Self.clampChannel(green, default: 1.0) }
    }
    /// Blue channel in sRGB, clamped to `0.0...1.0`.
    public var blue: Double {
      didSet { blue = Self.clampChannel(blue, default: 1.0) }
    }

    /// Opaque white (`r: 1, g: 1, b: 1`).
    public static let white = BackgroundColor(red: 1.0, green: 1.0, blue: 1.0)
    /// Opaque black (`r: 0, g: 0, b: 0`).
    public static let black = BackgroundColor(red: 0.0, green: 0.0, blue: 0.0)

    /// Creates an opaque sRGB background color with channels clamped to `0.0...1.0`.
    public init(red: Double, green: Double, blue: Double) {
      self.red = Self.clampChannel(red, default: 1.0)
      self.green = Self.clampChannel(green, default: 1.0)
      self.blue = Self.clampChannel(blue, default: 1.0)
    }

    /// Decodes an opaque sRGB background color, clamping out-of-range or non-finite channels.
    public init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      self.init(
        red: try container.decode(Double.self, forKey: .red),
        green: try container.decode(Double.self, forKey: .green),
        blue: try container.decode(Double.self, forKey: .blue),
      )
    }

    private static func clampChannel(_ value: Double, default defaultValue: Double) -> Double {
      guard value.isFinite else { return defaultValue }
      let clamped = min(max(0.0, value), 1.0)
      return clamped == 0.0 ? 0.0 : clamped
    }
  }

  /// Output image format for normalized re-encoding.
  public enum Format: Sendable, Hashable, Codable {
    /// Lossy sRGB JPEG flattening transparency onto `backgroundColor` with `quality` clamped to `0.0...1.0`.
    case jpeg(quality: Double = 0.85, backgroundColor: BackgroundColor = .white)
    /// Lossless sRGB PNG preserving alpha when `backgroundColor` is `nil`, or flattening onto `backgroundColor`.
    case png(backgroundColor: BackgroundColor? = nil)

    /// MIME type emitted for this output format.
    public var mimeType: String {
      switch self {
      case .jpeg:
        "image/jpeg"
      case .png:
        "image/png"
      }
    }

    var backgroundColor: BackgroundColor? {
      switch self {
      case .jpeg(_, let background):
        background
      case .png(let background):
        background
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
      case .jpeg(let quality, let backgroundColor):
        let raw = quality.isFinite ? min(max(0.0, quality), 1.0) : 0.85
        let clampedQuality = raw == 0.0 ? 0.0 : raw
        return .jpeg(quality: clampedQuality, backgroundColor: backgroundColor)
      case .png:
        return self
      }
    }
  }

  /// Controls how source container metadata (EXIF, GPS, TIFF, IPTC) is handled during normalization.
  public enum MetadataPolicy: String, Sendable, Hashable, Codable {
    /// Strips all EXIF, GPS, TIFF, IPTC, and other source metadata (privacy-first default).
    case stripAll
    /// Preserves non-location source metadata while stripping GPS dictionaries and IPTC location
    /// tags, and normalizing orientation and pixel dimensions to match the upright encoded pixels.
    case preserveExcludingLocation
    /// Preserves all source metadata (including GPS and IPTC location tags) while normalizing
    /// orientation and pixel dimensions to match the upright encoded pixels.
    case preserveAll
  }

  /// Container formats eligible for zero-reencode raw-byte passthrough.
  public enum PassthroughFormat: String, Sendable, Hashable, Codable, CaseIterable {
    /// JPEG (`image/jpeg`).
    case jpeg
    /// PNG (`image/png`).
    case png
    /// WebP (`image/webp`).
    case webp
    /// GIF (`image/gif`).
    case gif
    /// HEIC / HEIF (`image/heic`).
    case heic

    /// MIME type associated with this container format.
    public var mimeType: String {
      switch self {
      case .jpeg:
        "image/jpeg"
      case .png:
        "image/png"
      case .webp:
        "image/webp"
      case .gif:
        "image/gif"
      case .heic:
        "image/heic"
      }
    }

    init?(typeIdentifier: String) {
      guard let utType = UTType(typeIdentifier) else { return nil }
      if utType.conforms(to: .jpeg) {
        self = .jpeg
      } else if utType.conforms(to: .png) {
        self = .png
      } else if utType.conforms(to: .webP) {
        self = .webp
      } else if utType.conforms(to: .gif) {
        self = .gif
      } else if utType.conforms(to: .heic) || utType.conforms(to: .heif) {
        self = .heic
      } else {
        return nil
      }
    }
  }

  /// Normalization parameters applied when decoding, orienting, optionally downscaling,
  /// and re-encoding image attachments.
  public struct Normalization: Sendable, Hashable, Codable {
    /// Output encoding format (default: `.jpeg(quality: 0.85, backgroundColor: .white)`).
    public var format: Format {
      didSet { format = format.normalized }
    }
    /// Maximum allowed length in pixels for the image's longer edge (`nil` disables downscaling;
    /// non-nil values are clamped to `>= 1`).
    public var maxLongEdge: Int? {
      didSet { maxLongEdge = maxLongEdge.map { max(1, $0) } }
    }
    /// Source metadata retention policy (default: ``MetadataPolicy/stripAll``).
    public var metadataPolicy: MetadataPolicy

    /// Default privacy-first normalization (`.jpeg(quality: 0.85, backgroundColor: .white)`,
    /// `maxLongEdge: 2048`, `.stripAll`).
    public static let `default` = Normalization()

    /// Lossless alpha-preserving PNG normalization (`maxLongEdge: 2048`, `.stripAll`).
    public static let losslessPNG = Normalization(format: .png())

    /// Creates a normalization policy with clamped format and pixel bounds.
    public init(
      format: Format = .jpeg(),
      maxLongEdge: Int? = 2048,
      metadataPolicy: MetadataPolicy = .stripAll,
    ) {
      self.format = format.normalized
      self.maxLongEdge = maxLongEdge.map { max(1, $0) }
      self.metadataPolicy = metadataPolicy
    }

    /// Decodes a normalization policy, sanitizing decoded bounds.
    public init(from decoder: any Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      self.init(
        format: try container.decode(Format.self, forKey: .format),
        maxLongEdge: try container.decodeIfPresent(Int.self, forKey: .maxLongEdge),
        metadataPolicy: try container.decode(MetadataPolicy.self, forKey: .metadataPolicy),
      )
    }
  }

  /// Top-level image processing strategy.
  public enum Mode: Sendable, Hashable, Codable {
    /// Always decodes, orients upright, optionally downscales, applies `metadataPolicy`,
    /// and re-encodes into `Normalization.format`.
    case normalize(Normalization)
    /// Forwards raw bytes untouched for `imageData` and `fileURL` inputs whose container format is
    /// in `allowedFormats` and whose orientation matches any explicit override, bypassing
    /// re-encoding, downscaling, orientation baking, and EXIF/GPS metadata stripping.
    ///
    /// Falls back to `fallback` normalization for `CGImage` inputs (which lack raw container bytes),
    /// conflicting orientation overrides, or sources whose container format is not in `allowedFormats`.
    case passthrough(
      allowedFormats: Set<PassthroughFormat> = ImageEncoding.defaultPassthroughFormats,
      fallback: Normalization = .default,
    )
  }

  /// Formats accepted across both OpenAI and Gemini vision endpoints for raw-byte passthrough.
  public static let defaultPassthroughFormats: Set<PassthroughFormat> = [.jpeg, .png, .webp]

  /// Active image encoding strategy.
  public var mode: Mode

  /// Default privacy-first image encoding policy (sRGB JPEG at quality `0.85` on white,
  /// `maxLongEdge: 2048`, `.stripAll` metadata).
  public static let `default` = ImageEncoding()

  /// Lossless alpha-preserving sRGB PNG policy (`maxLongEdge: 2048`, `.stripAll` metadata).
  public static let losslessPNG = ImageEncoding(format: .png())

  /// Creates a normalizing image encoding policy.
  public init(
    format: Format = .jpeg(),
    maxLongEdge: Int? = 2048,
    metadataPolicy: MetadataPolicy = .stripAll,
  ) {
    self.mode = .normalize(
      Normalization(
        format: format,
        maxLongEdge: maxLongEdge,
        metadataPolicy: metadataPolicy,
      )
    )
  }

  /// Creates an image encoding policy from an explicit ``Mode``.
  public init(mode: Mode) {
    self.mode = mode
  }

  /// Creates a passthrough image encoding policy that forwards raw bytes for allowed formats
  /// (skipping re-encoding, downscaling, orientation baking, and EXIF/GPS metadata stripping)
  /// and falls back to `fallback` normalization for `CGImage`, conflicting orientation overrides,
  /// or non-matching container formats.
  public static func passthrough(
    allowedFormats: Set<PassthroughFormat> = defaultPassthroughFormats,
    fallback: Normalization = .default,
  ) -> ImageEncoding {
    ImageEncoding(mode: .passthrough(allowedFormats: allowedFormats, fallback: fallback))
  }

  /// Decodes raw image bytes and encodes them according to ``mode``.
  public func encode(
    imageData: Data,
    orientation: CGImagePropertyOrientation? = nil,
  ) throws -> EncodedImage {
    guard let source = CGImageSourceCreateWithData(imageData as CFData, nil) else {
      throw ImageEncodingError.unreadableImageData
    }
    return try encode(source: source, orientationOverride: orientation, rawData: imageData)
  }

  /// Loads an image from disk and encodes it according to ``mode``.
  public func encode(
    fileURL: URL,
    orientation: CGImagePropertyOrientation? = nil,
  ) throws -> EncodedImage {
    guard let urlSource = CGImageSourceCreateWithURL(fileURL as CFURL, nil) else {
      throw ImageEncodingError.unreadableImageData
    }
    switch mode {
    case .normalize(let normalization):
      return try encodeNormalized(
        source: urlSource,
        orientationOverride: orientation,
        normalization: normalization,
      )
    case .passthrough(let allowedFormats, let fallback):
      // Pre-check container headers first so non-matching large files (such as HEIC/TIFF)
      // avoid loading raw bytes into RAM before falling back to URL-backed decoding.
      guard
        passthroughDescriptor(
          for: urlSource,
          orientationOverride: orientation,
          allowedFormats: allowedFormats,
        ) != nil
      else {
        return try encodeNormalized(
          source: urlSource,
          orientationOverride: orientation,
          normalization: fallback,
        )
      }
      let rawData: Data
      do {
        rawData = try Data(contentsOf: fileURL)
      } catch {
        throw ImageEncodingError.unreadableImageData
      }
      guard let dataSource = CGImageSourceCreateWithData(rawData as CFData, nil) else {
        throw ImageEncodingError.unreadableImageData
      }
      return try encode(source: dataSource, orientationOverride: orientation, rawData: rawData)
    }
  }

  /// Normalizes and encodes a `CGImage` according to ``mode`` (using the fallback normalization
  /// when ``mode`` is `.passthrough`).
  public func encode(
    cgImage: CGImage,
    orientation: CGImagePropertyOrientation = .up,
  ) throws -> EncodedImage {
    let normalization =
      switch mode {
      case .normalize(let norm):
        norm
      case .passthrough(_, let fallback):
        fallback
      }
    return try encodeNormalized(
      cgImage: cgImage,
      orientation: orientation,
      sourceProperties: nil,
      normalization: normalization,
    )
  }

  // MARK: - Helpers

  private static let excludedSourcePropertyKeys: Set<String> = [
    kCGImagePropertyPixelWidth as String,
    kCGImagePropertyPixelHeight as String,
    kCGImagePropertyDepth as String,
    kCGImagePropertyColorModel as String,
    kCGImagePropertyProfileName as String,
    kCGImagePropertyHasAlpha as String,
    kCGImagePropertyOrientation as String,
    kCGImagePropertyJFIFDictionary as String,
    kCGImagePropertyPNGDictionary as String,
    kCGImagePropertyGIFDictionary as String,
    kCGImagePropertyHEICSDictionary as String,
    kCGImagePropertyWebPDictionary as String,
  ]

  private static let iptcLocationKeys: Set<String> = [
    kCGImagePropertyIPTCCity as String,
    kCGImagePropertyIPTCSubLocation as String,
    kCGImagePropertyIPTCProvinceState as String,
    kCGImagePropertyIPTCCountryPrimaryLocationName as String,
    kCGImagePropertyIPTCCountryPrimaryLocationCode as String,
    kCGImagePropertyIPTCContentLocationName as String,
    kCGImagePropertyIPTCContentLocationCode as String,
  ]

  private func encode(
    source: CGImageSource,
    orientationOverride: CGImagePropertyOrientation?,
    rawData: Data,
  ) throws -> EncodedImage {
    switch mode {
    case .normalize(let normalization):
      return try encodeNormalized(
        source: source,
        orientationOverride: orientationOverride,
        normalization: normalization,
      )
    case .passthrough(let allowedFormats, let fallback):
      if let passed = tryPassthrough(
        source: source,
        rawData: rawData,
        orientationOverride: orientationOverride,
        allowedFormats: allowedFormats,
      ) {
        return passed
      }
      return try encodeNormalized(
        source: source,
        orientationOverride: orientationOverride,
        normalization: fallback,
      )
    }
  }

  private func passthroughDescriptor(
    for source: CGImageSource,
    orientationOverride: CGImagePropertyOrientation?,
    allowedFormats: Set<PassthroughFormat>,
  ) -> (format: PassthroughFormat, visualWidth: Int, visualHeight: Int)? {
    guard CGImageSourceGetCount(source) > 0,
      let typeIdentifier = CGImageSourceGetType(source) as String?,
      let detectedFormat = PassthroughFormat(typeIdentifier: typeIdentifier),
      allowedFormats.contains(detectedFormat),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any],
      let rawWidth = (properties[kCGImagePropertyPixelWidth as String] as? NSNumber)?.intValue,
      let rawHeight = (properties[kCGImagePropertyPixelHeight as String] as? NSNumber)?.intValue,
      rawWidth > 0,
      rawHeight > 0
    else {
      return nil
    }

    let sourceOrientation = Self.sourceOrientation(from: properties)
    if let orientationOverride, orientationOverride != sourceOrientation {
      return nil
    }

    let swapsAxes = Self.swapsWidthAndHeight(sourceOrientation)
    let visualWidth = swapsAxes ? rawHeight : rawWidth
    let visualHeight = swapsAxes ? rawWidth : rawHeight
    return (detectedFormat, visualWidth, visualHeight)
  }

  private func tryPassthrough(
    source: CGImageSource,
    rawData: Data,
    orientationOverride: CGImagePropertyOrientation?,
    allowedFormats: Set<PassthroughFormat>,
  ) -> EncodedImage? {
    guard !rawData.isEmpty,
      let descriptor = passthroughDescriptor(
        for: source,
        orientationOverride: orientationOverride,
        allowedFormats: allowedFormats,
      )
    else {
      return nil
    }

    return EncodedImage(
      data: rawData,
      mimeType: descriptor.format.mimeType,
      pixelWidth: descriptor.visualWidth,
      pixelHeight: descriptor.visualHeight,
    )
  }

  private func encodeNormalized(
    source: CGImageSource,
    orientationOverride: CGImagePropertyOrientation?,
    normalization: Normalization,
  ) throws -> EncodedImage {
    let sourceProperties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any]

    if let maxLongEdge = normalization.maxLongEdge {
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
        sourceProperties: sourceProperties,
        normalization: normalization,
      )
    }

    let fullOptions: [CFString: Any] = [
      kCGImageSourceShouldCacheImmediately: true
    ]
    guard let fullImage = CGImageSourceCreateImageAtIndex(source, 0, fullOptions as CFDictionary) else {
      throw ImageEncodingError.unreadableImageData
    }
    let effectiveOrientation = orientationOverride ?? Self.sourceOrientation(from: sourceProperties)

    return try encodeNormalized(
      cgImage: fullImage,
      orientation: effectiveOrientation,
      sourceProperties: sourceProperties,
      normalization: normalization,
    )
  }

  private func encodeNormalized(
    cgImage: CGImage,
    orientation: CGImagePropertyOrientation,
    sourceProperties: [String: Any]?,
    normalization: Normalization,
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
      if let maxLongEdge = normalization.maxLongEdge, longEdge > maxLongEdge {
        Double(maxLongEdge) / Double(longEdge)
      } else {
        1.0
      }

    let outputWidth = max(1, Int((Double(visualWidth) * scale).rounded()))
    let outputHeight = max(1, Int((Double(visualHeight) * scale).rounded()))

    let drawWidth = swapsAxes ? CGFloat(outputHeight) : CGFloat(outputWidth)
    let drawHeight = swapsAxes ? CGFloat(outputWidth) : CGFloat(outputHeight)

    let backgroundColor = normalization.format.backgroundColor
    let bitmapInfo =
      backgroundColor == nil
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
    if let backgroundColor {
      context.setFillColor(
        red: backgroundColor.red,
        green: backgroundColor.green,
        blue: backgroundColor.blue,
        alpha: 1.0,
      )
      context.fill(canvasRect)
    } else {
      context.clear(canvasRect)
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

    return try writeDestination(
      rendered,
      width: outputWidth,
      height: outputHeight,
      sourceProperties: sourceProperties,
      normalization: normalization,
    )
  }

  private func writeDestination(
    _ image: CGImage,
    width: Int,
    height: Int,
    sourceProperties: [String: Any]?,
    normalization: Normalization,
  ) throws -> EncodedImage {
    let utType = normalization.format.utType
    let mimeType = normalization.format.mimeType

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

    var destinationProps = Self.destinationMetadata(
      from: sourceProperties,
      policy: normalization.metadataPolicy,
      outputWidth: width,
      outputHeight: height,
    )
    destinationProps[kCGImageDestinationEmbedThumbnail as String] = false
    if case .jpeg(let quality, _) = normalization.format {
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

  private static func sourceOrientation(from properties: [String: Any]?) -> CGImagePropertyOrientation {
    (properties?[kCGImagePropertyOrientation as String] as? NSNumber)
      .flatMap { CGImagePropertyOrientation(rawValue: $0.uint32Value) } ?? .up
  }

  private static func destinationMetadata(
    from sourceProperties: [String: Any]?,
    policy: MetadataPolicy,
    outputWidth: Int,
    outputHeight: Int,
  ) -> [String: Any] {
    guard policy != .stripAll, let sourceProperties else {
      return [:]
    }

    var filtered: [String: Any] = [:]
    for (key, value) in sourceProperties where !excludedSourcePropertyKeys.contains(key) {
      if policy == .preserveExcludingLocation && key == (kCGImagePropertyGPSDictionary as String) {
        continue
      }
      filtered[key] = value
    }

    if policy == .preserveExcludingLocation,
      var iptc = filtered[kCGImagePropertyIPTCDictionary as String] as? [String: Any]
    {
      for locationKey in iptcLocationKeys {
        iptc.removeValue(forKey: locationKey)
      }
      if iptc.isEmpty {
        filtered.removeValue(forKey: kCGImagePropertyIPTCDictionary as String)
      } else {
        filtered[kCGImagePropertyIPTCDictionary as String] = iptc
      }
    }

    // Pixels are already baked upright; normalize orientation and dimensions so decoders never double-rotate.
    filtered[kCGImagePropertyOrientation as String] = CGImagePropertyOrientation.up.rawValue
    if var tiff = filtered[kCGImagePropertyTIFFDictionary as String] as? [String: Any] {
      tiff[kCGImagePropertyTIFFOrientation as String] = CGImagePropertyOrientation.up.rawValue
      filtered[kCGImagePropertyTIFFDictionary as String] = tiff
    }
    if var exif = filtered[kCGImagePropertyExifDictionary as String] as? [String: Any] {
      exif[kCGImagePropertyExifPixelXDimension as String] = outputWidth
      exif[kCGImagePropertyExifPixelYDimension as String] = outputHeight
      filtered[kCGImagePropertyExifDictionary as String] = exif
    }

    return filtered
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
