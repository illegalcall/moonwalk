import CoreGraphics
import Foundation
import QuartzCore
import Testing
@testable import MoonwalkClient

private final class Shown: @unchecked Sendable {
    let lock = NSLock()
    var answer = false, exists = true
}

/// A plan that waits in the window "Helper" of "Chat" at 0, 0, 240 x 240, then clicks; `shown` says what that window shows.
private func waitingSession(_ shown: Shown) -> Session {
    let s = planSession()
    s.perform = { _ in }
    s.windowRows = { [[kCGWindowOwnerPID as String: 4242, kCGWindowLayer as String: 0, kCGWindowNumber as String: 77,
                       kCGWindowOwnerName as String: "Chat", kCGWindowName as String: "Helper",
                       kCGWindowBounds as String: CGRect(x: 0, y: 0, width: 240, height: 240).dictionaryRepresentation]] }
    s.laterWindowExists = { _ in shown.lock.withLock { shown.exists } }
    // 120 x 120 points are 10 x 10 cells; the answer lights the first five.
    s.laterPicture = { _ in
        var cells = [UInt8](repeating: 100, count: 300)
        if shown.lock.withLock({ shown.answer }) { for c in 0..<5 { cells[c] = 200 } }
        return cells
    }
    deliver(s, #"{"type":"computer.plan","plan_id":"p1","steps":[{"id":"w","action":"when","region":[0,0,120,120],"seen":{"appears":{"name":"Answer"}},"ms":20000},{"id":"c","action":"click","x":5,"y":5}]}"#)
    return s
}

@Test func aWaitGoesOnAfterItsPlanAndSaysOnceWhenItsThingCame() async throws {
    let shown = Shown()
    let s = waitingSession(shown)
    try await Task.sleep(for: .milliseconds(300))
    deliver(s, #"{"type":"plan.background","plan_id":"p1","id":"w"}"#)
    var m = try await waitSent(s) { $0.contains { $0["type"] as? String == "plan.backgrounded" } }
    #expect(s.q.sync { s.plan == nil && s.later.count == 1 }, "the plan has ended and the wait goes on")
    try await Task.sleep(for: .milliseconds(1200))
    shown.lock.withLock { shown.answer = true }
    m = try await waitSent(s) { $0.contains { $0["type"] as? String == "when.seen" } }
    let seen = try #require(m.first { $0["type"] as? String == "when.seen" })
    #expect(seen["id"] as? String == "w" && seen["app"] as? String == "Chat" && seen["window"] as? String == "Helper")
    #expect(!m.contains { $0["id"] as? String == "c" }, "the click after the wait did not run")
    try await Task.sleep(for: .milliseconds(1200))
    #expect(sent(s).filter { $0["type"] as? String == "when.seen" }.count == 1 && s.q.sync { s.later.isEmpty })
}

@Test func aWaitInAWindowThatClosedEndsWithoutAnAnswer() async throws {
    let shown = Shown()
    let s = waitingSession(shown)
    try await Task.sleep(for: .milliseconds(300))
    deliver(s, #"{"type":"plan.background","plan_id":"p1","id":"w"}"#)
    shown.lock.withLock { shown.exists = false }
    let m = try await waitSent(s) { $0.contains { $0["type"] as? String == "when.ended" } }
    #expect(m.first { $0["type"] as? String == "when.ended" }?["reason"] as? String == "window_gone")
    #expect(!m.contains { $0["type"] as? String == "when.seen" })
}

@Test func aWaitWhosePlaceChangedSinceItBeganStaysInItsPlan() async throws {
    let shown = Shown()
    let s = waitingSession(shown)
    func picture(_ t: CFTimeInterval, _ on: Bool) -> Glance {
        var cells = [UInt8](repeating: 100, count: 20 * 20 * 3)
        if on { for c in 0..<5 { cells[c] = 200 } }
        return Glance(t: t, cells: cells)
    }
    try await Task.sleep(for: .milliseconds(300))  // the wait has begun
    s.q.sync {
        s.glances = Glances(bounds: CGRect(x: 0, y: 0, width: 240, height: 240))
        _ = s.glances.add(picture(s.actedAt - 1, false))
        _ = s.glances.add(picture(CACurrentMediaTime(), true))  // the answer came after the wait began
    }
    deliver(s, #"{"type":"plan.background","plan_id":"p1","id":"w"}"#)
    let m = try await waitSent(s) { $0.contains { $0["type"] as? String == "plan.background_refused" } }
    #expect(!m.contains { $0["type"] as? String == "plan.backgrounded" } && s.q.sync { s.later.isEmpty && s.plan != nil })
}

@Test func aChangeLongBeforeTheHandoverDoesNotKeepTheWaitInItsPlan() async throws {
    let shown = Shown()
    let s = waitingSession(shown)
    try await Task.sleep(for: .milliseconds(2000))
    s.q.sync {
        var lit = [UInt8](repeating: 100, count: 20 * 20 * 3)
        for c in 0..<5 { lit[c] = 200 }
        s.glances = Glances(bounds: CGRect(x: 0, y: 0, width: 240, height: 240))
        _ = s.glances.add(Glance(t: s.actedAt - 0.5, cells: [UInt8](repeating: 100, count: 20 * 20 * 3)))
        _ = s.glances.add(Glance(t: s.actedAt + 0.1, cells: lit))  // "Thinking…" right after it began, 1.9 s ago
    }
    deliver(s, #"{"type":"plan.background","plan_id":"p1","id":"w"}"#)
    _ = try await waitSent(s) { $0.contains { $0["type"] as? String == "plan.backgrounded" } }
}
