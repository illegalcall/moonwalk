import ApplicationServices
import CoreVideo
import Foundation
import QuartzCore
import Synchronization
import Testing
@testable import MoonwalkClient

private let area = CGRect(x: 0, y: 0, width: 480, height: 480)

private func glance(_ t: Double, _ lit: Set<Int>, _ pointer: CGPoint? = nil) -> Glance {
    var cells = [UInt8](repeating: 100, count: 40 * 40 * 3)
    for s in lit { for y in 0..<4 { for x in 0..<4 { cells[(s / 10 * 4 + y) * 40 + s % 10 * 4 + x] = 200 } } }
    return Glance(t: t, cells: cells, pointer: pointer)
}

/// Pictures of 40 x 40 cells at these seconds, each with bright squares of 4 x 4 cells at these squares, and an input at 10 s.
private func answer(_ pictures: [(Double, Set<Int>)], seen: Bool = false, pointers: [CGPoint] = [], at squares: [Int] = [0, 1]) -> Answer {
    var all = Glances(bounds: area)
    for (k, (t, lit)) in pictures.enumerated() { _ = all.add(glance(t, lit, pointers.isEmpty ? nil : pointers[k])) }
    let points = squares.map { CGPoint(x: Double($0 % 10) * 48 + 24, y: Double($0 / 10) * 48 + 24) }
    return Answer(all, in: area, since: 10, acted: seen ? nil : 10, points: seen ? [] : points)!
}

@Test func theAnswerIsWhatChangesAfterTheInputsOwnChange() {
    // A thing moves from square 0 to 1, and 3 s later another one from 99 to 77.
    let mine: [(Double, Set<Int>)] = [(5, [0, 99]), (10.05, [99]), (10.2, [1, 99])]
    var a = answer(mine)
    #expect(a.seen(at: 14) == nil && a.seen(at: 14.3)?.sure == false, "it can have been all there was")
    a = answer(mine + [(13, [1]), (13.2, [1, 77])])
    #expect(a.seen(at: 13.4) == nil, "it has not settled")
    #expect(a.seen(at: 13.51).map { $0.at == 13 && $0.sure } == true)
    // An answer that comes within the second, and one that looks like more of the input's own change.
    a = answer(mine + [(10.6, [1, 77])])
    #expect(a.seen(at: 11).map { $0.at == 10.6 && $0.sure } == true)
    a = answer(mine + [(10.6, [0, 1, 99])])
    #expect(a.seen(at: 14.5) == nil && a.seen(at: 14.7)?.sure == false)
    // The input itself changed nothing in the region.
    a = answer([(5, []), (14, [50])])
    #expect(a.seen(at: 14.4).map { $0.at == 14 && $0.sure } == true)
}

@Test func anAnswerInTheSamePictureAsTheOwnChangeIsNotWaitedForLong() {
    var a = answer([(5, [0, 99]), (10.1, [1, 77])])
    #expect(a.seen(at: 11.5) == nil)
    #expect(a.seen(at: 11.7).map { !$0.sure } == true)
}

/// When an answer `ms` after an input at 10 s is told, with late pictures now and then. The input's own change begins
/// after 20 ms: a thing moves in 100 ms from square 0 to the one below it. `square` answers.
private func told(_ ms: Int, _ square: Int, late: Int, moves: Bool) -> Double? {
    var a = answer([(5, [0, 99])], at: [0, 10]), shown: Set<Int> = [0, 99]
    for f in 0..<360 {
        let t = 10 + Double(f) / 60
        var lit: Set<Int> = t < 10.02 ? [0, 99] : moves && t < 10.12 ? [0, 10, 99] : [10, 99]
        if t >= 10 + Double(ms) / 1000 { lit.insert(square) }
        if lit != shown, (f + late) % 7 != 0 {
            a.add(glance(t + 0.004, lit))
            shown = lit
        }
        if a.seen(at: t + 0.005) != nil { return (t - 10) * 1000 - Double(ms) }
    }
    return nil
}

@Test(arguments: [30, 60, 100, 130, 200, 500]) func anAnswerSoonAfterTheInputEndsTheWaitSoon(ms: Int) throws {
    for (square, most) in [(77, ms < 100 ? 1700.0 : 400), (11, 4400)] {
        let after = (0..<14).map { told(ms, square, late: $0 % 7, moves: $0 > 6) ?? .infinity }
        #expect(after.allSatisfy { $0 < most }, "\(ms) ms, square \(square): \(after.map { $0.rounded() })")
    }
}

@Test func aMovingScreenKeepsThePictureFromBeforeTheInput() {
    var all = Glances(bounds: area)
    for f in 0..<1800 { _ = all.add(glance(Double(f) / 60 + 1, [f % 100]), thin: true) }
    #expect(all.all[0].t < 1.2 && all.all.count > 200 && all.all.last!.t > 30.9)
    // One that stayed is kept, however soon it came after the one before.
    _ = all.add(glance(40, [1]), thin: true)
    _ = all.add(glance(40.02, [2]), thin: true)
    _ = all.add(glance(42, [3]), thin: true)
    #expect(all.all.suffix(3).map(\.t) == [40, 40.02, 42])
}

@Test func aColourThatIsAlreadyThereIsFound() throws {
    var all = Glances(bounds: area), cells = [UInt8](repeating: 128, count: 4800)
    _ = all.add(Glance(t: 5, cells: cells))
    for y in 20..<24 { for x in 10..<14 { (cells[y * 40 + x], cells[1600 + 2 * (y * 40 + x)], cells[1601 + 2 * (y * 40 + x)]) = (100, 100, 212) } }
    _ = all.add(Glance(t: 10.1, cells: cells))
    var a = Answer(all, in: area, since: 10, acted: 10, points: [])!
    a.hue = Hue("#e02020")
    let p = try #require(a.place)
    #expect(abs(p.x - 144) < 1 && abs(p.y - 264) < 1)
    a.hue = Hue("#20c020")
    #expect(a.place == nil)
}

@Test func whatClaudeHasNotSeenYetCountsAtOnce() {
    var a = answer([(5, [0]), (10.5, [0, 44])], seen: true)
    #expect(a.seen(at: 20) != nil && abs(a.place!.x - 216) < 1 && abs(a.place!.y - 216) < 1)
    a = answer([(5, [0])], seen: true)
    #expect(a.seen(at: 20) == nil)
    a = answer([(5, [0]), (11, [0, 44]), (12, [0])], seen: true)
    #expect(a.seen(at: 20) == nil, "it looks as in the last picture again")
}

@Test(.inTime) func whatStillMovesIsLeftToTheCaptureOfTheWait() async throws {
    // Between where it was and where it is, there is nothing to click.
    let shown = Shown(), s = shown.s, look = #"{"id":"w","action":"when","seen":"change","region":[0,0,480,480],"ms":100}"#
    shown.show([0])
    deliver(s, #"{"type":"screen.still","id":"x"}"#)
    let now = CACurrentMediaTime()
    s.q.sync { for k in 1...3 { _ = s.glances.add(glance(now + 2 + Double(k) / 60, [k])) } }
    var r = try await shown.ask("p1", [look])
    #expect(r["ok"] as? Bool == false, "\(r)")
    s.q.sync { s.glances.all.removeLast(3) }
    shown.show([5])
    r = try await shown.ask("p2", [look])
    #expect(r["ok"] as? Bool == true, "\(r)")
}

@Test func thePlaceOfAnAnswerIsNotThatOfTheClick() throws {
    let a = answer([(5, [0, 99]), (10.05, [1, 99]), (13, [1, 99, 77])]), p = try #require(a.place)
    #expect(abs(p.x - 360) < 1 && abs(p.y - 360) < 1, "\(p)")
}

@Test func theMousePointerIsNoChange() {
    // The pointer covers a cell and moves on.
    var all = Glances(bounds: area)
    for (k, x) in [5, 5, 20, 30].enumerated() {
        var cells = [UInt8](repeating: 100, count: 4800)
        cells[20 * 40 + x] = 180
        _ = all.add(Glance(t: 5 + Double(k) * 3, cells: cells, pointer: CGPoint(x: x * 12 + 6, y: 246)))
    }
    var a = Answer(all, in: area, since: 10, acted: 10, points: [CGPoint(x: 66, y: 246)])!
    #expect(all.all.count == 3 && a.seen(at: 40) == nil)
}

/// An NV12 picture of 480 x 480 points, grey with light squares of 48 points.
private func nv12(_ lit: Set<Int>) -> CVPixelBuffer {
    var made: CVPixelBuffer?
    CVPixelBufferCreate(nil, 480, 480, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &made)
    let b = made!
    CVPixelBufferLockBaseAddress(b, [])
    let y = CVPixelBufferGetBaseAddressOfPlane(b, 0)!, row = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
    memset(y, 100, row * 480)
    memset(CVPixelBufferGetBaseAddressOfPlane(b, 1)!, 128, CVPixelBufferGetBytesPerRowOfPlane(b, 1) * 240)
    for s in lit { for r in 0..<48 { memset(y + (s / 10 * 48 + r) * row + s % 10 * 48, 220, 48) } }
    CVPixelBufferUnlockBaseAddress(b, [])
    return b
}

/// A session that sees only the pictures given to `show`, and runs plans with `ask`, which returns the last step's result.
private struct Shown: @unchecked Sendable {
    let s: Session
    init() {
        s = recording().0
        s.displays = { [DisplayInfo(id: 1, name: "a", bounds: area, scale: 1, main: true)] }
        s.pointerLocation = { nil }
        s.openEye = { _ in }
        s.q.sync { (s.state.status, s.capturedDisplayID) = (.thinking, 1) }
    }
    func show(_ lit: Set<Int>) { nonisolated(unsafe) let b = nv12(lit); s.q.sync { s.emit(b, display: 1, fresh: true) } }
    func ask(_ id: String, _ steps: [String]) async throws -> [String: Any] {
        deliver(s, plan(steps).replacingOccurrences(of: "p1", with: id))
        return try await waitSent(s) { $0.contains { $0["plan_id"] as? String == id && ["plan.completed", "computer.input.nack"].contains($0["type"] as? String) || $0["plan_id"] as? String == id && $0["ok"] as? Bool == false } }.last { $0["plan_id"] as? String == id && $0["type"] as? String == "plan.step_result" }!
    }
}

@Test(.inTime) func aWatchThatStartsLateStillSeesTheAnswer() async throws {
    let shown = Shown(), s = shown.s, show = shown.show, ask = shown.ask
    show([11, 88])
    deliver(s, #"{"type":"screen.still","id":"x"}"#)
    // The click is a plan of its own; its change and the answer come before the plan that waits for the answer.
    _ = try await ask("p1", [#"{"id":"c1","action":"click","x":72,"y":72,"at_ms":0}"#])
    show([88])
    try await Task.sleep(for: .milliseconds(500))
    show([66])
    let look = #"{"id":"w","action":"when","seen":"answer","region":[0,0,480,480],"ms":2000}"#
    var r = try await ask("p2", [look])
    #expect(r["ok"] as? Bool == true, "\(r)")
    // Claude got a picture since, and nothing is new; then something is, for either kind.
    deliver(s, #"{"type":"screen.still","id":"y"}"#)
    r = try await ask("p3", [look.replacingOccurrences(of: "2000", with: "300")])
    #expect(r["ok"] as? Bool == false)
    show([66, 33])
    r = try await ask("p4", [look.replacingOccurrences(of: "answer", with: "change")])
    #expect(r["ok"] as? Bool == true && "\(r)".contains("last picture"))
    // The picture of a change before the wait comes late. The capture of the wait itself has seen nothing change.
    deliver(s, #"{"type":"screen.still","id":"z"}"#)
    s.q.asyncAfter(deadline: .now() + 0.2) { nonisolated(unsafe) let b = nv12([66]); s.emit(b, display: 1, fresh: true) }
    r = try await ask("p5", [look.replacingOccurrences(of: "answer", with: "change")])
    #expect(r["ok"] as? Bool == true, "\(r)")
}

/// The last one has as many cells as before.
@Test(.inTime, arguments: [CGSize(width: 240, height: 240), CGSize(width: 960, height: 960), CGSize(width: 240, height: 960)])
func aWaitForAnAnswerEndsWhenTheVideoMovesToADisplayOfAnotherSize(size: CGSize) async throws {
    let shown = Shown(), s = shown.s
    shown.show([11])
    deliver(s, #"{"type":"screen.still","id":"x"}"#)
    s.q.asyncAfter(deadline: .now() + 0.3) {
        #expect(s.answering != nil)
        s.displays = { [DisplayInfo(id: 2, name: "b", bounds: CGRect(origin: .zero, size: size), scale: 1, main: true)] }
        s.capturedDisplayID = 2
        for lit in [[11], [66]] as [Set<Int>] { s.emit(nv12(lit), display: 2, fresh: true) }
    }
    let r = try await shown.ask("p1", [#"{"id":"w","action":"when","seen":"answer","region":[0,0,480,480],"ms":2000}"#])
    #expect(r["ok"] as? Bool == false && "\(r)".contains("no picture of that region"), "\(r)")
}

@Test(.inTime) func aLatePictureFromBeforeADisplayChangedItsSizeIsNotKept() async throws {
    let s = Shown().s
    @Sendable func other(_ side: Int) -> [DisplayInfo] { [DisplayInfo(id: 2, name: "b", bounds: CGRect(x: 0, y: 0, width: side, height: side), scale: 1)] }
    s.otherPicture = { d, cols, rows in
        if d.bounds.width == 480 { try? await Task.sleep(for: .milliseconds(200)) }
        return [UInt8](repeating: 100, count: cols * rows * 3)
    }
    s.q.sync {
        s.displays = { other(480) }
        s.lookElsewhere()
        s.displays = { other(240) }
        s.lookingSince = nil  // the first look took more than 5 s
        s.lookElsewhere()
    }
    try await Task.sleep(for: .milliseconds(500))
    let cells: [Int]? = s.q.sync { s.elsewhere[2]?.glances.all.map(\.cells.count) }
    #expect(cells == [20 * 20 * 3])
}

@Test func thePictureOfASecondLookCountsOnceItsPlanReplacesTheWait() throws {
    let shown = Shown(), s = shown.s
    shown.show([11])
    s.q.sync {
        s.lastRealFrameAt = 5
        s.handle(Data(#"{"type":"screen.still","id":"x"}"#.utf8))
        s.lastRealFrameAt = 9
        s.handle(Data(#"{"type":"screen.still","id":"y","look":true}"#.utf8))
        #expect(s.pictureAt == 5, "the plan that waits was written for the first picture")
        s.plan = Session.PlanRun(id: "p1", steps: [try! Step(["id": "w", "action": "when", "ms": 60000])], next: 1, run: s.planRuns)
        s.handle(Data(#"{"type":"plan.cancel","plan_id":"p1","waiting":"w"}"#.utf8))
        #expect(s.pictureAt == 9 && s.plan == nil)
    }
}

/// A click on Start at (72, 72) changes the square there, and `texts` below it are what accessibility knows then. Returns
/// the result of a wait for the answer that begins after it.
private func afterStart(_ texts: [String], before: [String] = ["Getting ready", "Play at 5:41"], typed: Bool = false, seen: String = "answer", then: [String] = []) async throws -> (ok: Bool, detail: String) {
    let shown = Shown(), s = shown.s
    @Sendable func know(_ texts: [String], button: String) {
        s.ax.q.sync {
            _ = s.ax.state.update([(AXUIElementCreateApplication(90_100), AXNode(role: "AXTextField", name: "Message", frame: CGRect(x: 0, y: 400, width: 90, height: 20), enabled: true, value: .string("See you at noon"))),
                                   (AXUIElementCreateApplication(90_101), AXNode(role: "AXStaticText", name: button, frame: CGRect(x: 50, y: 60, width: 45, height: 22), enabled: true))]
                + texts.enumerated().map { (AXUIElementCreateApplication(pid_t(90_102 + $0.offset)), AXNode(role: "AXStaticText", name: $0.element, frame: CGRect(x: 50, y: 100 + 30 * $0.offset, width: 200, height: 23), enabled: true)) })
        }
    }
    know(before, button: "Start")
    shown.show([11, 88])
    deliver(s, #"{"type":"screen.still","id":"x"}"#)
    s.perform = { a in
        guard case .click = a else { return }
        shown.show([88])
        know(texts, button: "Started")
    }
    let click = #"{"id":"c1","action":"click","x":72,"y":72,"at_ms":50}"#
    _ = try await shown.ask("p1", typed ? [#"{"id":"k","action":"key","keys":["a"],"at_ms":0}"#, click] : [click])
    let r = try await shown.ask("p2", [#"{"id":"w","action":"when","seen":"\#(seen)","region":[0,0,480,480],"ms":1200}"#] + then)
    return (r["ok"] as? Bool == true, "\(r)")
}

@Test(.inTime) func wordsThatCameWithTheClickEndTheWaitAtOnce() async throws {
    var r = try await afterStart(["The word is lantern", "Play at 5:41"])
    #expect(r.ok && r.detail.contains("can be your own change"), "\(r)")
    // The same for a change that no input follows.
    r = try await afterStart(["The word is lantern", "Play at 5:41"], seen: "change", then: [#"{"id":"n","action":"wait","ms":1}"#])
    #expect(r.ok, "\(r)")
    r = try await afterStart(["The word is lantern", "Play at 5:41"], seen: "change", then: [#"{"id":"n","action":"click","x":9,"y":9}"#])
    #expect(!r.ok, "\(r)")
    // The clicked thing itself, a clock, words that were in a field, and words that follow typing are no answer.
    r = try await afterStart(["Getting ready", "Play at 5:42"])
    #expect(!r.ok, "\(r)")
    r = try await afterStart(["Getting ready", "See you at noon"])
    #expect(!r.ok, "\(r)")
    r = try await afterStart(["The word is lantern", "Play at 5:41"], typed: true)
    #expect(!r.ok, "\(r)")
}

@Test(.inTime, arguments: [100, 400]) func aChangeBeforeTheWaitEndsItAtOnce(ms: Int) async throws {
    let shown = Shown()
    let look = #"{"id":"w","action":"when","seen":"change","region":[0,0,480,480],"ms":300}"#
    shown.show([11, 88])
    deliver(shown.s, #"{"type":"screen.still","id":"x"}"#)
    shown.show([11, 88, 44])
    try await Task.sleep(for: .milliseconds(ms))
    var r = try await shown.ask("p1", [look])
    #expect(r["ok"] as? Bool == true && "\(r)".contains("since your last picture, at (216, 216)"), "\(r)")
    // Our own click changes its square, and Claude waits without a picture since. Then a change elsewhere comes too.
    let clicked = Mutex(0.0)
    shown.s.perform = { _ in
        clicked.withLock { $0 = CACurrentMediaTime() }
        DispatchQueue(label: "picture").asyncAfter(deadline: .now() + 0.05) { shown.show([88, 44]) }
    }
    _ = try await shown.ask("p2", [#"{"id":"c1","action":"click","x":72,"y":72,"at_ms":0}"#])
    // Counted from the click, since how long it settles varies: 4 s after its own change that one would count.
    try await Task.sleep(for: .seconds(max(0, clicked.withLock { $0 } + 0.5 + Double(ms) / 1000 - CACurrentMediaTime())))
    r = try await shown.ask("p3", [look])
    #expect(r["ok"] as? Bool == false, "\(r)")
    shown.show([88, 44, 77])
    try await Task.sleep(for: .milliseconds(ms))
    r = try await shown.ask("p4", [look])
    #expect(r["ok"] as? Bool == true && "\(r)".contains("after your input"), "\(r)")
}
