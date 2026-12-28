import Metal
import Synchronization
import Vision
import simd

/// Colours from 0 to 1.
private typealias RGB = SIMD3<Float>
@inline(__always) private func apart(_ a: RGB, _ b: RGB) -> Float { simd_reduce_add(simd_abs(a - b)) / 3 }
private func nearest(_ c: RGB, _ all: [RGB]) -> Float { all.reduce(1) { min($0, apart($1, c)) } }

/// Finds a thing that was marked in one picture in others, by its shape and its colours: moved, a little larger or
/// smaller, and with `turns` at any angle. What looks like it in the first picture and was not marked is refused later.
final class ThingFinder {
    struct Pixels {
        var w: Int, h: Int, rgba: [UInt8]
        func cut(_ x: Int, _ y: Int, _ w: Int, _ h: Int) -> Pixels {
            Pixels(w: w, h: h, rgba: (y..<y + h).flatMap { (row: Int) -> ArraySlice<UInt8> in
                let from = (row * self.w + x) * 4
                return rgba[from..<from + w * 4]
            })
        }
        /// The colour between pixels.
        @inline(__always) fileprivate static func at(_ p: UnsafePointer<UInt8>, _ w: Int, _ h: Int, _ x: Float, _ y: Float) -> RGB {
            let x = min(max(x, 0), Float(w) - 1.001), y = min(max(y, 0), Float(h) - 1.001), i = Int(x), j = Int(y), u = x - Float(i), v = y - Float(j)
            @inline(__always) func c(_ i: Int, _ j: Int) -> RGB { let q = p + (j * w + i) * 4; return RGB(Float(q[0]), Float(q[1]), Float(q[2])) }
            return ((c(i, j) * (1 - u) + c(i + 1, j) * u) * (1 - v) + (c(i, j + 1) * (1 - u) + c(i + 1, j + 1) * u) * v) / 255
        }
    }
    struct Found {
        var box: CGRect
        /// 0 is the best.
        var score: Double
        /// 8 x 8 colours of the thing as if it stood like the marked one, 0 to 255.
        var look: [[Int]] {
            let r = Patch.rim, w = Double(patch.w - 2 * r - 1), h = Double(patch.h - 2 * r - 1)
            return (0..<64).map { i in
                let c = patch[r + Int((w * (Double(i & 7) + 0.5) / 8).rounded()), r + Int((h * (Double(i >> 3) + 0.5) / 8).rounded())]
                return (0..<3).map { Int(c[$0] * 255) }
            }
        }
        fileprivate var patch: Patch
        fileprivate var middle: SIMD2<Double> { [box.midX, box.midY] }
        fileprivate func covers(_ p: SIMD2<Double>) -> Bool { abs(box.midX - p.x) < box.width / 2 && abs(box.midY - p.y) < box.height / 2 }
    }

    // MARK: What was marked

    /// The marked thing with `rim` pixels around it, or another place turned and sized like it.
    fileprivate struct Patch {
        static let rim = 3
        var w = 0, h = 0, colors: [RGB] = []
        subscript(_ x: Int, _ y: Int) -> RGB { colors[y * w + x] }
    }

    private struct Mark {
        var patch = Patch(), on: [Bool] = []
        var w: Int { patch.w }
        var h: Int { patch.h }
        var colors: [RGB] { patch.colors }
        /// Pixels between two colours: mixtures of them.
        var edge: [Bool] = []
        var own: [RGB] = [], around: [RGB] = [], contrast: Float = 0

        init?(_ p: Pixels, _ box: CGRect) {
            let x0 = max(0, Int(box.minX) - 5), y0 = max(0, Int(box.minY) - 5), x1 = min(p.w, Int(box.maxX) + 6), y1 = min(p.h, Int(box.maxY) + 6)
            guard x1 - x0 > 5, y1 - y0 > 5 else { return nil }
            func color(_ x: Int, _ y: Int) -> RGB {
                let i = (min(max(y, 0), p.h - 1) * p.w + min(max(x, 0), p.w - 1)) * 4
                return RGB(Float(p.rgba[i]), Float(p.rgba[i + 1]), Float(p.rgba[i + 2])) / 255
            }
            var ring: [RGB] = [], inside: [(x: Int, y: Int, far: Float)] = []
            for y in y0..<y1 { for x in x0..<x1 where x < x0 + 2 || x >= x1 - 2 || y < y0 + 2 || y >= y1 - 2 { ring.append(color(x, y)) } }
            around = Self.palette(ring, least: 0.08)
            for y in y0 + 2..<y1 - 2 { for x in x0 + 2..<x1 - 2 { inside.append((x, y, nearest(color(x, y), around))) } }
            let far = inside.map(\.far).sorted()
            guard let most = far.last, most > 0.03 else { return nil }
            contrast = min(0.5, far[min(far.count - 1, far.count * 97 / 100)])
            if contrast < 0.03 { contrast = most }
            // On an even background all that stands out a little is the thing, on a busy one only what stands out clearly.
            let even = around.count < 4 && ring.count { nearest($0, around) < 0.06 } * 10 > ring.count * 9
            let least = even ? max(0.06, contrast * 0.22) : contrast * 0.5, thing = inside.filter { $0.far > least }
            guard thing.count > 8 else { return nil }
            let xs = thing.map(\.x), ys = thing.map(\.y), r = Patch.rim, a = xs.min()! - r, b = xs.max()! + r, c = ys.min()! - r, d = ys.max()! + r
            let w = b - a + 1, h = d - c + 1, colors = (c...d).flatMap { y in (a...b).map { color($0, y) } }
            patch = Patch(w: w, h: h, colors: colors)
            on = colors.map { [around] in nearest($0, around) > least }
            edge = colors.indices.map { [contrast] i in
                let x = i % w, y = i / w
                return [(1, 0), (-1, 0), (0, 1), (0, -1)].contains { u, v in
                    x + u >= 0 && x + u < w && y + v >= 0 && y + v < h && apart(colors[i], colors[(y + v) * w + x + u]) > contrast * 0.22
                }
            }
            var core = colors.indices.filter { on[$0] && !edge[$0] }
            if core.count < 12 || core.count * 8 < thing.count {  // thin lines: the pixels farthest from the background
                let all = colors.indices.filter { on[$0] }.map { ($0, nearest(colors[$0], around)) }.sorted { $0.1 > $1.1 }
                core = all.prefix(max(8, all.count * 2 / 5)).map(\.0)
                for i in core { edge[i] = false }
            } else {  // thin parts in a colour of their own
                let known = Self.palette(core.map { colors[$0] }, least: 0.02)
                let more = colors.indices.filter { on[$0] && edge[$0] && nearest(colors[$0], known) > contrast * 0.45 && nearest(colors[$0], around) > contrast * 0.6 }
                if more.count > 6 { core += more; for i in more { edge[i] = false } }
            }
            own = Self.palette(core.map { colors[$0] }, least: 0.02)
        }

        /// The colours that take up more than `least` of the pixels, at most six.
        private static func palette(_ pixels: [RGB], least: Float) -> [RGB] {
            var all: [(c: RGB, n: Float)] = []
            for p in pixels {
                var best = -1, m: Float = 0.08
                for i in all.indices { let d = apart(all[i].c, p); if d < m { (m, best) = (d, i) } }
                if best >= 0 { all[best].n += 1; all[best].c += (p - all[best].c) / all[best].n } else if all.count < 32 { all.append((p, 1)) }
            }
            return all.filter { $0.n > least * Float(pixels.count) }.sorted { $0.n > $1.n }.prefix(6).map(\.c)
        }

        /// Which of the thing's own colours is nearest.
        func kind(_ c: RGB) -> Int {
            var k = 0, m: Float = 9
            for (i, o) in own.enumerated() { let d = apart(o, c); if d < m { (m, k) = (d, i) } }
            return k
        }

        /// The least difference between a colour and the pixels at `i` and beside it.
        func least(_ c: RGB, _ i: Int, _ patch: [RGB]) -> Float {
            let x = i % w, y = i / w
            var d: Float = 9
            for v in max(0, y - 1)...min(h - 1, y + 1) { for u in max(0, x - 1)...min(w - 1, x + 1) { d = min(d, apart(c, patch[v * w + u])) } }
            return d
        }
    }

    /// Something that looks like the thing and is not it: the pixels that tell the two apart even when shifted by one, and
    /// how much lighter or darker each of the thing's colours is there.
    /// The letters and digits on the thing, nil until they are read.
    private final class Word: Sendable { let text = Mutex<String?>(nil), done = DispatchSemaphore(value: 0) }

    private struct Other { var colors: [RGB], telling: [Int], shade: [RGB] }

    private var mark: Mark!, others: [Other] = [], word = Word()
    private var points: [Point] = [], poses: [SIMD2<Float>] = []
    /// Pixels of the thing and beside it for the fine comparison, and how much each may differ; 0 for the edges, which
    /// only tell the exact place.
    private var fine: [(i: Int, may: Float)] = []
    /// One step of the first search in pixels, and how near to the thing's colours the background may be.
    private var cell: Float = 1, offMay: Float = 0.1
    private var last: (picture: Pixels, found: Found, missed: Int)?
    /// Where one of the others stood in the last picture.
    private var refused: [SIMD2<Double>] = []
    private var read: [(at: SIMD2<Double>, t: Double, same: Bool)] = []
    private lazy var near: ThingFinder = ThingFinder()
    /// Learnt from the last picture in which the thing was clear, for one that slowly changes.
    private lazy var lately: ThingFinder = ThingFinder()
    private var clear: (picture: Pixels, box: CGRect)?, knowsLately = false, turns = false
    private var texture: (any MTLTexture)?, map: (any MTLBuffer)?

    /// False when the thing cannot be told from what is around it.
    func learn(_ p: Pixels, _ box: CGRect, turns: Bool = false) -> Bool {
        (last, read, word) = (nil, [], Word())
        guard learnLook(p, box, turns: turns) else { return false }
        let patch = mark.patch, word = word
        DispatchQueue.global(qos: .userInitiated).async {
            Self.reader
            let text = Self.text(patch)
            word.text.withLock { $0 = text }
            word.done.signal()
        }
        (self.turns, clear, knowsLately) = (turns, nil, false)
        last = (p, Found(box: box, score: 0, patch: mark.patch), 0)
        return true
    }

    /// True while the text on the thing is not read yet: until then `find` gives only what stands where the thing was marked.
    var isReading: Bool { word.text.withLock { $0 == nil } }

    /// Before the first use, and again after some starts, macOS prepares its reader for about half a minute. Its faster
    /// reader stands still in the same process meanwhile, so a second process of the app does it.
    static let reader: Void = {
        guard Bundle.main.bundleIdentifier != nil, let app = Bundle.main.executablePath else { return prepareReader() }
        let p = Process()
        p.executableURL = URL(filePath: "/bin/zsh")
        // A name of its own, so that nothing takes it for the running app.
        p.arguments = ["-fc", #"exec -a moonwalk-reader "$0" --prepare-reader"#, app]
        if (try? p.run()) != nil { p.waitUntilExit() }
    }()

    static func prepareReader() { _ = text(Patch(w: 40, h: 20, colors: [RGB](repeating: .one, count: 800))) }

    /// While macOS still prepares its reader, the search goes on without it after 0.3 s.
    func waitForText() {
        if word.done.wait(timeout: .now() + 0.3) == .timedOut { word.text.withLock { $0 = $0 ?? "" } }
    }

    private func learnLook(_ p: Pixels, _ box: CGRect, turns: Bool) -> Bool {
        guard Self.metal != nil, let m = Mark(p, box) else { return false }
        (mark, others) = (m, [])
        cell = min(4, max(1, Float(min(m.w, m.h)) / 20))
        let clear = m.colors.map { 0.6 * nearest($0, m.around) }
        func beside(_ i: Int) -> Bool {
            let x = i % m.w, y = i / m.w
            return (max(0, y - 2)...min(m.h - 1, y + 2)).contains { v in (max(0, x - 2)...min(m.w - 1, x + 2)).contains { m.on[v * m.w + $0] } }
        }
        var random = SameOrder()
        let on = m.on.indices.filter { m.on[$0] && !m.edge[$0] }.shuffled(using: &random)
        let off = m.on.indices.filter { !m.on[$0] && !m.edge[$0] }.shuffled(using: &random)
        // A pale part gets a finer limit than a strong one.
        offMay = min(0.3, max(0.04, 0.6 * (m.own.map { nearest($0, m.around) }.min() ?? 0.1)))
        func point(_ i: Int) -> Point {
            Point(x: Float(i % m.w) - Float(m.w - 1) / 2, y: Float(i / m.w) - Float(m.h - 1) / 2, on: m.on[i] ? 1 : 0,
                  may: m.on[i] ? min(0.3, max(0.05, clear[i])) : 0, color: SIMD4(m.colors[i], 0))
        }
        points = (0..<48).flatMap { i in [on, off].compactMap { i < $0.count ? point($0[i]) : nil } }
        // The pixels just beside the thing tell shapes apart.
        fine = (on.prefix(160) + off.filter(beside).prefix(120)).map { ($0, min(0.3, max(0.05, clear[$0]))) }
        fine += m.edge.indices.filter { m.edge[$0] }.shuffled(using: &random).prefix(80).map { ($0, 0) }
        let angles: [Float] = turns ? (0..<24).map { Float($0) * .pi / 12 } : [0, -0.25, 0.25]
        let sizes: [Float] = turns ? [1, 0.85, 1.18] : [1, 0.88, 1.14, 0.77, 1.3, 0.68, 1.45]
        poses = sizes.flatMap { s in angles.map { [cos($0) * s, sin($0) * s] } }
        others = compare(p).filter { h in
            h.fits > 0.45 && h.differs < 0.7 && !(abs(box.midX - Double(h.x)) < box.width / 2 && abs(box.midY - Double(h.y)) < box.height / 2)
        }.map { Other(colors: $0.colors, telling: telling($0.colors), shade: differ($0.colors).2) }
        // The rest are more of the same thing.
        others.removeAll { $0.telling.isEmpty && !$0.shade.contains { apart($0, .zero) > max(0.03, 0.1 * m.contrast) } }
        return true
    }

    // MARK: Looking for it

    /// The things in the next picture, the one that goes on from the last picture first. `t` is in seconds.
    func find(_ p: Pixels, at t: Double) -> [Found] {
        var found = search(p), sure = true
        if let l = last {
            func way(_ f: Found) -> Double { simd_distance(f.middle, l.found.middle) }
            // A thing that changes its pose still looks like it did in the picture before, near its last place.
            if found.isEmpty, l.missed < 6 {
                let b = l.found.box, size = max(b.width, b.height), more = max(24, size * 0.6)
                let part = b.insetBy(dx: -more, dy: -more).intersection(CGRect(x: 0, y: 0, width: p.w, height: p.h))
                let old = part.intersection(CGRect(x: 0, y: 0, width: l.picture.w, height: l.picture.h))
                if part.width > 21, part.height > 21, old == part {
                    let x = Int(part.minX), y = Int(part.minY), w = Int(part.maxX) - x, h = Int(part.maxY) - y
                    if near.learnLook(l.picture.cut(x, y, w, h), b.offsetBy(dx: -Double(x), dy: -Double(y)), turns: false) {
                        found = near.search(p.cut(x, y, w, h), loose: true).map { var f = $0; f.box = f.box.offsetBy(dx: Double(x), dy: Double(y)); return f }
                            .filter { f in way(f) < size * 0.5 && !refused.contains { f.covers($0) } }
                        found = found.min { way($0) < way($1) }.map { [$0] } ?? []
                        sure = found.isEmpty
                    }
                }
            }
            if found.isEmpty {
                if let c = clear { (clear, knowsLately) = (nil, lately.learnLook(c.picture, c.box, turns: turns)) }
                if knowsLately { found = lately.search(p).filter { f in !refused.contains { f.covers($0) } } }
            } else { found.sort { way($0) < way($1) } }
        }
        guard let text = word.text.withLock({ $0 }) else { return found.filter { f in last.map { f.covers($0.found.middle) } ?? false } }
        if !text.isEmpty {
            read.removeAll { t - $0.t > 0.3 }
            found = found.filter { f in
                if let i = read.firstIndex(where: { f.covers($0.at) }) { read[i].at = f.middle; return read[i].same }
                let now = Self.text(f.patch), same = now.isEmpty || now == text
                read.append((f.middle, t, same))
                return same
            }
        }
        if let f = found.first {
            last = (p, f, 0)
            if sure { clear = (p, f.box) }
        } else { last?.missed += 1 }
        return found
    }

    /// `loose`: a place where most of the thing fits is enough.
    private func search(_ p: Pixels, loose: Bool = false) -> [Found] {
        var out: [Found] = []
        refused = []
        for h in compare(p) {
            if h.differs < 0.6, h.other >= 0.85 { refused.append([Double(h.x), Double(h.y)]) }
            let same = h.differs < 0.15 && h.other < 0.8 || h.differs < 0.4 && h.other >= 0 && h.other < 0.5
            guard h.strange < 0.42, same && h.fits > 0.5 || loose && h.fits > 0.82 else { continue }
            let w = Float(mark.w - 2 * Patch.rim), tall = Float(mark.h - 2 * Patch.rim), c = abs(h.pose.x), s = abs(h.pose.y)
            let bw = Double(c * w + s * tall), bh = Double(s * w + c * tall), box = CGRect(x: Double(h.x) - bw / 2, y: Double(h.y) - bh / 2, width: bw, height: bh)
            let f = Found(box: box, score: Double(h.differs + h.strange / 2), patch: Patch(w: mark.w, h: mark.h, colors: h.colors))
            if !out.contains(where: { f.covers($0.middle) }) { out.append(f) }
        }
        let best = out.map(\.score).min() ?? 0  // next to a clear match a clearly worse one does not count
        return out.filter { $0.score < best + 0.1 }.sorted { $0.score < $1.score }
    }

    /// A place that may be the thing. `pose` is its size times the cosine and sine of its angle.
    private struct Hit: Sendable {
        var x: Float = 0, y: Float = 0, pose: SIMD2<Float> = [1, 0]
        /// How well it fits, 0 to 1; how much its worst small part differs; how much of it has colours the thing has not,
        /// because something covers it; and above 1 when it is more like one of the others, -1 when there is none.
        var fits: Float = 0, differs: Float = 9, strange: Float = 9, other: Float = -1
        var colors: [RGB] = []
    }

    /// The best places, each at the pose that fits best.
    private func compare(_ p: Pixels) -> [Hit] {
        var kept: [Place] = []
        let least = Float(min(mark.w, mark.h)) * 0.4
        for a in sweep(p).sorted(by: { $0.fits > $1.fits }) where kept.count < 14 {
            if !kept.contains(where: { abs($0.x - a.x) < least && abs($0.y - a.y) < least }) { kept.append(a) }
        }
        var hits = [Hit](repeating: Hit(), count: kept.count)
        p.rgba.withUnsafeBufferPointer { px in hits.withUnsafeMutableBufferPointer { out in
            let kept = kept
            nonisolated(unsafe) let (me, px, out) = (self, px.baseAddress!, out)
            DispatchQueue.concurrentPerform(iterations: kept.count) { i in
                var h = me.refine(px, p.w, p.h, kept[i])
                let shift: [RGB]
                (h.differs, h.strange, shift) = me.differ(h.colors)
                if h.differs < 0.6 { h.other = me.other(h.colors, shift) }
                out[i] = h
            }
        } }
        return hits
    }

    /// Small steps in place, size and angle as long as it fits better.
    private func refine(_ px: UnsafePointer<UInt8>, _ w: Int, _ h: Int, _ from: Place) -> Hit {
        let m = mark!, cx = Float(m.w - 1) / 2, cy = Float(m.h - 1) / 2
        func color(_ i: Int, _ j: Int, _ x: Float, _ y: Float, _ p: SIMD2<Float>) -> RGB {
            let u = Float(i) - cx, v = Float(j) - cy
            return Pixels.at(px, w, h, x + u * p.x - v * p.y, y + u * p.y + v * p.x)
        }
        func fits(_ x: Float, _ y: Float, _ p: SIMD2<Float>) -> Float {
            var on: Float = 0, off: Float = 0, ons: Float = 0, offs: Float = 0, rest: Float = 0
            for f in fine {
                let c = color(f.i % m.w, f.i / m.w, x, y, p)
                rest += min(1, apart(c, m.patch.colors[f.i]) * 3)
                if f.may == 0 { continue }
                if m.on[f.i] { on += min(1, max(0, 1.25 - apart(c, m.patch.colors[f.i]) / f.may)); ons += 1 }
                else { off += min(1, max(0, nearest(c, m.own) / offMay - 0.25)); offs += 1 }
            }
            return (on / max(1, ons) + off / max(1, offs)) / 2 - 0.2 * rest / Float(fine.count)
        }
        let start = poses[from.pose]
        var (x, y, size, angle) = (from.x - 0.5, from.y - 0.5, simd_length(start), atan2(start.y, start.x)), best = fits(x, y, start)
        var step = max(1, cell * 0.75), grow: Float = 0.06, turn: Float = 0.1
        for _ in 0..<5 {
            var moved = true, n = 0
            while moved, n < 4 {
                (moved, n) = (false, n + 1)
                for d in [[step, 0, 0, 0], [-step, 0, 0, 0], [0, step, 0, 0], [0, -step, 0, 0], [0, 0, grow, 0], [0, 0, -grow, 0], [0, 0, 0, turn], [0, 0, 0, -turn]] as [SIMD4<Float>] {
                    let s = size * (1 + d.z), a = angle + d.w, v = fits(x + d.x, y + d.y, [cos(a) * s, sin(a) * s])
                    if v > best + 0.0005 { (best, x, y, size, angle, moved) = (v, x + d.x, y + d.y, s, a, true) }
                }
            }
            (step, grow, turn) = (step / 2, grow / 2, turn / 2)
        }
        let pose: SIMD2<Float> = [cos(angle) * size, sin(angle) * size]
        return Hit(x: x, y: y, pose: pose, fits: best, colors: (0..<m.h).flatMap { j in (0..<m.w).map { color($0, j, x, y, pose) } })
    }

    /// How much the worst small part differs, how much has colours that are not the thing's, and how much lighter or
    /// darker each of its colours is here.
    private func differ(_ c: [RGB]) -> (Float, Float, [RGB]) {
        let m = mark!, w = m.w, h = m.h, colors = m.colors, alien = max(0.05, m.contrast * 0.28), kinds = colors.map(m.kind)
        var shift = m.own.map { _ in RGB.zero }, n = m.own.map { _ in Float(0) }
        for k in c.indices where m.on[k] && !m.edge[k] && apart(c[k], colors[k]) < 0.15 { shift[kinds[k]] += c[k] - colors[k]; n[kinds[k]] += 1 }
        for i in shift.indices where n[i] > 0 { shift[i] /= n[i] }
        let own = zip(m.own, shift).map { $0 + $1 }, all = own + m.around
        let want = colors.indices.map { m.on[$0] ? colors[$0] + shift[kinds[$0]] : colors[$0] }
        // A colour is never off by more than about half the way to the background.
        let may = m.own.map { min(max(0.035, m.contrast * 0.38), max(0.03, 0.45 * nearest($0, m.around))) }
        // `bad` holds, for each corner, how many pixels above and left of it are wrong.
        var bad = [Float](repeating: 0, count: (w + 1) * (h + 1)), odd: Float = 0, on: Float = 0
        for y in 0..<h { for x in 0..<w {
            let k = y * w + x
            var wrong = false
            if m.on[k] {
                on += 1
                if max(m.least(want[k], k, c), m.least(c[k], k, want)) > may[kinds[k]] {
                    if nearest(c[k], all) > alien { odd += 1 } else { wrong = true }
                }
            } else {  // the thing's colours beside it where the marked one has none, and not only next to an edge
                wrong = m.least(c[k], k, colors) > may[m.kind(c[k])] && (max(0, y - 1)...min(h - 1, y + 1)).allSatisfy { v in (max(0, x - 1)...min(w - 1, x + 1)).allSatisfy { u in
                    own.indices.contains { apart(own[$0], c[v * w + u]) <= may[$0] }
                } }
            }
            bad[(y + 1) * (w + 1) + x + 1] = (wrong ? 1 : 0) + bad[y * (w + 1) + x + 1] + bad[(y + 1) * (w + 1) + x] - bad[y * (w + 1) + x]
        } }
        let g = max(5, min(min(w, h), Int((Float(min(w, h)) * 0.2).rounded())))
        var worst: Float = 0
        for y in 0...h - g { for x in 0...w - g {
            worst = max(worst, bad[(y + g) * (w + 1) + x + g] - bad[y * (w + 1) + x + g] - bad[(y + g) * (w + 1) + x] + bad[y * (w + 1) + x])
        } }
        return (worst / Float(g * g), odd / max(1, on), shift)
    }

    /// The pixels that tell one of the others from the thing even when it is shifted by one. None when nowhere three by
    /// three of them differ clearly: two pictures of the same thing differ along its edges.
    private func telling(_ c: [RGB]) -> [Int] {
        let m = mark!, colors = m.colors, may = max(0.05, m.contrast * 0.3)
        // Not what is behind the two.
        let off = c.indices.map { m.on[$0] || apart(c[$0], m.own[m.kind(c[$0])]) < may ? max(m.least(colors[$0], $0, c), m.least(c[$0], $0, colors)) : 0 }
        let clear = (0..<m.h - 2).contains { y in (0..<m.w - 2).contains { x in
            (0..<9).reduce(Float(0)) { $0 + off[(y + $1 / 3) * m.w + x + $1 % 3] } > 9 * 0.28 * m.contrast
        } }
        return clear ? c.indices.filter { off[$0] > may } : []
    }

    private func other(_ c: [RGB], _ shift: [RGB]) -> Float {
        let m = mark!, colors = m.colors, may = max(0.03, m.contrast * 0.2)
        func shifted(_ q: RGB) -> RGB { let k = m.kind(q); return apart(q, m.own[k]) < may ? q + shift[k] : q }
        let want = colors.map(shifted)
        var most: Float = -1
        for o in others {
            var a: Float = 0, b: Float = 0
            if o.telling.isEmpty { for (now, its) in zip(shift, o.shade) { a += apart(now, .zero); b += apart(now, its) } }
            else {
                let its = o.colors.map(shifted)
                for i in o.telling { a += m.least(c[i], i, want); b += m.least(c[i], i, its) }
            }
            most = max(most, a / max(b, 0.001))
        }
        return most
    }

    /// The letters and digits in it, without spaces.
    private static func text(_ p: Patch) -> String {
        let k = max(1, Int((48 / Double(p.h)).rounded(.up))), side = 8, w = p.w + 2 * side, h = p.h + 2 * side
        var px = [UInt8](repeating: 255, count: w * h * 4)
        for y in 0..<h { for x in 0..<w {
            let c = p[min(p.w - 1, max(0, x - side)), min(p.h - 1, max(0, y - side))]
            for e in 0..<3 { px[(y * w + x) * 4 + e] = UInt8(min(255, max(0, c[e] * 255))) }
        } }
        guard let image = image(Pixels(w: w, h: h, rgba: px), larger: k) else { return "" }
        let ask = VNRecognizeTextRequest()
        ask.recognitionLevel = .accurate
        ask.usesLanguageCorrection = false
        try? VNImageRequestHandler(cgImage: image).perform([ask])
        return (ask.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined().filter { $0.isLetter || $0.isNumber }
    }

    private static func image(_ p: Pixels, larger k: Int) -> CGImage? {
        let space = CGColorSpace(name: CGColorSpace.sRGB)!, info = CGImageAlphaInfo.noneSkipLast.rawValue
        guard let data = CGDataProvider(data: Data(p.rgba) as CFData),
              let image = CGImage(width: p.w, height: p.h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: p.w * 4, space: space, bitmapInfo: CGBitmapInfo(rawValue: info),
                                  provider: data, decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        guard k > 1 else { return image }
        let c = CGContext(data: nil, width: p.w * k, height: p.h * k, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: info)
        c?.interpolationQuality = .high
        c?.draw(image, in: CGRect(x: 0, y: 0, width: p.w * k, height: p.h * k))
        return c?.makeImage()
    }

    // MARK: The first search, on the graphics chip: every place and pose, a few points each

    private struct Point { var x, y, on, may: Float; var color: SIMD4<Float> }
    private struct Place { var fits, x, y: Float; var pose: Int }
    private struct Sizes { var w, points, poses, own: UInt32; var cell, level, may, pad: Float }

    /// Nil without a graphics chip.
    static let metal: (queue: any MTLCommandQueue, sweep: any MTLComputePipelineState)? = {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let sweep = try? device.makeLibrary(source: source, options: nil).makeFunction(name: "sweep") else { return nil }
        return (try? device.makeComputePipelineState(function: sweep)).map { (queue, $0) }
    }()

    private static let source = """
        #include <metal_stdlib>
        using namespace metal;
        struct Point { float x, y, on, may; float4 color; };
        struct Sizes { uint w, points, poses, own; float cell, level, may, pad; };
        static float apart(float3 a, float3 b) { float3 d = abs(a - b); return (d.x + d.y + d.z) / 3; }
        kernel void sweep(texture2d<float> t [[texture(0)]], constant Point* points [[buffer(0)]], constant float2* poses [[buffer(1)]],
                          constant Sizes& s [[buffer(2)]], constant float4* own [[buffer(3)]], device float2* out [[buffer(4)]], uint2 g [[thread_position_in_grid]]) {
          constexpr sampler smooth(coord::normalized, filter::linear, mip_filter::linear, address::clamp_to_edge);
          float2 size = float2(t.get_width(), t.get_height()), o = (float2(g) + 0.5) * s.cell;
          float best = 0, which = 0;
          for (uint k = 0; k < s.poses; k++) {
            float2 r = poses[k]; float on = 0, off = 0, ons = 0, offs = 0; bool hopeless = false;
            for (uint i = 0; i < s.points; i++) {
              constant Point& q = points[i];
              float3 c = t.sample(smooth, (o + float2(q.x * r.x - q.y * r.y, q.x * r.y + q.y * r.x)) / size, level(s.level)).rgb;
              if (q.on > 0.5) { on += saturate(1.25 - apart(c, q.color.rgb) / q.may); ons++; }
              else { float m = 1; for (uint f = 0; f < s.own; f++) m = min(m, apart(c, own[f].rgb)); off += saturate(m / s.may - 0.25); offs++; }
              if (i == 15 && on + off < 8) { hopeless = true; break; }
            }
            if (hopeless) continue;
            float a = on / max(ons, 1.0), b = off / max(offs, 1.0), v = min(a, b) * 0.5 + 0.25 * (a + b);
            if (v > best) { best = v; which = k; }
          }
          out[g.y * s.w + g.x] = float2(best, which);
        }
        """

    /// The places that fit better than those beside them.
    private func sweep(_ p: Pixels) -> [Place] {
        let w = Int(Float(p.w) / cell), h = Int(Float(p.h) / cell)
        guard w > 2, h > 2, let metal = Self.metal else { return [] }
        let device = metal.queue.device
        if texture?.width != p.w || texture?.height != p.h {
            let d = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: p.w, height: p.h, mipmapped: true)
            d.storageMode = .shared
            texture = device.makeTexture(descriptor: d)
        }
        if (map?.length ?? 0) < w * h * 8 { map = device.makeBuffer(length: w * h * 8) }
        guard let texture, let map, let work = metal.queue.makeCommandBuffer(), let smaller = work.makeBlitCommandEncoder() else { return [] }
        p.rgba.withUnsafeBytes { texture.replace(region: MTLRegionMake2D(0, 0, p.w, p.h), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: p.w * 4) }
        smaller.generateMipmaps(for: texture)
        smaller.endEncoding()
        guard let e = work.makeComputeCommandEncoder() else { return [] }
        var sizes = Sizes(w: UInt32(w), points: UInt32(points.count), poses: UInt32(poses.count), own: UInt32(mark.own.count),
                          cell: cell, level: max(0.6, log2(cell)), may: offMay, pad: 0)
        e.setComputePipelineState(metal.sweep)
        e.setTexture(texture, index: 0)
        e.setBytes(points, length: points.count * MemoryLayout<Point>.stride, index: 0)
        e.setBytes(poses, length: poses.count * MemoryLayout<SIMD2<Float>>.stride, index: 1)
        e.setBytes(&sizes, length: MemoryLayout<Sizes>.stride, index: 2)
        e.setBytes(mark.own.map { SIMD4($0, 0) }, length: mark.own.count * 16, index: 3)
        e.setBuffer(map, offset: 0, index: 4)
        e.dispatchThreads(MTLSize(width: w, height: h, depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        e.endEncoding()
        work.commit()
        work.waitUntilCompleted()
        let out = map.contents().bindMemory(to: SIMD2<Float>.self, capacity: w * h)
        var places: [Place] = []
        for y in 1..<h - 1 { for x in 1..<w - 1 {
            let i = y * w + x, v = out[i].x
            if v > 0.55, v >= out[i - 1].x, v >= out[i + 1].x, v >= out[i - w].x, v >= out[i + w].x {
                places.append(Place(fits: v, x: (Float(x) + 0.5) * cell, y: (Float(y) + 0.5) * cell, pose: Int(out[i].y)))
            }
        } }
        return places
    }
}

/// The same order every time, so that a thing is learnt the same way every time.
private struct SameOrder: RandomNumberGenerator {
    var s: UInt64 = 7
    mutating func next() -> UInt64 {
        s &+= 0x9E37_79B9_7F4A_7C15
        var z = s
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// The second process of the app: prepares macOS's text reader in the background and ends, at the latest with the app.
public func runReaderPreparation() -> Never {
    setpriority(PRIO_DARWIN_PROCESS, 0, PRIO_DARWIN_BG)
    let app = getppid(), end = DispatchSource.makeProcessSource(identifier: app, eventMask: .exit, queue: .global())
    end.setEventHandler { exit(0) }
    end.resume()
    if getppid() == app { ThingFinder.prepareReader() }
    exit(0)
}
