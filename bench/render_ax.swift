// Draws an ax.snapshot JSON as a 1440x900 window screenshot: render_ax SNAPSHOT.json OUT.png
import AppKit
let args = CommandLine.arguments
let snap = try! JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: args[1]))) as! [String: Any]
let W = 1440, H = 900
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: W, pixelsHigh: H, bitsPerSample: 8, samplesPerPixel: 4,
                           hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
func fill(_ r: NSRect, _ c: NSColor) { c.setFill(); NSBezierPath(roundedRect: r, xRadius: 5, yRadius: 5).fill() }
func text(_ s: String, _ p: NSPoint, _ size: CGFloat) {
    (s as NSString).draw(at: p, withAttributes: [.font: NSFont.systemFont(ofSize: size), .foregroundColor: NSColor.black])
}
fill(NSRect(x: 0, y: 0, width: W, height: H), .white)
text("\(snap["app"] ?? "")  \(snap["window"] ?? "")", NSPoint(x: 620, y: H - 45), 15)
for e in snap["elements"] as! [[String: Any]] {
    guard let f = e["frame"] as? [Double], f.count == 4 else { continue }
    let r = NSRect(x: f[0], y: Double(H) - f[1] - f[3], width: f[2], height: f[3])
    let role = e["role"] as? String ?? ""
    fill(r, role.contains("Text") ? NSColor(white: 0.97, alpha: 1) : NSColor(white: 0.88, alpha: 1))
    text(e["name"] as? String ?? "", NSPoint(x: r.minX + 4, y: r.midY - 8), 12)
}
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: args[2]))
