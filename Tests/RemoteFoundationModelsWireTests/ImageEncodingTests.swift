import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
import RemoteFoundationModelsWire

@Suite("CoreGraphics/ImageIO ImageEncoding and EncodedImageCache")
struct ImageEncodingTests {
    private func makeTestCGImage(width: Int, height: Int, transparent: Bool = false) throws -> CGImage {
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        let context = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo.rawValue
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
            kCGImagePropertyGPSDictionary: [
                kCGImagePropertyGPSLatitude: 37.3349,
                kCGImagePropertyGPSLongitude: 122.0090,
            ],
            kCGImagePropertyExifDictionary: [
                kCGImagePropertyExifUserComment: "Sensitive EXIF comment",
            ],
        ]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        #expect(CGImageDestinationFinalize(dest))
        return data as Data
    }

    @Test("Downscales to maxLongEdge, bakes EXIF orientation upright, and strips all EXIF and GPS metadata")
    func downscalesRotatesAndStripsMetadata() throws {
        // Source is 400x200 with EXIF orientation .right (90 deg CW -> visual 200x400)
        let rawCG = try makeTestCGImage(width: 400, height: 200)
        let dirtyJPEG = try makeJPEGWithEXIFAndGPS(image: rawCG, orientation: .right)

        let encoding = ImageEncoding(maxLongEdge: 160, quality: 0.8)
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
        let encoding = ImageEncoding(maxLongEdge: 1024, quality: 0.9)
        let encoded = try encoding.encode(cgImage: transparentImage, orientation: .up)

        // Never upscaled
        #expect(encoded.pixelWidth == 40)
        #expect(encoded.pixelHeight == 20)

        // Decode back and verify pixel is near-white (opaque white background)
        let source = try #require(CGImageSourceCreateWithData(encoded.data as CFData, nil))
        let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        var pixel = [UInt8](repeating: 0, count: 4)
        let ctx = try #require(CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.draw(decoded, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        #expect(pixel[0] >= 250 && pixel[1] >= 250 && pixel[2] >= 250)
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

        let encoding = ImageEncoding(maxLongEdge: 512, quality: 0.8)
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

    @Test("File URL with EXIF .right does not double-rotate when orientation override matches or overrides EXIF")
    func fileURLOrientationOverrideDoesNotDoubleRotate() throws {
        // Raw 40x20: left half red, right half blue.
        let rawCG = try makeTestCGImage(width: 40, height: 20)
        let jpegData = try makeJPEGWithEXIFAndGPS(image: rawCG, orientation: .right)

        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("rfm-exif-\(UUID().uuidString).jpg")
        try jpegData.write(to: fileURL)
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let encoding = ImageEncoding(maxLongEdge: 512, quality: 0.95)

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
            let ctx = try #require(CGContext(
                data: &pixels,
                width: img.width,
                height: img.height,
                bitsPerComponent: 8,
                bytesPerRow: img.width * 4,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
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

        let redImage = try #require(CGImage(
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
            intent: .defaultIntent
        ))
        let blueImage = try #require(CGImage(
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
            intent: .defaultIntent
        ))
        let p3RedImage = try #require(CGImage(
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
            intent: .defaultIntent
        ))

        let cache = EncodedImageCache(maxBytes: 1_000_000, maxEntries: 8)
        let encoding = ImageEncoding(maxLongEdge: 64, quality: 0.95)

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
            let ctx = try #require(CGContext(
                data: &px,
                width: 1,
                height: 1,
                bitsPerComponent: 8,
                bytesPerRow: 4,
                space: sRGB,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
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

        let mask1 = try #require(normalDecode.withUnsafeBufferPointer { buf in
            CGImage(
                maskWidth: 2,
                height: 2,
                bitsPerComponent: 8,
                bitsPerPixel: 8,
                bytesPerRow: 2,
                provider: p1,
                decode: buf.baseAddress,
                shouldInterpolate: false
            )
        })
        let mask2 = try #require(invertedDecode.withUnsafeBufferPointer { buf in
            CGImage(
                maskWidth: 2,
                height: 2,
                bitsPerComponent: 8,
                bitsPerPixel: 8,
                bytesPerRow: 2,
                provider: p2,
                decode: buf.baseAddress,
                shouldInterpolate: false
            )
        })
        #expect(mask1.isMask == true)
        #expect(mask1.colorSpace == nil)

        let cache = EncodedImageCache(maxBytes: 1_000_000, maxEntries: 8)
        let encoding = ImageEncoding(maxLongEdge: 64, quality: 0.9)
        let encoded1 = try cache.encodedImage(forCGImage: mask1, orientation: .up, encoding: encoding)
        let encoded2 = try cache.encodedImage(forCGImage: mask2, orientation: .up, encoding: encoding)
        #expect(cache.entryCount == 2)
        #expect(!encoded1.data.isEmpty)
        #expect(!encoded2.data.isEmpty)
    }
}
