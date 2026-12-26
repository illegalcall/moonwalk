import AppKit
import SwiftUI

/// Text sizes a shape can ask for.
public enum TextSize: String, Sendable {
    case small, normal, large, huge
    var scale: CGFloat { switch self { case .small: 0.75; case .normal: 1; case .large: 1.4; case .huge: 2 } }
}

/// The text scale after `size`, a TextSize or "larger" or "smaller" than `scale`.
func textScale(_ size: String, from scale: CGFloat) -> CGFloat {
    let step = 1.35
    switch size {
    case "larger": return min(scale * step, 3)
    case "smaller": return max(scale / step, 0.6)
    default: return TextSize(rawValue: size)?.scale ?? scale
    }
}

/// Something the model points out on screen. Frames and points are main-display points, top-left origin.
public struct OverlayShape: Equatable, Sendable {
    public enum Kind: String, Sendable { case highlight, ring, arrow, callout, pill, path, label }
    public var kind: Kind
    public var frame: CGRect
    /// Start of an arrow, or anchor point a `pill` leader line points to.
    public var from: CGPoint?
    public var text = ""
    /// Second line of a `.pill` or `.callout`; with it, or a newline in `text`, the shape is drawn as a title card.
    public var subtitle = ""
    public var color = "#3b82f6"
    /// Freehand/curved ink points for `.path` (main-display points, top-left origin).
    public var points: [CGPoint] = []
    /// Catmull-Rom curve smoothing for `.path`.
    public var smooth = true
    /// Close `.path` back to its first point.
    public var closed = false
    /// Stroke width for `.path` (points).
    public var lineWidth: CGFloat = 3
    /// Soft colored glow on `.path` and `.pill` leader lines.
    public var glow = true
    /// Nil uses the size the user last asked for.
    public var size: TextSize?
    /// Stays when a new set of drawings replaces the others.
    public var keep = false
    /// Moves with what is under it, and goes when that does.
    var follow = true
    /// The `screen.still` the coordinates were read from; nil when they are where things are now.
    var still: String?
    var element: Target?
    /// Names the drawing in messages with the server; the overlay sets it when the shape has no name.
    var id = ""
    /// `id` is a name from the server: the drawing stays in sight until it is changed or removed by it.
    var named = false
    /// The fields that differ from the drawing of that name; nil for a new drawing.
    var changed: Set<String>?
    /// What the follower knows the thing under the drawing by; new when the drawing gets a new place.
    var thing = ""

    public init(
        kind: Kind,
        frame: CGRect = .zero,
        from: CGPoint? = nil,
        text: String = "",
        subtitle: String = "",
        color: String = "#3b82f6",
        points: [CGPoint] = [],
        smooth: Bool = true,
        closed: Bool = false,
        lineWidth: CGFloat = 3,
        glow: Bool = true,
        size: TextSize? = nil
    ) {
        self.kind = kind
        self.frame = frame
        self.from = from
        self.text = text
        self.subtitle = subtitle
        self.color = color
        self.points = points
        self.smooth = smooth
        self.closed = closed
        self.lineWidth = lineWidth
        self.glow = glow
        self.size = size
    }
}

extension OverlayShape {
    /// The part of the screen the shape is about.
    var region: CGRect {
        guard kind == .path, !points.isEmpty else { return frame }
        return smoothPath(points: points, smooth: smooth, closed: closed).boundingBoxOfPath
    }

    /// What the drawing is tied to: the inside of a closed outline, else the area pointed at. Nil when it stays put.
    var followed: CGPath? {
        guard follow else { return nil }
        if kind == .path, closed { return smoothPath(points: points, smooth: smooth, closed: true) }
        if !region.isNull, region.width > 0 || region.height > 0 { return CGPath(rect: region, transform: nil) }
        return kind == .label ? nil : CGPath(rect: CGRect(origin: anchor, size: .zero), transform: nil)
    }

    func moved(_ m: CGAffineTransform) -> OverlayShape {
        guard m != .identity else { return self }
        var s = self
        (s.frame, s.from, s.points) = (frame.applying(m), from?.applying(m), points.map { $0.applying(m) })
        return s
    }

    /// Title and subtitle of a card: the subtitle field, else the lines after the first in `text`. Nil for a one-line
    /// pill or callout, which keeps its compact look.
    var cardLines: (title: String, subtitle: String)? {
        guard kind == .pill || kind == .callout else { return nil }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: true).map { $0.trimmingCharacters(in: .whitespaces) }
        let sub = subtitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let title = lines.first, !sub.isEmpty || lines.count > 1 else { return nil }
        return (title, sub.isEmpty ? lines.dropFirst().joined(separator: lines.contains { $0.hasPrefix("- ") || $0.hasPrefix("* ") } ? "\n" : " ") : sub)
    }
}

public enum OverlayEvent: Equatable, Sendable {
    /// The agent is about to do this; `name` is the target element's.
    case act(Action, name: String?)
    /// Replaces the annotations on screen that are not kept. Annotations stay until they are closed, cleared or replaced;
    /// `ms` is unused.
    case annotate([OverlayShape], ms: Int)
    /// Adds shapes to the annotations on screen.
    case annotateAppend([OverlayShape], ms: Int)
    /// What the display shows where the next annotations go.
    case under(Detail)
    /// Lights the edge of this display or window for half a second.
    case look(CGRect)
    /// Sets the text size of all drawings, now and later: a TextSize, "larger" or "smaller".
    case textSize(String)
    /// Marks the drawings with these ids as kept.
    case keep([String])
    /// Removes the drawings with these ids.
    case remove([String])
    /// Removes the drawings that are not kept.
    case clear
    case clearAll
}

private func jsonDouble(_ v: Any?) -> Double? {
    guard let v else { return nil }
    if let n = v as? NSNumber {
        if CFGetTypeID(n) == CFBooleanGetTypeID() { return nil }
        let d = n.doubleValue
        return d.isFinite ? d : nil
    }
    if let d = v as? Double, d.isFinite { return d }
    if let i = v as? Int { return Double(i) }
    if let c = v as? CGFloat, c.isFinite { return Double(c) }
    return nil
}

private func jsonDoubles(_ v: Any?) -> [Double]? {
    guard let arr = v as? [Any] else { return nil }
    var out: [Double] = []
    out.reserveCapacity(arr.count)
    for el in arr {
        guard let d = jsonDouble(el) else { return nil }
        out.append(d)
    }
    return out
}

private func jsonPoints(_ v: Any?) -> [CGPoint]? {
    guard let arr = v as? [Any] else { return nil }
    var out: [CGPoint] = []
    out.reserveCapacity(arr.count)
    for item in arr {
        guard let pair = jsonDoubles(item), pair.count == 2 else { return nil }
        out.append(CGPoint(x: pair[0], y: pair[1]))
    }
    return out
}

/// Shapes of an `overlay.annotate` message. `resolve` finds the frame of a target; a shape without valid geometry is dropped.
func overlayShapes(_ obj: [String: Any], resolve: (Target) -> CGRect?) -> [OverlayShape] {
    (obj["shapes"] as? [[String: Any]] ?? []).prefix(32).compactMap { d in
        guard let kind = (d["kind"] as? String).flatMap(OverlayShape.Kind.init) else { return nil }
        let rawText = String((d["text"] as? String ?? "").prefix(300))
        let subtitle = String((d["subtitle"] as? String ?? "").prefix(300))
        let from = jsonDoubles(d["from"]).flatMap { $0.count == 2 ? CGPoint(x: $0[0], y: $0[1]) : nil }
        let smooth = (d["smooth"] as? Bool) ?? true
        let closed = (d["closed"] as? Bool) ?? false
        let width = CGFloat(min(max(jsonDouble(d["width"]) ?? 3.0, 1.0), 24.0))
        let glow = (d["glow"] as? Bool) ?? true
        let size = (d["size"] as? String).flatMap(TextSize.init)
        func with(_ s: OverlayShape, element: Target? = nil) -> OverlayShape {
            var s = s
            (s.keep, s.follow, s.element) = (d["keep"] as? Bool == true, d["follow"] as? Bool != false, element)
            s.still = element == nil ? obj["still"] as? String : nil
            if let name = d["name"] as? String, !name.isEmpty {
                (s.id, s.named, s.keep, s.changed) = (name, true, true, (d["changed"] as? [String]).map(Set.init))
            }
            return s
        }

        if kind == .path {
            guard let pts = jsonPoints(d["points"]), pts.count >= 2 else { return nil }
            let xs = pts.map(\.x), ys = pts.map(\.y)
            let bounds = CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
            let color = d["color"] as? String ?? "#38bdf8"
            return with(OverlayShape(kind: .path, frame: bounds, from: from, text: rawText, color: color,
                                     points: pts, smooth: smooth, closed: closed, lineWidth: width, glow: glow, size: size))
        }

        var frame: CGRect?, element: Target?
        if let t = d["target"], let json = try? JSONSerialization.data(withJSONObject: t, options: .fragmentsAllowed),
           let target = try? JSONDecoder().decode(Target.self, from: json) {
            (frame, element) = (resolve(target), target)
        } else if let f = jsonDoubles(d["frame"]), f.count == 4, f[2] >= 0, f[3] >= 0 {
            frame = CGRect(x: f[0], y: f[1], width: f[2], height: f[3])
        } else if kind == .pill || kind == .label, let from {
            frame = CGRect(origin: from, size: .zero)
        }
        guard let frame else { return nil }

        if (kind == .pill || kind == .label), rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return nil
        }

        let defaultColor: String = switch kind {
        case .pill, .path: "#38bdf8"
        case .label: "#ffffff"
        case .highlight, .ring, .arrow, .callout: "#3b82f6"
        }
        let color = d["color"] as? String ?? defaultColor
        return with(OverlayShape(kind: kind, frame: frame, from: from, text: rawText, subtitle: subtitle, color: color,
                                 smooth: smooth, closed: closed, lineWidth: width, glow: glow, size: size), element: element)
    }
}

/// What the agent cursor says while it does `action`.
func caption(_ action: Action, name: String?) -> String {
    let name = name.map { $0.count > 40 ? $0.prefix(39) + "…" : $0 } ?? ""
    switch action {
    case .move: return name
    case .turn: return "Turn"
    case .click(_, let button, let count):
        let verb = button == .right ? "Right-click" : count == 2 ? "Double-click" : "Click"
        return name.isEmpty ? verb : "\(verb) \(name)"
    case .drag: return name.isEmpty ? "Drag" : "Drag \(name)"
    case .scroll: return "Scroll"
    case .type: return "Typing"
    case .key: return "Press keys"
    case .hold(let h): return h.point == nil ? "Hold keys" : "Press and hold"
    case .wait: return "Waiting"
    case .openApp(let app): return "Open \(app)"
    case .dropFiles(let files, _): return "Drop " + (files.count == 1 ? files[0].lastPathComponent : "\(files.count) files")
    case .shortcut(let s): return s.rawValue.replacingOccurrences(of: "_", with: " ").capitalized
    case .find(let text): return "Find \(text)"
    case .zoom(let z, _): return z == .reset ? "Reset zoom" : "Zoom \(z.rawValue)"
    case .screenshot: return "Screenshot"
    case .openURL(let url, _): return "Open \(url.isFileURL ? url.lastPathComponent : url.host ?? "link")"
    case .switchScreen: return "Switch screen"
    case .moveWindow: return "Move window"
    case .live: return "Live"
    case .moveMic: return "Move the mic"
    case .drawPath: return "Draw"
    case .clipboardPaste: return "Paste"
    }
}

/// Path of the agent cursor: a shallow arc with a minimum-jerk speed profile, so it starts and ends at rest.
struct Glide {
    let from, to, control: CGPoint
    let duration: Double

    init(from: CGPoint, to: CGPoint, reduceMotion: Bool = false) {
        (self.from, self.to) = (from, to)
        let (dx, dy) = (to.x - from.x, to.y - from.y)
        let d = hypot(dx, dy)
        duration = reduceMotion || d < 2 ? 0 : min(0.4, 0.14 + d * 0.0002)
        // Bends toward the top of the screen by a tenth of the distance.
        let bend = min(d * 0.1, 80) * (dx >= 0 ? 1 : -1)
        control = d < 2 ? to : CGPoint(x: (from.x + to.x) / 2 + dy / d * bend, y: (from.y + to.y) / 2 - dx / d * bend)
    }

    static func ease(_ t: Double) -> Double { t * t * t * (t * (6 * t - 15) + 10) }

    /// Position at `t` in 0...1 of the duration.
    func point(_ t: Double) -> CGPoint {
        let s = Self.ease(min(1, max(0, t))), r = 1 - s
        return CGPoint(x: r * r * from.x + 2 * r * s * control.x + s * s * to.x,
                       y: r * r * from.y + 2 * r * s * control.y + s * s * to.y)
    }
}

/// Where a display shows something, in cells of 4 points, so that a drawing can keep off it.
public struct Detail: Equatable, Sendable {
    let display: CGRect
    private static let cell: CGFloat = 4
    private let cols: Int, rows: Int
    /// How many cells above and left of each corner show something.
    private var sums: [Int32]

    /// A cell shows something when its luma goes up and down again, as in text. The edge between two plain areas, such as that
    /// of a window, and hairlines do not count.
    init?(_ b: CVPixelBuffer, display: CGRect) {
        guard CVPixelBufferIsPlanar(b), CVPixelBufferLockBaseAddress(b, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        let w = CVPixelBufferGetWidthOfPlane(b, 0), h = CVPixelBufferGetHeightOfPlane(b, 0), row = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
        guard let luma = CVPixelBufferGetBaseAddressOfPlane(b, 0)?.assumingMemoryBound(to: UInt8.self), display.width > 0, display.height > 0 else { return nil }
        (self.display, cols, rows) = (display, Int(display.width / Self.cell), Int(display.height / Self.cell))
        sums = [Int32](repeating: 0, count: (cols + 1) * (rows + 1))
        let step = max(1, Int(CGFloat(w) / display.width))
        /// How much the luma goes back and forth on the `n` steps from `i`.
        func waves(_ i: Int, _ by: Int, _ n: Int) -> Int {
            var (way, last) = (0, Int(luma[i]))
            for k in stride(from: 1, through: n, by: 1) { let v = Int(luma[i + k * by]); (way, last) = (way + abs(v - last), v) }
            return way - abs(last - Int(luma[i]))
        }
        for y in 0..<rows {
            let top = y * h / rows, down = (min(h - 1, (y + 1) * h / rows) - top) / step
            for x in 0..<cols {
                let left = x * w / cols, along = (min(w - 1, (x + 1) * w / cols) - left) / step
                let full = waves(top * row + left, step, along) > 112 || waves((top + down / 2 * step) * row + left, step, along) > 112
                    || waves(top * row + left + along / 2 * step, step * row, down) > 112
                let i = (y + 1) * (cols + 1) + x + 1
                sums[i] = sums[i - 1] + sums[i - cols - 1] - sums[i - cols - 2] + (full ? 1 : 0)
            }
        }
    }

    /// Whether nothing is shown in `r`.
    func free(_ r: CGRect) -> Bool {
        let c = r.intersection(display).offsetBy(dx: -display.minX, dy: -display.minY)
        guard !c.isNull else { return true }
        let x0 = Int(c.minX / Self.cell), y0 = Int(c.minY / Self.cell)
        let x1 = max(x0, min(cols, Int((c.maxX / Self.cell).rounded(.up)))), y1 = max(y0, min(rows, Int((c.maxY / Self.cell).rounded(.up))))
        return sums[y1 * (cols + 1) + x1] - sums[y0 * (cols + 1) + x1] - sums[y1 * (cols + 1) + x0] + sums[y0 * (cols + 1) + x0] == 0
    }
}

/// Whether a text at `r` reads as beside `thing`.
private func onRow(_ r: CGRect, of thing: CGRect) -> Bool { (thing.minY - 6...thing.maxY + 6).contains(r.midY) }

/// Where a text of `size` goes and where its arrow lands.
///
/// `target` is the thing being explained. When it has a size, the arrow lands just outside its edge, and `from`, when it
/// lies outside the target, is where the model wants the card: the card is centered there if that is clear, else at the
/// nearest clear spot around it. Without such a `from`, the card goes `gap` beside the target's right, left, top or
/// bottom edge. When `target` has no size, `from` (or its origin) is the point the arrow lands on.
/// The card keeps `clearance` off the target and 8 pt off `occupied`, and stays inside `bounds`. When a place is free close
/// by, it also covers nothing `under` it, and its way to the target crosses nothing there. From the place the
/// model wants, it may cross what else is marked, but none of the other `texts`. A text without a line (`lined`) stands on the
/// target's row first.
func placeLabel(_ size: CGSize, target: CGRect, from: CGPoint?, occupied: [CGRect], in bounds: CGRect,
                gap: CGFloat = 48, clearance: CGFloat = 20, under: Detail? = nil, texts: [CGRect] = [], lined: Bool = true) -> (rect: CGRect, tip: CGPoint) {
    let margin: CGFloat = 12
    let inner = bounds.width > size.width + margin * 2 && bounds.height > size.height + margin * 2
        ? bounds.insetBy(dx: margin, dy: margin) : bounds
    func centered(_ c: CGPoint) -> CGRect {
        CGRect(x: min(max(c.x - size.width / 2, inner.minX), max(inner.minX, inner.maxX - size.width)),
               y: min(max(c.y - size.height / 2, inner.minY), max(inner.minY, inner.maxY - size.height)),
               width: size.width, height: size.height)
    }
    let sized = target.width > 0 || target.height > 0
    let point = sized ? nil : (from ?? target.origin)
    let goal = point.map { CGRect(origin: $0, size: .zero) } ?? target
    let keepOff = point.map { CGRect(x: $0.x - 6, y: $0.y - 6, width: 12, height: 12) } ?? target.insetBy(dx: -clearance, dy: -clearance)
    let avoid = occupied.map { $0.insetBy(dx: -8, dy: -8) } + [keepOff]
    func overlap(_ r: CGRect) -> CGFloat {
        avoid.reduce(0) { sum, a in let hit = a.intersection(r); return hit.isNull ? sum : sum + hit.width * hit.height }
    }

    func tip(_ r: CGRect) -> CGPoint { point ?? arrowTip(toward: target, from: CGPoint(x: r.midX, y: r.midY)) }
    /// Whether `r` covers nothing.
    func free(_ r: CGRect) -> Bool { overlap(r) == 0 && under?.free(r.insetBy(dx: -8, dy: -4)) != false }
    /// Whether the way from `r` to the target is free, up to `near` before it, also of `things`.
    func open(_ r: CGRect, _ near: CGFloat, _ things: [CGRect]) -> Bool {
        let to = tip(r), c = CGPoint(x: r.midX, y: r.midY), d = hypot(to.x - c.x, to.y - c.y)
        return !stride(from: 0, through: d, by: 3).contains { t in
            let p = CGPoint(x: c.x + (to.x - c.x) * t / d, y: c.y + (to.y - c.y) * t / d), box = CGRect(x: p.x - 3, y: p.y - 3, width: 6, height: 6)
            return !r.intersects(box) && !goal.insetBy(dx: -near, dy: -near).contains(p) && (under?.free(box) == false || things.contains { $0.intersects(box) })
        }
    }
    /// Whether something above or below the target is beside `r`, at most `by` away, so that `r` could be read as about that.
    func astray(_ r: CGRect, _ by: CGFloat = 10_000) -> Bool {
        let beside = r.insetBy(dx: -by, dy: 0).intersection(CGRect(x: goal.minX, y: r.minY, width: goal.width, height: r.height))
        return !onRow(r, of: goal) && !beside.isNull && (under?.free(beside) == false || occupied.contains { $0.intersects(beside) })
    }

    var spots: [CGRect] = []
    /// Spots further along the target's row, then those a little above or below its middle.
    func row(_ c: CGPoint, _ step: CGFloat) -> [CGRect] {
        [0, -0.25, 0.25, -0.5, 0.5].flatMap { dy in (0...10).map { centered(CGPoint(x: c.x + CGFloat($0) * step, y: c.y + dy * target.height)) } }
    }
    if sized, let from, !target.contains(from) {
        spots.append(centered(from))
        if target.minY <= from.y, from.y <= target.maxY {  // beside its row of a list a label stays on the row
            for k in 1...10 { spots.append(centered(CGPoint(x: from.x + CGFloat(k) * 24, y: from.y))) }
        }
        for ring in 1...10 {
            for k in 0..<8 {
                let a = CGFloat(k) * .pi / 4, r = CGFloat(ring) * 24
                spots.append(centered(CGPoint(x: from.x + cos(a) * r, y: from.y + sin(a) * r)))
            }
        }
    }
    let sides = [CGPoint(x: goal.maxX + gap + size.width / 2, y: goal.midY), CGPoint(x: goal.minX - gap - size.width / 2, y: goal.midY),
                 CGPoint(x: goal.midX, y: goal.minY - gap - size.height / 2), CGPoint(x: goal.midX, y: goal.maxY + gap + size.height / 2)]
    for slide: CGFloat in [0, 1, -1, 2, -2, 3, -3] {
        for (i, c) in sides.enumerated() {  // slid along the side when the spot is taken
            let along = i < 2 ? CGPoint(x: 0, y: slide * (size.height + 12)) : CGPoint(x: slide * (size.width / 2 + 12), y: 0)
            spots.append(centered(CGPoint(x: c.x + along.x, y: c.y + along.y)))
        }
    }
    /// The free spot nearest the target on a grid over the display, for a crowded target.
    func nearest(_ good: (CGRect) -> Bool) -> CGRect? {
        let step: CGFloat = 24
        var best: (rect: CGRect, d: CGFloat)?
        for y in stride(from: inner.minY, through: inner.maxY - size.height, by: step) {
            for x in stride(from: inner.minX, through: inner.maxX - size.width, by: step) {
                let r = CGRect(x: x, y: y, width: size.width, height: size.height)
                let d = hypot(r.midX - goal.midX, r.midY - goal.midY)
                if d < best?.d ?? .infinity, good(r) { best = (r, d) }
            }
        }
        return best?.rect
    }
    let along = row(sides[0], 24) + row(sides[1], -24)
    /// The first place that is good, else the nearest, at most `far` from the target.
    func find(_ far: CGFloat, _ good: (CGRect) -> Bool) -> CGRect? {
        func fits(_ r: CGRect) -> Bool { free(r) && goal.insetBy(dx: -far, dy: -far).intersects(r) && good(r) }
        return (spots + along).first(where: fits) ?? nearest(fits)
    }
    func clear() -> CGRect? {
        guard under != nil else { return nil }
        if sized, let from, !target.contains(from), free(spots[0]), open(spots[0], 12, texts), !astray(spots[0]) { return spots[0] }
        let close: CGFloat = lined ? 90 : 48
        return (lined ? nil : find(240) { onRow($0, of: goal) && open($0, 4, occupied) })
            ?? find(close) { open($0, 4, occupied) && !astray($0) } ?? find(close) { open($0, 12, occupied) && !astray($0) } ?? find(240) { onRow($0, of: goal) }
            ?? find(240) { open($0, 12, occupied) && !astray($0, 100) } ?? find(240) { open($0, 12, occupied) }
    }
    let rect = clear() ?? spots.first { overlap($0) == 0 } ?? nearest { overlap($0) == 0 } ?? spots.min { overlap($0) < overlap($1) }!
    return (rect, tip(rect))
}

/// Angled leader line from the edge of `pillRect` to `anchor`. Returns nil if `anchor` lies inside `pillRect`.
func pillLeaderPath(from pillRect: CGRect, to anchor: CGPoint) -> CGPath? {
    guard !pillRect.insetBy(dx: -2, dy: -2).contains(anchor) else { return nil }
    let c = CGPoint(x: pillRect.midX, y: pillRect.midY)
    let dx = anchor.x - c.x, dy = anchor.y - c.y
    let d = hypot(dx, dy)
    guard d > 2 else { return nil }
    let ux = dx / d, uy = dy / d
    let halfW = pillRect.width / 2 + 1
    let halfH = pillRect.height / 2 + 1
    let tx = abs(ux) > 0.0001 ? halfW / abs(ux) : .greatestFiniteMagnitude
    let ty = abs(uy) > 0.0001 ? halfH / abs(uy) : .greatestFiniteMagnitude
    let t = min(tx, ty, d)
    let start = CGPoint(x: c.x + ux * t, y: c.y + uy * t)
    let p = CGMutablePath()
    p.move(to: start)
    p.addLine(to: anchor)
    return p
}

/// Card look: dark ink on an off-white card, legible over dark apps and light whiteboards.
enum CardMetrics {
    static func titleFont(_ scale: CGFloat) -> NSFont { .systemFont(ofSize: 24 * scale, weight: .semibold) }
    static func subtitleFont(_ scale: CGFloat) -> NSFont { .systemFont(ofSize: 20 * scale, weight: .regular) }
    static let maxTextWidth: CGFloat = 460, padX: CGFloat = 16, padY: CGFloat = 12, gap: CGFloat = 4
    static let closeSize: CGFloat = 22, closeInset: CGFloat = 7
    static let arrowColor = "#38bdf8", arrowWidth: CGFloat = 3, headLength: CGFloat = 13
}

/// The card's close button, inside its top-right corner.
func cardCloseRect(_ card: CGRect) -> CGRect {
    let size = CardMetrics.closeSize
    return CGRect(x: (card.maxX - CardMetrics.closeInset - size).rounded(), y: (card.minY + CardMetrics.closeInset).rounded(),
                  width: size, height: size)
}

/// Where an arrow aimed at `target` from `p` lands: `target` itself when it is a point, else just outside its edge.
func arrowTip(toward target: CGRect, from p: CGPoint, gap: CGFloat = 5) -> CGPoint {
    let c = CGPoint(x: target.midX, y: target.midY)
    let dx = p.x - c.x, dy = p.y - c.y, d = hypot(dx, dy)
    guard target.width > 0 || target.height > 0, d > 0.5 else { return c }
    let ux = dx / d, uy = dy / d
    let tx = abs(ux) > 0.0001 ? target.width / 2 / abs(ux) : .greatestFiniteMagnitude
    let ty = abs(uy) > 0.0001 ? target.height / 2 / abs(uy) : .greatestFiniteMagnitude
    let t = min(min(tx, ty) + gap, d)
    return CGPoint(x: c.x + ux * t, y: c.y + uy * t)
}

/// Shaft from the edge of `card` to `tip` with an open V head at `tip`. Nil when `tip` is under the card.
func cardArrowPath(from card: CGRect, to tip: CGPoint, head: CGFloat = CardMetrics.headLength) -> CGPath? {
    guard let shaft = pillLeaderPath(from: card, to: tip) else { return nil }
    let start = shaftStart(shaft)
    let d = hypot(tip.x - start.x, tip.y - start.y)
    guard d > 4 else { return nil }
    let ux = (tip.x - start.x) / d, uy = (tip.y - start.y) / d
    let p = CGMutablePath()
    p.move(to: start)
    p.addLine(to: tip)
    let spread: CGFloat = 0.5  // about 27° each side
    for side in [CGFloat(1), -1] {
        let bx = -ux * cos(spread) + side * -uy * sin(spread), by = -uy * cos(spread) + side * ux * sin(spread)
        p.move(to: CGPoint(x: tip.x + bx * min(head, d * 0.6), y: tip.y + by * min(head, d * 0.6)))
        p.addLine(to: tip)
    }
    return p
}

private func shaftStart(_ path: CGPath) -> CGPoint {
    var start = CGPoint.zero
    path.applyWithBlock { el in if el.pointee.type == .moveToPoint { start = el.pointee.points[0] } }
    return start
}

/// Smooth Catmull-Rom → cubic Bezier `CGPath` (or straight polyline when `smooth == false` or 2 points).
func smoothPath(points: [CGPoint], smooth: Bool = true, closed: Bool = false) -> CGPath {
    let p = CGMutablePath()
    let n = points.count
    guard n >= 2 else { return p }
    p.move(to: points[0])
    if !smooth || n == 2 {
        for i in 1..<n { p.addLine(to: points[i]) }
        if closed { p.closeSubpath() }
        return p
    }
    let segments = closed ? n : n - 1
    for i in 0..<segments {
        let p0 = closed ? points[(i - 1 + n) % n] : points[max(0, i - 1)]
        let p1 = points[i]
        let p2 = points[(i + 1) % n]
        let p3 = closed ? points[(i + 2) % n] : points[min(n - 1, i + 2)]
        let cp1 = CGPoint(x: p1.x + (p2.x - p0.x) / 6.0, y: p1.y + (p2.y - p0.y) / 6.0)
        let cp2 = CGPoint(x: p2.x - (p3.x - p1.x) / 6.0, y: p2.y - (p3.y - p1.y) / 6.0)
        p.addCurve(to: p2, control1: cp1, control2: cp2)
    }
    if closed { p.closeSubpath() }
    return p
}

/// Shaft and head of an arrow that stops at the edge of `target`.
func arrowPath(from: CGPoint, to target: CGRect) -> CGPath {
    let c = CGPoint(x: target.midX, y: target.midY)
    let d = max(hypot(c.x - from.x, c.y - from.y), 0.001)
    let (ux, uy) = ((c.x - from.x) / d, (c.y - from.y) / d)
    let inset = min(target.width / 2 / max(abs(ux), 0.001), target.height / 2 / max(abs(uy), 0.001)) + 6
    let tip = CGPoint(x: c.x - ux * min(inset, d), y: c.y - uy * min(inset, d))
    let p = CGMutablePath()
    p.move(to: from)
    p.addLine(to: tip)
    for side in [1.0, -1.0] {
        p.move(to: tip)
        p.addLine(to: CGPoint(x: tip.x - ux * 14 + uy * 8 * side, y: tip.y - uy * 14 - ux * 8 * side))
    }
    return p
}

/// Parses `#RGB`, `#RRGGBB`, or `#RRGGBBAA` hex strings into sRGB `CGColor`.
func cgColor(_ hex: String) -> CGColor {
    let clean = String(hex.trimmingCharacters(in: .whitespacesAndNewlines).drop { $0 == "#" })
    if clean.count == 3, let v = UInt32(clean, radix: 16) {
        let r = CGFloat((v >> 8) & 0xF) / 15
        let g = CGFloat((v >> 4) & 0xF) / 15
        let b = CGFloat(v & 0xF) / 15
        return CGColor(srgbRed: r, green: g, blue: b, alpha: 1)
    }
    if clean.count == 8, let v = UInt32(clean, radix: 16) {
        return CGColor(srgbRed: CGFloat((v >> 24) & 255) / 255, green: CGFloat((v >> 16) & 255) / 255,
                       blue: CGFloat((v >> 8) & 255) / 255, alpha: CGFloat(v & 255) / 255)
    }
    let v = UInt32(clean, radix: 16) ?? 0x3b82f6
    return CGColor(srgbRed: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1)
}

private final class OverlayView: NSView {
    override var isFlipped: Bool { true }
}

/// A panel above all windows that passes clicks on.
@MainActor func clickThroughPanel(_ frame: NSRect) -> NSPanel {
    let window = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    window.isOpaque = false
    window.backgroundColor = .clear
    window.hasShadow = false
    window.level = .statusBar
    window.ignoresMouseEvents = true
    window.hidesOnDeactivate = false
    window.isReleasedWhenClosed = false
    window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    window.isExcludedFromWindowsMenu = true
    window.setAccessibilityElement(false)
    return window
}

/// A CoreGraphics global rect (origin at the top-left of the primary display, y down, as AX, CGEvent and the server
/// use) as an AppKit global rect (origin at the bottom-left of the primary display, y up). The same flip converts back.
func appKitRect(_ r: CGRect, primaryHeight: CGFloat) -> CGRect {
    CGRect(x: r.minX, y: primaryHeight - r.maxY, width: r.width, height: r.height)
}

func appKitPoint(_ p: CGPoint, primaryHeight: CGFloat) -> CGPoint {
    CGPoint(x: p.x, y: primaryHeight - p.y)
}

/// Index of the display (CoreGraphics global rects, primary first) that contains `p`, else the primary's.
func displayIndex(containing p: CGPoint, in displays: [CGRect]) -> Int {
    displays.firstIndex { $0.contains(p) } ?? 0
}

extension OverlayShape {
    /// The point that decides which display the shape is drawn on: its target's center, or `from` for a point target.
    var anchor: CGPoint {
        if kind == .path, let first = points.first { return first }
        if frame.width == 0, frame.height == 0, let from { return from }
        return CGPoint(x: frame.midX, y: frame.midY)
    }
}

/// Where a non-pill annotation's close button goes: centered on the top-right corner of `bounds`, kept inside `screen`.
func closeButtonRect(for bounds: CGRect, in screen: CGRect, size: CGFloat = 22) -> CGRect {
    let inner = screen.insetBy(dx: 4, dy: 4)
    // Whole points, so the window keeps its size: AppKit rounds window frames outward.
    return CGRect(x: min(max(bounds.maxX - size / 2, inner.minX), inner.maxX - size).rounded(),
                  y: min(max(bounds.minY - size / 2, inner.minY), inner.maxY - size).rounded(), width: size, height: size)
}

/// Pill geometry: text inset, and the close button inside the capsule's right end.
enum PillMetrics {
    static func font(_ scale: CGFloat) -> NSFont { .systemFont(ofSize: 24 * scale, weight: .semibold) }
    static let maxTextWidth: CGFloat = 460, padX: CGFloat = 18, padY: CGFloat = 9, minHeight: CGFloat = 42
    static let closeSize: CGFloat = 22, closeInset: CGFloat = 8, closeGap: CGFloat = 8
    /// Width the text leaves for the close button.
    static var trailing: CGFloat { closeGap + closeSize + closeInset }
}

/// The close button inside the right end of `pill`, vertically centered.
func pillCloseRect(_ pill: CGRect) -> CGRect {
    let size = PillMetrics.closeSize
    return CGRect(x: (pill.maxX - PillMetrics.closeInset - size).rounded(), y: (pill.midY - size / 2).rounded(), width: size, height: size)
}

/// What a pill is matched on when a new one arrives: its text, the point it labels and its target's frame.
struct PillKey: Equatable {
    let text: String
    let anchor: CGPoint
    let target: CGRect

    init(_ s: OverlayShape) {
        text = s.text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        anchor = s.anchor
        target = s.frame
    }
}

/// Whether `b` labels the same thing as `a`: same text, or an anchor within 24 pt on an overlapping or point target.
func samePill(_ a: PillKey, _ b: PillKey) -> Bool {
    if a.text == b.text { return true }
    let near = hypot(a.anchor.x - b.anchor.x, a.anchor.y - b.anchor.y) <= 24
    return near && (a.target.intersects(b.target) || a.target.isEmpty || b.target.isEmpty)
}

/// A small clickable panel above the click-through overlay: a × inside a pill, a round × badge, or "Clear all".
/// It never becomes key, so clicking it leaves keyboard focus in the user's app.
final class ClosePanel: NSPanel {
    enum Style { case inPill, inCard, badge, clearAll }
    let onClick: () -> Void

    init(frame: CGRect, style: Style, label: String, onClick: @escaping () -> Void) {
        self.onClick = onClick
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = style != .inPill && style != .inCard
        level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)  // just above the overlay
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isExcludedFromWindowsMenu = true
        contentView = CloseButtonView(frame: CGRect(origin: .zero, size: frame.size), style: style, label: label)
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// "Clear all" at 14 pt medium, and the size of its capsule.
enum ClearAllMetrics {
    static var title: NSAttributedString {
        NSAttributedString(string: "Clear all", attributes: [
            .font: NSFont.systemFont(ofSize: 14, weight: .medium), .foregroundColor: NSColor(white: 1, alpha: 0.94)])
    }
    static var size: CGSize { CGSize(width: ceil(title.size().width) + 56, height: 32) }
}

private final class CloseButtonView: NSView {
    let normal: CGColor, hover: CGColor

    init(frame: CGRect, style: ClosePanel.Style, label: String) {
        let frosted = CGColor(srgbRed: 10.0 / 255.0, green: 12.0 / 255.0, blue: 16.0 / 255.0, alpha: 0.92)
        let slate = CGColor(srgbRed: 15.0 / 255.0, green: 23.0 / 255.0, blue: 42.0 / 255.0, alpha: 1)
        (normal, hover) = switch style {
        case .inPill: (CGColor(gray: 1, alpha: 0.10), CGColor(gray: 1, alpha: 0.24))
        case .inCard: (slate.copy(alpha: 0.06)!, slate.copy(alpha: 0.15)!)
        case .badge, .clearAll: (frosted, CGColor(srgbRed: 44.0 / 255.0, green: 48.0 / 255.0, blue: 56.0 / 255.0, alpha: 0.96))
        }
        super.init(frame: frame)
        wantsLayer = true
        let badge = layer!
        badge.backgroundColor = normal
        badge.cornerRadius = frame.height / 2
        if style == .badge || style == .clearAll {
            badge.borderColor = CGColor(gray: 1, alpha: 0.16)
            badge.borderWidth = 0.75
        }
        let c = style == .clearAll ? CGPoint(x: frame.width - 19, y: frame.height / 2) : CGPoint(x: frame.midX, y: frame.midY)
        let r: CGFloat = style == .clearAll ? 4 : 3.8
        let p = CGMutablePath()
        p.move(to: CGPoint(x: c.x - r, y: c.y - r))
        p.addLine(to: CGPoint(x: c.x + r, y: c.y + r))
        p.move(to: CGPoint(x: c.x - r, y: c.y + r))
        p.addLine(to: CGPoint(x: c.x + r, y: c.y - r))
        let cross = CAShapeLayer()
        cross.path = p
        cross.strokeColor = style == .inCard ? cgColor("#334155") : CGColor(gray: 1, alpha: style == .inPill ? 0.88 : 0.94)
        cross.lineWidth = 1.8
        cross.lineCap = .round
        cross.contentsScale = 2
        badge.addSublayer(cross)
        if style == .clearAll {
            let t = CATextLayer()
            t.string = ClearAllMetrics.title
            t.contentsScale = 2
            let h = ceil(ClearAllMetrics.title.size().height)
            t.frame = CGRect(x: 16, y: ((frame.height - h) / 2).rounded(), width: frame.width - 46, height: h)
            badge.addSublayer(t)
        }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(label)
    }

    required init?(coder: NSCoder) { nil }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseEntered(with event: NSEvent) { layer?.backgroundColor = hover }
    override func mouseExited(with event: NSEvent) { layer?.backgroundColor = normal }
    override func mouseDown(with event: NSEvent) {}  // without it mouseUp does not arrive
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { (window as? ClosePanel)?.onClick() }
    }
    override func accessibilityPerformPress() -> Bool {
        (window as? ClosePanel)?.onClick()
        return true
    }
}

/// Transparent click-through window over the main display: the agent's cursor and the model's annotations.
/// Core Animation runs the motion, so drawing does not delay the commands it shows. Annotations stay until the user
/// closes them with their × panel or "Clear all", or until `.clear`; only those small panels take clicks.
@MainActor public final class Overlay {
    /// One click-through panel per display. Its `root` layer draws in CoreGraphics global coordinates: its bounds are
    /// the display's global rect, so shapes keep the coordinates the server sends.
    struct Display {
        let window: NSPanel
        let root: CALayer
        var bounds: CGRect { root.bounds }
    }
    private(set) var displays: [Display] = []
    /// The primary display's panel and layer.
    var window: NSPanel { displays[0].window }
    var root: CALayer { displays[0].root }
    var primaryHeight: CGFloat { displays[0].bounds.height + raised }
    /// The agent's pointer and its label, as the overlay draws them.
    static func dressPointer(_ cursor: CALayer, bubble: CALayer, label: CATextLayer) {
        // The accent colour with a white edge, the same on every page.
        let arrow = CAShapeLayer()
        let p = CGMutablePath()
        p.addLines(between: Look.pointerCorners.map { CGPoint(x: $0.x * Look.pointerSize, y: $0.y * Look.pointerSize) })
        p.closeSubpath()
        arrow.path = p
        arrow.fillColor = Look.accent
        arrow.strokeColor = .white
        arrow.lineWidth = 1.5
        arrow.lineJoin = .round
        let fill = CAShapeLayer()
        fill.name = "fill"
        fill.lineWidth = 0.75
        bubble.addSublayer(fill)
        label.fontSize = Look.pointerLabelFont.pointSize
        label.font = Look.pointerLabelFont
        label.foregroundColor = .white
        label.contentsScale = 2
        label.truncationMode = .end
        bubble.addSublayer(label)
        tonePointerLabel(.dark, bubble: bubble, label: label)
        cursor.addSublayer(arrow)
        cursor.addSublayer(bubble)
        cursor.shadowOpacity = 0.3
        cursor.shadowRadius = 2.5
        cursor.shadowOffset = CGSize(width: 0, height: 1)
    }

    /// Colours the pointer's label for the page behind it: dark with white text, or light with dark text.
    static func tonePointerLabel(_ tone: GlassTone, bubble: CALayer, label: CATextLayer) {
        let fill = bubble.sublayers?.first { $0.name == "fill" } as? CAShapeLayer
        fill?.fillColor = tone == .light ? CGColor(gray: 1, alpha: 0.99) : CGColor(srgbRed: 0.05, green: 0.07, blue: 0.14, alpha: 0.99)
        fill?.strokeColor = tone == .light ? CGColor(gray: 0, alpha: 0.1) : CGColor(gray: 1, alpha: 0.22)
        label.foregroundColor = tone == .light ? CGColor(srgbRed: 0.07, green: 0.086, blue: 0.118, alpha: 1) : .white
    }

    /// Writes `text` into the label at the pointer at `to` on a display with `bounds`.
    static func placePointerLabel(_ text: String, at to: CGPoint, in bounds: CGRect, bubble: CALayer, label: CATextLayer) {
        label.string = text
        let w = min(ceil((text as NSString).size(withAttributes: [.font: Look.pointerLabelFont]).width) + 2, 260)
        bubble.isHidden = text.isEmpty
        // Below and right of the tip; left of it near the right edge, above it near the bottom. The corner nearest the
        // tip stays square, so the label points at it.
        let h = Look.pointerLabelHeight, left = to.x + w + 50 > bounds.maxX, up = to.y + 60 > bounds.maxY
        bubble.frame = CGRect(x: left ? -w - 26 : 22, y: up ? -h - 6 : 22, width: w + 26, height: h)
        if let fill = bubble.sublayers?.first(where: { $0.name == "fill" }) as? CAShapeLayer {
            fill.frame = bubble.bounds
            fill.path = labelPath(bubble.bounds.size, tipCorner: (left ? 1 : 0) + (up ? 2 : 0))
        }
        label.frame = CGRect(x: 13, y: (h - 17) / 2, width: w, height: 17)
    }

    /// The label's outline: round ends, and a small corner (5) where it points at the tip. `tipCorner` 0 is the top
    /// left, 1 the top right, 2 the bottom left, 3 the bottom right, in the flipped layer.
    static func labelPath(_ size: CGSize, tipCorner: Int) -> CGPath {
        let big = size.height / 2, small: CGFloat = 5
        let r = (0..<4).map { $0 == tipCorner ? small : big }
        let (w, h) = (size.width, size.height)
        let p = CGMutablePath()
        p.move(to: CGPoint(x: r[0], y: 0))
        p.addLine(to: CGPoint(x: w - r[1], y: 0))
        p.addArc(tangent1End: CGPoint(x: w, y: 0), tangent2End: CGPoint(x: w, y: r[1]), radius: r[1])
        p.addLine(to: CGPoint(x: w, y: h - r[3]))
        p.addArc(tangent1End: CGPoint(x: w, y: h), tangent2End: CGPoint(x: w - r[3], y: h), radius: r[3])
        p.addLine(to: CGPoint(x: r[2], y: h))
        p.addArc(tangent1End: CGPoint(x: 0, y: h), tangent2End: CGPoint(x: 0, y: h - r[2]), radius: r[2])
        p.addLine(to: CGPoint(x: 0, y: r[0]))
        p.addArc(tangent1End: .zero, tangent2End: CGPoint(x: r[0], y: 0), radius: r[0])
        p.closeSubpath()
        return p
    }

    /// Points every window is moved up; the tests use it to keep the windows off every display.
    private let raised: CGFloat
    let cursor = CALayer()
    let label = CATextLayer()
    let bubble = CALayer()
    /// One annotation on screen: its layers, where its text is, its key if it is a pill, and where its × button is.
    struct Pinned {
        let id: UUID
        var shape: OverlayShape
        let layers: [CALayer]
        let textPlace: CGRect?
        let pill: PillKey?
        var pillRect: CGRect? { pill == nil ? nil : textRect }
        let closePlace: CGRect
        let display: Int
        let panel: ClosePanel
        /// How the thing under it moved since this was drawn. Lines move, turn and scale with it; texts only move.
        var motion = CGAffineTransform.identity
        var now: OverlayShape { shape.moved(motion) }
        /// `r` moved with the point of the thing nearest to it, which keeps its distance when the thing grows.
        private func moved(_ r: CGRect) -> CGRect {
            let a = shape.region, p = CGPoint(x: min(max(r.midX, a.minX), a.maxX), y: min(max(r.midY, a.minY), a.maxY)), to = p.applying(motion)
            return r.offsetBy(dx: to.x - p.x, dy: to.y - p.y)
        }
        var region: CGRect { shape.region.applying(motion) }
        var textRect: CGRect? { textPlace.map(moved) }
        var closeRect: CGRect { moved(closePlace) }
        /// Where the mouse is near this drawing or its ×. A text beside something on the screen is only the text.
        var reach: CGRect {
            let text = textRect ?? .null, isText = [.label, .pill, .callout].contains(shape.kind)
            return (isText ? text : region.union(text)).union(closeRect).insetBy(dx: -16, dy: -16)
        }
    }
    /// How far the thing under each drawing has moved since the drawing came, by `thing`.
    private var motions: [String: CGAffineTransform] = [:]
    /// The things that are out of sight. Their drawings are not shown.
    private var away: Set<String> = []
    var pinned: [Pinned] = [] {
        didSet {
            if pinned.isEmpty != oldValue.isEmpty { watchMouse(!pinned.isEmpty) }
            guard !reporting else { return }
            reporting = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                reporting = false
                let ids = Set(pinned.map(\.shape.thing))
                motions = motions.filter { ids.contains($0.key) }
                away.formIntersection(ids)
                onFollow?(pinned.compactMap { p in
                    p.shape.followed.map { FollowedArea(id: p.shape.thing, outline: $0, display: displays[p.display].bounds, still: p.shape.still, element: p.shape.element) }
                })
                report()
            }
        }
    }
    /// Where the mouse is, in CoreGraphics global points; the tests set it.
    lazy var mouse: () -> CGPoint = { [unowned self] in appKitPoint(NSEvent.mouseLocation, primaryHeight: primaryHeight) }
    /// Mouse monitors while something is drawn.
    private(set) var monitors: [Any] = []
    private func watchMouse(_ on: Bool) {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
        guard on else { return }
        let moves: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged]
        if let g = NSEvent.addGlobalMonitorForEvents(matching: moves, handler: { [weak self] _ in self?.showCloseNearMouse() }) { monitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: moves, handler: { [weak self] e in self?.showCloseNearMouse(); return e }) { monitors.append(l) }
    }
    /// Shows the × of the drawings the mouse is near, and of all with VoiceOver, which has no mouse.
    func showCloseNearMouse() {
        let m = mouse(), all = NSWorkspace.shared.isVoiceOverEnabled
        for p in pinned {
            let show = !away.contains(p.shape.thing) && (all || p.reach.contains(m))
            guard show != p.panel.isVisible else { continue }
            if show { p.panel.orderFrontRegardless() } else { p.panel.orderOut(nil) }
        }
    }
    private func report() {
        let now = drawings
        if now != reported { (reported, _) = (now, onChange?(now)) }
    }
    /// A drawing on screen as the server hears about it.
    struct Drawing: Equatable, Sendable {
        let id, kind, text: String
        let frame: CGRect
        let keep: Bool
    }
    var drawings: [Drawing] {
        pinned.filter { !away.contains($0.shape.thing) }.map { Drawing(id: $0.shape.id, kind: $0.shape.kind.rawValue, text: $0.shape.text, frame: $0.region, keep: $0.shape.keep) }
    }
    /// Called with what is drawn, once after each change.
    var onChange: (([Drawing]) -> Void)?
    /// Called with what is to be followed, once after each change.
    var onFollow: (([FollowedArea]) -> Void)?
    private var reported: [Drawing] = []
    private var reporting = false, reportingMoves = false
    private var lastID = 0, lastThing = 0
    var clearAllPanel: ClosePanel?
    var shapes: [CALayer] { pinned.flatMap(\.layers) }
    /// Pill frames on screen, which new pills avoid.
    var occupiedPillRects: [CGRect] { pinned.compactMap(\.pillRect) }
    private var under: Detail?
    /// Things the shapes being added point at, before those shapes are drawn.
    private var arriving: [CGRect] = []
    private func under(_ bounds: CGRect) -> Detail? { under?.display == bounds ? under : nil }
    /// What a text about `region` must not cover: the other texts and the things the other shapes point at.
    private func obstacles(for region: CGRect, in bounds: CGRect) -> [CGRect] {
        pinned.compactMap(\.textRect) + (pinned.map(\.region) + arriving).filter { blocks($0, region, in: bounds) }
    }
    /// Whether a text about `region` keeps off `thing`. Large areas and those around `region` would leave it no room.
    private func blocks(_ thing: CGRect, _ region: CGRect, in bounds: CGRect) -> Bool {
        !thing.isEmpty && !thing.contains(region) && thing.width * thing.height < bounds.width * bounds.height / 4
    }
    var hideCursor: DispatchWorkItem?
    var at: CGPoint
    public var enabled = true {
        didSet { if !enabled { clear() } }
    }

    let defaults: UserDefaults
    /// Multiplies the size of all text; the user's last choice, kept after a restart.
    var textScale: CGFloat {
        didSet { defaults.set(Double(textScale), forKey: "annotationTextScale") }
    }

    public convenience init(defaults: UserDefaults = .standard) {
        self.init(displays: Overlay.screenBounds(), defaults: defaults)
    }

    /// CoreGraphics global bounds of each connected screen, primary first.
    static func screenBounds() -> [CGRect] {
        guard let h = NSScreen.screens.first?.frame.height else { return [] }
        return NSScreen.screens.map { appKitRect($0.frame, primaryHeight: h) }
    }

    /// `rects` are the displays' CoreGraphics global bounds, primary first.
    init(displays rects: [CGRect], defaults: UserDefaults = .standard, raised: CGFloat = 0) {
        self.raised = raised
        self.defaults = defaults
        let saved = defaults.double(forKey: "annotationTextScale")
        textScale = saved > 0 ? min(max(saved, 0.6), 3) : 1
        let rects = rects.isEmpty ? [.zero] : rects
        at = CGPoint(x: rects[0].midX, y: rects[0].midY)
        Overlay.dressPointer(cursor, bubble: bubble, label: label)
        cursor.opacity = 0
        setDisplays(rects)
        // Follows displays being added, removed, moved or resized.
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let rects = Overlay.screenBounds()
                if !rects.isEmpty, rects != self.displays.map(\.bounds) { self.setDisplays(rects) } else { self.placePanels() }
            }
        }
    }

    isolated deinit {
        clearShapes()
        closeDisplays()
    }

    /// Replaces the display panels; annotations drawn for the old arrangement are cleared.
    private func setDisplays(_ rects: [CGRect]) {
        clear()
        closeDisplays()
        displays = rects.map { makeDisplay($0, primaryHeight: rects[0].height + raised) }
        displays[0].root.addSublayer(cursor)
        at = CGPoint(x: rects[0].midX, y: rects[0].midY)
    }

    private func closeDisplays() {
        cursor.removeFromSuperlayer()
        for d in displays {
            d.window.orderOut(nil)
            d.window.close()
        }
        displays = []
    }

    private func makeDisplay(_ bounds: CGRect, primaryHeight: CGFloat) -> Display {
        let window = clickThroughPanel(appKitRect(bounds, primaryHeight: primaryHeight))
        let view = OverlayView(frame: CGRect(origin: .zero, size: bounds.size))
        view.wantsLayer = true
        view.setAccessibilityElement(false)
        window.contentView = view
        let root = CALayer()
        root.frame = view.bounds
        root.bounds.origin = bounds.origin
        root.isGeometryFlipped = false
        view.layer!.addSublayer(root)
        window.orderFrontRegardless()  // on screen from the start so the capture filter knows this process
        return Display(window: window, root: root)
    }

    private func displayIndex(for p: CGPoint) -> Int {
        MoonwalkClient.displayIndex(containing: p, in: displays.map(\.bounds))
    }

    /// Adds `l` to `root` under the agent cursor when the cursor is on that display.
    private func insert(_ l: CALayer, into root: CALayer) {
        if cursor.superlayer === root { root.insertSublayer(l, below: cursor) } else { root.addSublayer(l) }
    }

    public func show(_ e: OverlayEvent) {
        guard enabled else { return }
        switch e {
        case .clear:
            pinned.filter { !$0.shape.keep }.forEach { dismiss($0.id) }
            cursor.opacity = 0
        case .clearAll: clear()
        case .remove(let ids): pinned.filter { ids.contains($0.shape.id) }.forEach { dismiss($0.id) }
        case .keep(let ids): for i in pinned.indices where ids.contains(pinned[i].shape.id) { pinned[i].shape.keep = true }
        case .annotate(let s, _): annotate(s, append: false)
        case .annotateAppend(let s, _): annotate(s, append: true)
        case .under(let detail): under = detail
        case .look(let frame): look(at: frame)
        case .textSize(let size):
            textScale = MoonwalkClient.textScale(size, from: textScale)
            let all = pinned.map(\.now)
            clearShapes()
            annotate(all)
        case .act(let action, let name):
            if case .wait = action { return }
            fly(to: action.points.first, caption: caption(action, name: name), click: action.isClick)
            if case .drag(_, let end, _) = action { fly(to: end, caption: caption(action, name: name), click: false) }
        }
    }

    /// The light along the edge while it shows.
    private(set) var gaze: CALayer?
    /// A white line with blue light on its inside, as a small picture whose middle stretches.
    private static let gazeEdge: CGImage? = {
        let side: CGFloat = 100, scale: CGFloat = 2
        guard let c = CGContext(data: nil, width: 200, height: 200, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        c.scaleBy(x: scale, y: scale)
        let all = CGRect(x: 0, y: 0, width: side, height: side), shape = CGPath(roundedRect: all, cornerWidth: 12, cornerHeight: 12, transform: nil)
        c.addPath(shape)
        c.clip()
        // The light is the shadow of a ring that is 9 wide inside the shape; the ring itself lies outside the picture.
        c.saveGState()
        c.setShadow(offset: CGSize(width: 400 * scale, height: 0), blur: 26 * scale, color: Look.gaze)
        c.translateBy(x: -400, y: 0)
        c.addRect(all.insetBy(dx: -60, dy: -60))
        c.addPath(CGPath(roundedRect: all.insetBy(dx: 9, dy: 9), cornerWidth: 6, cornerHeight: 6, transform: nil))
        c.fillPath(using: .evenOdd)
        c.restoreGState()
        c.addPath(shape)
        c.setStrokeColor(.white)
        c.setLineWidth(6)  // its outer half is cut off
        c.strokePath()
        return c.makeImage()
    }()

    private func look(at frame: CGRect) {
        gaze?.removeFromSuperlayer()
        let l = CALayer()
        l.frame = frame
        l.contents = Overlay.gazeEdge
        l.contentsScale = 2
        l.contentsCenter = CGRect(x: 0.49, y: 0.49, width: 0.02, height: 0.02)
        l.opacity = 0
        let fade = CAKeyframeAnimation(keyPath: "opacity")
        (fade.values, fade.keyTimes, fade.duration) = ([0, 1, 1, 0], [0, 0.2, 0.4, 1], 0.5)
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self] in
            l.removeFromSuperlayer()
            if self?.gaze === l { self?.gaze = nil }
        }
        displays[displayIndex(for: CGPoint(x: frame.midX, y: frame.midY))].root.insertSublayer(l, at: 0)
        l.add(fade, forKey: "fade")
        CATransaction.commit()
        gaze = l
    }

    /// Lets `follower` find what is under the drawings.
    func follow(with follower: Follower) {
        onFollow = { follower.follow($0) }
        follower.onChange = { [weak self] changes in DispatchQueue.main.async { MainActor.assumeIsolated { self?.follow(changes) } } }
    }

    /// Moves the drawings with the things under them, and hides or removes those whose thing is out of sight.
    func follow(_ changes: [String: Followed]) {
        var all = pinned
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for i in all.indices {
            let id = all[i].shape.thing
            guard case .moved(let m)? = changes[id] else { continue }
            all[i].motion = all[i].motion.concatenating((motions[id] ?? .identity).inverted()).concatenating(m)
            motions[id] = m
            let p = all[i], from = p.textPlace ?? .zero, to = p.textRect ?? .zero
            let text = CGAffineTransform(translationX: to.minX - from.minX, y: to.minY - from.minY)
            for (k, l) in p.layers.enumerated() {
                l.setAffineTransform(k == 0 && p.pill == nil && p.shape.kind != .label ? p.motion : text)
            }
            p.panel.setFrameOrigin(screenRect(p.closeRect).origin)
        }
        CATransaction.commit()
        for p in all {
            let id = p.shape.thing
            guard !p.shape.named, let c = changes[id], c != .gone, (c == .hidden) != away.contains(id) else { continue }
            if c == .hidden { away.insert(id) } else { away.remove(id) }
            showOrHide(p)
        }
        reporting = true  // moving is reported below, not at every step
        pinned = all
        reporting = false
        showCloseNearMouse()
        // One the user keeps comes back with its thing.
        pinned.filter { changes[$0.shape.thing] == .gone && !$0.shape.keep }.forEach { dismiss($0.id) }
        guard !reportingMoves else { return }
        reportingMoves = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.reportingMoves = false
            self?.report()
        }
    }

    /// Core Animation fades the layers.
    private func showOrHide(_ p: Pinned) {
        let hide = away.contains(p.shape.thing)
        p.layers.forEach { $0.opacity = hide ? 0 : 1 }
        showCloseNearMouse()
    }

    func fly(to target: CGPoint?, caption text: String, click: Bool) {
        let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let g = Glide(from: cursor.presentation()?.position ?? at, to: target ?? at, reduceMotion: reduce)
        at = g.to
        let d = displays[displayIndex(for: g.to)]
        if cursor.superlayer !== d.root {  // the glide starts off this display's edge
            cursor.removeAllAnimations()
            cursor.removeFromSuperlayer()
            d.root.addSublayer(cursor)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        Overlay.placePointerLabel(text, at: g.to, in: d.bounds, bubble: bubble, label: label)
        toneLabel(at: CGRect(origin: CGPoint(x: g.to.x + bubble.frame.minX, y: g.to.y + bubble.frame.minY), size: bubble.frame.size))
        cursor.position = g.to
        cursor.opacity = 1
        CATransaction.commit()
        if g.duration > 0 {
            let a = CAKeyframeAnimation(keyPath: "position")
            let n = max(2, Int(g.duration * 120))
            a.values = (0...n).map { NSValue(point: g.point(Double($0) / Double(n))) }
            a.calculationMode = .linear
            a.duration = g.duration
            cursor.add(a, forKey: "glide")
        }
        if click { ring(at: g.to, delay: g.duration, in: d.root) }
        hideCursor?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.cursor.opacity = 0 }
        hideCursor = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5, execute: work)
    }

    /// The label's tone, read from the page under it. One reading runs at a time, then the newest place is read: each asks
    /// macOS for the window list, and many at once hold up every capture on the Mac.
    private var labelTone = GlassTone.dark
    private var labelRect: CGRect?
    private var readingTone = false
    var readBackdrop: @MainActor (CGRect) async -> Double? = { await backdropLuminance($0) }
    private func toneLabel(at rect: CGRect) {
        Overlay.tonePointerLabel(labelTone, bubble: bubble, label: label)
        labelRect = rect
        guard !readingTone else { return }
        readingTone = true
        Task { @MainActor [weak self] in
            while let self, let rect = self.labelRect {
                self.labelRect = nil
                guard let l = await self.readBackdrop(rect), self.labelRect == nil else { continue }
                let tone = Look.tone(luminance: l, previous: self.labelTone)
                guard tone != self.labelTone else { continue }
                self.labelTone = tone
                Overlay.tonePointerLabel(tone, bubble: self.bubble, label: self.label)
            }
            self?.readingTone = false
        }
    }

    private func ring(at p: CGPoint, delay: Double, in root: CALayer) {
        let r = CAShapeLayer()
        r.path = CGPath(ellipseIn: CGRect(x: -18, y: -18, width: 36, height: 36), transform: nil)
        r.position = p
        r.fillColor = nil
        r.strokeColor = .white
        r.lineWidth = 2.5
        r.shadowOpacity = 0.5
        r.shadowRadius = 3
        r.shadowOffset = .zero
        r.opacity = 0
        insert(r, into: root)
        let grow = CABasicAnimation(keyPath: "transform.scale"), fade = CABasicAnimation(keyPath: "opacity")
        (grow.fromValue, grow.toValue) = (0.4, 1.25)
        (fade.fromValue, fade.toValue) = (1, 0)
        let g = CAAnimationGroup()
        g.animations = [grow, fade]
        g.duration = 0.5
        g.beginTime = CACurrentMediaTime() + delay
        g.timingFunction = CAMediaTimingFunction(name: .easeOut)
        r.add(g, forKey: "ring")
        DispatchQueue.main.asyncAfter(deadline: .now() + delay + 0.6) { r.removeFromSuperlayer() }
    }

    func annotate(_ list: [OverlayShape], append: Bool = false) {
        if !append { pinned.filter { !$0.shape.keep }.forEach { remove($0.id) } }
        var list = list.compactMap(current)
        let names = Set(list.filter(\.named).map(\.id))
        let changing = pinned.filter { names.contains($0.shape.id) }
        changing.forEach { remove($0.id) }
        let still = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        arriving = list.map(\.region)
        defer { arriving = [] }
        // A text already on screen that covers one of the new things is placed again.
        let covering = pinned.filter { p in
            arriving.contains { p.textRect?.intersects($0) == true && blocks($0, p.region, in: displays[p.display].bounds) }
        }
        covering.forEach { remove($0.id) }
        list += covering.map(\.now)

        for var s in list {
            if s.id.isEmpty {
                lastID += 1
                s.id = "d\(lastID)"
            }
            if s.thing.isEmpty {
                lastThing += 1
                s.thing = s.named ? "\(s.id) \(lastThing)" : s.id
            }
            let reduce = still || changing.contains { $0.shape.id == s.id }
            let i = displayIndex(for: s.anchor)
            let bounds = displays[i].bounds
            let scale = displays[i].window.backingScaleFactor > 0 ? displays[i].window.backingScaleFactor : 2
            let color = cgColor(s.color)
            if s.kind == .pill || s.cardLines != nil {
                // A pill for something already labelled replaces the old one instead of stacking on its anchor.
                let key = PillKey(s)
                for old in pinned where !old.shape.named && old.pill.map({ samePill($0, key) }) == true {
                    s.keep = s.keep || old.shape.keep
                    remove(old.id)
                }
                if let lines = s.cardLines {
                    let (layer, rect) = cardLayer(s, title: lines.title, subtitle: lines.subtitle, bounds: bounds, scale: scale, reduceMotion: reduce)
                    pin(s, [layer], textRect: rect, pill: key, closeRect: cardCloseRect(rect), display: i, style: .inCard, label: "Close \(plain(lines.title))")
                } else {
                    let (layer, rect) = pillLayer(s, color: color, bounds: bounds, scale: scale, reduceMotion: reduce)
                    pin(s, [layer], textRect: rect, pill: key, closeRect: pillCloseRect(rect), display: i, style: .inPill, label: "Close \(plain(s.text))")
                }
                continue
            }
            switch s.kind {
            case .pill: break  // drawn above
            case .path:
                var layers = [pathLayer(s, color: color, scale: scale, reduceMotion: reduce)]
                let text = s.text.isEmpty ? nil : textBox(s, near: s.region, color: color, in: bounds, scale: scale)
                if let text { layers.append(text) }
                pin(s, layers, textRect: text?.frame, box: s.region.insetBy(dx: -s.lineWidth, dy: -s.lineWidth), display: i)
            case .label:
                // Text that points at nothing sits where `from` says.
                let spot = s.from ?? s.frame.origin
                let target = s.region.isEmpty ? CGRect(x: spot.x, y: spot.y + 200, width: 1, height: 1) : s.region
                let text = textBox(s, near: target, from: s.region.isEmpty ? spot : s.from, color: color, in: bounds, scale: scale, joined: !s.region.isEmpty)
                pin(s, [text], textRect: text.frame, box: text.frame, display: i)
            case .highlight, .ring, .arrow, .callout:
                let l = CAShapeLayer()
                l.strokeColor = color
                l.fillColor = nil
                l.lineWidth = s.lineWidth
                l.lineCap = .round
                l.lineJoin = .round
                switch s.kind {
                case .highlight:
                    l.path = CGPath(roundedRect: s.frame.insetBy(dx: -4, dy: -4), cornerWidth: 8, cornerHeight: 8, transform: nil)
                    l.fillColor = color.copy(alpha: 0.12)
                case .ring:
                    let d = max(s.frame.width, s.frame.height, 24) + 12
                    l.path = CGPath(ellipseIn: CGRect(x: s.frame.midX - d / 2, y: s.frame.midY - d / 2, width: d, height: d), transform: nil)
                case .arrow:
                    let toward: CGFloat = s.frame.midX > bounds.midX ? -1 : 1
                    l.path = arrowPath(from: s.from ?? CGPoint(x: s.frame.midX + toward * 140, y: max(10, s.frame.midY - 110)), to: s.frame)
                default: break
                }
                if !reduce {
                    let a = CABasicAnimation(keyPath: "strokeEnd")
                    (a.fromValue, a.toValue, a.duration) = (0, 1, 0.35)
                    a.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    l.add(a, forKey: "draw")
                }
                // The × sits on the text box when there is one, else on the drawn shape.
                let drawn = l.path.map { $0.boundingBoxOfPath.insetBy(dx: -s.lineWidth / 2, dy: -s.lineWidth / 2) } ?? s.frame
                var layers: [CALayer] = [l]
                var text: CALayer?
                if !s.text.isEmpty {
                    // An arrow's text sits at its tail.
                    let tail = s.kind == .arrow ? l.path.map(shaftStart) : nil
                    let c = textBox(s, near: s.kind == .ring ? drawn : s.region, from: tail, color: color, in: bounds, scale: scale, joined: tail == nil)
                    layers.append(c)
                    text = c
                }
                pin(s, layers, textRect: text?.frame, box: text?.frame ?? drawn, display: i)
            }
        }
        updateClearAll()
    }

    /// `s` to draw now. A change to a named drawing keeps the place that has now unless it gives a new one; nil when
    /// the user closed that drawing.
    private func current(_ s: OverlayShape) -> OverlayShape? {
        guard let changed = s.changed else { return s }
        guard let old = pinned.first(where: { $0.shape.id == s.id })?.now else { return nil }
        var s = s
        s.changed = nil
        guard changed.isDisjoint(with: ["frame", "target", "points"]) else { return s }
        (s.frame, s.points, s.element, s.still, s.thing) = (old.frame, old.points, old.element, nil, old.thing)
        if !changed.contains("from") { s.from = old.from }
        return s
    }

    private func pin(_ s: OverlayShape, _ layers: [CALayer], textRect: CGRect?, box: CGRect, display i: Int) {
        pin(s, layers, textRect: textRect, pill: nil, closeRect: closeButtonRect(for: box, in: displays[i].bounds), display: i,
            style: .badge, label: "Close annotation")
    }

    private func pin(_ s: OverlayShape, _ layers: [CALayer], textRect: CGRect?, pill: PillKey?, closeRect: CGRect, display i: Int,
                     style: ClosePanel.Style, label: String) {
        layers.forEach { insert($0, into: displays[i].root) }
        let id = UUID()
        let panel = ClosePanel(frame: screenRect(closeRect), style: style, label: label) { [weak self] in self?.dismiss(id) }
        let p = Pinned(id: id, shape: s, layers: layers, textPlace: textRect, pill: pill, closePlace: closeRect, display: i, panel: panel)
        pinned.append(p)
        showOrHide(p)
    }

    /// A CoreGraphics global rect as the AppKit global rect windows use.
    func screenRect(_ r: CGRect) -> CGRect {
        appKitRect(r, primaryHeight: primaryHeight)
    }

    /// Top center of the display with the latest annotation, below its menu bar.
    func clearAllRect() -> CGRect {
        let d = displays[pinned.last.map { min($0.display, displays.count - 1) } ?? 0].bounds
        let screen = NSScreen.screens.first { appKitRect($0.frame, primaryHeight: primaryHeight) == d }
        let menuBar = screen.map { $0.frame.maxY - $0.visibleFrame.maxY } ?? 24
        let size = ClearAllMetrics.size
        return CGRect(x: (d.midX - size.width / 2).rounded(), y: d.minY + min(menuBar, 60) + 10, width: size.width, height: size.height)
    }

    /// Shows "Clear all" while two or more annotations are on screen.
    private func updateClearAll() {
        if pinned.count >= 2, clearAllPanel == nil {
            let panel = ClosePanel(frame: screenRect(clearAllRect()), style: .clearAll, label: "Clear all annotations") { [weak self] in
                self?.clearShapes()
            }
            clearAllPanel = panel
            panel.orderFrontRegardless()
        } else if pinned.count >= 2 {
            clearAllPanel?.setFrame(screenRect(clearAllRect()), display: false)
        } else if let panel = clearAllPanel {
            clearAllPanel = nil
            panel.orderOut(nil)
            panel.close()
        }
    }

    func placePanels() {
        for p in pinned { p.panel.setFrame(screenRect(p.closeRect), display: false) }
        clearAllPanel?.setFrame(screenRect(clearAllRect()), display: false)
    }

    /// Removes one annotation, its layers and its × panel.
    func dismiss(_ id: UUID) {
        remove(id)
        updateClearAll()
    }

    private func remove(_ id: UUID) {
        guard let i = pinned.firstIndex(where: { $0.id == id }) else { return }
        let p = pinned.remove(at: i)
        p.layers.forEach { $0.removeFromSuperlayer() }
        p.panel.orderOut(nil)
        p.panel.close()
    }

    /// Dark frosted rounded capsule with bright semibold text + angled glowing leader line.
    private func pillLayer(_ s: OverlayShape, color: CGColor, bounds: CGRect, scale: CGFloat, reduceMotion: Bool) -> (CALayer, CGRect) {
        let container = CALayer()

        let k = s.size?.scale ?? textScale
        let attr = drawn(s.text, font: PillMetrics.font(k), color: NSColor(cgColor: color) ?? .systemCyan)
        let textBounds = attr.boundingRect(with: CGSize(width: textWidth(PillMetrics.maxTextWidth * k, in: bounds), height: 1000), options: [.usesLineFragmentOrigin, .usesFontLeading]).size
        let textW = ceil(textBounds.width) + 2
        let textH = ceil(textBounds.height) + 1
        let padX = PillMetrics.padX
        let pillSize = CGSize(width: padX + textW + PillMetrics.trailing,
                              height: max(PillMetrics.minHeight, textH + PillMetrics.padY * 2))

        let (pillRect, anchor) = placeLabel(pillSize, target: s.frame, from: s.from, occupied: obstacles(for: s.frame, in: bounds), in: bounds, under: under(bounds), texts: pinned.compactMap(\.textRect))

        // Angled glowing leader line + subtle anchor dot.
        if let leaderPath = pillLeaderPath(from: pillRect, to: anchor) {
            let line = CAShapeLayer()
            line.path = leaderPath
            line.strokeColor = color.copy(alpha: 0.92)
            line.fillColor = nil
            line.lineWidth = 2.0
            line.lineCap = .round
            line.lineJoin = .round
            if s.glow {
                line.shadowColor = color
                line.shadowOpacity = 0.75
                line.shadowRadius = 5
                line.shadowOffset = .zero
            }
            if !reduceMotion {
                let draw = CABasicAnimation(keyPath: "strokeEnd")
                (draw.fromValue, draw.toValue, draw.duration) = (0, 1, 0.20)
                draw.timingFunction = CAMediaTimingFunction(name: .easeOut)
                line.add(draw, forKey: "draw")
            }
            container.addSublayer(line)

            let dot = CAShapeLayer()
            dot.path = CGPath(ellipseIn: CGRect(x: anchor.x - 3, y: anchor.y - 3, width: 6, height: 6), transform: nil)
            dot.fillColor = color
            if s.glow {
                dot.shadowColor = color
                dot.shadowOpacity = 0.85
                dot.shadowRadius = 4
                dot.shadowOffset = .zero
            }
            container.addSublayer(dot)
        }

        // Dark frosted capsule.
        let capsule = CALayer()
        capsule.frame = pillRect
        capsule.backgroundColor = Look.surface
        capsule.cornerRadius = pillRect.height / 2
        capsule.cornerCurve = .continuous
        capsule.borderColor = color.copy(alpha: 0.38)
        capsule.borderWidth = 1.0
        capsule.shadowColor = CGColor(gray: 0, alpha: 1)
        capsule.shadowOpacity = 0.48
        capsule.shadowRadius = 10
        capsule.shadowOffset = CGSize(width: 0, height: 4)

        let textLayer = CATextLayer()
        textLayer.string = attr
        textLayer.isWrapped = true
        textLayer.contentsScale = scale
        textLayer.frame = CGRect(x: padX, y: floor((pillRect.height - textH) / 2), width: textW, height: textH)
        capsule.addSublayer(textLayer)

        if !reduceMotion {
            let pop = CABasicAnimation(keyPath: "transform.scale")
            (pop.fromValue, pop.toValue) = (0.92, 1.0)
            let fade = CABasicAnimation(keyPath: "opacity")
            (fade.fromValue, fade.toValue) = (0, 1)
            let group = CAAnimationGroup()
            group.animations = [pop, fade]
            group.duration = 0.18
            group.timingFunction = CAMediaTimingFunction(name: .easeOut)
            capsule.add(group, forKey: "pop")
        }

        container.addSublayer(capsule)
        return (container, pillRect)
    }

    /// Off-white title card beside the target with a cyan arrow to it. The card stays off the target and on its display.
    private func cardLayer(_ s: OverlayShape, title: String, subtitle: String, bounds: CGRect, scale: CGFloat,
                           reduceMotion: Bool) -> (CALayer, CGRect) {
        let container = CALayer()
        let m = CardMetrics.self, k = s.size?.scale ?? textScale
        let titleFont = m.titleFont(k), subtitleFont = m.subtitleFont(k), maxTextWidth = textWidth(m.maxTextWidth * k, in: bounds)
        let titleAttr = drawn(title, font: titleFont, color: NSColor(cgColor: cgColor("#0f172a"))!)
        let subAttr = drawn(subtitle, font: subtitleFont, color: NSColor(cgColor: cgColor("#334155"))!)
        let closeRoom = m.closeSize + m.closeInset + 6
        let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading]
        let titleSize = titleAttr.boundingRect(with: CGSize(width: maxTextWidth - closeRoom, height: 1000), options: options).size
        let subSize = subtitle.isEmpty ? .zero : subAttr.boundingRect(with: CGSize(width: maxTextWidth, height: 1000), options: options).size
        let titleH = ceil(titleSize.height), subH = subtitle.isEmpty ? 0 : ceil(subSize.height) + 2
        let textW = max(ceil(titleSize.width) + closeRoom, ceil(subSize.width) + 2, 150)
        let size = CGSize(width: textW + m.padX * 2, height: m.padY * 2 + titleH + (subtitle.isEmpty ? 0 : m.gap + subH))

        let (card, tip) = placeLabel(size, target: s.frame, from: s.from, occupied: obstacles(for: s.frame, in: bounds), in: bounds, under: under(bounds), texts: pinned.compactMap(\.textRect))

        if let path = cardArrowPath(from: card, to: tip) {
            let arrow = CAShapeLayer()
            arrow.path = path
            arrow.strokeColor = cgColor(m.arrowColor)
            arrow.fillColor = nil
            arrow.lineWidth = m.arrowWidth
            arrow.lineCap = .round
            arrow.lineJoin = .round
            arrow.contentsScale = scale
            arrow.shadowColor = CGColor(gray: 0, alpha: 1)  // keeps cyan readable on white
            arrow.shadowOpacity = 0.28
            arrow.shadowRadius = 1.5
            arrow.shadowOffset = .zero
            if !reduceMotion {
                let draw = CABasicAnimation(keyPath: "strokeEnd")
                (draw.fromValue, draw.toValue, draw.duration) = (0, 1, 0.22)
                draw.timingFunction = CAMediaTimingFunction(name: .easeOut)
                arrow.add(draw, forKey: "draw")
            }
            container.addSublayer(arrow)
        }

        let box = CALayer()
        box.frame = card
        box.backgroundColor = CGColor(srgbRed: 250.0 / 255.0, green: 251.0 / 255.0, blue: 253.0 / 255.0, alpha: 0.97)
        box.cornerRadius = 16
        box.cornerCurve = .continuous
        box.borderColor = CGColor(srgbRed: 15.0 / 255.0, green: 23.0 / 255.0, blue: 42.0 / 255.0, alpha: 0.14)
        box.borderWidth = 1
        box.shadowColor = CGColor(gray: 0, alpha: 1)
        box.shadowOpacity = 0.24
        box.shadowRadius = 14
        box.shadowOffset = CGSize(width: 0, height: 6)
        let t = CATextLayer()
        t.string = titleAttr
        t.isWrapped = true
        t.contentsScale = scale
        t.frame = CGRect(x: m.padX, y: m.padY, width: size.width - m.padX * 2 - closeRoom, height: titleH)
        box.addSublayer(t)
        if !subtitle.isEmpty {
            let st = CATextLayer()
            st.string = subAttr
            st.isWrapped = true
            st.contentsScale = scale
            st.frame = CGRect(x: m.padX, y: m.padY + titleH + m.gap, width: size.width - m.padX * 2, height: subH)
            box.addSublayer(st)
        }
        if !reduceMotion {
            let pop = CABasicAnimation(keyPath: "transform.scale")
            (pop.fromValue, pop.toValue) = (0.94, 1.0)
            let fade = CABasicAnimation(keyPath: "opacity")
            (fade.fromValue, fade.toValue) = (0, 1)
            let group = CAAnimationGroup()
            group.animations = [pop, fade]
            group.duration = 0.18
            group.timingFunction = CAMediaTimingFunction(name: .easeOut)
            box.add(group, forKey: "pop")
        }
        container.addSublayer(box)
        return (container, card)
    }

    /// Smooth glowing freehand screen ink stroke (Catmull-Rom curve + outer aura + crisp core).
    private func pathLayer(_ s: OverlayShape, color: CGColor, scale: CGFloat, reduceMotion: Bool) -> CALayer {
        let cgPath = smoothPath(points: s.points, smooth: s.smooth, closed: s.closed)
        let container = CALayer()

        func animateStroke(_ layer: CAShapeLayer) {
            guard !reduceMotion else { return }
            let draw = CABasicAnimation(keyPath: "strokeEnd")
            (draw.fromValue, draw.toValue, draw.duration) = (0, 1, 0.25)
            draw.timingFunction = CAMediaTimingFunction(name: .easeOut)
            layer.add(draw, forKey: "draw")
        }

        if s.glow {
            let aura = CAShapeLayer()
            aura.path = cgPath
            aura.strokeColor = color.copy(alpha: 0.30)
            aura.fillColor = nil
            aura.lineWidth = s.lineWidth * 2.6
            aura.lineCap = .round
            aura.lineJoin = .round
            aura.contentsScale = scale
            aura.shadowColor = color
            aura.shadowOpacity = 0.9
            aura.shadowRadius = max(8, s.lineWidth * 2.5)
            aura.shadowOffset = .zero
            animateStroke(aura)
            container.addSublayer(aura)
        }

        let stroke = CAShapeLayer()
        stroke.path = cgPath
        stroke.strokeColor = color
        stroke.fillColor = nil
        stroke.lineWidth = s.lineWidth
        stroke.lineCap = .round
        stroke.lineJoin = .round
        stroke.contentsScale = scale
        if s.glow {
            stroke.shadowColor = color
            stroke.shadowOpacity = 0.85
            stroke.shadowRadius = max(4, s.lineWidth * 1.4)
            stroke.shadowOffset = .zero
        }
        animateStroke(stroke)
        container.addSublayer(stroke)
        return container
    }

    /// The widest a text may be: `wanted`, but no more than 40% of the display.
    private func textWidth(_ wanted: CGFloat, in bounds: CGRect) -> CGFloat { min(wanted, bounds.width * 0.4) }

    /// White text in a dark box with a `color` border, beside `target` or centered at `from`. With `joined` it keeps off what the
    /// display shows, and has a line to a target that it does not stand beside.
    private func textBox(_ s: OverlayShape, near target: CGRect, from: CGPoint? = nil, color: CGColor, in bounds: CGRect,
                         scale: CGFloat, joined: Bool = true) -> CALayer {
        let k = s.size?.scale ?? textScale
        let text = drawn(s.text, font: .systemFont(ofSize: 24 * k, weight: .semibold), color: .white)
        let size = text.boundingRect(with: CGSize(width: textWidth(400 * k, in: bounds), height: 1000),
                                     options: [.usesLineFragmentOrigin, .usesFontLeading]).size
        let t = CATextLayer()
        t.string = text
        t.isWrapped = true
        t.contentsScale = scale
        t.frame = CGRect(x: 14, y: 7, width: ceil(size.width) + 2, height: ceil(size.height) + 2)
        let box = CALayer()
        box.backgroundColor = Look.surface
        box.borderColor = color
        box.borderWidth = 1.5
        box.cornerRadius = 12
        box.cornerCurve = .continuous
        let (rect, tip) = placeLabel(CGSize(width: t.frame.width + 28, height: t.frame.height + 14), target: target, from: from,
                                     occupied: obstacles(for: target, in: bounds), in: bounds, gap: 14, clearance: 10, under: joined ? under(bounds) : nil,
                                     texts: pinned.compactMap(\.textRect), lined: false)
        box.frame = rect
        if joined, !onRow(rect, of: target), let path = cardArrowPath(from: rect, to: tip) {
            let line = CAShapeLayer()
            var toBox = CGAffineTransform(translationX: -rect.minX, y: -rect.minY)
            (line.path, line.strokeColor, line.fillColor, line.lineWidth, line.lineCap) = (path.copy(using: &toBox), color, nil, 2, .round)
            box.addSublayer(line)
        }
        box.addSublayer(t)
        return box
    }

    func clearShapes() {
        for p in pinned {
            p.layers.forEach { $0.removeFromSuperlayer() }
            p.panel.orderOut(nil)
            p.panel.close()
        }
        pinned = []
        updateClearAll()
    }

    public func clear() {
        clearShapes()
        hideCursor?.cancel()
        cursor.opacity = 0
    }
}
