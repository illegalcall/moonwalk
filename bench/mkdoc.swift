// Test files for unseen.tsv, drawn offscreen.
//   mkdoc photo OUT.png          400x240 picture: red block top left, blue block bottom right
//   mkdoc chart OUT.png          bar chart of sales by month, no values printed
//   mkdoc pdf OUT.pdf PAGE...    one page per argument, lines split on |
//   mkdoc corners FILE           width, height and the colour (red, blue, other) near each corner: tl tr bl br
import AppKit
import CoreText
let a = CommandLine.arguments
func png(_ w: Int, _ h: Int, _ out: String, _ draw: (CGContext) -> Void) {
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(.white); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    draw(ctx)
    let rep = NSBitmapImageRep(cgImage: ctx.makeImage()!)
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
}
func text(_ ctx: CGContext, _ s: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat) {
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: s, attributes: [.font: NSFont.systemFont(ofSize: size), .foregroundColor: NSColor.black]))
    ctx.textPosition = CGPoint(x: x, y: y); CTLineDraw(line, ctx)
}
switch a[1] {
case "photo":
    // CoreGraphics puts y = 0 at the bottom.
    png(400, 240, a[2]) { c in
        c.setFillColor(CGColor(red: 0.85, green: 0.1, blue: 0.1, alpha: 1)); c.fill(CGRect(x: 0, y: 140, width: 140, height: 100))
        c.setFillColor(CGColor(red: 0.1, green: 0.2, blue: 0.85, alpha: 1)); c.fill(CGRect(x: 260, y: 0, width: 140, height: 100))
        c.setFillColor(CGColor(gray: 0.6, alpha: 1)); c.fill(CGRect(x: 170, y: 90, width: 60, height: 60))
    }
case "chart":
    let data: [(String, CGFloat)] = [("Jan", 41), ("Feb", 55), ("Mar", 78), ("Apr", 92), ("May", 63), ("Jun", 47)]
    png(900, 560, a[2]) { c in
        text(c, "Monthly sales", 360, 510, 30)
        c.setFillColor(CGColor(gray: 0.2, alpha: 1)); c.fill(CGRect(x: 80, y: 80, width: 760, height: 2))
        for (i, (m, v)) in data.enumerated() {
            let x = 110 + CGFloat(i) * 120
            c.setFillColor(CGColor(red: 0.2, green: 0.45, blue: 0.8, alpha: 1)); c.fill(CGRect(x: x, y: 82, width: 70, height: v * 4.4))
            text(c, m, x + 14, 45, 24)
        }
    }
case "pdf":
    let url = URL(fileURLWithPath: a[2]) as CFURL
    var box = CGRect(x: 0, y: 0, width: 612, height: 792)
    let c = CGContext(url, mediaBox: &box, nil)!
    for page in a[3...] {
        c.beginPDFPage(nil)
        var y: CGFloat = 720
        for l in page.split(separator: "|", omittingEmptySubsequences: false) {
            let big = l.hasPrefix("# ")
            text(c, big ? String(l.dropFirst(2)) : String(l), 60, y, big ? 22 : 13)
            y -= big ? 34 : 20
        }
        c.endPDFPage()
    }
    c.closePDF()
case "corners":
    guard let img = NSImage(contentsOfFile: a[2]), let cg = img.cgImage(forProposedRect: nil, context: nil, hints: nil) else { print("unreadable"); exit(1) }
    let rep = NSBitmapImageRep(cgImage: cg)
    let w = rep.pixelsWide, h = rep.pixelsHigh
    func at(_ x: Int, _ y: Int) -> String {
        guard let col = rep.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return "other" }
        return col.redComponent > 0.6 && col.blueComponent < 0.4 ? "red" : col.blueComponent > 0.6 && col.redComponent < 0.4 ? "blue" : "other"
    }
    // NSBitmapImageRep puts y = 0 at the top.
    let (dx, dy) = (w / 10, h / 10)
    print("\(w) \(h) tl=\(at(dx, dy)) tr=\(at(w - dx, dy)) bl=\(at(dx, h - dy)) br=\(at(w - dx, h - dy))")
default:
    print("unknown command"); exit(2)
}
