import Foundation

/// Beats seen on a display: the line through the times when each came on and when it went off, which share the interval.
struct Rhythm: Equatable {
    struct Beat: Equatable { var n: Int, t: CFTimeInterval }

    private(set) var interval: Double
    /// When beat 0 comes on by the line.
    private(set) var start: CFTimeInterval
    private(set) var on: [Beat]
    private(set) var off: [Beat] = []
    /// How much later than expected the first beat came that can be the effect of our own input, until one shows that
    /// the beats go on by themselves.
    private var echo: Double?
    private var alone = false
    /// How long after coming on a beat goes off, by the line.
    private var stay: Double?
    static let fading = 0.5

    /// The last beat seen.
    var count: Int { on.last!.n }
    func at(_ n: Double) -> CFTimeInterval { start + n * interval }

    func earlier(by d: Double) -> Rhythm {
        var r = self
        r.start -= d
        return r
    }

    /// `on`: evenly spaced, at least two. `off`: when some of these went off again.
    init(on times: [CFTimeInterval], off ends: [CFTimeInterval] = []) {
        on = times.enumerated().map { Beat(n: $0.offset, t: $0.element) }
        (interval, start) = ((times.last! - times[0]) / Double(times.count - 1), times[0])
        fit()
        ends.forEach { add(off: $0) }
    }

    /// `inputs`: when we clicked or pressed. What such an input lights up looks like a beat that is always late by the
    /// same time, give or take two pictures. Following it would make every input later than the one before.
    mutating func add(on t: CFTimeInterval, inputs: [CFTimeInterval] = []) {
        let n = Int(((t - start) / interval).rounded()), late = t - at(Double(n))
        guard n > count, abs(late) < 0.25 * interval else { return }
        if !inputs.contains(where: { (0.012..<0.2).contains(t - $0) }) { alone = true }
        if !alone, late > 0 {
            let usual = echo ?? late
            echo = usual
            guard late - usual > 0.035 else { return }
            alone = true
        }
        on.append(Beat(n: n, t: t))
        fit()
    }

    mutating func add(off t: CFTimeInterval) {
        guard let last = on.last(where: { $0.t < t }), off.last?.n ?? -1 < last.n, t - last.t < interval else { return }
        // Something that does not always stay on for the same time says nothing about the interval.
        if let before = off.last, let its = on.last(where: { $0.n == before.n }), abs((t - last.t) - (before.t - its.t)) > max(0.04, 0.1 * interval) { return off = [] }
        off.append(Beat(n: last.n, t: t))
        fit()
    }

    /// Uses the last 8 beats, the newest most, since a tempo can change slowly. A beat far from the line counts little.
    private mutating func fit() {
        (on, off) = (on.suffix(8), off.suffix(8))
        let age = [on, off].map { $0.map { [count] b in pow(Self.fading, Double(max(0, count - b.n - 3))) } }
        /// By how far each beat is from the line, `middles` being a point of it for each kind.
        func weighed(_ middles: [(n: Double, t: Double)]) -> [[Double]] {
            zip(zip([on, off], age), middles).map { beats, m in
                zip(beats.0, beats.1).map { $1 * min(1, 0.01 / max(1e-6, abs($0.t - m.t - interval * (Double($0.n) - m.n)))) }
            }
        }
        // From the line before, so that a late beat has no say in what late is.
        var weights = on.count > 4 ? weighed([(0, start), (0, start + (stay ?? 0))]) : age
        for _ in 0..<5 {
            var (up, down) = (0.0, 0.0), middles: [(n: Double, t: Double)] = []
            for (beats, w) in zip([on, off], weights) {
                let all = w.reduce(0, +)
                guard all > 0 else { middles.append((0, 0)); continue }
                let n = zip(beats, w).reduce(0) { $0 + Double($1.0.n) * $1.1 } / all
                let t = beats[0].t + zip(beats, w).reduce(0) { $0 + ($1.0.t - beats[0].t) * $1.1 } / all
                middles.append((n, t))
                for (b, w) in zip(beats, w) {
                    up += w * (Double(b.n) - n) * (b.t - t)
                    down += w * (Double(b.n) - n) * (Double(b.n) - n)
                }
            }
            guard down > 0 else { return }
            interval = up / down
            start = middles[0].t - interval * middles[0].n
            stay = off.isEmpty ? nil : middles[1].t - interval * middles[1].n - start
            weights = weighed(middles)
        }
    }
}
