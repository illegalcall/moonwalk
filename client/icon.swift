// cat Sources/MoonwalkClient/Figure.swift icon.swift > X.swift; swift X.swift OUT.xcassets : draws the app icon, the moonwalk figure on silver, in every size.
// It is an asset catalog because macOS puts the 16 and 32 px pictures of an .icns file in a grey frame.
import AppKit
import SwiftUI

let out = CommandLine.arguments[1]
let space = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ hex: Int, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: alpha)
}

func gradient(_ stops: [(CGFloat, CGColor)]) -> CGGradient {
    CGGradient(colorsSpace: space, colors: stops.map(\.1) as CFArray, locations: stops.map(\.0))!
}

/// Fills the inside edge of `path` with `g`, `width` wide.
func rim(_ c: CGContext, _ path: CGPath, _ width: CGFloat, _ g: CGGradient, _ a: CGPoint, _ b: CGPoint) {
    c.saveGState()
    c.addPath(path)
    c.clip()
    c.addPath(path.copy(strokingWithWidth: width * 2, lineCap: .round, lineJoin: .round, miterLimit: 1))
    c.clip()
    c.drawLinearGradient(g, start: a, end: b, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    c.restoreGState()
}

/// Draws in a square of 1024 units with y down.
func draw(_ c: CGContext, pixels n: Int) {
    let small = n <= 32, pixel = 1024 / CGFloat(n)
    // Apple's grid. macOS frames an icon in grey when its shape is not this one, at any size.
    let box = CGRect(x: 100, y: 100, width: 824, height: 824)
    let plate = RoundedRectangle(cornerRadius: box.width * 0.232, style: .continuous).path(in: box).cgPath
    let (corner, end) = (CGPoint(x: box.minX, y: box.minY), CGPoint(x: box.maxX, y: box.maxY))

    if !small {
        c.saveGState()
        c.setShadow(offset: CGSize(width: 0, height: -12 / pixel), blur: 26 / pixel, color: color(0x050B20, 0.34))
        c.addPath(plate)
        c.setFillColor(color(0xDBE1EB))
        c.fillPath()
        c.restoreGState()
    }
    c.saveGState()
    c.addPath(plate)
    c.clip()
    c.drawLinearGradient(gradient([(0, color(0xF7F9FC)), (0.5, color(0xDBE1EB)), (1, color(0xA9B5C9))]),
                         start: corner, end: CGPoint(x: box.minX + box.width * 0.35, y: box.maxY), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    c.restoreGState()
    // Light inside a thin grey line, which keeps the edge visible on a white page.
    let line = max(3, pixel * 0.7)
    if !small { rim(c, plate, line + 7, gradient([(0, color(0xFFFFFF)), (0.45, color(0xFFFFFF, 0.45)), (1, color(0xFFFFFF, 0.9))]), corner, end) }
    rim(c, plate, line, gradient([(0, color(0x8391AB, 0.75)), (1, color(0x66748F, 0.75))]), corner, end)

    // Small pictures get the one-colour figure, larger and heavier.
    let scale: CGFloat = 8.8 * (small ? 1.02 : n == 64 ? 1 : 0.95), weight: CGFloat = n == 16 ? 3 : n == 32 ? 0.9 : 0
    c.saveGState()
    c.translateBy(x: 512, y: 512)
    c.scaleBy(x: scale, y: scale)
    c.translateBy(x: -Figure.middle.x, y: -Figure.middle.y)
    if !small { c.setShadow(offset: CGSize(width: 0, height: -11 / pixel), blur: 24 / pixel, color: color(0x1B2745, 0.4)) }
    c.beginTransparencyLayer(auxiliaryInfo: nil)
    c.setFillColor(color(0xFFFFFF))
    if !small { c.addPath(Figure.socks.cgPath); c.fillPath() }
    c.saveGState()
    let figure = (small ? Figure.flat : Figure.dark).cgPath
    c.addPath(small ? figure.union(figure.copy(strokingWithWidth: weight, lineCap: .round, lineJoin: .round, miterLimit: 1)) : figure)
    c.clip()
    c.drawLinearGradient(gradient([(0, color(0x0B1020)), (1, color(n == 16 ? 0x0F1730 : 0x26345A))]), start: CGPoint(x: 40, y: 10), end: CGPoint(x: 50, y: 92),
                         options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    c.restoreGState()
    if !small { c.addPath(Figure.glove.cgPath); c.fillPath() }
    c.endTransparencyLayer()
    c.restoreGState()
}

let set = out + "/AppIcon.appiconset"
try FileManager.default.createDirectory(atPath: set, withIntermediateDirectories: true)
var images: [[String: String]] = []
for (points, scale) in [16, 32, 128, 256, 512].flatMap({ [($0, 1), ($0, 2)] }) {
    let n = points * scale, name = "\(points)@\(scale)x.png"
    let c = CGContext(data: nil, width: n, height: n, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    c.translateBy(x: 0, y: CGFloat(n))
    c.scaleBy(x: CGFloat(n) / 1024, y: -CGFloat(n) / 1024)
    draw(c, pixels: n)
    let png = NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!
    try png.write(to: URL(filePath: "\(set)/\(name)"))
    images.append(["idiom": "mac", "size": "\(points)x\(points)", "scale": "\(scale)x", "filename": name])
}
let contents: [String: Any] = ["images": images, "info": ["version": 1, "author": "icon.swift"]]
try JSONSerialization.data(withJSONObject: contents).write(to: URL(filePath: set + "/Contents.json"))
