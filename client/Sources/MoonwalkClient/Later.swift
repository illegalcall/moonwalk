import CoreGraphics
import CoreVideo
import QuartzCore
import ScreenCaptureKit

/// A `when` that goes on after its plan has ended, so that the user can do something else meanwhile. Only its window is
/// looked at, so a window in front of it does not count.
struct LaterWait: Sendable {
    var planID, id: String
    var window: CGWindowID
    var app, title: String
    /// The part of the window it looks at, from the window's top left, in points.
    var place: CGRect
    var until: CFTimeInterval
    var first, last: [UInt8]?
    /// The cells that changed between the first two pictures: they move by themselves.
    var moving: Set<Int>?
    var changedAt: CFTimeInterval = 0
    /// How long nothing may change before it counts: the step's quiet_ms for "still", else 1.5 s.
    var quiet: CFTimeInterval = 1.5
    /// A picture of the window came at all; without one it could not be seen, as on another Space.
    var pictured = false

    var cols: Int { max(1, Int(place.width / Glances.cell)) }
    var rows: Int { max(1, Int(place.height / Glances.cell)) }

    /// Takes the picture `cells` taken at `t`. True once more than 2 cells look different from the first picture,
    /// without those that moved by themselves, and nothing has changed for `quiet`.
    mutating func add(_ cells: [UInt8], at t: CFTimeInterval) -> Bool {
        let n = cols * rows
        guard cells.count == n * 3 else { return false }
        func differs(_ a: [UInt8], _ b: [UInt8]) -> Set<Int> {
            Set((0..<n).filter { c in [c, n + 2 * c, n + 2 * c + 1].contains { abs(Int(a[$0]) - Int(b[$0])) > 3 } })
        }
        pictured = true
        defer { last = cells }
        guard let first else {
            self.first = cells
            return false
        }
        guard let moving else {
            moving = differs(first, cells)
            return false
        }
        if let last, !differs(last, cells).subtracting(moving).isEmpty { changedAt = t }
        return differs(first, cells).subtracting(moving).count > 2 && t - changedAt >= quiet
    }
}

extension Session {
    /// Moves the running `when` `id` of plan `planID` out of its plan into `later`, and ends the plan. False when it is not
    /// running, has seen its thing or something changed in its place in the last 1.5 s, or when no window lies under it.
    func background(_ planID: String, _ id: String, ms: Int? = nil) -> Bool {
        guard let p = plan, p.id == planID, let step = p.running, step.command.id == id, step.command.action == "when",
              eyes[id]?.fired != true, let area = region(of: step) else { return false }
        // What it waits for may be coming in now, not yet still enough for the step to see it, and a first picture taken
        // now would already hold it. The step sees it in a moment.
        if glances.new(in: area, since: max(actedAt, CACurrentMediaTime() - 1.5))?.isEmpty == false { return false }
        let middle = CGPoint(x: area.midX, y: area.midY)
        for w in windowRows?() ?? onScreenWindowList() where w[kCGWindowOwnerPID as String] as? Int != Int(getpid()) {
            guard w[kCGWindowLayer as String] as? Int == 0, let n = w[kCGWindowNumber as String] as? Int,
                  let b = w[kCGWindowBounds as String] as? [String: Any], let r = CGRect(dictionaryRepresentation: b as CFDictionary),
                  r.contains(middle) else { continue }
            let place = area.intersection(r).offsetBy(dx: -r.minX, dy: -r.minY)
            // 5 minutes, or what is left of them when the turn told of an earlier wait waits again.
            var wait = LaterWait(planID: planID, id: id, window: CGWindowID(n), app: w[kCGWindowOwnerName as String] as? String ?? "",
                                 title: w[kCGWindowName as String] as? String ?? "", place: place,
                                 until: CACurrentMediaTime() + Double(ms ?? 300_000) / 1000)
            if case .still(let quiet)? = step.seen { wait.quiet = max(wait.quiet, quiet) }
            later.append(wait)
            send("plan.backgrounded", ["plan_id": planID, "id": id])
            cancelPlan()
            if later.count == 1 { lookLater() }
            return true
        }
        return false
    }

    /// Looks at the windows of `later` every 0.5 s, one at a time, and says when one has what it waited for.
    func lookLater() {
        guard !closed, let w = later.first else { return }
        let now = CACurrentMediaTime()
        if now > w.until || !windowExists(w.window) {
            later.removeFirst()
            send("when.ended", ["plan_id": w.planID, "id": w.id, "reason": now <= w.until ? "window_gone" : w.pictured ? "timeout" : "unseen"])
            return lookLater()
        }
        Task { [laterPicture] in
            let cells = await laterPicture(w)
            self.q.async {
                guard let i = self.later.firstIndex(where: { $0.id == w.id && $0.planID == w.planID }) else { return self.lookLater() }
                if let cells, self.later[i].add(cells, at: CACurrentMediaTime()) {
                    let seen = self.later.remove(at: i)
                    self.send("when.seen", ["plan_id": seen.planID, "id": seen.id, "app": seen.app, "window": seen.title])
                } else if self.later.count > 1 {
                    self.later.append(self.later.remove(at: i))  // the others' turn
                }
                self.q.asyncAfter(deadline: .now() + 0.5 / Double(max(1, self.later.count))) { self.lookLater() }
            }
        }
    }

    func windowExists(_ id: CGWindowID) -> Bool {
        laterWindowExists?(id) ?? ((CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]])?.isEmpty == false)
    }
}

/// The cells of `w`'s place in its window, also when other windows cover it. Nil when it cannot be pictured now, as on
/// another Space.
@Sendable func laterCells(_ w: LaterWait) async -> [UInt8]? {
    guard mayReachOutside, let content = try? await screenContent(), let window = content.windows.first(where: { $0.windowID == w.window }) else { return nil }
    let cfg = SCStreamConfiguration()
    cfg.sourceRect = w.place
    (cfg.width, cfg.height) = (w.cols * 4, w.rows * 4)
    cfg.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
    cfg.showsCursor = false
    guard let sb = try? await SCScreenshotManager.captureSampleBuffer(contentFilter: SCContentFilter(desktopIndependentWindow: window), configuration: cfg),
          let buffer = sb.imageBuffer else { return nil }
    return glanceCells(buffer, cols: w.cols, rows: w.rows)
}
