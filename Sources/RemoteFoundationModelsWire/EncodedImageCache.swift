package import CoreGraphics
import CryptoKit
import Dispatch
package import Foundation
package import ImageIO
import Synchronization

/// Memory-pressure-aware LRU cache for encoded sRGB JPEGs keyed by content fingerprint
/// and encoding parameters.
package final class EncodedImageCache: Sendable {
    private struct CacheKey: Hashable, Sendable {
        let fingerprint: Data
        let maxLongEdge: Int
        let qualityBits: UInt64
        let orientationRaw: UInt32
    }

    private struct CacheEntry: Sendable {
        let value: EncodedImage
        let byteCost: Int
        var accessTick: UInt64
    }

    private struct State: Sendable {
        var entries: [CacheKey: CacheEntry] = [:]
        var totalBytes: Int = 0
        var tick: UInt64 = 0
    }

    package static let shared = EncodedImageCache()

    private let maxBytes: Int
    private let maxEntries: Int
    private let state = Mutex<State>(State())
    private let pressureSource: (any DispatchSourceMemoryPressure)?

    package init(maxBytes: Int = 64 * 1024 * 1024, maxEntries: Int = 64) {
        self.maxBytes = max(1, maxBytes)
        self.maxEntries = max(1, maxEntries)

        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: DispatchQueue.global(qos: .utility)
        )
        self.pressureSource = source
        source.setEventHandler { [weak self] in
            self?.removeAll()
        }
        source.resume()
    }

    deinit {
        pressureSource?.cancel()
    }

    package var entryCount: Int {
        state.withLock { $0.entries.count }
    }

    package var totalBytes: Int {
        state.withLock { $0.totalBytes }
    }

    package func removeAll() {
        state.withLock { state in
            state.entries.removeAll(keepingCapacity: false)
            state.totalBytes = 0
        }
    }

    package func encodedImage(
        forData data: Data,
        orientation: CGImagePropertyOrientation?,
        encoding: ImageEncoding
    ) throws -> EncodedImage {
        let key = CacheKey(
            fingerprint: Data(SHA256.hash(data: data)),
            maxLongEdge: encoding.maxLongEdge,
            qualityBits: encoding.quality.bitPattern,
            orientationRaw: orientation?.rawValue ?? 0
        )
        if let cached = lookup(key) {
            return cached
        }
        let encoded = try encoding.encode(imageData: data, orientation: orientation)
        store(encoded, for: key)
        return encoded
    }

    package func encodedImage(
        forFileURL url: URL,
        orientation: CGImagePropertyOrientation?,
        encoding: ImageEncoding
    ) throws -> EncodedImage {
        let key = CacheKey(
            fingerprint: fileFingerprint(for: url),
            maxLongEdge: encoding.maxLongEdge,
            qualityBits: encoding.quality.bitPattern,
            orientationRaw: orientation?.rawValue ?? 0
        )
        if let cached = lookup(key) {
            return cached
        }
        let encoded = try encoding.encode(fileURL: url, orientation: orientation)
        store(encoded, for: key)
        return encoded
    }

    package func encodedImage(
        forCGImage cgImage: CGImage,
        orientation: CGImagePropertyOrientation,
        encoding: ImageEncoding
    ) throws -> EncodedImage {
        guard let fingerprint = cgImageFingerprint(cgImage) else {
            return try encoding.encode(cgImage: cgImage, orientation: orientation)
        }
        let key = CacheKey(
            fingerprint: fingerprint,
            maxLongEdge: encoding.maxLongEdge,
            qualityBits: encoding.quality.bitPattern,
            orientationRaw: orientation.rawValue
        )
        if let cached = lookup(key) {
            return cached
        }
        let encoded = try encoding.encode(cgImage: cgImage, orientation: orientation)
        store(encoded, for: key)
        return encoded
    }

    // MARK: - LRU Operations

    private func lookup(_ key: CacheKey) -> EncodedImage? {
        state.withLock { state in
            guard var entry = state.entries[key] else { return nil }
            state.tick &+= 1
            entry.accessTick = state.tick
            state.entries[key] = entry
            return entry.value
        }
    }

    private func store(_ encoded: EncodedImage, for key: CacheKey) {
        let cost = encoded.data.count
        guard cost <= maxBytes else { return }

        state.withLock { state in
            if let existing = state.entries.removeValue(forKey: key) {
                state.totalBytes -= existing.byteCost
            }
            state.tick &+= 1
            state.entries[key] = CacheEntry(value: encoded, byteCost: cost, accessTick: state.tick)
            state.totalBytes += cost

            while state.entries.count > maxEntries || state.totalBytes > maxBytes {
                guard let oldest = state.entries.min(by: { $0.value.accessTick < $1.value.accessTick }) else {
                    break
                }
                state.entries.removeValue(forKey: oldest.key)
                state.totalBytes -= oldest.value.byteCost
            }
        }
    }

    private func fileFingerprint(for url: URL) -> Data {
        var hasher = SHA256()
        hasher.update(data: Data(url.standardizedFileURL.path.utf8))
        if let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) {
            if let size = values.fileSize {
                withUnsafeBytes(of: size) { hasher.update(bufferPointer: $0) }
            }
            if let modified = values.contentModificationDate {
                var ts = modified.timeIntervalSince1970.bitPattern
                withUnsafeBytes(of: &ts) { hasher.update(bufferPointer: $0) }
            }
        }
        return Data(hasher.finalize())
    }

    private func cgImageFingerprint(_ image: CGImage) -> Data? {
        guard let providerData = image.dataProvider?.data else { return nil }
        let bytes = CFDataGetBytePtr(providerData)
        let length = CFDataGetLength(providerData)
        guard let bytes, length > 0 else { return nil }

        var hasher = SHA256()
        var layout = (
            image.width,
            image.height,
            image.bytesPerRow,
            image.bitsPerComponent,
            image.bitsPerPixel,
            image.bitmapInfo.rawValue,
            image.alphaInfo.rawValue,
            image.renderingIntent.rawValue,
            image.shouldInterpolate ? UInt8(1) : UInt8(0),
            image.isMask ? UInt8(1) : UInt8(0)
        )
        withUnsafeBytes(of: &layout) { hasher.update(bufferPointer: $0) }

        if let colorSpace = image.colorSpace {
            var csHeader = (UInt8(1), colorSpace.model.rawValue, colorSpace.numberOfComponents)
            withUnsafeBytes(of: &csHeader) { hasher.update(bufferPointer: $0) }
            if let name = colorSpace.name as String? {
                let utf8 = Data(name.utf8)
                var nameLen = utf8.count
                withUnsafeBytes(of: &nameLen) { hasher.update(bufferPointer: $0) }
                hasher.update(data: utf8)
            } else {
                var zero = 0
                withUnsafeBytes(of: &zero) { hasher.update(bufferPointer: $0) }
            }
            if let icc = colorSpace.copyICCData() as Data? {
                var iccLen = icc.count
                withUnsafeBytes(of: &iccLen) { hasher.update(bufferPointer: $0) }
                hasher.update(data: icc)
            } else {
                var zero = 0
                withUnsafeBytes(of: &zero) { hasher.update(bufferPointer: $0) }
            }
        } else {
            var noneMarker = UInt8(0)
            withUnsafeBytes(of: &noneMarker) { hasher.update(bufferPointer: $0) }
        }

        if let decodePtr = image.decode {
            let componentCount: Int
            if image.isMask {
                componentCount = 1
            } else if let components = image.colorSpace?.numberOfComponents, components > 0 {
                componentCount = components
            } else {
                // Unknown component count for a non-mask image with an explicit decode array: skip caching safely.
                return nil
            }
            let decodeValueCount = componentCount * 2
            var decodeMarker = (UInt8(1), decodeValueCount)
            withUnsafeBytes(of: &decodeMarker) { hasher.update(bufferPointer: $0) }
            hasher.update(
                bufferPointer: UnsafeRawBufferPointer(
                    start: decodePtr,
                    count: decodeValueCount * MemoryLayout<CGFloat>.stride
                )
            )
        } else {
            var noneMarker = UInt8(0)
            withUnsafeBytes(of: &noneMarker) { hasher.update(bufferPointer: $0) }
        }

        hasher.update(bufferPointer: UnsafeRawBufferPointer(start: bytes, count: length))
        return Data(hasher.finalize())
    }
}
