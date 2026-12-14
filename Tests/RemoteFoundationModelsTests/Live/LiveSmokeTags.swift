import CoreGraphics
import Testing

extension Tag {
  @Tag static var liveNetwork: Self
}

func makeLiveSmokeImage() throws -> CGImage {
  let cs = try #require(CGColorSpace(name: CGColorSpace.sRGB))
  let ctx = try #require(
    CGContext(
      data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue,
    ))
  ctx.setFillColor(red: 0.9, green: 0.1, blue: 0.1, alpha: 1.0)
  ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
  return try #require(ctx.makeImage())
}
