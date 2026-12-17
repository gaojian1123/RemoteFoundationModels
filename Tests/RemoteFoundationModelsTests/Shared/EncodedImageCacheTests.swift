import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import RemoteFoundationModels

@Suite("EncodedImageCache")
struct EncodedImageCacheTests {
  private func makeTestCGImage(width: Int, height: Int) throws -> CGImage {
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
    context.setFillColor(red: 0.9, green: 0.1, blue: 0.1, alpha: 1.0)
    context.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
    context.setFillColor(red: 0.1, green: 0.2, blue: 0.9, alpha: 1.0)
    context.fill(CGRect(x: width / 2, y: 0, width: width / 2, height: height))
    return try #require(context.makeImage())
  }

  private func makeJPEGWithEXIFAndGPS(image: CGImage, orientation: CGImagePropertyOrientation) throws -> Data {
    let data = NSMutableData()
    let dest = try #require(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
    let props: [CFString: Any] = [
      kCGImagePropertyOrientation: orientation.rawValue,
      kCGImagePropertyGPSDictionary: [
        kCGImagePropertyGPSLatitude: 37.3349,
        kCGImagePropertyGPSLongitude: 122.0090,
      ],
      kCGImagePropertyExifDictionary: [
        kCGImagePropertyExifUserComment: "Sensitive EXIF comment"
      ],
    ]
    CGImageDestinationAddImage(dest, image, props as CFDictionary)
    #expect(CGImageDestinationFinalize(dest))
    return data as Data
  }

  @Test("EncodedImageCache serves cache hits and evicts LRU entries under entry and byte limits")
  func cacheHitsAndLRUEviction() throws {
    let cache = EncodedImageCache(maxBytes: 100_000, maxEntries: 2)
    let img1 = try makeTestCGImage(width: 32, height: 32)
    let img2 = try makeTestCGImage(width: 48, height: 32)
    let img3 = try makeTestCGImage(width: 64, height: 32)
    let d1 = try makeJPEGWithEXIFAndGPS(image: img1, orientation: .up)
    let d2 = try makeJPEGWithEXIFAndGPS(image: img2, orientation: .up)
    let d3 = try makeJPEGWithEXIFAndGPS(image: img3, orientation: .up)

    let encoding = ImageEncoding(format: .jpeg(quality: 0.8), maxLongEdge: 512)
    let first = try cache.encodedImage(forData: d1, orientation: nil, encoding: encoding)
    #expect(cache.entryCount == 1)

    // Second lookup is a cache hit
    let hit = try cache.encodedImage(forData: d1, orientation: nil, encoding: encoding)
    #expect(hit == first)
    #expect(cache.entryCount == 1)

    // Fill to capacity (2), touch d1 to make d2 LRU, then insert d3 -> d2 evicted
    _ = try cache.encodedImage(forData: d2, orientation: nil, encoding: encoding)
    #expect(cache.entryCount == 2)
    _ = try cache.encodedImage(forData: d1, orientation: nil, encoding: encoding)
    _ = try cache.encodedImage(forData: d3, orientation: nil, encoding: encoding)
    #expect(cache.entryCount == 2)

    cache.removeAll()
    #expect(cache.entryCount == 0)
  }

  @Test("EncodedImageCache differentiates CGImages sharing identical bytes with different pixel layout or color space")
  func encodedImageCacheDistinguishesPixelLayoutAndColorSpace() throws {
    let sRGB = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let p3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))

    // Identical raw bytes [255, 0, 0, 255]:
    // - noneSkipLast -> RGBA = (255, 0, 0) -> RED
    // - noneSkipFirst -> xRGB = (0, 0, 255) -> BLUE
    let pixelBytes = Data([255, 0, 0, 255])
    let provider1 = try #require(CGDataProvider(data: pixelBytes as CFData))
    let provider2 = try #require(CGDataProvider(data: pixelBytes as CFData))
    let provider3 = try #require(CGDataProvider(data: pixelBytes as CFData))

    let redImage = try #require(
      CGImage(
        width: 1,
        height: 1,
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        bytesPerRow: 4,
        space: sRGB,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
        provider: provider1,
        decode: nil,
        shouldInterpolate: false,
        intent: .defaultIntent,
      ))
    let blueImage = try #require(
      CGImage(
        width: 1,
        height: 1,
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        bytesPerRow: 4,
        space: sRGB,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue),
        provider: provider2,
        decode: nil,
        shouldInterpolate: false,
        intent: .defaultIntent,
      ))
    let p3RedImage = try #require(
      CGImage(
        width: 1,
        height: 1,
        bitsPerComponent: 8,
        bitsPerPixel: 32,
        bytesPerRow: 4,
        space: p3,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
        provider: provider3,
        decode: nil,
        shouldInterpolate: false,
        intent: .defaultIntent,
      ))

    let cache = EncodedImageCache(maxBytes: 1_000_000, maxEntries: 8)
    let encoding = ImageEncoding(format: .jpeg(quality: 0.95), maxLongEdge: 64)

    let encodedRed = try cache.encodedImage(forCGImage: redImage, orientation: .up, encoding: encoding)
    let encodedBlue = try cache.encodedImage(forCGImage: blueImage, orientation: .up, encoding: encoding)
    let encodedP3 = try cache.encodedImage(forCGImage: p3RedImage, orientation: .up, encoding: encoding)

    #expect(cache.entryCount == 3)
    #expect(encodedRed.data != encodedBlue.data)

    // Decode both cached JPEGs into sRGB and verify red vs blue pixels did not collide.
    func singlePixelRGB(_ jpeg: Data) throws -> (UInt8, UInt8, UInt8) {
      let src = try #require(CGImageSourceCreateWithData(jpeg as CFData, nil))
      let img = try #require(CGImageSourceCreateImageAtIndex(src, 0, nil))
      var px = [UInt8](repeating: 0, count: 4)
      let ctx = try #require(
        CGContext(
          data: &px,
          width: 1,
          height: 1,
          bitsPerComponent: 8,
          bytesPerRow: 4,
          space: sRGB,
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
        ))
      ctx.draw(img, in: CGRect(x: 0, y: 0, width: 1, height: 1))
      return (px[0], px[1], px[2])
    }

    let redRGB = try singlePixelRGB(encodedRed.data)
    let blueRGB = try singlePixelRGB(encodedBlue.data)
    let p3RGB = try singlePixelRGB(encodedP3.data)
    #expect(redRGB.0 > 180 && redRGB.2 < 80)
    #expect(blueRGB.2 > 180 && blueRGB.0 < 80)
    #expect(p3RGB.0 > 180)
  }

  @Test("EncodedImageCache safely fingerprints CGImage masks with 2-value decode arrays without over-reading")
  func encodedImageCacheSafelyFingerprintsImageMasks() throws {
    let maskBytes = Data([0x80, 0xFF, 0x00, 0x40])
    let p1 = try #require(CGDataProvider(data: maskBytes as CFData))
    let p2 = try #require(CGDataProvider(data: maskBytes as CFData))
    let normalDecode: [CGFloat] = [0.0, 1.0]
    let invertedDecode: [CGFloat] = [1.0, 0.0]

    let mask1 = try #require(
      normalDecode.withUnsafeBufferPointer { buf in
        CGImage(
          maskWidth: 2,
          height: 2,
          bitsPerComponent: 8,
          bitsPerPixel: 8,
          bytesPerRow: 2,
          provider: p1,
          decode: buf.baseAddress,
          shouldInterpolate: false,
        )
      })
    let mask2 = try #require(
      invertedDecode.withUnsafeBufferPointer { buf in
        CGImage(
          maskWidth: 2,
          height: 2,
          bitsPerComponent: 8,
          bitsPerPixel: 8,
          bytesPerRow: 2,
          provider: p2,
          decode: buf.baseAddress,
          shouldInterpolate: false,
        )
      })
    #expect(mask1.isMask == true)
    #expect(mask1.colorSpace == nil)

    let cache = EncodedImageCache(maxBytes: 1_000_000, maxEntries: 8)
    let encoding = ImageEncoding(format: .jpeg(quality: 0.9), maxLongEdge: 64)
    let encoded1 = try cache.encodedImage(forCGImage: mask1, orientation: .up, encoding: encoding)
    let encoded2 = try cache.encodedImage(forCGImage: mask2, orientation: .up, encoding: encoding)
    #expect(cache.entryCount == 2)
    #expect(!encoded1.data.isEmpty)
    #expect(!encoded2.data.isEmpty)
  }

  @Test("EncodedImageCache isolates entries across format, quality, maxLongEdge, and orientation")
  func isolatesEntriesAcrossImageEncodingPolicies() throws {
    let rawCG = try makeTestCGImage(width: 40, height: 20)
    let sourceJPEG = try makeJPEGWithEXIFAndGPS(image: rawCG, orientation: .up)
    let cache = EncodedImageCache(maxBytes: 2_000_000, maxEntries: 16)

    let jpegHigh = ImageEncoding(format: .jpeg(quality: 0.85), maxLongEdge: 32)
    let jpegLow = ImageEncoding(format: .jpeg(quality: 0.4), maxLongEdge: 32)
    let jpegUnscaled = ImageEncoding(format: .jpeg(quality: 0.85), maxLongEdge: nil)
    let pngScaled = ImageEncoding(format: .png, maxLongEdge: 32)

    let r1 = try cache.encodedImage(forData: sourceJPEG, orientation: nil, encoding: jpegHigh)
    let r2 = try cache.encodedImage(forData: sourceJPEG, orientation: nil, encoding: jpegLow)
    let r3 = try cache.encodedImage(forData: sourceJPEG, orientation: nil, encoding: jpegUnscaled)
    let r4 = try cache.encodedImage(forData: sourceJPEG, orientation: nil, encoding: pngScaled)
    let r5 = try cache.encodedImage(forData: sourceJPEG, orientation: .right, encoding: jpegHigh)

    #expect(cache.entryCount == 5)
    #expect(r1.pixelWidth == 32)
    #expect(r2.mimeType == "image/jpeg")
    #expect(r2.data != r1.data)
    #expect(r3.pixelWidth == 40)
    #expect(r4.mimeType == "image/png")
    #expect(r5.pixelWidth == 16)
    #expect(r5.pixelHeight == 32)
  }

  @Test("EncodedImageCache caches fileURL images with EXIF orientation and throws on missing files")
  func cachesFileURLAndThrowsOnMissingFile() throws {
    let rawCG = try makeTestCGImage(width: 40, height: 20)
    let jpegData = try makeJPEGWithEXIFAndGPS(image: rawCG, orientation: .right)
    let fileURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("rfm-cache-file-\(UUID().uuidString).jpg")
    try jpegData.write(to: fileURL)
    defer { try? FileManager.default.removeItem(at: fileURL) }

    let cache = EncodedImageCache(maxBytes: 1_000_000, maxEntries: 8)
    let encoding = ImageEncoding(format: .jpeg(quality: 0.9), maxLongEdge: 512)

    let first = try cache.encodedImage(forFileURL: fileURL, orientation: nil, encoding: encoding)
    let second = try cache.encodedImage(forFileURL: fileURL, orientation: nil, encoding: encoding)
    #expect(cache.entryCount == 1)
    #expect(first == second)
    #expect(first.pixelWidth == 20)
    #expect(first.pixelHeight == 40)

    let missingURL = FileManager.default.temporaryDirectory
      .appendingPathComponent("rfm-cache-missing-\(UUID().uuidString).jpg")
    #expect(throws: ImageEncodingError.unreadableImageData) {
      _ = try cache.encodedImage(forFileURL: missingURL, orientation: nil, encoding: encoding)
    }
    #expect(cache.entryCount == 1)
  }
}
