import CoreGraphics
import Foundation
import ImageIO

extension ImageEncoding {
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
    kCGImagePropertyIPTCExtLocationCreated as String,
    kCGImagePropertyIPTCExtLocationShown as String,
  ]

  private static let preservedPNGMetadataKeys: Set<String> = [
    kCGImagePropertyPNGAuthor as String,
    kCGImagePropertyPNGComment as String,
    kCGImagePropertyPNGCopyright as String,
    kCGImagePropertyPNGCreationTime as String,
    kCGImagePropertyPNGDescription as String,
    kCGImagePropertyPNGDisclaimer as String,
    kCGImagePropertyPNGSoftware as String,
    kCGImagePropertyPNGSource as String,
    kCGImagePropertyPNGTitle as String,
    kCGImagePropertyPNGWarning as String,
  ]

  // MARK: - Container Completeness Verification

  static func isContainerComplete(_ data: Data, format: PassthroughFormat) -> Bool {
    data.withUnsafeBytes { rawBuffer in
      let bytes = rawBuffer.bindMemory(to: UInt8.self)
      switch format {
      case .jpeg:
        return isCompleteJPEG(bytes)
      case .png:
        return isCompletePNG(bytes)
      case .webp:
        return isCompleteWebP(bytes)
      case .gif:
        return isCompleteGIF(bytes)
      case .heic:
        return isCompleteISOBMFF(bytes)
      }
    }
  }

  private static func isCompleteJPEG(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
    guard bytes.count >= 4, bytes[0] == 0xFF, bytes[1] == 0xD8 else {
      return false
    }
    var offset = 2
    while offset < bytes.count {
      guard bytes[offset] == 0xFF else { return false }
      while offset < bytes.count, bytes[offset] == 0xFF {
        offset += 1
      }
      guard offset < bytes.count else { return false }
      let marker = bytes[offset]
      offset += 1

      if marker == 0xD9 {
        return true
      }
      if marker == 0x00 || marker == 0x01 || marker == 0xD8 || (0xD0...0xD7).contains(marker) {
        continue
      }
      guard offset + 2 <= bytes.count else { return false }
      let segmentLength = (Int(bytes[offset]) << 8) | Int(bytes[offset + 1])
      guard segmentLength >= 2, segmentLength <= bytes.count - offset else {
        return false
      }
      offset += segmentLength

      if marker == 0xDA {
        while offset < bytes.count {
          if bytes[offset] == 0xFF {
            var next = offset + 1
            while next < bytes.count, bytes[next] == 0xFF {
              next += 1
            }
            guard next < bytes.count else { return false }
            let code = bytes[next]
            if code == 0x00 || (0xD0...0xD7).contains(code) {
              offset = next + 1
              continue
            }
            if code == 0xD9 {
              return true
            }
            // Another marker follows (e.g. progressive scan SOS/DHT): resume outer marker loop.
            offset = next - 1
            break
          }
          offset += 1
        }
      }
    }
    return false
  }

  private static func isCompletePNG(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
    let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    guard bytes.count >= 20, bytes.prefix(8).elementsEqual(signature) else {
      return false
    }
    var offset = 8
    while offset + 12 <= bytes.count {
      let chunkLen =
        (UInt64(bytes[offset]) << 24)
        | (UInt64(bytes[offset + 1]) << 16)
        | (UInt64(bytes[offset + 2]) << 8)
        | UInt64(bytes[offset + 3])
      let isIEND =
        bytes[offset + 4] == 0x49
        && bytes[offset + 5] == 0x45
        && bytes[offset + 6] == 0x4E
        && bytes[offset + 7] == 0x44
      guard chunkLen <= UInt64(bytes.count - offset - 12) else {
        return false
      }
      if isIEND {
        return true
      }
      offset += 12 + Int(chunkLen)
    }
    return false
  }

  private static func isCompleteWebP(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
    guard bytes.count >= 12,
      bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46,
      bytes[8] == 0x57, bytes[9] == 0x45, bytes[10] == 0x42, bytes[11] == 0x50
    else {
      return false
    }
    let riffSize =
      UInt64(bytes[4])
      | (UInt64(bytes[5]) << 8)
      | (UInt64(bytes[6]) << 16)
      | (UInt64(bytes[7]) << 24)
    return riffSize <= UInt64(bytes.count - 8)
  }

  private static func isCompleteGIF(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
    guard bytes.count >= 14,
      bytes[0] == 0x47, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x38,
      bytes[4] == 0x37 || bytes[4] == 0x39, bytes[5] == 0x61
    else {
      return false
    }
    return bytes[bytes.count - 1] == 0x3B
  }

  private static func isCompleteISOBMFF(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
    guard bytes.count >= 12 else { return false }
    var offset = 0
    var sawFtyp = false
    var sawMedia = false
    while offset + 8 <= bytes.count {
      let size32 =
        (UInt64(bytes[offset]) << 24)
        | (UInt64(bytes[offset + 1]) << 16)
        | (UInt64(bytes[offset + 2]) << 8)
        | UInt64(bytes[offset + 3])
      let boxType = (bytes[offset + 4], bytes[offset + 5], bytes[offset + 6], bytes[offset + 7])
      let boxSize: UInt64
      if size32 == 0 {
        boxSize = UInt64(bytes.count - offset)
      } else if size32 == 1 {
        guard offset + 16 <= bytes.count else { return false }
        let size64 =
          (UInt64(bytes[offset + 8]) << 56)
          | (UInt64(bytes[offset + 9]) << 48)
          | (UInt64(bytes[offset + 10]) << 40)
          | (UInt64(bytes[offset + 11]) << 32)
          | (UInt64(bytes[offset + 12]) << 24)
          | (UInt64(bytes[offset + 13]) << 16)
          | (UInt64(bytes[offset + 14]) << 8)
          | UInt64(bytes[offset + 15])
        guard size64 >= 16 else { return false }
        boxSize = size64
      } else if size32 >= 8 {
        boxSize = size32
      } else {
        return false
      }
      guard boxSize <= UInt64(bytes.count - offset) else { return false }
      if boxType == (0x66, 0x74, 0x79, 0x70) {
        sawFtyp = true
      } else if boxType == (0x6D, 0x64, 0x61, 0x74) || boxType == (0x6D, 0x65, 0x74, 0x61) {
        sawMedia = true
      }
      offset += Int(boxSize)
    }
    return offset == bytes.count && sawFtyp && sawMedia
  }

  // MARK: - Metadata Filtering & Orientation Geometry

  static func sourceOrientation(from properties: [String: Any]?) -> CGImagePropertyOrientation {
    (properties?[kCGImagePropertyOrientation as String] as? NSNumber)
      .flatMap { CGImagePropertyOrientation(rawValue: $0.uint32Value) } ?? .up
  }

  static func destinationMetadata(
    from sourceProperties: [String: Any]?,
    policy: MetadataPolicy,
    outputFormat: Format,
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

    if case .png = outputFormat,
      let sourcePNG = sourceProperties[kCGImagePropertyPNGDictionary as String] as? [String: Any]
    {
      var descriptivePNG: [String: Any] = [:]
      for (key, value) in sourcePNG where preservedPNGMetadataKeys.contains(key) {
        descriptivePNG[key] = value
      }
      if !descriptivePNG.isEmpty {
        filtered[kCGImagePropertyPNGDictionary as String] = descriptivePNG
      }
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

  static func swapsWidthAndHeight(_ orientation: CGImagePropertyOrientation) -> Bool {
    switch orientation {
    case .leftMirrored, .right, .rightMirrored, .left:
      true
    case .up, .upMirrored, .down, .downMirrored:
      false
    @unknown default:
      false
    }
  }

  static func uprightTransform(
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
