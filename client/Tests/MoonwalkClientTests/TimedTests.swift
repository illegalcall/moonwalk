import ApplicationServices
import Foundation
import QuartzCore
import Synchronization
import Testing
@testable import MoonwalkClient

// The clock and the picture picker, with made-up times.

@Test func timedStepsAreDueOnOneClockAndErrorsDoNotAddUp() {
    var run = TimedRun(zero: 100, first: 0)
    for i in 1...20 {
        let due = run.due(i * 590)
        #expect(abs(due - (100 + Double(i) * 0.59)) < 1e-9)
        #expect(run.ran(i * 590, at: due + 0.012) == i * 590 + 12)
    }
}

@Test func aStepThatWasHeldUpMovesTheRestSoThatTheGapsStay() {
    var run = TimedRun(zero: 100, first: 200)
    #expect(run.next(700, now: 100.3, interval: nil) == 100.5)
    #expect(run.ran(700, at: 102) == 2200)
    #expect(abs(run.next(1200, now: 102, interval: nil) - 102.5) < 1e-9)
    #expect(abs(run.next(1700, now: 102.6, interval: nil) - 103) < 1e-9)
}

@Test func aLateStepLeavesTheNextOneOnTimeWhenItStillCanBe() {
    var run = TimedRun(zero: 100, first: 0)
    _ = run.ran(500, at: 100.7)
    #expect(run.next(1000, now: 100.7, interval: nil) == 101)
}

@Test func aHeldUpStepAfterARegularChangeJoinsALaterOne() {
    var run = TimedRun(zero: 100, first: 0)
    _ = run.ran(500, at: 101.2)
    #expect(abs(run.next(1000, now: 101.2, interval: 0.5) - 102) < 1e-9)
}

@Test func watchPicksEvenlySpacedPicturesWithTheTimeTheyWereShown() {
    var w = WatchPicker(from: 10, ms: 1000, frames: 5, shown: 9.99)
    var got: [Double] = []
    // The screen moves at 60 fps for half a second, then stands still.
    for i in 1...30 { got += w.take(before: 10.005 + Double(i) / 60) }
    got += w.take(before: .infinity)
    #expect(got.count == 5)
    for (t, want) in zip(got, [10, 10.25, 10.5, 10.75, 11]) { #expect(abs(t - want) <= 1 / 60.0 + 1e-9) }
    #expect(got[1] != 10.25)  // a moving picture carries its own time
    #expect(got[3] == 10.75 && got[4] == 11)  // a standing one shows the screen at the time asked for
}

// Session: `perform` records the actions instead of posting them.

struct Done: Equatable { var action: Action, at: CFTimeInterval }

func recording() -> (Session, () -> [Done]) {
    let s = planSession(live: true)
    let done = Mutex<[Done]>([])
    s.perform = { a in done.withLock { $0.append(Done(action: a, at: CACurrentMediaTime())) } }
    return (s, { done.withLock { $0 } })
}

func click(_ id: Int, _ more: String = "") -> String { #"{"id":"c\#(id)","action":"click","x":10,"y":10\#(more)}"# }

func plan(_ steps: [String]) -> String { #"{"type":"computer.plan","plan_id":"p1","steps":[\#(steps.joined(separator: ","))]}"# }

func results(_ s: Session) -> [[String: Any]] { sent(s).filter { $0["type"] as? String == "plan.step_result" } }

@Test(.inTime) func timedClicksRunAtTheirTimesAndReportThem() async throws {
    let (s, done) = recording()
    deliver(s, plan((0..<5).map { click($0, #","at_ms":\#($0 * 200)"#) }))
    _ = try await waitSent(s) { $0.contains { $0["type"] as? String == "plan.completed" } }
    let times = done().map(\.at), at = results(s).map { $0["at_ms"] as? Int ?? -1 }
    #expect(times.count == 5 && at.count == 5)
    // On a busy Mac one of them can be held up.
    let late = zip(at, 0...).map { abs($0 - $1 * 200) }.sorted()
    let wrong = zip(at, times).map { Double($0) / 1000 - $1 }.sorted()
    #expect(late[3] < 15 && min(wrong[3] - wrong[0], wrong[4] - wrong[1]) < 0.025, "\(at) \(times)")
}

@Test(.inTime) func stopEndsATimedRunAtOnce() async throws {
    let (s, _) = recording(), count = Mutex(0)
    s.perform = { _ in if count.withLock({ $0 += 1; return $0 }) == 2 { s.stop() } }
    deliver(s, plan((0..<20).map { click($0, #","at_ms":\#($0 * 5)"#) }))
    try await Task.sleep(for: .milliseconds(700))
    #expect(count.withLock { $0 } == 2)
    #expect(s.q.sync { !s.busy && s.plan == nil })
}

@Test(.inTime, arguments: [false, true]) func aWaitAfterAClickCountsFromTheClick(appended: Bool) async throws {
    let (s, done) = recording()
    let wait = #"{"id":"c2","action":"wait","ms":400}"#
    if appended {
        deliver(s, plan([click(1)]))
        deliver(s, #"{"type":"plan.append","plan_id":"p1","steps":[\#(wait),\#(click(3))]}"#)
    } else {
        deliver(s, plan([click(1), wait, click(3)]))
    }
    while done().count < 2 { try await Task.sleep(for: .milliseconds(5)) }
    let gap = (done()[1].at - done()[0].at) * 1000
    #expect((399...600 + InTime.lateMs).contains(gap), "\(gap) ms")
    #expect(results(s).prefix(2).map { $0["id"] as? String } == ["c1", "c2"])
}

@Test(.inTime) func anAppendToAPlanThatHasEndedIsIgnored() async throws {
    let (s, _) = recording()
    deliver(s, plan([#"{"id":"c1","action":"wait","ms":0}"#]))
    _ = try await waitSent(s) { $0.contains { $0["type"] as? String == "plan.completed" } }
    deliver(s, #"{"type":"plan.append","plan_id":"p1","steps":[{"id":"c2","action":"wait","ms":0}]}"#)
    try await Task.sleep(for: .milliseconds(100))
    #expect(results(s).count == 1 && s.q.sync { !s.busy && s.plan == nil })
}

@Test(.inTime) func aWatchNeedsTheScreen() async throws {
    let (s, _) = recording()
    deliver(s, plan([#"{"id":"c1","action":"watch","ms":200,"frames":3,"watch_id":"w"}"#]))
    let m = try await waitSent(s) { $0.contains { $0["ok"] as? Bool == false } }
    #expect(m.contains { ($0["error"] as? String)?.contains("not being captured") == true })
}

// A clicked button whose label counts up.

private func counting(_ live: @escaping @Sendable () -> AXNode?) -> AXTracker {
    let ref = AXUIElementCreateApplication(91_300)
    let t = AXTracker(elementReader: { _ in live() }) { _ in }
    t.q.sync { _ = t.state.update([(ref, node("AXButton", "Tap 0 / 8"))]) }
    if case .found(let r) = t.resolve(.id("e1")) { t.clicked(r) } else { Issue.record("not found") }
    return t
}

@Test func theButtonJustClickedIsFoundAgainWhenItsLabelCounts() {
    let n = Mutex(0)
    let t = counting { n.withLock { node("AXButton", "Tap \($0) / 8") } }
    for i in 1...8 {
        n.withLock { $0 = i }
        for target in [Target.match(role: "AXButton", name: "Tap 0 / 8"), .id("e1")] {
            guard case .found(let r) = t.resolve(target) else { Issue.record("lost at \(i)"); return }
            #expect(r.node.name == "Tap \(i) / 8")
            t.clicked(r)
        }
    }
    guard case .notFound = t.resolve(.match(role: "AXButton", name: "Other")) else { Issue.record("found by a name it never had"); return }
}

@Test func anotherElementIsNeverTakenForTheClickedOne() {
    var moved = node("AXButton", "Tap 1 / 8")
    moved.frame = moved.frame.offsetBy(dx: 0, dy: moved.frame.height * 2)
    for other in [node("AXButton", "Send"), node("AXButton", "Tap 1 / 8 again"), node("AXLink", "Tap 1 / 8"), moved] {
        let live = Mutex(node("AXButton", "Tap 0 / 8"))
        let t = counting { live.withLock { $0 } }
        live.withLock { $0 = other }
        if case .found = t.resolve(.id("e1")) { Issue.record("took \(other)") }
    }
    // Two rows that differ only in a number: the one that was not clicked is not the other one.
    let t = AXTracker(elementReader: { _ in node("AXButton", "Row 42") }) { _ in }
    t.q.sync { _ = t.state.update([(AXUIElementCreateApplication(91_301), node("AXButton", "Row 41"))]) }
    if case .found = t.resolve(.id("e1")) { Issue.record("took another row") }
}
