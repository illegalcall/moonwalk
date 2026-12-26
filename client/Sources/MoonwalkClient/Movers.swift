import Foundation

/// The separate things that move in a run of small RGB pictures: what differs from the still background. A thing that
/// has not changed for a second is background, and so is the place it left at once.
struct Movers {
    struct Thing: Equatable { var id: Int, box: CGRect, color: [Int] }
    private struct Known { var thing: Thing, seen: Double, step = CGVector.zero }
    private var back: [UInt8] = [], next: [UInt8] = [], since: [Double] = [], size = (0, 0)
    private var known: [Known] = [], ids = 0

    /// Boxes are in cells of the picture.
    mutating func add(_ rgb: [UInt8], _ w: Int, _ h: Int, at t: Double) -> [Thing] {
        guard size == (w, h), back.count == rgb.count else {
            (back, next, since, size, known) = (rgb, rgb, Array(repeating: t, count: w * h), (w, h), [])
            return []
        }
        var front = [Bool](repeating: false, count: w * h)
        func far(_ a: UInt8, _ b: UInt8, _ d: Int) -> Bool { abs(Int(a) - Int(b)) > d }
        rgb.withUnsafeBufferPointer { now in
            for i in 0..<(w * h) {
                let k = i * 3
                if far(now[k], next[k], 12) || far(now[k + 1], next[k + 1], 12) || far(now[k + 2], next[k + 2], 12) {
                    (next[k], next[k + 1], next[k + 2], since[i]) = (now[k], now[k + 1], now[k + 2], t)
                }
                front[i] = far(now[k], back[k], 16) || far(now[k + 1], back[k + 1], 16) || far(now[k + 2], back[k + 2], 16)
            }
        }
        var found: [(CGRect, [Int])] = [], stack: [Int] = [], part: [Int] = [], halves: [CGRect] = []
        let all = front, few = all.lazy.filter { $0 }.count < w * h * 7 / 10
        for i in 0..<(w * h) where front[i] {
            var (x0, y0, x1, y1, n, sum) = (w, h, 0, 0, 0, [0, 0, 0])
            front[i] = false; stack.append(i); part.removeAll(keepingCapacity: true)
            var (changed, edge, sides) = (0.0, 0, 0)
            while let j = stack.popLast() {
                let (x, y) = (j % w, j / w)
                (x0, y0, x1, y1, n) = (min(x0, x), min(y0, y), max(x1, x), max(y1, y), n + 1)
                part.append(j); changed = max(changed, since[j])
                for c in 0..<3 { sum[c] += Int(rgb[j * 3 + c]) }
                // At its edge a thing differs from what is around it now, the place it left did so in the background.
                for o in [x > 0 ? j - 1 : j, x < w - 1 ? j + 1 : j, y > 0 ? j - w : j, y < h - 1 ? j + w : j] where !all[o] {
                    for c in 0..<3 {
                        let (a, b) = (abs(Int(rgb[j * 3 + c]) - Int(rgb[o * 3 + c])), abs(Int(back[j * 3 + c]) - Int(back[o * 3 + c])))
                        edge += a - b; sides += a + b
                    }
                }
                for v in max(0, y - 1)...min(h - 1, y + 1) { for u in max(0, x - 1)...min(w - 1, x + 1) where front[v * w + u] { front[v * w + u] = false; stack.append(v * w + u) } }
            }
            if t - changed > 1 || edge * 2 < -sides { for j in part { for c in 0..<3 { back[j * 3 + c] = rgb[j * 3 + c] } }; continue }
            let box = CGRect(x: x0, y: y0, width: x1 - x0 + 1, height: y1 - y0 + 1)
            if edge * 2 < sides { halves.append(box) } else if n > 2 { found.append((box, sum.map { $0 / n })) }
        }
        // A thing still partly where it was at first shows only its front and the back it left: together they are its box.
        while var box = halves.popLast() {
            while let i = halves.firstIndex(where: { $0.insetBy(dx: -1, dy: -1).intersects(box) }) { box = box.union(halves.remove(at: i)) }
            let k = (Int(box.midY) * w + Int(box.midX)) * 3
            if box.width * box.height > 2 { found.append((box, (0..<3).map { Int(rgb[k + $0]) })) }
        }
        // A page that scrolls, new light or a new picture, not things.
        if found.count > 40 || !few { found = [] }
        known.removeAll { t - $0.seen > 0.4 }
        // The nearest pairs first, from where each thing would be by now.
        var pairs: [(Double, Int, Int)] = []
        for (a, k) in known.enumerated() {
            let p = CGPoint(x: k.thing.box.midX + k.step.dx * (t - k.seen), y: k.thing.box.midY + k.step.dy * (t - k.seen))
            for (b, f) in found.enumerated() {
                let d = hypot(f.0.midX - p.x, f.0.midY - p.y), reach = 2 * max(f.0.width, f.0.height) + 0.25 * Double(w) * min(1, (t - k.seen) * 15)
                if d < reach { pairs.append((d + 0.3 * Double(zip(f.1, k.thing.color).map { abs($0 - $1) }.max()!), a, b)) }
            }
        }
        var (olds, news) = (Set<Int>(), Set<Int>())
        for (_, a, b) in pairs.sorted(by: { $0.0 < $1.0 }) where !olds.contains(a) && !news.contains(b) {
            olds.insert(a); news.insert(b)
            let dt = max(t - known[a].seen, 0.001), old = known[a].thing.box
            known[a].step = CGVector(dx: (found[b].0.midX - old.midX) / dt, dy: (found[b].0.midY - old.midY) / dt)
            (known[a].thing.box, known[a].thing.color, known[a].seen) = (found[b].0, found[b].1, t)
        }
        for b in found.indices where !news.contains(b) { ids += 1; known.append(Known(thing: Thing(id: ids, box: found[b].0, color: found[b].1), seen: t)) }
        return known.filter { $0.seen == t }.map(\.thing)
    }
}
