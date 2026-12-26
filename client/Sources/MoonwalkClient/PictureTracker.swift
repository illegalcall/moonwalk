import Accelerate
import CoreGraphics
import CoreVideo

/// Luma of a frame and the same halved 4 times.
final class Pyramid {
    let levels: [(w: Int, h: Int, px: [UInt8])]
    /// The luma of `b`, halved first `halvings` times.
    init?(_ b: CVPixelBuffer, halvings: Int = 0) {
        CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        guard CVPixelBufferIsPlanar(b), min(CVPixelBufferGetWidth(b), CVPixelBufferGetHeight(b)) >> halvings >= 128, let base = CVPixelBufferGetBaseAddressOfPlane(b, 0) else { return nil }
        let w = CVPixelBufferGetWidthOfPlane(b, 0), h = CVPixelBufferGetHeightOfPlane(b, 0), row = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
        var px = [UInt8](repeating: 0, count: w * h)
        px.withUnsafeMutableBytes { d in for y in 0..<h { memcpy(d.baseAddress! + y * w, base + y * row, w) } }
        var all = [(w: w, h: h, px: px)]
        while all.count < 5 + halvings, let l = all.last {
            let hw = l.w / 2, hh = l.h / 2
            var half = [UInt8](repeating: 0, count: hw * hh)
            l.px.withUnsafeBufferPointer { s in half.withUnsafeMutableBufferPointer { d in
                for y in 0..<hh {
                    let a = s.baseAddress! + 2 * y * l.w, b = a + l.w, o = d.baseAddress! + y * hw
                    for x in 0..<hw { o[x] = UInt8((UInt16(a[2 * x]) + UInt16(a[2 * x + 1]) + UInt16(b[2 * x]) + UInt16(b[2 * x + 1]) + 2) >> 2) }
                }
            } }
            all.append((hw, hh, half))
        }
        levels = Array(all.dropFirst(min(halvings, all.count - 1)))
    }
}

/// A shift, turn and scale, as CGAffineTransform keeps them.
private extension CGAffineTransform {
    var scale: CGFloat { hypot(a, b) }
    func shifted(_ d: CGPoint) -> CGAffineTransform { concatenating(CGAffineTransform(translationX: d.x, y: d.y)) }
}

/// Follows the picture inside an outline from frame to frame.
///
/// Corner points inside the outline are matched with the frame they were picked in, not with the frame before, so small
/// errors do not add up. When the picture has changed too much for that, points are picked again from the last frame.
struct PictureTracker {
    private(set) var motion = CGAffineTransform.identity  // from the first frame to now
    private(set) var score = 1.0  // share of the points that agree
    private var key: Pyramid, keyMotion = CGAffineTransform.identity, points: [CGPoint] = []
    private var last: Pyramid
    private var speed = CGPoint.zero
    private let outline: CGPath, spots: [CGPoint]
    private var misses = 0, steps = 0
    /// The thing was not in the last frames. `step` still looks for it.
    var lost: Bool { misses > 3 }
    private var past: [(frame: Pyramid, motion: CGAffineTransform)]  // 30 to 60 frames ago, and up to 30

    /// Nil when the area has too little detail to follow. `outline` is in pixels of `frame`.
    init?(_ frame: Pyramid, outline: CGPath) {
        (key, last, self.outline) = (frame, frame, outline)
        past = [(frame, .identity), (frame, .identity)]
        let box = outline.boundingBoxOfPath
        spots = (0..<256).map { CGPoint(x: box.minX + box.width * (CGFloat($0 % 16) + 0.5) / 16, y: box.minY + box.height * (CGFloat($0 / 16) + 0.5) / 16) }
            .filter { outline.contains($0) }
        points = corners(frame, .identity)
        guard points.count >= Self.fewest else { return nil }
    }

    /// The motion since the first frame, or nil when the thing is gone.
    mutating func step(_ frame: Pyramid) -> CGAffineTransform? {
        if !lost, abs(speed.x) + abs(speed.y) < 0.05, same(frame) { return motion }
        // One of several equal things that got lost is only taken back where it stood still: another may come past.
        let sure = !lost || unique()
        guard sure || hypot(motion.tx - past[0].motion.tx, motion.ty - past[0].motion.ty) < 2 else { return nil }
        let ahead = CGFloat(min(misses, 3) + 1), guess = motion.shifted(CGPoint(x: speed.x * ahead, y: speed.y * ahead))
        var found: (motion: CGAffineTransform, score: Double)?
        /// Tries `m` with the points in use, then with new ones from the last frame.
        func attempt(_ m: CGAffineTransform, coarse: Bool = false, least: Double = Self.enough) {
            func better(_ f: (motion: CGAffineTransform, score: Double)) -> Bool { f.score >= least && f.score > found?.score ?? 0 }
            if let f = match(key, keyMotion, points, frame, m, coarse), better(f) { found = f }
            guard !lost, (found?.score ?? 0) < Self.good else { return }
            if fresh == nil { fresh = corners(last, motion) }
            if fresh!.count >= Self.fewest, let f = match(last, motion, fresh!, frame, m, coarse), better(f) {
                (key, keyMotion, points, found) = (last, motion, fresh!, f)
            }
        }
        var fresh: [CGPoint]?
        attempt(guess, least: lost ? Self.good : Self.enough)
        // What is just leaving the picture is not looked for elsewhere.
        if (found?.score ?? 0) < Self.good, sure, lost || inside(guess, frame) {
            // After a jump the match must be good: other text looks a little like the text looked for.
            for m in near(frame) where !wasThere(m, frame, guess) { attempt(m, least: Self.good) }
            if found == nil { attempt(guess, coarse: true, least: Self.good) }
            if found == nil, unique() {
                for m in far(frame, from: lost ? past[0] : (last, motion)) where !wasThere(m, frame, guess) && (found?.score ?? 0) < Self.good { attempt(m, least: Self.good) }
            }
        }
        // Picking new points at each step would also follow a slow fade into another scene.
        guard let f = found, !lost || f.score >= Self.good, likeness(past[0].frame, past[0].motion, frame, f.motion) > 0.3 else {
            misses += 1
            // The last pictures may show little more than the edge of the page it left, so it is looked for as it was before.
            if misses == 4 { (key, keyMotion, points) = (past[0].frame, past[0].motion, corners(past[0].frame, past[0].motion)) }
            score = found?.score ?? 0
            return lost ? nil : motion
        }
        misses = 0
        let c = CGPoint(x: outline.boundingBoxOfPath.midX, y: outline.boundingBoxOfPath.midY), a = c.applying(motion), b = c.applying(f.motion)
        speed = CGPoint(x: (b.x - a.x) / ahead, y: (b.y - a.y) / ahead)
        (motion, score, last) = (f.motion, f.score, frame)
        steps += 1
        if steps % 30 == 0 { (past, known) = ([past[1], (frame, motion)], nil) }
        return motion
    }

    /// Whether the area looks exactly as in the last frame, as when something changes elsewhere on the screen.
    private func same(_ frame: Pyramid) -> Bool {
        let l = 1, a = last.levels[l], b = frame.levels[l]
        guard (a.w, a.h) == (b.w, b.h) else { return false }
        return spots.allSatisfy { s in
            let q = s.applying(motion), x = Int(q.x) >> l, y = Int(q.y) >> l
            return x < 0 || y < 0 || x >= a.w || y >= a.h || abs(Int(a.px[y * a.w + x]) - Int(b.px[y * a.w + x])) < 2
        }
    }

    /// Whether the middle of the area is in the picture.
    private func inside(_ m: CGAffineTransform, _ frame: Pyramid) -> Bool {
        let box = outline.boundingBoxOfPath
        return CGRect(x: 0, y: 0, width: frame.levels[0].w, height: frame.levels[0].h).contains(CGPoint(x: box.midX, y: box.midY).applying(m))
    }

    private static let half = 4  // the match window is 9 x 9
    private static let fewest = 5, good = 0.6, enough = 0.3

    /// Whether what is at `m` now was already there in the last frame and moved along, as in a list with equal rows.
    private func wasThere(_ m: CGAffineTransform, _ frame: Pyramid, _ guess: CGAffineTransform) -> Bool {
        let d = CGPoint(x: m.tx - guess.tx, y: m.ty - guess.ty)
        guard hypot(d.x, d.y) > 8 else { return false }
        return square(0, 0, 2).contains { likeness(last, motion.shifted(CGPoint(x: d.x + CGFloat($0.x * 2), y: d.y + CGFloat($0.y * 2))), frame, m) > 0.8 }
    }

    /// Whether the thing was on the screen only once, half a second to a second ago; `known` keeps the answer.
    private var known: Bool?
    private mutating func unique() -> Bool {
        let (f, m) = past[0]
        let answer = known ?? !far(f, from: past[0]).contains { hypot($0.tx - m.tx, $0.ty - m.ty) > 8 && likeness(f, m, f, $0) > 0.8 }
        known = answer
        return answer
    }

    /// How different the area is from how it was in `from` when it has moved by each of `shifts`, in pixels of level `l`.
    private func costs(_ frame: Pyramid, _ from: (frame: Pyramid, motion: CGAffineTransform), _ l: Int, _ every: Int, _ shifts: [(x: Int, y: Int)]) -> [(cost: Int32, x: Int, y: Int)] {
        let a = from.frame.levels[l], b = frame.levels[l]
        let dots = stride(from: 0, to: spots.count, by: every).compactMap { i -> (x: Int, y: Int, v: Int32)? in
            let q = spots[i].applying(from.motion), x = Int(q.x) >> l, y = Int(q.y) >> l
            return q.x >= 0 && q.y >= 0 && x < a.w && y < a.h ? (x, y, Int32(a.px[y * a.w + x])) : nil
        }
        guard dots.count * every >= 32 else { return [] }
        return b.px.withUnsafeBufferPointer { px in
            shifts.compactMap { d in
                var cost: Int32 = 0, n: Int32 = 0
                for s in dots {
                    let x = s.x + d.x, y = s.y + d.y
                    if x >= 0, y >= 0, x < b.w, y < b.h { cost += abs(Int32(px[y * b.w + x]) - s.v); n += 1 }
                }
                return Int(n) * 10 > dots.count * 6 ? (cost * 64 / n, d.x, d.y) : nil
            }
        }
    }

    private func square(_ x: Int, _ y: Int, _ r: Int) -> [(x: Int, y: Int)] { (y - r...y + r).flatMap { j in (x - r...x + r).map { ($0, j) } } }

    /// The best place within 64 pixels, for a sudden start or stop: `match` alone only bridges a few pixels in text.
    private func near(_ frame: Pyramid) -> [CGAffineTransform] {
        guard let m = costs(frame, (last, motion), 1, 1, square(0, 0, 32)).min(by: { $0.cost < $1.cost }) else { return [] }
        return [motion.shifted(CGPoint(x: m.x * 2, y: m.y * 2))]
    }

    /// The best 3 places in the whole frame.
    private func far(_ frame: Pyramid, from: (frame: Pyramid, motion: CGAffineTransform)) -> [CGAffineTransform] {
        let t = frame.levels[3], box = outline.boundingBoxOfPath.applying(from.motion), left = Int(box.midX) >> 3, up = Int(box.midY) >> 3
        var best: [(cost: Int32, x: Int, y: Int)] = []
        let all = costs(frame, from, 3, 2, (-up..<t.h - up).flatMap { y in (-left..<t.w - left).map { ($0, y) } })
        for c in all.sorted(by: { $0.cost < $1.cost }) where best.count < 64 {  // fewer would miss equal rows that lie between the steps
            if !best.contains(where: { abs($0.x - c.x) + abs($0.y - c.y) < 3 }) { best.append(c) }
        }
        for l in [2, 1] {
            best = best.compactMap { b in costs(frame, from, l, 1, square(b.x * 2, b.y * 2, 3)).min { $0.cost < $1.cost } }
        }
        return best.sorted { $0.cost < $1.cost }.prefix(3).map { from.motion.shifted(CGPoint(x: $0.x * 2, y: $0.y * 2)) }
    }

    /// Up to 80 spread corner points of `frame` inside the outline moved by `m`, in the coordinates of the first frame.
    private func corners(_ frame: Pyramid, _ m: CGAffineTransform) -> [CGPoint] {
        let (w, h, px) = frame.levels[0], back = m.inverted()
        let box = outline.boundingBoxOfPath.applying(m).insetBy(dx: -4, dy: -4).intersection(CGRect(x: 8, y: 8, width: w - 16, height: h - 16))
        guard !box.isNull, box.width > 8, box.height > 8 else { return [] }
        let cell = max(6, sqrt(box.width * box.height / 160))
        var found: [(p: CGPoint, e: Float, inside: Bool)] = []
        px.withUnsafeBufferPointer { p in
            for cy in stride(from: box.minY, to: box.maxY, by: cell) {
                for cx in stride(from: box.minX, to: box.maxX, by: cell) {
                    var best: (CGPoint, Float) = (.zero, 0)
                    for y in stride(from: Int(cy), to: Int(min(cy + cell, box.maxY)), by: 3) {
                        for x in stride(from: Int(cx), to: Int(min(cx + cell, box.maxX)), by: 3) {
                            var xx: Float = 0, yy: Float = 0, xy: Float = 0
                            for j in -3...3 { for i in -3...3 {
                                let k = (y + j) * w + x + i
                                let gx = Float(p[k + 1]) - Float(p[k - 1]), gy = Float(p[k + w]) - Float(p[k - w])
                                xx += gx * gx; yy += gy * gy; xy += gx * gy
                            } }
                            let e = (xx + yy) / 2 - ((xx - yy) * (xx - yy) / 4 + xy * xy).squareRoot()
                            if e > best.1 { best = (CGPoint(x: x, y: y), e) }
                        }
                    }
                    let q = best.0.applying(back)
                    if best.1 > 300 { found.append((q, best.1, outline.contains(q))) }
                }
            }
        }
        // Next to a strong corner, noise along a plain edge is no corner.
        let least = (found.map(\.e).max() ?? 0) * 0.05
        let strong = found.filter { $0.e > least }.sorted { $0.e > $1.e }, inside = strong.filter(\.inside)
        return (inside.count >= 12 ? inside : strong).prefix(80).map(\.p)
    }

    /// Finds `points` of the frame `a`, where the thing has moved by `ma`, in `b`, starting from the
    /// motion `guess`. `coarse` bridges larger errors of the guess, but can lose the way in text.
    private func match(_ a: Pyramid, _ ma: CGAffineTransform, _ points: [CGPoint], _ b: Pyramid, _ guess: CGAffineTransform,
                       _ coarse: Bool) -> (motion: CGAffineTransform, score: Double)? {
        let rel = guess.inverted().concatenating(ma)
        let pairs: [(from: CGPoint, to: CGPoint)] = points.compactMap { p in
            follow(a, p.applying(ma), b, p.applying(guess), rel, coarse ? 4 : 1).map { (p, $0) }
        }
        let n = pairs.count
        guard n >= Self.fewest else { return nil }
        /// The motion that takes two points to where they were found.
        func motion(_ p: (from: CGPoint, to: CGPoint), _ q: (from: CGPoint, to: CGPoint)) -> CGAffineTransform? {
            let u = CGPoint(x: q.from.x - p.from.x, y: q.from.y - p.from.y), v = CGPoint(x: q.to.x - p.to.x, y: q.to.y - p.to.y), d = u.x * u.x + u.y * u.y
            guard d > 144 else { return nil }
            return similar((u.x * v.x + u.y * v.y) / d, (u.x * v.y - u.y * v.x) / d, p.from, p.to)
        }
        func similar(_ c: CGFloat, _ s: CGFloat, _ from: CGPoint, _ to: CGPoint) -> CGAffineTransform? {
            let k = hypot(c, s) / guess.scale
            guard k > 0.75, k < 1.33 else { return nil }
            return CGAffineTransform(a: c, b: s, c: -s, d: c, tx: to.x - c * from.x + s * from.y, ty: to.y - s * from.x - c * from.y)
        }
        func agree(_ m: CGAffineTransform, _ within: CGFloat) -> [(from: CGPoint, to: CGPoint)] {
            pairs.filter { let q = $0.from.applying(m); return hypot(q.x - $0.to.x, q.y - $0.to.y) < within }
        }
        var best: [(from: CGPoint, to: CGPoint)] = []
        for k in 0..<min(120, n * (n - 1) / 2) {
            let i = k % n, j = (i + 1 + (k / n) * 7 % (n - 1)) % n
            if let m = motion(pairs[i], pairs[j]) {
                let g = agree(m, 2)
                if g.count > best.count { best = g }
            }
        }
        guard best.count >= Self.fewest else { return nil }
        // Least squares over the points that agree.
        let c = CGFloat(best.count)
        let f = CGPoint(x: best.reduce(0) { $0 + $1.from.x } / c, y: best.reduce(0) { $0 + $1.from.y } / c)
        let t = CGPoint(x: best.reduce(0) { $0 + $1.to.x } / c, y: best.reduce(0) { $0 + $1.to.y } / c)
        var dot: CGFloat = 0, cross: CGFloat = 0, den: CGFloat = 0
        for g in best {
            let u = CGPoint(x: g.from.x - f.x, y: g.from.y - f.y), v = CGPoint(x: g.to.x - t.x, y: g.to.y - t.y)
            dot += u.x * v.x + u.y * v.y; cross += u.x * v.y - u.y * v.x; den += u.x * u.x + u.y * u.y
        }
        guard den > 100, let m = similar(dot / den, cross / den, f, t), likeness(a, ma, b, m) > 0.5 else { return nil }
        return (m, Double(best.count) / Double(points.count))
    }

    /// How much the area as a whole looks the same, 1 at most: single points also match on other text or texture.
    private func likeness(_ a: Pyramid, _ ma: CGAffineTransform, _ b: Pyramid, _ mb: CGAffineTransform) -> Float {
        let l = 1, f = CGFloat(1 << l), A = a.levels[l], B = b.levels[l]
        var n: Float = 0, x: Float = 0, y: Float = 0, xx: Float = 0, yy: Float = 0, xy: Float = 0
        A.px.withUnsafeBufferPointer { ap in B.px.withUnsafeBufferPointer { bp in
            for s in spots {
                let p = s.applying(ma), q = s.applying(mb)
                let px = p.x / f - 0.25, py = p.y / f - 0.25, qx = q.x / f - 0.25, qy = q.y / f - 0.25
                guard min(px, py, qx, qy) >= 0, px < CGFloat(A.w - 1), py < CGFloat(A.h - 1), qx < CGFloat(B.w - 1), qy < CGFloat(B.h - 1) else { continue }
                let u = sample(ap.baseAddress!, A.w, Float(px), Float(py)), v = sample(bp.baseAddress!, B.w, Float(qx), Float(qy))
                n += 1; x += u; y += v; xx += u * u; yy += v * v; xy += u * v
            }
        } }
        guard n >= Float(spots.count) * 0.4 else { return 0 }
        let va = xx - x * x / n, vb = yy - y * y / n
        // A plain area has nothing to compare but its brightness.
        if va < 8 * n { return abs(x - y) < 24 * n && vb < 120 * n ? 1 : 0 }
        return (xy - x * y / n) / max((va * vb).squareRoot(), 1)
    }

    /// Lucas-Kanade from level `top` to the finest: where the window around `p` of `a` is in `b`, near `q0`. `rel` is the turn and
    /// scale from `b` back to `a`. Nil when the windows do not look alike.
    private func follow(_ a: Pyramid, _ p: CGPoint, _ b: Pyramid, _ q0: CGPoint, _ rel: CGAffineTransform, _ top: Int) -> CGPoint? {
        let r = Self.half, side = 2 * r + 1, n = side * side
        var q = (Float(q0.x), Float(q0.y)), ncc: Float = 0
        return withUnsafeTemporaryAllocation(of: Float.self, capacity: 4 * n) { buf in
            let T = buf.baseAddress!, gx = T + n, gy = gx + n, I = gy + n
            for l in stride(from: top, through: 0, by: -1) {
                let f = Float(1 << l), A = a.levels[l], B = b.levels[l]
                let ok = A.px.withUnsafeBufferPointer { ap in B.px.withUnsafeBufferPointer { bp -> Bool in
                    let px = (Float(p.x) + 0.5) / f - 0.5, py = (Float(p.y) + 0.5) / f - 0.5
                    // Both windows show the same piece at the scale and angle of `b`.
                    let c = Float(rel.a), s = Float(rel.b)
                    let m = Float(r + 1) * max(abs(c) + abs(s), 1) + 1
                    guard px > m, py > m, px < Float(A.w) - m - 1, py < Float(A.h) - m - 1 else { return l > 0 }
                    var xx: Float = 0, yy: Float = 0, xy: Float = 0, mean: Float = 0
                    for j in 0..<side { for i in 0..<side {
                        let u = Float(i - r), v = Float(j - r), k = j * side + i
                        let x = px + c * u - s * v, y = py + s * u + c * v
                        T[k] = sample(ap.baseAddress!, A.w, x, y); mean += T[k]
                        gx[k] = (sample(ap.baseAddress!, A.w, x + c, y + s) - sample(ap.baseAddress!, A.w, x - c, y - s)) / 2
                        gy[k] = (sample(ap.baseAddress!, A.w, x - s, y + c) - sample(ap.baseAddress!, A.w, x + s, y - c)) / 2
                        xx += gx[k] * gx[k]; yy += gy[k] * gy[k]; xy += gx[k] * gy[k]
                    } }
                    mean /= Float(n)
                    let det = xx * yy - xy * xy
                    guard det > 1 else { return l > 0 }
                    var u = (q.0 + 0.5) / f - 0.5, v = (q.1 + 0.5) / f - 0.5
                    let u0 = u, v0 = v, lim = Float(r + 2)
                    for _ in 0..<8 {
                        guard u > lim, v > lim, u < Float(B.w) - lim - 1, v < Float(B.h) - lim - 1 else { return l > 0 }
                        var im: Float = 0
                        for j in 0..<side { for i in 0..<side { let c = j * side + i; I[c] = sample(bp.baseAddress!, B.w, u + Float(i - r), v + Float(j - r)); im += I[c] } }
                        im /= Float(n)
                        var bx: Float = 0, by: Float = 0, tt: Float = 0, ii: Float = 0, ti: Float = 0
                        for c in 0..<n { let t = T[c] - mean, i = I[c] - im, e = t - i; bx += e * gx[c]; by += e * gy[c]; tt += t * t; ii += i * i; ti += t * i }
                        ncc = ti / max((tt * ii).squareRoot(), 1e-3)
                        let du = (yy * bx - xy * by) / det, dv = (xx * by - xy * bx) / det
                        u += du; v += dv
                        if abs(du) + abs(dv) < 0.03 { break }
                    }
                    // A coarse level that ran away is ignored.
                    if hypot(u - u0, v - v0) < Float(2 * r) { q = ((u + 0.5) * f - 0.5, (v + 0.5) * f - 0.5) } else if l == 0 { return false }
                    return true
                } }
                if !ok { return nil }
            }
            return ncc > 0.6 ? CGPoint(x: CGFloat(q.0), y: CGFloat(q.1)) : nil
        }
    }
}

@inline(__always) private func sample(_ p: UnsafePointer<UInt8>, _ w: Int, _ x: Float, _ y: Float) -> Float {
    let xi = Int(x), yi = Int(y), fx = x - Float(xi), fy = y - Float(yi), a = p + yi * w + xi
    let top = Float(a[0]) + (Float(a[1]) - Float(a[0])) * fx, low = Float(a[w]) + (Float(a[w + 1]) - Float(a[w])) * fx
    return top + (low - top) * fy
}
