import CoreGraphics
import ScreenCaptureKit

/// Mean relative luminance (0 to 1) of what shows under `rect`, in global top-left points, without this app's floating
/// parts: a picture 16 pixels wide. Nil when the screen cannot be read.
func backdropLuminance(_ rect: CGRect) async -> Double? {
    guard mayReachOutside, rect.width >= 1, rect.height >= 1,
          let content = try? await screenContent(),
          let display = content.displays.first(where: { $0.frame.contains(CGPoint(x: rect.midX, y: rect.midY)) }) else { return nil }
    let cfg = SCStreamConfiguration()
    cfg.sourceRect = rect.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
    cfg.width = 16
    cfg.height = max(4, Int((16 * rect.height / rect.width).rounded()))
    cfg.showsCursor = false
    guard let image = try? await SCScreenshotManager.captureImage(contentFilter: captureFilter(content, display: display), configuration: cfg)
    else { return nil }
    return meanLuminance(image)
}

/// WCAG relative luminance averaged over the pixels of `image`.
func meanLuminance(_ image: CGImage) -> Double {
    let w = image.width, h = image.height
    var px = [UInt8](repeating: 0, count: w * h * 4)
    guard let ctx = CGContext(data: &px, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return 0 }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    func lin(_ v: UInt8) -> Double { let c = Double(v) / 255; return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
    var sum = 0.0
    for i in stride(from: 0, to: px.count, by: 4) { sum += 0.2126 * lin(px[i]) + 0.7152 * lin(px[i + 1]) + 0.0722 * lin(px[i + 2]) }
    return sum / Double(max(1, w * h))
}
