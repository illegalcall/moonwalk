// swift bench/contrast.swift PNG X Y W H [light] : the worst glass beside the text in the rect (2x pixels), and the
// contrast of the ink and of 82% ink against it, by WCAG 2 relative luminance. Dark glass has white ink; light glass
// has near-black ink, so its worst glass is the darkest pixel.
import AppKit
let a = CommandLine.arguments
let rep = NSBitmapImageRep(data: try! Data(contentsOf: URL(fileURLWithPath: a[1])))!
let (x, y, w, h) = (Int(a[2])!, Int(a[3])!, Int(a[4])!, Int(a[5])!)
let light = a.count > 6 && a[6] == "light"
func lin(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
func lum(_ c: (Double, Double, Double)) -> Double { 0.2126 * lin(c.0) + 0.7152 * lin(c.1) + 0.0722 * lin(c.2) }
func ratio(_ p: Double, _ q: Double) -> Double { (max(p, q) + 0.05) / (min(p, q) + 0.05) }
var worst = light ? 2.0 : -1.0, glass = (0.0, 0.0, 0.0)
for py in stride(from: y, to: y + h, by: 2) { for px in stride(from: x, to: x + w, by: 2) {
    guard let c = rep.colorAt(x: px, y: py)?.usingColorSpace(.sRGB) else { continue }
    let rgb = (Double(c.redComponent), Double(c.greenComponent), Double(c.blueComponent)), l = lum(rgb)
    if light ? l < worst : l > worst { worst = l; glass = rgb }
}}
let ink = light ? (0.07, 0.086, 0.118) : (1.0, 1.0, 1.0)
let detail = (0.82 * ink.0 + 0.18 * glass.0, 0.82 * ink.1 + 0.18 * glass.1, 0.82 * ink.2 + 0.18 * glass.2)
print(String(format: "glass %.3f (#%02X%02X%02X)  ink %.2f:1  82%% %.2f:1", worst, Int(glass.0 * 255), Int(glass.1 * 255), Int(glass.2 * 255),
             ratio(lum(ink), worst), ratio(lum(detail), worst)))
