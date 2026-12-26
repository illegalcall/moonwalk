import Accelerate
import CoreGraphics
import CoreVideo
import Foundation
import QuartzCore

/// A display as a grid of cells of 12 points: their luma, then their chroma pairs.
struct Glance {
    var t: CFTimeInterval
    var cells: [UInt8]
    /// The mouse pointer is in the pictures.
    var pointer: CGPoint?
}

/// The pictures of the captured display that differ, for the last minute.
struct Glances {
    static let cell: CGFloat = 12
    var bounds = CGRect.null
    var all: [Glance] = []
    var cols: Int { Int((bounds.width / Self.cell).rounded(.up)) }
    var rows: Int { Int((bounds.height / Self.cell).rounded(.up)) }

    /// `thin`: keeps no more than about ten a second.
    mutating func add(_ g: Glance, thin: Bool = false) -> Bool {
        guard g.t > all.last?.t ?? 0, g.cells != all.last?.cells else { return false }
        if thin, all.count > 1, g.t - all.last!.t < 0.09, all.last!.t - all[all.count - 2].t < 0.09 { all.removeLast() }
        all.append(g)
        // What was on the display a minute ago stays as the first.
        while all.count > 2, all.count > 600 || g.t - all[1].t > 60 { all.removeFirst() }
        return true
    }

    /// The column and row at a global point.
    func at(_ p: CGPoint) -> (x: Int, y: Int) {
        (Int(((p.x - bounds.minX) / Self.cell).rounded(.down)), Int(((p.y - bounds.minY) / Self.cell).rounded(.down)))
    }
}

func glanceCells(_ buffer: CVPixelBuffer, cols: Int, rows: Int) -> [UInt8]? {
    guard cols > 0, rows > 0, CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
          CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    var cells = [UInt8](repeating: 0, count: cols * rows * 3)
    let ok = cells.withUnsafeMutableBytes { out in
        [0, 1].allSatisfy { plane in
            guard let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane) else { return false }
            var from = vImage_Buffer(data: base, height: vImagePixelCount(CVPixelBufferGetHeightOfPlane(buffer, plane)),
                                     width: vImagePixelCount(CVPixelBufferGetWidthOfPlane(buffer, plane)),
                                     rowBytes: CVPixelBufferGetBytesPerRowOfPlane(buffer, plane))
            var to = vImage_Buffer(data: out.baseAddress! + plane * cols * rows, height: vImagePixelCount(rows),
                                   width: vImagePixelCount(cols), rowBytes: cols * (plane + 1))
            let flags = vImage_Flags(kvImageEdgeExtend)
            return (plane == 0 ? vImageScale_Planar8(&from, &to, nil, flags) : vImageScale_CbCr8(&from, &to, nil, flags)) == kvImageNoError
        }
    }
    return ok ? cells : nil
}

/// Tells in one region the change that an input makes itself from what something else does after it.
struct Answer {
    /// Changes less than 0.3 s apart, and the cells that changed.
    struct Burst { var start, end: CFTimeInterval, cells: Set<Int> }

    /// How long the change that an input makes can take to begin.
    static let own = 1.0
    /// How long to wait for more when the first change can already hold the answer, and when it looks like only our own.
    static let unsure = 1.5, alone = 4.0
    static let quiet = 0.3

    let grid: Glances
    /// When the input was, nil when Claude has seen the screen since.
    let acted: CFTimeInterval?
    private let area: CGRect, points: [CGPoint]
    private let region: [Int], places: Set<Int>
    private let first: Glance
    private var last: Glance, previous: Glance
    private(set) var bursts: [Burst] = []
    /// Only what shows this colour now and did not before counts for `place`.
    var hue: Hue?
    /// The cells that the input itself changed, when that began and when it last went on.
    private var mine: Set<Int> = [], began: CFTimeInterval?, grown: CFTimeInterval = 0
    /// The places whose own change is still to come.
    private var open: Set<Int>
    /// When something else changed during the first burst, and whether something else is in one picture with the input's
    /// own change.
    private var other: CFTimeInterval?, mixed = false

    /// `points`: where the input acted.
    init?(_ glances: Glances, in area: CGRect, since t: CFTimeInterval, acted: CFTimeInterval?, points: [CGPoint]) {
        let area = area.intersection(glances.bounds)
        guard !area.isEmpty, let i = glances.all.lastIndex(where: { $0.t <= t }) ?? glances.all.indices.first else { return nil }
        let (a, b) = (glances.at(area.origin), glances.at(CGPoint(x: area.maxX - 0.01, y: area.maxY - 0.01))), cols = glances.cols
        region = (a.y...b.y).flatMap { y in (a.x...b.x).map { y * cols + $0 } }
        places = Set(points.map(glances.at).filter { (0..<cols).contains($0.x) && (0..<glances.rows).contains($0.y) }.map { $0.y * cols + $0.x })
        (self.area, self.points) = (area, points)
        (grid, self.acted, first, last, previous, open) = (glances, acted, glances.all[i], glances.all[i], glances.all[i], places)
        glances.all[(i + 1)...].forEach { add($0) }
    }

    mutating func add(_ g: Glance) {
        let cells = changed(last, g)
        (previous, last) = (last, g)
        guard !cells.isEmpty else { return }
        if bursts.isEmpty || bursts.count == 1 && g.t - bursts[0].end < Self.quiet { sort(Set(cells), at: g.t) }
        if let b = bursts.last, g.t - b.end < Self.quiet {
            bursts[bursts.count - 1] = Burst(start: b.start, end: g.t, cells: b.cells.union(cells))
        } else {
            bursts.append(Burst(start: g.t, end: g.t, cells: Set(cells)))
        }
    }

    /// Tells the input's own change from others in a picture of the first burst.
    private mutating func sort(_ cells: Set<Int>, at t: CFTimeInterval) {
        guard let began else {
            let own = around(places, in: cells)
            (mine, began, grown) = (own.isDisjoint(with: cells) ? cells : own, t, t)
            mixed = !cells.isSubset(of: own)
            open = open.filter { !near($0, cells) }
            return
        }
        // While it moves or grows it goes on where it was. After a pause only a place still open can show more of it.
        let next = t - grown < 0.04 ? around(mine, in: cells) : mine.union(around(open, in: cells)).union(cells.filter { near($0, mine) })
        if !cells.isSubset(of: next) {
            if t - began >= 0.024 { other = other ?? t } else { mixed = true }
        }
        if !next.isDisjoint(with: cells) { (mine, grown) = (next, t) }
        open = open.filter { !near($0, cells) }
    }

    /// When the answer began, once nothing has changed for `quiet` seconds. `sure` is false when it can also be the
    /// input's own change.
    mutating func seen(at now: CFTimeInterval, quiet: Double = Self.quiet) -> (at: CFTimeInterval, sure: Bool)? {
        guard let burst = bursts.first, now - bursts.last!.end >= quiet else { return nil }
        guard let acted else { return changed(first, last).isEmpty ? nil : (bursts.last!.start, true) }
        if burst.start - acted > Self.own { return (burst.start, true) }
        if let b = bursts.dropFirst().first(where: { $0.start - acted > Self.own || !$0.cells.allSatisfy { near($0, mine) } }) { return (b.start, true) }
        if let other { return (other, false) }
        if told { return (burst.start, false) }
        let still = now - bursts.last!.end
        return still >= Self.alone || mixed && still >= (quiet > 0 ? Self.unsure : 0) ? (burst.start, false) : nil
    }

    /// New words came after a click, elsewhere than on the clicked thing.
    private var told = false
    /// Nothing was typed just before the click, which could show up as new words.
    var clicked = false

    mutating func read(_ news: [(t: CFTimeInterval, node: AXNode)]) {
        guard clicked, !told, let acted else { return }
        told = news.contains { n in n.t > acted && n.node.frame.intersects(area) && !points.contains(where: n.node.frame.contains) }
    }

    /// It changed several times until just now, as something that moves does.
    func moving(at now: CFTimeInterval) -> Bool {
        guard let hue else { return bursts.last.map { $0.end > $0.start && now - $0.end < Self.quiet } ?? false }
        let was = region.filter { hue.matches(color(previous, $0)) }
        return now - last.t < Self.quiet && !was.isEmpty && was != region.filter { hue.matches(color(last, $0)) }
    }

    /// The middle of what looks different now, without the input's own change if there is more.
    var place: CGPoint? {
        var cells = changed(first, last).filter { i in hue.map { $0.matches(color(last, i)) && !$0.matches(color(first, i)) } ?? true }
        if acted != nil, hue == nil, !mine.isSuperset(of: cells) { cells.removeAll(where: mine.contains) }
        let n = CGFloat(cells.count)
        guard n > 0 else { return nil }
        return CGPoint(x: grid.bounds.minX + (cells.reduce(0) { $0 + CGFloat($1 % grid.cols) } / n + 0.5) * Glances.cell,
                       y: grid.bounds.minY + (cells.reduce(0) { $0 + CGFloat($1 / grid.cols) } / n + 0.5) * Glances.cell)
    }

    private func color(_ g: Glance, _ i: Int) -> Hue {
        let n = grid.cols * grid.rows
        let (y, cb, cr) = (Float(g.cells[i]), Float(g.cells[n + 2 * i]) - 128, Float(g.cells[n + 2 * i + 1]) - 128)
        let rgb = [y + 1.402 * cr, y - 0.344 * cb - 0.714 * cr, y + 1.772 * cb].map { min(255, max(0, $0)) }  // BT.601, as captured
        return Hue(rgb[0], rgb[1], rgb[2])
    }

    /// The cells of the region that differ, without those at the pointer.
    private func changed(_ a: Glance, _ b: Glance) -> [Int] {
        let n = grid.cols * grid.rows, pointers = [a.pointer, b.pointer].compactMap { $0.map(grid.at) }
        return region.filter { i in
            (abs(Int(a.cells[i]) - Int(b.cells[i])) > 3 || abs(Int(a.cells[n + 2 * i]) - Int(b.cells[n + 2 * i])) > 3
                || abs(Int(a.cells[n + 2 * i + 1]) - Int(b.cells[n + 2 * i + 1])) > 3)
                && !pointers.contains { abs(i % grid.cols - $0.x) <= 2 && abs(i / grid.cols - $0.y) <= 2 }
        }
    }

    /// `cells` that touch `start`, directly or through others of them.
    private func around(_ start: Set<Int>, in cells: Set<Int>) -> Set<Int> {
        var found = start, open = Array(start)
        while let c = open.popLast() {
            for i in neighbours(c) where cells.contains(i) && found.insert(i).inserted { open.append(i) }
        }
        return found
    }

    private func near(_ i: Int, _ cells: Set<Int>) -> Bool { cells.contains(i) || neighbours(i).contains(where: cells.contains) }

    /// Up to 3 cells away: the pointer hides those nearest to a click.
    private func neighbours(_ i: Int) -> [Int] {
        (-3...3).flatMap { dy in (-3...3).compactMap { dx in
            let (x, y) = (i % grid.cols + dx, i / grid.cols + dy)
            return (0..<grid.cols).contains(x) && (0..<grid.rows).contains(y) ? y * grid.cols + x : nil
        } }
    }
}

extension Session {
    /// Notes a picture of `display`.
    func glance(_ buffer: CVPixelBuffer, _ display: CGDirectDisplayID, at t: CFTimeInterval) {
        guard let bounds = displays().first(where: { $0.id == display })?.bounds else { return }
        // A running wait compares cells of the old grid, so it ends.
        if bounds != glances.bounds { (glances, answering) = (Glances(bounds: bounds), nil) }
        guard let cells = glanceCells(buffer, cols: glances.cols, rows: glances.rows) else { return }
        let g = Glance(t: t, cells: cells, pointer: pointerLocation())
        if glances.add(g, thin: t - (inputs.last?.t ?? 0) > Answer.own + 0.2) { answering?.add(g) }
    }

    /// The cells of `area` that a click at `t` changed. Nil when there is no telling: no pictures of that place from before
    /// and after the click.
    func newInPicture(_ area: CGRect, since t: CFTimeInterval) -> [Int]? {
        // An equal picture is not kept, so without a later one a frame that came after the click tells.
        guard let new = glances.new(in: area, since: t), glances.all.last!.t > t || lastRealFrameAt > t else { return nil }
        return new
    }

    /// What has happened in the region of `step` since the last input, or since Claude's last picture if that is newer.
    func answer(in step: Step) -> Answer? {
        guard let region = region(of: step) else { return nil }
        let acted = inputs.last.flatMap { $0.t > pictureAt ? $0.t : nil }
        // An input can take several steps, such as a click on a thing and one on its new place.
        let recent = acted.map { t in inputs.filter { $0.t > t - 3 } } ?? []
        var a = Answer(glances, in: region, since: acted ?? pictureAt, acted: acted, points: recent.flatMap(\.points))
        a?.clicked = recent.allSatisfy(\.click)
        return a
    }

    func whenAnswered(_ token: Int, until end: CFTimeInterval, done: @escaping @Sendable (Outcome) -> Void) {
        let now = CACurrentMediaTime()
        guard runs(token), plan != nil else { return done(.nack(reason: "user_takeover", detail: nil)) }
        guard answering != nil else { return done(.failed("no picture of that region")) }
        answering!.read(ax.q.sync { ax.state.news })
        if let (t, sure) = answering!.seen(at: now, quiet: now > end ? 0 : Answer.quiet) {
            seen(at: now, every: nil)
            let after = answering!.acted.map { "\(Int((t - $0) * 1000)) ms after your input" } ?? "since your last picture"
            return done(.ok(detail: sure ? "it changed \(after)" : "it changed \(after), so soon that this can be your own change, the answer or both, and nothing since. Look before you wait again"))
        }
        if now > end { return done(.failed("not seen in time")) }
        wake(at: now + 0.05, token) { self.whenAnswered(token, until: end, done: done) }
    }
}
