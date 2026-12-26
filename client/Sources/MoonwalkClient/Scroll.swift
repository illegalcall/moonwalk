import ApplicationServices
import QuartzCore

/// Positive dy scrolls down and positive dx scrolls right; CGEvent wheels use the opposite sign.
func wheelEvent(_ dx: Int32, _ dy: Int32, at p: CGPoint) -> CGEvent? {
    let e = CGEvent(scrollWheelEvent2Source: CGEventSource(stateID: .privateState), units: .pixel, wheelCount: 2, wheel1: -dy, wheel2: -dx, wheel3: 0)
    e?.flags = []
    e?.location = p
    return e
}

func scrollSeconds(_ dx: Int32, _ dy: Int32) -> Double { min(0.09, 0.045 + Double(max(dx.magnitude, dy.magnitude)) / 6000) }

/// Scrolls in small events with a soft start and end, as a hand does. Each brings the way up to what is due at its time,
/// so a late one makes the movement no longer. False when it was interrupted.
func smoothScroll(_ dx: Int32, _ dy: Int32, interrupted: () -> Bool, send: (Int32, Int32) -> Void) -> Bool {
    let start = CACurrentMediaTime(), seconds = scrollSeconds(dx, dy)
    var sent: (x: Int32, y: Int32) = (0, 0)
    while sent != (dx, dy) {
        guard !interrupted() else { return false }
        let now = CACurrentMediaTime(), t = min(1, (now - start + 0.008) / seconds), part = Glide.ease(t)
        let due = (x: Int32((Double(dx) * part).rounded()), y: Int32((Double(dy) * part).rounded()))
        if due != sent { send(due.x - sent.x, due.y - sent.y) }
        sent = due
        if t < 1 { sleep(until: now + 0.008) }
    }
    return true
}

/// What was near the point of a scroll step before it, to tell how far the step moved it.
struct ScrollTrace: @unchecked Sendable {
    let places: [(AXUIElement, CGRect)]
    /// nil without pictures of the display.
    let picture: Glance?
    /// The front window.
    let area: CGRect
    let dx, dy: CGFloat
    /// The last reading, since a scroll can take a moment.
    var last: Double?

    /// The part of the asked distance that things moved: 1 for all, 0 for nothing, nil when not known.
    func share(_ now: Glances, frame: (AXUIElement) -> CGRect?) -> Double? {
        let vertical = abs(dy) >= abs(dx), asked = vertical ? dy : dx
        var moves: [CGFloat: Int] = [:], still = true
        for (e, before) in places {
            guard let after = frame(e) else { still = false; continue }
            let d = (vertical ? before.minY - after.minY : before.minX - after.minX) / asked
            if d >= 0.9 { return 1 }
            if d != 0 { moves[d, default: 0] += 1 }
        }
        if let most = moves.max(by: { ($0.value, $0.key) < ($1.value, $1.key) })?.key { return most > 0 ? Double(most) : nil }
        // Some things stay in place while others move, such as the buttons on a map, so the pictures must agree.
        return still && samePicture(now) ? 0 : nil
    }

    /// Whether the window looks the same, except for something small such as the pointer or a spinner.
    private func samePicture(_ now: Glances) -> Bool {
        guard let a = picture?.cells, let b = now.all.last?.cells, a.count == b.count, now.bounds.intersects(area) else { return false }
        let shown = area.intersection(now.bounds), (x0, y0) = now.at(shown.origin)
        let (x1, y1) = now.at(CGPoint(x: shown.maxX - 1, y: shown.maxY - 1))
        var changed = 0
        for y in y0...max(y0, y1) {
            for i in (y * now.cols + x0)...(y * now.cols + max(x0, x1)) where abs(Int(a[i]) - Int(b[i])) > 8 { changed += 1 }
        }
        return changed < 40
    }
}

/// What a scroll step says about its `share`, nil when it went as asked.
func scrollDetail(_ share: Double, down: Bool, page: PageState) -> String? {
    guard share < 0.9 else { return nil }
    let end = share > 0 ? "moved \(max(1, Int((share * 100).rounded())))% of the distance, so it is now at its end"
        : "nothing moved: it is at its end, or all of it fits and it cannot scroll"
    if page.busy > 0 { return end + "; something here is still loading, wait for that with \"when\" before you scroll again" }
    guard down, page.area != nil else { return end }
    return end + ". If more is loading there, wait for that with \"when\", else go on with what is there. "
        + "Only if all of the page fits and it should load more when scrolled: it starts only "
        + #"when it can scroll, so make the page larger with key ["cmd","="] until it no longer fits, scroll, and press ["cmd","0"] when you are done"#
}

extension Session {
    /// Notes what is near `point` before a scroll.
    func traceScroll(_ dx: CGFloat, _ dy: CGFloat, at point: CGPoint) {
        guard dx != 0 || dy != 0 else { return }
        let start = CACurrentMediaTime(), read = frameReader ?? frameOf
        func far(_ f: CGRect) -> CGFloat { hypot(f.midX - point.x, f.midY - point.y) }
        var places: [(AXUIElement, CGRect)] = []
        for (_, e) in ax.elements().sorted(by: { far($0.0.frame) < far($1.0.frame) }).prefix(12) {
            // An app that answers slowly must not delay the scroll.
            guard CACurrentMediaTime() - start < 0.02 else { break }
            if let f = read(e) { places.append((e, f)) }
        }
        // Pictures are not noted between plans.
        if let f = lastFrame, lastRealFrameAt > glances.all.last?.t ?? 0 { glance(f.buffer, f.display, at: lastRealFrameAt) }
        let seen = captureWanted && !idle.sleeping && glances.bounds.contains(point)
        plan!.scroll = ScrollTrace(places: places, picture: seen ? glances.all.last : nil,
                                   area: ax.q.sync { ax.window.flatMap(frameOf) } ?? glances.bounds, dx: dx, dy: dy)
        log(String(format: "scroll: read %d places in %.1f ms", places.count, (CACurrentMediaTime() - start) * 1000))
    }

    /// Notes how far the running scroll step moved things. False while they may still be moving.
    func scrollMeasured(after acted: Double, page: PageState) -> Bool {
        guard let trace = plan!.scroll else { return true }
        let start = CACurrentMediaTime(), share = trace.share(glances, frame: frameReader ?? frameOf)
        // Chrome reports the places late, so on a web page a part of the distance can still be the whole.
        guard let share, share == 0 || share >= 0.9 || page.area == nil else { return true }
        if share < 0.9, acted < 1.5, share != trace.last || share == 0 && acted < 0.4 {
            plan!.scroll!.last = share
            return false
        }
        plan!.scroll = nil
        plan!.detail = scrollDetail(share, down: trace.dy > 0, page: page)
        log(String(format: "scroll: moved %.0f%%, read in %.1f ms", share * 100, (CACurrentMediaTime() - start) * 1000))
        return true
    }
}
