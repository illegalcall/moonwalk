import CoreGraphics
import CoreVideo
import QuartzCore
import ScreenCaptureKit

/// Pictures of a display that is not captured, taken while a task runs.
struct OtherDisplay {
    var glances: Glances
    /// When the first and the last picture were taken; one that shows nothing new is not kept.
    var first, last: CFTimeInterval
}

extension Glances {
    /// The cells of `area` that look different now than before a click at `t`, leaving out those at the pointer and those
    /// that changed in the 2 s before it (`history`), as a video, a clock, a cursor or a spinner does. Nil without a
    /// picture from before.
    func new(in area: CGRect, since t: CFTimeInterval, history: Double = 2) -> [Int]? {
        let area = area.intersection(bounds)
        guard !area.isEmpty, let i = all.lastIndex(where: { $0.t <= t }) else { return nil }
        guard i + 1 < all.count else { return [] }
        let (a, b) = (at(area.origin), at(CGPoint(x: area.maxX - 0.01, y: area.maxY - 0.01)))
        let region = (a.y...b.y).flatMap { y in (a.x...b.x).map { y * cols + $0 } }
        let earlier = all[..<i].filter { $0.t >= t - history } + [all[i]], now = all.last!
        let pointers = [all[i].pointer, now.pointer].compactMap { $0.map(at) }
        return region.filter { c in
            differs(all[i], now, c) && !zip(earlier, earlier.dropFirst()).contains { differs($0, $1, c) }
                && !pointers.contains { abs(c % cols - $0.x) <= 2 && abs(c / cols - $0.y) <= 2 }
        }
    }

    private func differs(_ x: Glance, _ y: Glance, _ c: Int) -> Bool {
        func far(_ i: Int) -> Bool { abs(Int(x.cells[i]) - Int(y.cells[i])) > 3 }
        let color = cols * rows + 2 * c
        return far(c) || far(color) || far(color + 1)
    }

    /// When the display last changed after `t` in a place that was not moving before `start`. A cell moves, as a video, a
    /// cursor or a spinner does, if its changes in the 2 s before lie 0.4 s or more apart; so do those next to it. Nil if
    /// nothing changed there.
    func ownChange(since t: CFTimeInterval, start: CFTimeInterval) -> CFTimeInterval? {
        guard let from = all.lastIndex(where: { $0.t <= t }), from + 1 < all.count else { return nil }
        let n = cols * rows
        var first = [CFTimeInterval](repeating: 0, count: n), moving = [Bool](repeating: false, count: n)
        for i in all.indices.dropFirst() where all[i].t > start - 2 && all[i].t <= start {
            for c in 0..<n where first[c] < .infinity && differs(all[i - 1], all[i], c) {
                if first[c] == 0 { first[c] = all[i].t }
                guard all[i].t - first[c] >= 0.4 else { continue }
                first[c] = .infinity
                for y in max(0, c / cols - 2)...min(rows - 1, c / cols + 2) {
                    for x in max(0, c % cols - 2)...min(cols - 1, c % cols + 2) { moving[y * cols + x] = true }
                }
            }
        }
        return all.indices[(from + 1)...].last { i in (0..<n).contains { !moving[$0] && differs(all[i - 1], all[i], $0) } }.map { all[$0].t }
    }

    /// The frame of `cells` in global points.
    func frame(of cells: [Int]) -> CGRect {
        cells.reduce(CGRect.null) {
            $0.union(CGRect(x: bounds.minX + CGFloat($1 % cols) * Self.cell, y: bounds.minY + CGFloat($1 / cols) * Self.cell, width: Self.cell, height: Self.cell))
        }
    }
}

/// Where `p` lies on a display, in words.
func placeName(_ p: CGPoint, in d: CGRect) -> String {
    let x = p.x < d.minX + d.width / 3 ? "left" : p.x > d.maxX - d.width / 3 ? "right" : ""
    let y = p.y < d.minY + d.height / 3 ? "top" : p.y > d.maxY - d.height / 3 ? "bottom" : ""
    return x.isEmpty && y.isEmpty ? "in the middle" : "at the " + [y, x].filter { !$0.isEmpty }.joined(separator: " ")
}

/// The app and title of the front window at `p` in `list`, a CGWindowList, without this app's and those that lie over a
/// whole display.
func windowAt(_ p: CGPoint, _ list: [[String: Any]], display: CGRect) -> (app: String, title: String)? {
    for w in list where w[kCGWindowOwnerPID as String] as? Int != Int(getpid()) && (w[kCGWindowAlpha as String] as? Double ?? 1) > 0 {
        guard let app = w[kCGWindowOwnerName as String] as? String, let b = w[kCGWindowBounds as String] as? [String: Any],
              let r = CGRect(dictionaryRepresentation: b as CFDictionary), r.contains(p),
              w[kCGWindowLayer as String] as? Int == 0 || !r.contains(display) else { continue }
        return (app, w[kCGWindowName as String] as? String ?? "")
    }
    return nil
}

extension Session {
    /// Takes a small picture of every display that is not captured.
    func lookElsewhere() {
        let others = displays().filter { $0.id != capturedDisplayID }
        elsewhere = elsewhere.filter { id, o in others.contains { $0.id == id && $0.bounds == o.glances.bounds } }
        // One at a time; a picture that never came is given up after 5 s.
        guard !others.isEmpty, !closed, CACurrentMediaTime() - (lookingSince ?? 0) > 5 else { return }
        lookingSince = CACurrentMediaTime()
        Task { [otherPicture] in
            for d in others {
                let grid = Glances(bounds: d.bounds), start = CACurrentMediaTime()
                let cells = await otherPicture(d, grid.cols, grid.rows)
                let end = CACurrentMediaTime()
                self.q.async {
                    // Whether a picture taken during the click shows it is not known.
                    guard let cells, self.inputs.last.map({ start < $0.t && $0.t < end }) != true else { return }
                    var o = self.elsewhere[d.id] ?? OtherDisplay(glances: grid, first: end, last: end)
                    guard o.glances.bounds == grid.bounds else { return }  // it came late, the display has changed
                    o.last = end
                    _ = o.glances.add(Glance(t: end, cells: cells))
                    self.elsewhere[d.id] = o
                }
            }
            self.q.async { self.lookingSince = nil }
        }
    }

    /// What showed up since a click at `t` on the displays that are not captured, and with `here` anywhere on the captured
    /// one: a window that was not among `windows`, or something new in the picture. `compared` is false when a display
    /// has no pictures from before and after the click.
    func elsewhereNews(since t: CFTimeInterval, windows: [WindowEntry], here: Bool = true) -> (text: String?, compared: Bool) {
        var found: [String] = [], compared = true
        let now = windowEntries?() ?? liveWindowList(), list = windowRows?() ?? onScreenWindowList()
        for d in displays() where here || d.id != capturedDisplayID {
            let captured = d.id == capturedDisplayID, on = captured ? "elsewhere on this display" : "on the other display \(d.name)"
            func count(_ all: [WindowEntry], _ app: String) -> Int { all.count { $0.app == app && $0.display == d.id && !$0.minimized } }
            if let w = now.first(where: { $0.display == d.id && !$0.minimized && count(now, $0.app) > count(windows, $0.app) }) {
                found.append("a new window of \(w.app)\(w.title.isEmpty ? "" : " \"\(w.title)\"") \(on)")
                continue
            }
            // Two pictures from before are needed to know what was moving.
            let grid = captured ? glances : elsewhere[d.id].flatMap { $0.first < t - 0.4 && $0.last > t ? $0.glances : nil }
            guard let grid, let cells = grid.new(in: d.bounds, since: t) else {
                if !captured { compared = false }
                continue
            }
            // A cursor or a digit is no more than two cells.
            guard cells.count > 2 else { continue }
            let frame = grid.frame(of: cells), middle = CGPoint(x: frame.midX, y: frame.midY)
            let window = windowAt(middle, list, display: d.bounds).flatMap { w in
                windowList(visible: [WindowEntry(app: w.app, title: w.title, display: d.id)], minimized: [], allowedApps: allowedApps,
                           hideTitle: { scopeGuard != nil && Scope.apps.contains($0) }).first
            }
            found.append("something new \(placeName(middle, in: d.bounds)) \(on)"
                + (window.map { ", in the window\($0.title.isEmpty ? "" : " \"\($0.title)\"") of \($0.app)" } ?? ""))
        }
        return (found.isEmpty ? nil : found.joined(separator: " and "), compared)
    }

    /// After a click that changed nothing around it, or only the look of the clicked thing: says what is new elsewhere, or
    /// that nothing changed. Looks until 1 s after the click, and at least 0.3 s. A display without pictures from before
    /// and after counts as changed.
    func lookAround(_ run: Int, _ w: ClickWatch, ax ax0: Int, settleMs: Int, until: CFTimeInterval? = nil) {
        guard step(run) != nil else { return }
        let t = inputs.last?.t ?? plan!.actedAt, until = until ?? max(t + 1, CACurrentMediaTime() + 0.3)
        let effect = clickEffect(w, ax: ax0), now = CACurrentMediaTime(), news = elsewhereNews(since: t, windows: w.windows)
        // A button can still be lit from the press while its picture changes.
        let lit = effect == .onlyItself && w.target.map { glances.new(in: $0, since: now - 0.2, history: 0)?.isEmpty == false } == true
        if effect == .something || effect == .onlyItself && !lit {
            if effect == .onlyItself, let text = news.text { plan!.detail = [plan!.detail, "\(text) after it"].compactMap { $0 }.joined(separator: "; ") }
            return check(run, settleMs: settleMs, since: now)
        }
        if effect == .nothing, let text = news.text { return unchanged(step(run)!, settleMs: settleMs, elsewhere: text) }
        guard now >= until else {
            if effect == .unknown { captureOneFrame() }
            lookElsewhere()
            return q.asyncAfter(deadline: .now() + 0.15) { self.lookAround(run, w, ax: ax0, settleMs: settleMs, until: until) }
        }
        effect == .nothing && news.compared ? unchanged(step(run)!, settleMs: settleMs, elsewhere: nil) : check(run, settleMs: settleMs, since: now)
    }
}

/// Display `d` as cells: their luma, then their chroma pairs, without the pointer and this app's floating parts.
@Sendable func displayCells(_ d: DisplayInfo, cols: Int, rows: Int) async -> [UInt8]? {
    guard mayReachOutside, let content = try? await screenContent(), let display = content.displays.first(where: { $0.displayID == d.id }) else { return nil }
    let cfg = SCStreamConfiguration()
    (cfg.width, cfg.height) = (cols * 4, rows * 4)
    cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
    cfg.showsCursor = false
    guard let sb = try? await SCScreenshotManager.captureSampleBuffer(contentFilter: captureFilter(content, display: display), configuration: cfg),
          let buffer = sb.imageBuffer else { return nil }
    return glanceCells(buffer, cols: cols, rows: rows)
}
