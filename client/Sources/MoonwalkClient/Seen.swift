import Accelerate
import CoreGraphics
import CoreVideo
import Foundation
import QuartzCore
import ScreenCaptureKit
import simd
import Vision

/// What a `when` step waits for in a region of the screen.
enum Seen: Equatable, Sendable {
    /// Something looks different from how it did at the start.
    case change
    /// Nothing has changed for this many seconds.
    case still(Double)
    /// Changes came this many times, evenly spaced.
    case repeats(Int)
    /// More of this colour than at the start, or than since then after it was gone.
    case color(Hue)
    /// These words can be read.
    case text(String)
    /// What something else does after an input, once it has settled.
    case answer
    /// Known from accessibility, without a picture.
    case check(Check)

    init(_ json: Any?, times: Int?, quietMs: Int?) throws {
        switch json {
        case nil, is NSNull: self = .change
        case let s as String where s == "change": self = .change
        case let s as String where s == "answer": self = .answer
        case let s as String where s == "still": self = .still(Double(min(10_000, max(50, quietMs ?? 500))) / 1000)
        case let s as String where s == "repeat":
            guard (2...16).contains(times ?? 4) else { throw PlanError(description: "times must be 2 to 16") }
            self = .repeats(times ?? 4)
        case let d as [String: Any]:
            if let c = d["color"] as? String {
                guard let hue = Hue(c) else { throw PlanError(description: "color must be #rrggbb") }
                self = .color(hue)
            } else if let t = d["text"] as? String, !t.trimmingCharacters(in: .whitespaces).isEmpty {
                self = .text(t)
            } else if let c = try Check.parse(d) {
                self = .check(c)
            } else { fallthrough }
        default: throw PlanError(description: "seen must be change, still, repeat, answer, a color, a text or a check")
        }
    }
}

/// A colour that also matches its lighter, darker and slightly different shades.
struct Hue: Equatable, Sendable {
    var hue, saturation, value: Float  // 0...6, 0...1, 0...1

    init(_ r: Float, _ g: Float, _ b: Float) {
        let high = max(r, g, b), range = high - min(r, g, b)
        value = high / 255
        saturation = high > 0 ? range / high : 0
        hue = range == 0 ? 0 : high == r ? (g - b) / range + (g < b ? 6 : 0) : high == g ? (b - r) / range + 2 : (r - g) / range + 4
    }

    init?(_ hex: String) {
        let s = hex.hasPrefix("#") ? hex.dropFirst() : hex[...]
        guard s.count == 6, let v = Int(s, radix: 16) else { return nil }
        self.init(Float(v >> 16), Float(v >> 8 & 255), Float(v & 255))
    }

    func matches(_ o: Hue) -> Bool {
        guard saturation > 0.25 else { return o.saturation < 0.25 && abs(value - o.value) < 0.2 }
        let d = abs(hue - o.hue)
        return min(d, 6 - d) < 0.35 && o.saturation > max(0.25, saturation - 0.35) && abs(value - o.value) < 0.35
    }

    /// How near `o` is to this colour: 4 for the same shade, 1 for one that just matches, 0 for another colour.
    func nearness(_ o: Hue) -> UInt8 {
        guard matches(o) else { return 0 }
        let d = abs(hue - o.hue), far = saturation > 0.25
            ? max(min(d, 6 - d), abs(saturation - o.saturation), abs(value - o.value)) / 0.35
            : max(o.saturation / 0.25, abs(value - o.value) / 0.2)
        return far < 0.3 ? 4 : far < 0.5 ? 3 : far < 0.75 ? 2 : 1
    }

    /// For each colour of 5 bits a channel, at red << 10 | green << 5 | blue: a 1 in 16 bits for each nearness it reaches, so
    /// that a sum over pixels counts all four.
    func table() -> [UInt64] {
        (0..<32768).map { [0, 1, 0x1_0001, 0x1_0001_0001, 0x1_0001_0001_0001][Int(nearness(Hue(Float($0 >> 10) * 255 / 31, Float($0 >> 5 & 31) * 255 / 31, Float($0 & 31) * 255 / 31)))] }
    }
}

/// The pictures of a region over time, each as the mean colour of a grid of cells.
struct Glimpses {
    struct Repeat {
        var times: [CFTimeInterval]
        var rhythm: Rhythm
        /// Nil when each beat shows something new.
        fileprivate var level: Level?
        /// When the newest beat already in `rhythm` came or went.
        fileprivate var fed: CFTimeInterval
    }

    /// How far a picture is from the region at rest, 0, to its look at the height of a beat, 1.
    fileprivate struct Level {
        var rest, peak: [Float]
        /// By any difference from rest, not only by the look of that one beat.
        var away: Bool

        func callAsFunction(_ cells: [Float]) -> Float {
            let size = vDSP.sumOfSquares(peak)
            return away ? (distance(cells, rest) / size).squareRoot() : (vDSP.dot(cells, peak) - vDSP.dot(rest, peak)) / size
        }
    }

    private(set) var seen: [(t: CFTimeInterval, cells: [Float])] = []

    /// False when nothing changed.
    @discardableResult mutating func add(_ cells: [Float], at t: CFTimeInterval, keep: Double = 20) -> Bool {
        if let last = seen.last, difference(last.cells, cells) < 1 { return false }
        seen.append((t, cells))
        if seen.count > 1, t - seen[1].t > keep { seen.remove(at: 1) }
        return true
    }

    /// Forgets what came before the last picture at `t`.
    mutating func start(at t: CFTimeInterval) {
        if let i = seen.lastIndex(where: { $0.t <= t }) { seen.removeFirst(i) }
    }

    /// `count` evenly spaced changes up to `now`, or a few less when the next one is overdue.
    func repeats(_ count: Int, at now: CFTimeInterval) -> Repeat? {
        var from = 0
        // A change that never comes back, like a button that goes away, can be the largest. Then look after it.
        for _ in 0..<4 {
            guard seen.count - from > 1 else { break }
            let rest = resting(from, now)
            let far = (from..<seen.count).max { distance(seen[$0].cells, rest) < distance(seen[$1].cells, rest) }!
            let peak = vDSP.subtract(seen[far].cells, rest)
            guard vDSP.sumOfSquares(peak) > 0 else { break }
            for away in [false, true] {
                let level = Level(rest: rest, peak: peak, away: away), (on, off) = beats(level, from)
                if let c = even(on, off, level, count, now) { return c }
            }
            from = far + 1
        }
        return even(jumps(), [], nil, count, now)
    }

    /// Adds what came since to the rhythm of `r`. `inputs`: when we clicked or pressed.
    func follow(_ r: inout Repeat, inputs: [CFTimeInterval]) {
        let from = seen.firstIndex { [r] in $0.t > r.rhythm.at(Double(r.rhythm.count) - 2.5) } ?? 0
        let (on, off) = r.level.map { beats($0, from) } ?? (jumps(), [])
        for (t, came) in (on.map { ($0, true) } + off.map { ($0, false) }).sorted(by: { $0.0 < $1.0 }) where t > r.fed {
            if came { r.rhythm.add(on: t, inputs: inputs) } else { r.rhythm.add(off: t) }
            r.fed = t
        }
    }

    /// The region as it is most of the time, from picture `from` on.
    private func resting(_ from: Int, _ now: CFTimeInterval) -> [Float] {
        let start = seen[from].t, n = 25
        var i = from
        let samples = (0..<n).map { k in
            let t = start + (now - start) * (Double(k) + 0.5) / Double(n)
            while i + 1 < seen.count, seen[i + 1].t <= t { i += 1 }
            return i
        }
        var rest = seen[samples[0]].cells
        let changed = Set(samples).reduce(into: [Float](repeating: 0, count: rest.count)) { $0 = vDSP.add($0, vDSP.absolute(vDSP.subtract(seen[$1].cells, rest))) }
        for c in changed.indices where changed[c] > 0.5 { rest[c] = samples.map { seen[$0].cells[c] }.sorted()[n / 2] }
        return rest
    }

    /// When the level starts to rise from rest, and when it has fallen by half again, from picture `from` on.
    private func beats(_ of: Level, _ from: Int) -> (on: [CFTimeInterval], off: [CFTimeInterval]) {
        let level = seen[from...].map { of($0.cells) }
        var (on, off): ([CFTimeInterval], [CFTimeInterval]) = ([], []), low = level[0] < 0.15
        for i in level.indices {
            if low, level[i] > 0.3 {
                var j = i
                while j > 1, level[j - 1] > 0.08, level[j - 1] < level[j] { j -= 1 }
                on.append(seen[from + j].t)
                low = false
            } else if level[i] < 0.5, off.count < on.count, i > 0, level[i - 1] >= 0.5 {
                off.append(seen[from + i].t)
            }
            if level[i] < 0.15 { low = true }
        }
        return (on, off)
    }

    /// Changes after a quiet moment, when each shows something new.
    private func jumps() -> [CFTimeInterval] {
        var times: [CFTimeInterval] = [], before: [[Float]] = []
        for i in seen.indices.dropFirst() where seen[i].t - seen[i - 1].t >= 0.08 {
            if before.contains(where: { difference($0, seen[i - 1].cells) < 1.5 }) { return [] }
            times.append(seen[i].t)
            before.append(seen[i - 1].cells)
        }
        return times
    }

    private func even(_ times: [CFTimeInterval], _ ends: [CFTimeInterval], _ level: Level?, _ count: Int, _ now: CFTimeInterval) -> Repeat? {
        let gaps = zip(times.dropFirst(), times).map(-)
        guard !gaps.isEmpty else { return nil }
        let recent = gaps.suffix(count - 1).sorted(), gap = recent[recent.count / 2]
        let regular = Array(times.suffix(gaps.reversed().prefix { abs($0 - gap) <= 0.2 * gap }.count + 1))
        let overdue = regular.count >= max(2, min(3, count - 1)) && now - regular.last! > 1.3 * gap
        guard gap >= 0.1, regular.count >= count || overdue else { return nil }
        return Repeat(times: regular, rhythm: Rhythm(on: regular, off: ends.filter { $0 > regular[0] }), level: level,
                      fed: max(times.last!, ends.last ?? 0))
    }

    struct Path {
        var points: [(t: CFTimeInterval, at: CGPoint)] = []
        /// Where it stood before the first of them.
        var from: CGPoint?
        /// False while its old place can still be taken for the thing.
        var sure = true
        /// The longest time from one of its pictures to the next.
        var gap: Double { zip(points.dropFirst(), points).map { $0.t - $1.t }.max() ?? 0 }
    }

    /// Where the thing that is new or moving was in the last pictures, in points of a picture of `size`: those of the last
    /// 0.15 s, or the last three when fewer come. `part` is where it is looked for first. `shade`: the cells say how much
    /// of a colour they show, and only this nearness and what is nearer counts.
    func path(shade: Int?, size: CGSize, part: CGRect) -> Path {
        guard let last = seen.last else { return Path() }
        let (rest, sure) = shade != nil ? (nil, true) : behind(last.t - seen[0].t < 1.5 ? seen[0].cells : resting(0, last.t), part)
        var path = Path(sure: sure), near: CGRect?, next = last.t
        // From the last picture back, each time where it was in the next one, since something else can look like it.
        for (t, cells) in seen.reversed() {
            // After a longer time it stood there, or something else did.
            let stood = next - t > 0.15, reach = stood ? 0 : max(0, next - t - 0.02) * 1000
            guard stood || t > last.t - 0.15 || path.points.count < 3,
                  let (at, box) = Self.centre(rest.map { Self.apart(cells, $0) } ?? Array(nearer(cells, shade!)),
                                              near?.insetBy(dx: -reach / size.width, dy: -reach / size.height) ?? part, only: near != nil) else { break }
            let p = CGPoint(x: at.x * size.width, y: at.y * size.height)
            if stood { path.from = sure ? p : nil; break }
            path.points.insert((t, p), at: 0)
            (near, next) = (box, t)
        }
        return path
    }

    /// The picture `rest` without the thing that has moved since, where the last picture shows what is behind it.
    /// `sure`: one colour explains all that changed, so its old place and its new one are not mixed up.
    private func behind(_ rest: [Float], _ part: CGRect) -> (rest: [Float], sure: Bool) {
        let now = seen.last!.cells, n = now.count / 3, size = Int(Double(n).squareRoot()), level = Self.apart(now, rest)
        func cell(_ a: [Float], _ c: Int) -> SIMD3<Float> { SIMD3(a[c], a[c + n], a[c + 2 * n]) }
        func around(_ c: Int) -> [Int] { [c % size > 0 ? c - 1 : -1, c % size < size - 1 ? c + 1 : -1, c - size, c + size].filter { (0..<n).contains($0) } }
        let all = level.indices.filter { level[$0] >= 3 }, inPart = all.filter {
            part.contains(CGPoint(x: (Double($0 % size) + 0.5) / Double(size), y: (Double($0 / size) + 0.5) / Double(size)))
        }
        let changed = inPart.isEmpty ? all : inPart
        guard let top = changed.max(by: { level[$0] < level[$1] }) else { return (rest, true) }
        let strong = changed.filter { level[$0] > level[top] / 2 }
        let some = stride(from: 0, to: changed.count, by: changed.count / 200 + 1).map { changed[$0] }
        let apart = some.reduce(0) { $0 + simd_distance(cell(now, $1), cell(rest, $1)) }
        // One colour that each changed cell has more of or less of. A mix, at the edge of the thing, is not as far from the others.
        var color = SIMD3<Float>(), most = Float(0)
        for i in stride(from: 0, to: strong.count, by: strong.count / 12 + 1) {
            for one in [cell(now, strong[i]), cell(rest, strong[i])] {
                let far = some.map { SIMD2(simd_distance(cell(rest, $0), one), simd_distance(cell(now, $0), one)) }
                let all = far.reduce(0) { $0 + $1.x + $1.y }
                if all > most, far.reduce(0, { $0 + abs($1.x - $1.y) }) > 0.96 * apart { (color, most) = (one, all) }
            }
        }
        // It is the thing's, or what is behind it, which is all around it too.
        let beside = Set(changed.flatMap { around($0) + around($0).flatMap(around) }.filter { level[$0] < 3 })
        let share = Double(beside.count { simd_distance(cell(now, $0), color) < 30 }) / Double(max(1, beside.count))
        let sure = most > 0 && (share < 0.4 || share > 0.55)
        let thing = !sure || share < 0.4
        if !sure {
            // What moved a moment ago still differs from the first picture at its old place, but no longer changes.
            let before = seen[seen.lastIndex { $0.t <= seen.last!.t - 0.1 } ?? 0].cells
            guard let top = Self.top(vDSP.minimum(level, Self.apart(now, before)), part) else { return (rest, false) }
            color = cell(now, top)
        }
        var out = rest, left = [Bool](repeating: false, count: n), known = left, came: [Int] = []
        for c in 0..<n where level[c] > 0 {
            known[c] = level[c] >= 3
            if (simd_distance(cell(rest, c), color) < simd_distance(cell(now, c), color)) == thing {
                left[c] = known[c]
                for i in [c, c + n, c + 2 * n] { out[i] = now[i] }
            } else if known[c] { came.append(c) }
        }
        // Between its new place and the one it left, it covers what is behind it in both pictures.
        guard sure, let top = came.max(by: { level[$0] < level[$1] }) else { return (out, sure) }
        let empty = thing ? cell(rest, top) : color, whole = color - empty
        func covered(_ c: Int) -> Bool {
            let d = cell(now, c) - empty
            guard thing else { return simd_length(d) > 25 }
            let along = simd_dot(d, whole) / simd_length_squared(whole)
            return along > 0.7 && simd_length(d - along * whole) < 0.3 * simd_length(d)
        }
        var i = 0, hidden: [Int] = [], open = came, touches = false
        while i < open.count {
            for c in around(open[i]) {
                if left[c], i >= came.count { touches = true }
                if !known[c], covered(c) { known[c] = true; open.append(c); hidden.append(c) }
            }
            i += 1
        }
        if touches { for c in hidden { (out[c], out[c + n], out[c + 2 * n]) = (empty.x, empty.y, empty.z) } }
        return (out, sure)
    }

    /// How far each cell is from another picture, in the colour channel that differs most.
    private static func apart(_ a: [Float], _ b: [Float]) -> [Float] {
        let n = a.count / 3, all = vDSP.absolute(vDSP.subtract(a, b))
        let two: [Float] = vDSP.maximum(all[0..<n], all[n..<2 * n])
        return vDSP.maximum(two, Array(all[(2 * n)...]))
    }

    /// The cell with the highest level, if there is one in `part` one of those. `only`: not one elsewhere.
    private static func top(_ level: [Float], _ part: CGRect, only: Bool = false) -> Int? {
        let n = Int(Double(level.count).squareRoot()), size = CGFloat(n)
        func cells(_ from: CGFloat, _ to: CGFloat) -> Range<Int> { max(0, Int(from * size))..<min(n, max(Int(from * size) + 1, Int((to * size).rounded(.up)))) }
        var near: Int?
        for y in cells(part.minY, part.maxY) { for i in cells(part.minX, part.maxX).map({ y * n + $0 }) where level[i] >= 3 && level[i] > near.map({ level[$0] }) ?? 0 { near = i } }
        if only || near != nil { return near }
        let (i, most) = vDSP.indexOfMaximum(level)
        return most >= 3 ? Int(i) : nil
    }

    /// Where a moving thing with this path will be at `t`, on along its line.
    static func place(_ path: Path, at t: CFTimeInterval) -> CGPoint? {
        guard let last = path.points.last, t - last.t < 0.5 else { return path.points.last?.at }
        // Only the last part of the path is straight after a turn.
        for (seconds, off) in [(1, 3.0), (0.08, 6.0)] {
            let p = path.points.filter { $0.t > last.t - seconds }, n = Double(p.count)
            guard last.t - p[0].t > 0.03 else { break }
            let (mt, mx, my) = (p.reduce(0) { $0 + $1.t } / n, p.reduce(0) { $0 + $1.at.x } / n, p.reduce(0) { $0 + $1.at.y } / n)
            let all = p.reduce(0) { $0 + ($1.t - mt) * ($1.t - mt) }
            let (vx, vy) = (p.reduce(0) { $0 + ($1.t - mt) * ($1.at.x - mx) } / all, p.reduce(0) { $0 + ($1.t - mt) * ($1.at.y - my) } / all)
            func on(_ t: CFTimeInterval) -> CGPoint { CGPoint(x: mx + vx * (t - mt), y: my + vy * (t - mt)) }
            if p.allSatisfy({ hypot($0.at.x - on($0.t).x, $0.at.y - on($0.t).y) < off }) { return on(t) }
        }
        return last.at
    }

    /// The centre of the thing around the top cell, and the cells it covers.
    private static func centre(_ level: [Float], _ part: CGRect, only: Bool) -> (at: CGPoint, box: CGRect)? {
        guard let top = top(level, part, only: only) else { return nil }
        let n = Int(Double(level.count).squareRoot())
        var blob = [top], known = [Bool](repeating: false, count: level.count), i = 0
        known[top] = true
        func add(_ x: Int, _ y: Int, over least: Float) {
            guard (0..<n).contains(x), (0..<n).contains(y), !known[y * n + x], level[y * n + x] > least else { return }
            known[y * n + x] = true
            blob.append(y * n + x)
        }
        while i < blob.count {
            for (dx, dy) in [(-1, 0), (1, 0), (0, -1), (0, 1)] { add(blob[i] % n + dx, blob[i] / n + dy, over: level[top] * 0.15) }
            i += 1
        }
        // Its edge covers little of some cells, which moves the centre as it crosses them.
        for c in blob { for dy in -1...1 { for dx in -1...1 { add(c % n + dx, c / n + dy, over: -.infinity) } } }
        let all = blob.reduce(0) { $0 + level[$1] }
        let (xs, ys, size) = (blob.map { $0 % n }, blob.map { $0 / n }, CGFloat(n))
        return (CGPoint(x: CGFloat(blob.reduce(0) { $0 + level[$1] * (Float($1 % n) + 0.5) } / all) / size,
                        y: CGFloat(blob.reduce(0) { $0 + level[$1] * (Float($1 / n) + 0.5) } / all) / size),
                CGRect(x: CGFloat(xs.min()!) / size, y: CGFloat(ys.min()!) / size,
                       width: CGFloat(xs.max()! - xs.min()! + 1) / size, height: CGFloat(ys.max()! - ys.min()! + 1) / size))
    }
}

private func difference(_ a: [Float], _ b: [Float]) -> Float { vDSP.maximumMagnitude(vDSP.subtract(a, b)) }
private func distance(_ a: [Float], _ b: [Float]) -> Float { vDSP.distanceSquared(a, b) }

/// Of the four grids of a colour: how much each cell shows of what is at least this near to it, 1 to 4.
private func nearer(_ cells: [Float], _ shade: Int) -> ArraySlice<Float> {
    let n = cells.count / 4
    return cells[(shade - 1) * n..<shade * n]
}

/// Whether that is most of the region, as a page behind the thing is.
private func fills(_ cells: [Float], _ shade: Int) -> Bool { vDSP.mean(nearer(cells, shade)) > 128 }

/// A grid of `n` x `n` cells of `part` of a BGRA picture: their mean blue, then green, then red. With `color`, a `Hue.table()`,
/// four grids instead: how much each cell shows of what matches it, then of what is nearer to it.
func gridCells(_ buffer: CVPixelBuffer, color: [UInt64]?, n: Int = 32, part: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)) -> [Float]? {
    let (width, height) = (CGFloat(CVPixelBufferGetWidth(buffer)), CGFloat(CVPixelBufferGetHeight(buffer)))
    let samples = 384 / n, x0 = Int((part.minX * width).rounded()), y0 = Int((part.minY * height).rounded())
    let w = Int((part.maxX * width).rounded()) - x0, h = Int((part.maxY * height).rounded()) - y0
    guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
          CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    guard let first = CVPixelBufferGetBaseAddress(buffer)?.assumingMemoryBound(to: UInt8.self) else { return nil }
    let row = CVPixelBufferGetBytesPerRow(buffer), base = first + y0 * row + x0 * 4
    var cells = [Float](repeating: 0, count: n * n * (color == nil ? 3 : 4))
    for cy in 0..<n {
        for cx in 0..<n {
            let (left, top) = (w * cx / n, h * cy / n), right = max(left + 1, w * (cx + 1) / n), bottom = max(top + 1, h * (cy + 1) / n)
            var (b, g, r, count) = (0, 0, 0, 0), hits: UInt64 = 0
            // At most 384 x 384 pixels in all.
            for y in stride(from: top, to: bottom, by: (bottom - top + samples - 1) / samples) {
                for x in stride(from: left, to: right, by: (right - left + samples - 1) / samples) {
                    let p = base + y * row + x * 4
                    if let color {
                        hits += color[Int(p[2] >> 3) << 10 | Int(p[1] >> 3) << 5 | Int(p[0] >> 3)]
                    } else { (b, g, r) = (b + Int(p[0]), g + Int(p[1]), r + Int(p[2])) }
                    count += 1
                }
            }
            let c = cy * n + cx
            if color != nil {
                for k in 0..<4 { cells[k * n * n + c] = Float((hits >> (16 * k) & 0xffff) * 255) / Float(count) }
            } else {
                (cells[c], cells[n * n + c], cells[2 * n * n + c]) = (Float(b) / Float(count), Float(g) / Float(count), Float(r) / Float(count))
            }
        }
    }
    return cells
}

/// Where `text` stands in `line` as whole words. After a sign at its end anything can follow: "10." is in "10.6".
func wholeWords(_ text: String, in line: String) -> Range<String.Index>? {
    let words = text.split(whereSeparator: \.isWhitespace).map { NSRegularExpression.escapedPattern(for: String($0)) }.joined(separator: #"\s+"#)
    let end = text.last { !$0.isWhitespace }.map { $0.isLetter || $0.isNumber } == false ? "" : #"(?![\p{L}\p{N}])"#
    return line.range(of: #"(?<![\p{L}\p{N}])"# + words + end, options: [.regularExpression, .caseInsensitive])
}

/// Where `text` stands in the picture as whole words, in parts of it.
func find(_ text: String, in buffer: CVPixelBuffer) -> CGPoint? {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .fast
    request.usesLanguageCorrection = false
    try? VNImageRequestHandler(cvPixelBuffer: buffer).perform([request])
    for line in request.results ?? [] {
        guard let best = line.topCandidates(1).first,
              let r = wholeWords(text, in: best.string) else { continue }
        let box = (try? best.boundingBox(for: r))?.boundingBox ?? line.boundingBox
        return CGPoint(x: box.midX, y: 1 - box.midY)
    }
    return nil
}

/// Looks at one region of a display for a `when` step, in a capture stream of its own.
final class Eye: NSObject, SCStreamOutput, @unchecked Sendable {
    struct Sight: Sendable {
        /// When it happened, by the display's own time of the picture.
        var at: CFTimeInterval
        var interval: Double?
        var times: [CFTimeInterval] = []
    }

    let region: CGRect, seen: Seen
    /// What is captured: the region with some of its surroundings, where a thing that comes in or is cut by the border is
    /// seen whole.
    let view: CGRect
    private let follows: Bool
    /// The region in parts of `view`.
    private let part: CGRect
    private let queue = DispatchQueue(label: "moonwalk.eye", qos: .userInteractive)
    private let reader = DispatchQueue(label: "moonwalk.eye.text", qos: .userInteractive)
    // On `queue`:
    private var stream: SCStream?
    private var glimpses = Glimpses(), wide = Glimpses()
    private var reference: [Float]?
    /// For a colour: since when each cell shows less of it than `reference`, and the most it showed since.
    private var less: [Int: (since: CFTimeInterval, most: Float)] = [:]
    /// Until when it is known what the region shows. While nothing changes, the stream says so with each picture time.
    private var checked: CFTimeInterval?
    private var began = CFTimeInterval.infinity
    private var end: CFTimeInterval = 0
    private var answer: (@Sendable (Sight?) -> Void)?
    private var ticks: DispatchSourceTimer?
    /// The newest picture and the time when repeats were last looked for.
    private var looked: (last: CFTimeInterval?, at: CFTimeInterval) = (nil, 0)
    private var unread: (CVPixelBuffer, CFTimeInterval)?
    private var reading = false, closed = false
    private var textAt: CGPoint?
    private var found: Glimpses.Repeat?
    /// How long before its picture a beat happened: an app draws ahead and the display shows it later, about two pictures.
    private var lead = 0.0

    private let color: [UInt64]?

    init(region: CGRect, seen: Seen, screen: CGRect) {
        (self.region, self.seen) = (region, seen)
        if case .color(let c) = seen { color = c.table() } else { color = nil }
        follows = color != nil || seen == .change
        view = follows ? region.insetBy(dx: -64, dy: -64).intersection(screen) : region
        part = CGRect(x: (region.minX - view.minX) / view.width, y: (region.minY - view.minY) / view.height,
                      width: region.width / view.width, height: region.height / view.height)
    }

    func open(_ screen: DisplayInfo) async throws {
        let content = try await screenContent()
        guard let display = content.displays.first(where: { $0.displayID == screen.id }) else { return }
        let cfg = SCStreamConfiguration()
        cfg.sourceRect = view.offsetBy(dx: -screen.bounds.minX, dy: -screen.bounds.minY)
        let scale = min(displayScreen(screen.id).scale, 1600 / max(view.width, view.height))
        (cfg.width, cfg.height) = (max(32, Int(view.width * scale)), max(32, Int(view.height * scale)))
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 120)
        cfg.pixelFormat = kCVPixelFormatType_32BGRA
        cfg.colorSpaceName = CGColorSpace.sRGB
        cfg.showsCursor = false
        let rate = CGDisplayCopyDisplayMode(screen.id)?.refreshRate ?? 0
        queue.sync { lead = 2 / (rate > 0 ? rate : 60) }
        let s = SCStream(filter: captureFilter(content, display: display), configuration: cfg, delegate: nil)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await s.startCapture()
        let late = queue.sync { () -> Bool in
            if !closed { stream = s }
            return closed
        }
        if late { try? await s.stopCapture() }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard let info = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let status = info[.status] as? Int else { return }
        let t = shownAt(info) ?? CACurrentMediaTime()
        if status == SCFrameStatus.idle.rawValue { checked = max(checked ?? t, t) }
        if status == SCFrameStatus.complete.rawValue, let buffer = sb.imageBuffer { see(buffer, at: t) }
    }

    /// For tests, a picture that did not come from a stream, or nil for its word that nothing changed.
    func show(_ buffer: CVPixelBuffer?, at t: CFTimeInterval) {
        nonisolated(unsafe) let buffer = buffer
        queue.async { if let buffer { self.see(buffer, at: t) } else { self.checked = t } }
    }

    private func see(_ buffer: CVPixelBuffer, at t: CFTimeInterval) {
        guard !closed, let cells = gridCells(buffer, color: color, part: part) else { return }
        checked = max(checked ?? t, t)
        if follows {
            // In finer cells, since the centre of a thing is as exact as they are. A small picture has no use for them.
            let n = CVPixelBufferGetWidth(buffer) < 256 ? 32 : 64
            if let all = n == 32 && view == region ? cells : gridCells(buffer, color: color, n: n) { wide.add(all, at: t, keep: 2) }
        }
        guard glimpses.add(cells, at: t) else { return }
        if case .text = seen {
            unread = (buffer, t)
            return read()
        }
        guard t > began, let before = reference else { return reference = cells }
        switch seen {
        case .change: if difference(before, cells) >= 3 { tell(Sight(at: t)) }
        case .color: if more(cells, at: t) { tell(Sight(at: t)) }
        default: break
        }
    }

    /// Whether a cell shows more of the colour than in `reference`, or than it did for 0.3 s since: a shorter gap is a
    /// page that is drawn again or a button that is pressed. On a page that matches the colour, a nearer shade counts.
    private func more(_ cells: [Float], at t: CFTimeInterval) -> Bool {
        let n = cells.count / 4, page = fills(reference!, 1), counts = (1...4).map { $0 == 1 || page && !fills(reference!, $0) }
        for c in cells.indices {
            if let l = less[c], t - l.since >= 0.3 { (reference![c], less[c]) = (l.most, nil) }
            if counts[c / n], cells[c] - reference![c] >= 50 { return true }
            less[c] = cells[c] < reference![c] ? (less[c]?.since ?? t, max(less[c]?.most ?? 0, cells[c])) : nil
        }
        return false
    }

    private func read() {
        guard case .text(let text) = seen, !reading, answer != nil, let (picture, t) = unread else { return }
        (reading, unread) = (true, nil)
        nonisolated(unsafe) let buffer = picture
        reader.async {
            let at = find(text, in: buffer)
            self.queue.async {
                self.reading = false
                guard let at else { return self.read() }
                self.textAt = at
                self.tell(Sight(at: t))
            }
        }
    }

    /// It has answered, also when that has not reached the session yet.
    var fired: Bool { queue.sync { began < .infinity && answer == nil } }

    /// Calls `answer` once with what was seen, or nil after `limit` seconds or `close()`. Changes in the first `grace`
    /// seconds are the effect of the step before. A colour counts from `-grace` seconds ago when that is negative, and
    /// with `unseen` also when it was there before: Claude has no picture that shows it.
    func begin(grace: Double, limit: Double, unseen: Bool = false, _ answer: @escaping @Sendable (Sight?) -> Void) {
        queue.async {
            guard !self.closed else { return answer(nil) }
            let now = CACurrentMediaTime()
            (self.answer, self.began, self.end) = (answer, unseen ? 0 : now + grace, now + limit)
            self.read()
            let ticks = DispatchSource.makeTimerSource(flags: .strict, queue: self.queue)
            ticks.schedule(deadline: .now(), repeating: 0.02, leeway: .milliseconds(1))
            ticks.setEventHandler { self.tick() }
            self.ticks = ticks
            ticks.resume()
            guard self.color != nil else { return }
            let seen = self.glimpses.seen, i = seen.lastIndex { $0.t <= self.began } ?? 0
            self.reference = unseen ? [Float](repeating: 0, count: 4 * 32 * 32) : seen.isEmpty ? nil : seen[i].cells
            if let came = seen.dropFirst(unseen ? 0 : i + 1).first(where: { self.more($0.cells, at: $0.t) }) { self.tell(Sight(at: came.t)) }
        }
    }

    private func tick() {
        let now = CACurrentMediaTime()
        switch seen {
        case .still(let quiet) where now - max(began, glimpses.seen.last?.t ?? now) >= quiet: tell(Sight(at: now))
        case .repeats(let n) where now > began && (glimpses.seen.last?.t != looked.last || now - looked.at > 0.1):
            looked = (glimpses.seen.last?.t, now)
            if glimpses.seen.first.map({ $0.t < began }) == true { glimpses.start(at: began) }
            if let r = glimpses.repeats(n, at: now) {
                found = r
                tell(Sight(at: r.rhythm.at(Double(r.rhythm.count)) - lead, interval: r.rhythm.interval, times: r.times.map { $0 - lead }))
            }
        default: break
        }
        if now > end { tell(nil) }
    }

    private func tell(_ sight: Sight?) {
        ticks?.cancel()
        ticks = nil
        let answer = answer
        self.answer = nil
        answer?(sight)
    }

    /// Ends the wait with something seen in another capture.
    func saw(at t: CFTimeInterval) { queue.async { self.tell(Sight(at: t)) } }

    /// The rhythm it told or last gave here, and the one by all beats seen until now, both as they happened.
    func follow(inputs: [CFTimeInterval]) -> (was: Rhythm, is: Rhythm)? {
        queue.sync {
            guard var r = found else { return nil }
            glimpses.follow(&r, inputs: inputs)
            defer { found = r }
            return (found!.rhythm.earlier(by: lead), r.rhythm.earlier(by: lead))
        }
    }

    /// Which shades are the thing, nil without a colour: all that match, or the nearest there is when a page behind it
    /// matches too. On `queue`.
    private var shade: Int? {
        guard color != nil else { return nil }
        guard let now = glimpses.seen.last?.cells, fills(now, 1) else { return 1 }
        return (2...4).last { !fills(now, $0) && vDSP.maximum(nearer(now, $0)) >= 50 } ?? 1
    }

    /// The path of what was seen while it moves, in points of `view`. On `queue`.
    private func moving() -> Glimpses.Path? {
        let path = wide.path(shade: shade, size: view.size, part: part)
        // It stopped when its next picture did not come although the stream went on.
        guard let b = path.points.last, let a = path.from ?? path.points.first?.at, hypot(b.at.x - a.x, b.at.y - a.y) > (path.sure ? 1.5 : 3),
              checked! - b.t < max(0.1, 1.5 * path.gap) else { return nil }
        return path
    }

    /// How long until there are enough pictures of something that moves to tell where it goes, 0 for what stands still.
    /// To ask again after it, or sooner.
    func untilFollowed(now: CFTimeInterval = CACurrentMediaTime()) -> Double {
        queue.sync {
            guard let checked else { return 0 }
            // The capture is held up. What it shows next can be elsewhere.
            if now - checked > 0.05 { return max(0, checked + 0.15 - now) }
            guard let path = moving(), let a = path.points.first, let b = path.points.last else { return 0 }
            if !path.sure, b.t - wide.seen[0].t < 0.6 { return max(0, wide.seen[1].t + 0.3 - now) }
            if b.t - a.t > 0.1 || path.gap > 0.06 { return 0 }
            return max(0, max(a.t + 0.12, b.t + (path.gap > 0 ? 1.3 * path.gap : 0.12)) - now)
        }
    }

    /// The centre of what was seen, in global points, where an app has it at `t`.
    func place(at t: CFTimeInterval) -> CGPoint? {
        queue.sync {
            if let path = moving(), let p = Glimpses.place(path, at: t + lead) {
                return CGPoint(x: view.minX + min(view.width, max(0, p.x)), y: view.minY + min(view.height, max(0, p.y)))
            }
            let p = textAt.map { CGPoint(x: $0.x * region.width, y: $0.y * region.height) }
                ?? glimpses.path(shade: shade, size: region.size, part: CGRect(x: 0, y: 0, width: 1, height: 1)).points.last?.at
            return p.map { CGPoint(x: region.minX + $0.x, y: region.minY + $0.y) }
        }
    }

    func close() {
        queue.async {
            self.closed = true
            self.tell(nil)
            nonisolated(unsafe) let s = self.stream
            self.stream = nil
            if s != nil { Task { try? await s?.stopCapture() } }
        }
    }
}

extension Session {
    /// Opens the capture for the `when` steps among `steps` whose region is known, then calls `body` on `q`.
    func openEyes(_ steps: [Step], _ body: @escaping @Sendable () -> Void) {
        let all = displays()
        var opening: [(Eye, DisplayInfo)] = []
        for step in steps {
            guard let seen = step.seen, eyes[step.command.id] == nil else { continue }
            if case .check = seen { continue }
            if seen == .answer { continue }
            guard let wanted = region(of: step),
                  let d = all.max(by: { $0.bounds.intersection(wanted).area < $1.bounds.intersection(wanted).area }) else { continue }
            let area = wanted.intersection(d.bounds)
            guard area.width >= 4, area.height >= 4 else { continue }
            let eye = Eye(region: area, seen: seen, screen: d.bounds)
            eyes[step.command.id] = eye
            opening.append((eye, d))
        }
        if let openEye { opening.forEach { openEye($0.0) } } else if !opening.isEmpty {
            Task { [opening] in
                await withTaskGroup(of: Void.self) { g in
                    for (eye, display) in opening {
                        g.addTask { do { try await eye.open(display) } catch { log("region not captured: \(error.localizedDescription)") } }
                    }
                }
                self.q.async(execute: body)
            }
            return
        }
        q.async(execute: body)
    }

    /// The part of the screen that a `when` step looks at, the front window if it names none.
    func region(of step: Step) -> CGRect? {
        if let r = step.command.region { return CGRect(x: r[0], y: r[1], width: r[2], height: r[3]) }
        if let target = step.command.target {
            guard case .found(let r) = ax.resolve(target) else { return nil }
            return r.node.frame
        }
        return ax.q.sync { ax.window.flatMap(frameOf) }
    }

    /// Runs a `when` step: waits until what it names is seen. That moment is 0 on the clock of the steps that follow.
    func when(_ step: Step, _ token: Int, done: @escaping @Sendable (Outcome) -> Void) {
        let now = CACurrentMediaTime(), limit = Double(step.command.ms ?? 10_000) / 1000, acted = actedAt
        actedAt = now
        if case .check(let check)? = step.seen { return whenPassed(check, token, until: now + limit, done: done) }
        // A change that nothing acts on can be told like an answer: a wrong guess clicks nothing.
        if step.seen == .answer || step.seen == .change && inputs.last?.t ?? 0 > pictureAt && plan!.steps[plan!.next...].allSatisfy({ noInputActions.contains($0.command.action) }) {
            answering = answer(in: step)
            return whenAnswered(token, until: now + limit, done: done)
        }
        // What Claude waits for can have come since its picture was taken.
        let before = plan.flatMap { $0.next > 1 ? $0.steps[$0.next - 2].command.action : nil }
        let afterInput = before.map(timedActions.contains) == true
        answering = nil
        switch step.seen {
        case .change, .color:
            guard before == nil || afterInput, let since = answer(in: step), before == nil || since.acted != nil else { break }
            answering = since
            if case .color(let hue) = step.seen { answering!.hue = hue }
            if came(now) {
                let place = answering!.place.map { ", at (\(Int($0.x)), \(Int($0.y)))" } ?? ""
                seen(at: now, every: nil)
                return done(.ok(detail: "it had already changed since your last \(since.acted == nil ? "picture" : "input")\(place)"))
            }
        default: break
        }
        guard let eye = eyes[step.command.id] else {
            return openEyes([step]) { [id = step.command.id] in
                guard let step = self.step(token), self.eyes[id] != nil else {
                    return done(.nack(reason: "target_not_found", detail: "no such region on a display"))
                }
                self.when(step, token, done: done)
            }
        }
        lastEye = eye
        // A light can come on sooner after a click than the click's own change ends, but the click does not have its colour.
        var grace = afterInput ? 0.15 : 0
        if grace > 0, case .color = step.seen { grace = acted - now }
        lookBack(token, plan!.next)
        let tell: @Sendable (Eye.Sight?) -> Void = { sight in
            guard self.runs(token), self.plan != nil else { return done(.nack(reason: "user_takeover", detail: nil)) }
            guard let sight else { return done(.failed("not seen within \(Int(limit * 1000)) ms")) }
            var zero = sight.at
            if let every = sight.interval {
                // Fewer than expected came: join a later one instead of starting late.
                let first = self.plan!.following.flatMap { $0.at(every) } ?? 0
                zero += every * max(0, ((CACurrentMediaTime() + 0.05 - zero - Double(first) / 1000) / every).rounded(.up))
            }
            self.seen(at: zero, every: sight.interval)
            let clock = self.plan!.clock!
            var said = "seen \(Int(((sight.at - now) * 1000).rounded())) ms after it began"
            if let every = sight.interval {
                said = "changes at ms \(sight.times.map { String(clock.ms($0)) }.joined(separator: ", ")), \(Int((every * 1000).rounded())) ms apart"
            } else if let p = eye.place(at: sight.at) { said += ", at (\(Int(p.x)), \(Int(p.y)))" }
            done(.ok(detail: said))
        }
        let unseen = before == nil && glances.all.first.map { $0.t > pictureAt } ?? true
        eye.begin(grace: grace, limit: limit, unseen: unseen) { sight in self.q.async { tell(sight) } }
    }

    /// Whether the region has changed since Claude's last picture, or since our last input by more than that input's own
    /// change, or has the colour now. What still moves is left to the capture of the wait, which can follow it.
    private func came(_ now: CFTimeInterval) -> Bool {
        guard answering?.moving(at: now) == false else { return false }
        return answering?.hue == nil ? answering?.seen(at: now, quiet: 0)?.sure == true : answering?.place != nil
    }

    /// The picture of a change just before the wait can come after it began, and the capture of the wait then starts with
    /// that change already there.
    private func lookBack(_ token: Int, _ step: Int) {
        guard runs(token), plan?.next == step, answering != nil else { return }
        let now = CACurrentMediaTime()
        if came(now) { lastEye?.saw(at: now) } else { wake(at: now + 0.05, token) { self.lookBack(token, step) } }
    }

    private func whenPassed(_ check: Check, _ token: Int, until end: CFTimeInterval, done: @escaping @Sendable (Outcome) -> Void) {
        let now = CACurrentMediaTime()
        guard runs(token), plan != nil else { return done(.nack(reason: "user_takeover", detail: nil)) }
        if check.passes(checkScreen()) {
            seen(at: now, every: nil)
            plan!.baseline = nil  // the check says what is in front now
            return done(.ok(detail: "seen \(Int((now - actedAt) * 1000)) ms after it began"))
        }
        if now > end { return done(.failed("not seen in time")) }
        wake(at: now + 0.015, token) { self.whenPassed(check, token, until: end, done: done) }
    }

    func seen(at zero: CFTimeInterval, every: Double?) {
        plan!.clock = TimedRun(zero: zero, first: 0)
        plan!.interval = every
        plan!.baseline?.modals = windowGuard().modals  // a dialog may be what it waited for
    }

    /// `due` of the running step by the beats seen until now. Moves the clock of the plan with them.
    func followed(_ due: CFTimeInterval) -> CFTimeInterval {
        guard plan?.interval != nil, let c = plan?.clock, let (was, now) = lastEye?.follow(inputs: inputs.map(\.t)), was != now else { return due }
        func moved(_ t: CFTimeInterval) -> CFTimeInterval { now.at((t - was.start) / was.interval) }
        plan!.clock = TimedRun(zero: moved(c.zero), first: c.first, late: c.late * now.interval / was.interval, last: c.last)
        plan!.interval = now.interval
        return moved(due)
    }

    func closeEyes() {
        eyes.values.forEach { $0.close() }
        eyes = [:]
        lastEye = nil
        answering = nil
    }
}

private extension CGRect {
    var area: CGFloat { isNull ? 0 : width * height }
}
