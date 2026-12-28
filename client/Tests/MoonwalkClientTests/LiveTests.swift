import AppKit
import CoreMedia
import Darwin
import Synchronization
import Testing
import WebKit
@testable import MoonwalkClient

private let page = CGSize(width: 1000, height: 500), shown = CGRect(x: 100, y: 50, width: 2000, height: 1000)

private func step(_ action: String, _ more: [String: Any] = ["x": 10.0, "y": 20.0]) -> [String: Any] { more.merging(["action": action]) { $1 } }

/// `#expect` cannot call what changes a struct.
private final class Steps {
    var s: LiveSteps
    init(_ allowed: [String]) { s = LiveSteps(allowed, page: page, screen: shown) }
    /// The command, nil when the step is refused.
    func run(_ step: [String: Any], at t: Double = 100) -> Command? { if case .run(let c) = s.check(step, at: t) { c } else { nil } }
    func check(_ step: [String: Any], at t: Double) -> LiveSteps.Verdict { s.check(step, at: t) }
    func see(_ kind: String, _ ids: [Int], at t: Double) { s.see(kind, ids, at: t) }
    func lostGrip(at t: Double) -> Bool { s.lostGrip(at: t) }
    func userActed(at t: Double) -> Bool { s.userActed(at: t) }
    var holding: Bool { s.holding }
    var allowed: Set<String> { s.allowed }
}

// MARK: The steps a page may ask for

@Test func aPageMayOnlyDoWhatItsActionNamed() {
    let none = Steps([])
    #expect(none.run(step("click")) == nil && none.run(["action": "key", "keys": ["right"]]) == nil)
    let s = Steps(["click", "key:right", "key:Z+cmd", "type", "open_app", "key:"])
    #expect(s.allowed == ["click", "key:right", "key:cmd+z"], "what no page may do cannot be named")
    let c = s.run(step("click"))
    #expect(c?.action == "click" && c?.x == 120 && c?.y == 90, "from the page's pixels to the screen's points")
    let turn = Steps(["move"]).run(step("move", ["dx": 30.0, "dy": -5.0]))
    #expect(turn?.x == nil && turn?.dx == 60 && turn?.dy == -10, "a distance needs no place")
    #expect(s.run(["action": "key", "keys": ["right"]])?.keys == ["right"] && s.run(["action": "key", "keys": ["cmd", "z"]]) != nil)
    #expect(s.run(["action": "key", "keys": ["left"]]) == nil && s.run(["action": "key", "keys": ["cmd", "right"]]) == nil)
    #expect(s.run(step("move")) == nil && s.run(step("press")) == nil && s.run(["action": "type", "text": "a"]) == nil)
    #expect(s.run(step("click", ["x": 1200.0, "y": 20.0])) == nil && s.run(step("click", [:])) == nil, "outside the page, or nowhere")
    #expect(s.run(step("click", ["x": 1.0, "y": 1.0, "hold_ms": 5000, "app": "Finder", "count": 99]))?.hold_ms == nil, "only the fields of its kind count")
}

@Test func aPageMayPressKeysTogetherThatItNamedApart() {
    let s = Steps(["key:left", "key:Down", "key:shift", "key:cmd", "key:q", "key:control", "key:opt", "key:fn", "key:ctrl+a"])
    func may(_ keys: String...) -> Bool { s.run(["action": "key", "keys": keys]) != nil }
    #expect(may("left", "down") && may("DOWN", "left") && may("shift", "left", "down"))
    #expect(!may("left", "up") && !may("left", "down", "up"), "each key has to be named")
    for m in ["cmd", "command", "ctrl", "control", "alt", "option", "opt", "fn"] {
        #expect(!may(m, "q") && !may("q", m) && !may("left", m, "down"), "\(m) goes only with what it was named with")
    }
    #expect(may("ctrl", "a") && !may("control", "a", "left"))
    func pressed(_ keys: Any) -> [String]? { s.run(["action": "key", "keys": keys])?.keys }
    #expect(pressed("left") == ["left"] && pressed("left+down") == ["left", "down"] && pressed(["left+down"]) == ["left", "down"])
    #expect(pressed("ctrl+a") == ["ctrl", "a"] && pressed("cmd+q") == nil && pressed("up") == nil && pressed("") == nil && pressed(5) == nil)
}

@Test func aPageMayOnlyDoSoManyStepsASecond() {
    let s = Steps(["click", "move", "key:right"])
    #expect((0..<100).count { s.run(step("click"), at: 100 + Double($0) / 100) != nil } == LiveSteps.others)
    #expect((0..<200).count { s.run(["action": "key", "keys": ["right"]], at: 100 + Double($0) / 200) != nil } == LiveSteps.keys)
    #expect((0..<200).count { s.run(step("move"), at: 100 + Double($0) / 200) != nil } == LiveSteps.smooth)
    #expect(s.run(step("click"), at: 101) != nil)
}

@Test func aPageGetsEveryPictureOfA60HzDisplayAnd60OfAFasterOne() {
    #expect([60, 59.94, 30].allSatisfy { LiveScreen.interval($0) == .zero })
    #expect([120, 0].allSatisfy { LiveScreen.interval($0) == CMTime(value: 1, timescale: 60) }, "0: the display does not say")
}

@Test func theUsersOwnMouseGoesFirstForAMoment() {
    let s = Steps(["click", "press"])
    #expect(!s.userActed(at: 100) && s.run(step("click"), at: 100.5) == nil && s.run(step("click"), at: 100.8) != nil)
    #expect(s.run(step("press"), at: 101) != nil && s.holding)
    #expect(s.userActed(at: 101.1), "the button goes up")
    #expect(!s.holding && s.check(step("release"), at: 101.2) == .refused("nothing is held"))
}

@Test func aLostHandLetsGoAndTheStepsWaitForIt() {
    let s = Steps(["press", "move"])
    s.see("hand", [1, 2], at: 100)
    #expect(s.run(step("press"), at: 100) != nil)
    s.see("hand", [1, 2], at: 100.2)
    #expect(!s.lostGrip(at: 100.4), "a picture or two without it")
    s.see("hand", [2], at: 100.5)
    #expect(s.lostGrip(at: 100.5), "the other hand is still there")
    #expect(s.run(step("move"), at: 100.5) == nil && !s.lostGrip(at: 100.5))
    s.see("hand", [3], at: 100.6)
    #expect(s.run(step("move"), at: 100.6) != nil && !s.holding)
    #expect(!s.lostGrip(at: 102), "nothing is held")
}

// MARK: The steps in the session

private final class Rig: Sendable {
    let s: Session
    private let log = Mutex<[String]>([])
    var what: [String] { log.withLock { $0 } }

    init() {
        s = planSession()
        @Sendable func note(_ w: String, _ log: borrowing Mutex<[String]>) { log.withLock { $0.append(w) } }
        s.perform = { [unowned self] a in note("\(a)", log) }
        s.held.sent = { [unowned self] e in
            let p = "\(Int(e.location.x)),\(Int(e.location.y))"
            switch e.type {
            case .leftMouseDown: note("down \(p)", log)
            case .leftMouseDragged: note("drag \(p)", log)
            case .leftMouseUp: note("up \(p)", log)
            case .keyDown, .keyUp: note("\(e.type == .keyDown ? "down" : "up") \(keyNames[Int(e.getIntegerValueField(.keyboardEventKeycode))] ?? "?")", log)
            default: break
            }
        }
        s.heldFront = { 7 }
    }

    func until(isolation: isolated (any Actor)? = #isolation, _ done: () -> Bool) async throws {
        for _ in 0..<3000 where !done() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(done(), "\(what)")
    }

    /// Presses what is held again for an hour, so that only a release ends it, however slow the Mac is.
    func keepDown(_ hold: Hold, page: Bool = false) {
        #expect(s.held.begin(hold, page: page))
        log.withLock { $0.removeLast(2) }
    }
}

private func press(_ x: Double, _ y: Double) -> Command { Command(id: "p", action: "click", x: x, y: y, hold_ms: Hold.longest) }

@MainActor private func live(_ s: Session) -> Live {
    let l = Live()
    (l.shows, l.senses) = (false, false)
    s.use(l)
    return l
}

@MainActor @Test func aStepOfAPageMeetsTheRefusalsOfEveryStep() async throws {
    let r = Rig()
    _ = live(r.s)
    r.s.liveStep(Command(id: "a", action: "key", keys: ["shift", "cmd", "q"]))
    r.s.liveStep(Command(id: "b", action: "click", x: -9000, y: 0))
    r.s.liveStep(Command(id: "c", action: "key", keys: ["right"]))
    try await r.until { !r.what.isEmpty }
    #expect(r.what.count == 1 && r.what[0].hasPrefix("key("), "\(r.what)")
    r.s.q.sync { r.s.takenOver = true }
    r.s.liveStep(Command(id: "d", action: "key", keys: ["right"]))
    try await Task.sleep(for: .milliseconds(100))
    #expect(r.what.count == 1)
}

@Test(arguments: ["release", "stop", "escape", "crash", "connection", "locked", "end"]) func aHeldButtonFollowsThePageAndGoesUpAtEveryEnd(way: String) async throws {
    let r = Rig(), s = r.s, l = await live(s)
    await l.prepare(LivePlan(title: "Dragging"), changing: false, screen: shown)
    try await r.until { s.q.sync { s.state.live.on } }
    s.liveStep(press(200, 200))
    try await r.until { r.what == ["down 200,200"] }
    r.keepDown(Hold(point: CGPoint(x: 200, y: 200), ms: hour), page: true)
    s.liveStep(Command(id: "m", action: "move", x: 260, y: 210))
    try await r.until { r.what.last == "drag 260,210" }
    switch way {
    case "release": s.liveStep(Command(id: "release", action: "release"))
    case "stop": s.stop()
    case "escape": s.q.sync { s.localInput(LocalInput(why: "esc", escape: true, key: true)) }
    case "crash": await MainActor.run { l.webViewWebContentProcessDidTerminate(WKWebView()) }
    case "connection": s.held.close()
    case "locked": await l.end("the screen is locked or asleep")
    default: deliver(s, #"{"type":"live.stop"}"#)
    }
    try await r.until { r.what.last == "up 260,210" }
    if way != "release", way != "connection" { try await r.until { s.q.sync { !s.state.live.on } } }
    #expect(r.what == ["down 200,200", "drag 260,210", "up 260,210"])
}

@MainActor @Test(arguments: ["time", "tap", "stop", "escape", "crash", "end"]) func keysPressedTogetherByAPageAllGoUp(way: String) async throws {
    let r = Rig(), l = live(r.s), s = r.s
    s.held.repeatDelay = 10
    l.prepare(LivePlan(title: "Playing"), changing: false, screen: shown)
    try await r.until { s.q.sync { s.state.live.on } }
    s.liveStep(Command(id: "k", action: "key", keys: ["left", "down"], hold_ms: way == "tap" ? nil : way == "time" ? 200 : 5000))
    try await r.until { r.what.starts(with: ["down left", "down down"]) }
    switch way {
    case "time", "tap": break
    case "stop": s.stop()
    case "escape": s.q.sync { s.localInput(LocalInput(why: "esc", escape: true, key: true)) }
    case "crash": l.webViewWebContentProcessDidTerminate(WKWebView())
    default: deliver(s, #"{"type":"live.stop"}"#)
    }
    try await r.until { r.what.count == 4 }
    #expect(r.what == ["down left", "down down", "up down", "up left"] && !s.held.active)
}

@MainActor @Test func aHundredKeysASecondAllArrive() async throws {
    let r = Rig()
    _ = live(r.s)
    let start = CACurrentMediaTime()
    for i in 0..<200 {
        r.s.liveStep(Command(id: "k\(i)", action: "key", keys: [i % 2 == 0 ? "left" : "right"]))
        let wait = start + Double(i + 1) / 100 - CACurrentMediaTime()
        if wait > 0 { try await Task.sleep(for: .seconds(wait)) }
        // A busy Mac must not make this test send faster than a page may.
        try await r.until { i - r.what.count < 50 }
    }
    try await r.until { r.what.count == 200 }
    #expect(zip(r.what, r.what.dropFirst()).allSatisfy { $0 != $1 }, "in their order")
}

@MainActor @Test func aPageDoesNothingWhileAPlanActsAndGoesOnWhileItWaits() async throws {
    let r = Rig()
    _ = live(r.s)
    deliver(r.s, #"{"type":"computer.plan","plan_id":"p","steps":[{"id":"w","action":"wait","ms":300}]}"#)
    try await r.until { r.s.q.sync { r.s.plan != nil } }
    r.s.liveStep(Command(id: "c", action: "key", keys: ["right"]))
    try await r.until { r.what.count == 1 }
    try await r.until { r.s.q.sync { r.s.plan == nil } }
    // `next` 0: it has come and has not begun yet. The last one's key is not down yet.
    for (first, next, moves) in [(["id": "l", "action": "watch", "ms": 300], 0, 1), (["id": "l", "action": "key", "keys": ["left"]], 0, 0),
                                 (["id": "l", "action": "key", "keys": ["left"]], 1, 0), (["id": "l", "action": "key", "keys": ["left"], "hold_ms": 300], 1, 0)] as [([String: Any], Int, Int)] {
        let before = r.what.count, step = try Step(first)
        r.s.q.sync {
            (r.s.busy, r.s.plan) = (true, Session.PlanRun(id: "n", steps: [step], run: r.s.planRuns))
            r.s.plan?.next = next
        }
        r.s.liveStep(Command(id: "e", action: "key", keys: ["right"]))
        try await Task.sleep(for: .milliseconds(200))
        #expect(r.what.count - before == moves, "\(r.what)")
        r.s.q.sync { (r.s.busy, r.s.plan) = (false, nil) }
    }
}

private func holds(_ step: String) -> String { #"{"type":"computer.plan","plan_id":"h","steps":[{"id":"h",\#(step)}]}"# }

private let hour = 3_600_000

// These three do not run on the main thread, which the other tests can keep busy for longer than a key may be held.
@Test func aPageGoesOnBesideTheKeyAPlanHolds() async throws {
    let r = Rig(), s = r.s
    _ = await live(s)
    s.held.repeatDelay = 3600
    deliver(s, holds(#""action":"key","keys":["left"],"hold_ms":9000"#))
    try await r.until { r.what == ["down left"] && s.q.sync { !s.planActs } }
    r.keepDown(Hold(keys: [123], ms: hour))
    s.liveStep(Command(id: "a", action: "move", x: 300, y: 200))
    s.liveStep(Command(id: "b", action: "key", keys: ["right"]))
    s.liveStep(Command(id: "c", action: "click", x: 200, y: 200))
    s.liveStep(Command(id: "d", action: "key", keys: ["left"]))
    s.liveStep(Command(id: "e", action: "key", keys: ["up"], hold_ms: 9000))
    try await r.until { r.what.last == "down up" }
    r.keepDown(Hold(keys: [126], ms: hour), page: true)
    #expect(r.what.count == 5 && r.what[1].hasPrefix("move(") && r.what[2].hasPrefix("key(124,") && r.what[3].hasPrefix("click("), "the plan's own key is not pressed again: \(r.what)")
    // Neither waits for the other's key to go up.
    s.held.release(page: false)
    try await r.until { s.q.sync { s.plan == nil } }
    #expect(r.what.last == "up left" && s.held.holds(page: true), "\(r.what)")
    s.releasePage()
    #expect(r.what.last == "up up" && !s.held.active)
}

@Test func aPageAimsWithTheButtonAPlanHolds() async throws {
    let r = Rig(), s = r.s
    _ = await live(s)
    deliver(s, holds(#""action":"click","x":200,"y":200,"hold_ms":9000"#))
    try await r.until { r.what == ["down 200,200"] && s.q.sync { !s.planActs } }
    r.keepDown(Hold(point: CGPoint(x: 200, y: 200), ms: hour))
    s.liveStep(Command(id: "a", action: "click", x: 210, y: 200))
    s.liveStep(Command(id: "b", action: "click", x: 210, y: 200, button: "right"))
    try await r.until { r.what.count == 2 }
    s.liveStep(Command(id: "c", action: "move", x: 220, y: 200))
    try await r.until { r.what.count == 3 }
    s.held.release(page: false)
    #expect(r.what.count == 4 && r.what[1].contains("right") && r.what[2...] == ["drag 220,200", "up 220,200"], "\(r.what)")
}

@MainActor @Test(arguments: [true, false]) func onlyThePlansOwnMovesMakeItsHoldLonger(page: Bool) async throws {
    let r = Rig(), held = r.s.held
    #expect(held.begin(Hold(point: .zero, ms: 5000)))
    let end = CACurrentMediaTime() + 5
    try await Task.sleep(for: .milliseconds(20))
    #expect(held.drag(to: CGPoint(x: 5, y: 5), page: page))
    _ = held.advance(to: end)
    #expect(held.active == !page, "\(r.what)")
}

@Test(arguments: ["stop", "escape", "connection", "acting plan", "cancel", "crash", "end"]) func everyEndReleasesWhatThePageAndThePlanHold(way: String) async throws {
    let r = Rig(), s = r.s, l = await live(s)
    s.held.repeatDelay = 3600
    await l.prepare(LivePlan(title: "Playing"), changing: false, screen: shown)
    try await r.until { s.q.sync { s.state.live.on } }
    deliver(s, holds(#""action":"key","keys":["left"],"hold_ms":9000"#))
    try await r.until { r.what == ["down left"] && s.q.sync { !s.planActs } }
    r.keepDown(Hold(keys: [123], ms: hour))
    s.liveStep(press(200, 200))
    s.liveStep(Command(id: "u", action: "key", keys: ["up"], hold_ms: 9000))
    try await r.until { r.what == ["down left", "down 200,200", "down up"] }
    r.keepDown(Hold(point: CGPoint(x: 200, y: 200), ms: hour), page: true)
    r.keepDown(Hold(keys: [126], ms: hour), page: true)
    func ups() -> Set<String> { Set(r.what.filter { $0.hasPrefix("up ") }) }
    switch way {
    case "stop": s.stop()
    case "escape": s.q.sync { s.localInput(LocalInput(why: "esc", escape: true, key: true)) }
    case "connection": s.held.close()
    case "acting plan": deliver(s, #"{"type":"computer.plan","plan_id":"o","steps":[{"id":"k","action":"key","keys":["space"]}]}"#)
    case "cancel": s.q.sync { s.cancelPlan() }
    case "crash": await MainActor.run { l.webViewWebContentProcessDidTerminate(WKWebView()) }
    default: deliver(s, #"{"type":"live.stop"}"#)
    }
    switch way {
    case "cancel":
        try await r.until { ups() == ["up left"] }
        try await Task.sleep(for: .milliseconds(150))
        #expect(ups() == ["up left"], "the page goes on")
        await l.end("stopped")
    case "crash", "end":
        try await r.until { ups() == ["up 200,200", "up up"] }
        try await Task.sleep(for: .milliseconds(150))
        #expect(ups() == ["up 200,200", "up up"], "the plan goes on")
        s.q.sync { s.cancelPlan() }
    default: break
    }
    try await r.until { ups() == ["up left", "up 200,200", "up up"] && !s.held.active }
}

private let clicker = #"{"type":"computer.plan","plan_id":"p","steps":[{"id":"l","action":"live","title":"Bell","how":"","uses":[],"steps":["click"],"size":[1000,500],"corner":[0,0],"html":"<script>setInterval(() => page.act({action:'click',x:5,y:5}), 50)</script>"}]}"#

@Test(arguments: ["sent", "announced", "prepared", "loading", "running"]) func aStopInWordsEndsAPageAtEveryMoment(moment: String) async throws {
    let r = Rig(), s = r.s, l = await live(s), stop = #"{"type":"live.stop"}"#
    func clicks() -> Int { r.what.count { $0.hasPrefix("click") } }
    func wait(_ done: @escaping @MainActor @Sendable () -> Bool) async throws {
        for _ in 0..<30_000 { if await done() { return }; try await Task.sleep(for: .milliseconds(1)) }
        Issue.record("it never was \(moment)")
    }
    nonisolated(unsafe) var stopped = false
    if moment == "prepared" {
        // Too short to wait for: the stop is sent from within it.
        await MainActor.run {
            let told = l.onState
            l.onState = { state in
                told?(state)
                guard state.on, l.view == nil, !stopped else { return }
                stopped = true
                deliver(s, stop)
            }
        }
    }
    if moment == "announced" {
        deliver(s, #"{"type":"live.plan","title":"Bell","how":"","uses":[]}"#)
    } else {
        deliver(s, clicker)
    }
    switch moment {
    case "prepared": try await wait { stopped }
    case "loading": try await wait { l.view != nil && !l.state.ready }
    case "running": try await r.until { clicks() > 0 }
    default: break
    }
    if !stopped { deliver(s, stop) }
    try await r.until { s.q.sync { !s.state.live.on } }
    s.q.sync {}
    await MainActor.run { #expect(!l.state.on && l.view == nil) }
    let before = clicks()
    #expect(moment == "running" || before == 0)
    try await Task.sleep(for: .seconds(1))
    await MainActor.run { #expect(!l.state.on && l.view == nil) }
    await l.end("the test is over")
    #expect(clicks() == before)
}

@Test func aStopForAPageWithNoPageOnChangesNothing() async throws {
    let r = Rig(), s = r.s, l = await live(s)
    s.held.repeatDelay = 3600
    deliver(s, #"{"type":"computer.plan","plan_id":"h","steps":[{"id":"w","action":"wait","ms":60000}]}"#)
    s.q.sync {}
    s.execQ.sync {}
    #expect(s.held.begin(Hold(keys: [123], ms: 3_600_000)))
    let told = types(s)
    deliver(s, #"{"type":"live.stop"}"#)
    s.q.sync {}
    await MainActor.run { #expect(!l.state.on) }
    try await Task.sleep(for: .milliseconds(200))
    #expect(types(s) == told)
    #expect(s.held.active && r.what == ["down left"])
    #expect(s.q.sync { s.plan?.id == "h" && !s.takenOver })
    s.held.close()
}

@MainActor @Test func aButtonGoesUpAfterItsPressAndIsNotPressedForAPageThatHasEnded() async throws {
    let r = Rig(), l = live(r.s), s = r.s
    s.execQ.async { usleep(100_000) }
    s.liveStep(press(200, 200))
    s.liveStep(Command(id: "release", action: "release"))
    try await r.until { r.what == ["down 200,200", "up 200,200"] }
    s.execQ.async { usleep(100_000) }
    s.liveStep(press(300, 200))
    s.liveStep(Command(id: "u", action: "key", keys: ["up"], hold_ms: 9000))
    s.q.sync {}
    l.onRelease?(true)
    s.execQ.sync {}
    #expect(r.what.count == 2 && !s.held.active, "\(r.what)")
}

// MARK: The page

/// Never put on screen. It says that it is, as WebKit slows down the timers of a page nobody can see.
private final class Unseen: NSWindow {
    override var isVisible: Bool { true }
    override var occlusionState: NSWindow.OcclusionState { .visible }
}

/// A page without a panel, camera or capture.
@MainActor private final class Page {
    let live = Live()
    var steps: [Command] = [], letGo: [Bool] = [], told: [String] = [], ended: Ended?
    /// What a loop says once its page has had its turn.
    var verdict = ""

    init(_ html: String, uses: [String] = [], steps: [String] = [], size: CGSize = page, corner: CGPoint = .zero, screen: CGRect = shown, change: (Live) -> Void = { _ in }) async throws {
        (live.shows, live.senses, live.patience) = (false, false, 120)
        change(live)
        live.onStep = { [unowned self] in self.steps.append($0) }
        live.onRelease = { [unowned self] in letGo.append($0) }
        live.onTell = { [unowned self] in told.append($0) }
        show(html, uses: uses, steps: steps, corner: corner, size: size, screen: screen)
        try await until { self.ended != nil }
    }

    func show(_ html: String, uses: [String] = [], steps: [String] = [], keeps: Bool = false, corner: CGPoint = .zero, size: CGSize = page, screen: CGRect = shown) {
        ended = nil
        live.show(LiveOrder(plan: LivePlan(title: "Test", how: "Look", uses: uses), steps: steps, html: html, size: size, corner: corner, keeps: keeps), screen: screen) { [unowned self] in ended = $0 }
    }

    private var snapshotWindow: Unseen?

    func snapshot() async -> [String: Any] {
        if snapshotWindow == nil {
            snapshotWindow = Unseen(contentRect: live.view?.bounds ?? shown, styleMask: .borderless, backing: .buffered, defer: true)
            snapshotWindow!.isReleasedWhenClosed = false
        }
        if let view = live.view, view.superview !== snapshotWindow!.contentView { snapshotWindow!.contentView!.addSubview(view) }
        return await live.snapshot()
    }

    func js(_ code: String) async throws -> Any? { try await live.view?.evaluateJavaScript(code) }

    func until(_ done: () -> Bool) async throws {
        for _ in 0..<6000 where !done() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(done())
    }
}

@MainActor @Test func aPageRunsInThePixelsOfThePictureAndAsksForSteps() async throws {
    var log = ""
    let p = try await Page("<script>page.act({action:'click',x:innerWidth/2,y:innerHeight/2});page.act({action:'move',x:1,y:1});page.tell('hello')</script>", steps: ["click"]) { $0.onLog = { log = $0 } }
    #expect(p.ended == .ok("the page runs") && p.live.state.ready)
    try await p.until { !p.told.isEmpty }
    #expect(p.told == ["hello"] && p.steps.map(\.action) == ["click"] && p.live.state.refused == "move was not named in steps")
    #expect(abs(p.steps[0].x! - shown.midX) <= 2 && abs(p.steps[0].y! - shown.midY) <= 2, "\(p.steps[0].x!), \(p.steps[0].y!)")
    try await p.until { log == "refused step 1: move was not named in steps" }
    p.live.end("stopped")
    #expect(!p.live.state.on && p.live.view == nil && p.letGo == [true])
}

@MainActor @Test func thePlacesOfAPageAreThoseOfThePictureItWasWrittenFor() async throws {
    let p = try await Page("<p>first")
    // The picture was a window at 100, 40 of the page.
    p.show("""
        <b id=b style="position:absolute;left:10px;top:20px">x</b><script>page.act({action:'click',x:10,y:20});
        page.on('hands', h => { if (h.length) window.tip = h[0].x + ' ' + h[0].joints.index[3][0] });
        page.on('screen', s => { window.light = s.light }, {region:[10,20,40,40], width:4})</script>
        """, uses: ["hands"], steps: ["click"], corner: CGPoint(x: -100, y: -40))
    try await p.until { p.ended != nil && !p.steps.isEmpty }
    #expect(p.steps[0].x == shown.minX + 110 * 2 && p.steps[0].y == shown.minY + 60 * 2)
    #expect(try await p.js("(r => r.x + ' ' + r.y)(document.getElementById('b').getBoundingClientRect())") as? String == "110 60")
    var reader = HandReader(page: page, picture: CGSize(width: 1280, height: 720))
    let tip = reader.see([testHand()], at: 1).first!.value["x"] as! Double
    p.live.hands([testHand()], picture: CGSize(width: 1280, height: 720), at: 1)
    let seen = try await p.js("window.tip") as? String ?? ""
    let parts = seen.split(separator: " ").compactMap { Double($0) }
    #expect(parts.count == 2 && parts.allSatisfy { abs($0 - (tip - 100)) < 0.2 }, "\(seen), \(tip)")
    p.live.look(picture(square: 44), at: 2)  // 400 wide for a page of 1000: the square is at 110 to 260
    try await Task.sleep(for: .milliseconds(100))
    #expect((try await p.js("window.light") as? Double ?? 1) < 0.2, "the part above the square")
    p.live.end("stopped")
}

@MainActor @Test func aPageKeepsALogAndHearsOfAStillScreen() async throws {
    var log = ""
    let p = try await Page("<script>let n=0;page.on('screen',s=>{page.log('picture',++n,s.changed)},{region:[0,0,100,100],width:4})</script>") { $0.onLog = { log = $0 } }
    let window = Unseen(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: .borderless, backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    window.contentView!.addSubview(try #require(p.live.view))
    p.live.look(picture(square: nil), at: 1)
    try await p.until { log.hasSuffix(" 0") && log.split(separator: "\n").count == 20 }
    #expect(!log.contains("picture 1 "), "only the last lines")
    p.live.end("stopped")
}

@MainActor @Test func aPageThatThrowsSaysSo() async throws {
    let p = try await Page("<script>nothing.here()</script>")
    guard case .failed(let why)? = p.ended else { return #expect(Bool(false), "\(String(describing: p.ended))") }
    #expect(why.contains("nothing"))
    p.live.end("stopped")
}

@MainActor @Test func aPageThatHangsLetsGoAndEnds() async throws {
    let p = try await Page("<script>page.act({action:'press',x:5,y:5});setTimeout(() => { for(;;); }, 300)</script>", steps: ["press"]) { $0.hangs = (0.3, 1.5) }
    #expect(p.steps.count == 1)
    try await p.until { !p.live.state.on }
    #expect(p.letGo == [false, true] && p.live.state.failed && p.live.state.why == "the page did not answer any more")
}

@MainActor @Test func aPageThatCrashesEnds() async throws {
    let p = try await Page("<p>hi")
    let pid = try #require(p.live.view).value(forKey: "_webProcessIdentifier") as! pid_t
    #expect(pid > 0 && kill(pid, SIGKILL) == 0)
    try await p.until { !p.live.state.on }
    #expect(p.live.state.why == "the page crashed" && p.letGo == [true])
}

@MainActor @Test func aLostHandLetsGoOfThePagesButton() async throws {
    let p = try await Page("<script>page.on('hands', h => { if (h.length) page.act({action:'press',x:5,y:5}) })</script>", uses: ["hands"], steps: ["press"])
    #expect(p.live.watchesHands && !p.live.state.ready && p.ended == .ok("the page runs; no hand is in view yet"))
    for _ in 0..<40 where p.steps.isEmpty {
        p.live.hands([testHand()], picture: CGSize(width: 1280, height: 720), at: CACurrentMediaTime())
        try await Task.sleep(for: .milliseconds(30))
    }
    #expect(!p.steps.isEmpty && p.live.state.ready)
    p.live.hands([], picture: CGSize(width: 1280, height: 720), at: CACurrentMediaTime())
    try await p.until { p.letGo == [false] }
    try await p.until { p.live.state.lost }
    p.live.end("stopped")
}

@MainActor @Test func theCameraIsOnlyForAPageThatUsesHands() async throws {
    let p = try await Page("<script>page.on('pointer', () => {})</script>")
    #expect(!p.live.watchesHands)
    p.show("<p>hands", uses: ["hands"])
    #expect(p.live.watchesHands)
    p.live.end("stopped")
    #expect(!p.live.watchesHands)
    p.live.idle = 0.1
    p.show("<p>hands", uses: ["hands"])
    try await p.until { !p.live.state.on }
    #expect(p.live.state.why == "no hand for a minute")
}

@MainActor @Test func theCameraStaysOnWhileClaudeLooksThroughIt() async throws {
    let p = try await Page("<script>page.look({id:'a',wish:'count',from:'camera'})</script>")
    try await p.until { p.live.state.camera }
    p.live.idle = 0
    p.live.tick()
    #expect(p.live.state.on && p.live.watchesHands)
    _ = try await p.js("page.look({id:'a'});0")
    try await p.until { !p.live.state.camera }
    p.live.idle = 60
    p.live.tick()
    #expect(p.live.state.on)
    _ = try await p.js("page.end();0")
    try await p.until { !p.live.state.on }
    #expect(p.live.state.why == "ended" && !p.live.state.failed)
}

/// A loop as the server writes it, on a grey page with bright squares. `marked` are the squares in Claude's picture, of
/// which it marked the first; without them it looks for the colour and the size.
@MainActor private func loop(_ more: String, marked: [(x: Int, y: Int, inner: UInt8)] = [], outer: UInt8 = 200, _ things: [(x: Int, y: Int, inner: UInt8)], faster: Double = 1, until done: (String) -> Bool = { _ in false },
                               after steps: @escaping (inout [(x: Int, y: Int, inner: UInt8)], Command) -> Void) async throws -> Page {
    let script = try String(contentsOf: URL(filePath: #filePath).appending(path: "../../../../server/loop.html").standardized, encoding: .utf8)
    let look = marked.first.map { "{pic:'\(claudesPicture(marked, outer: outer))',box:[\($0.x * 5 / 2),\($0.y * 5 / 2),100,100],at:[0,0]}" } ?? "{color:[200,200,200],size:[100,100]}"
    let order = "{look:\(look),in:[0,0,1000,500],screen:[0,0,1000,500],do:'click',\(more)}"
    var things = things
    // The page's log comes 300 ms late, and not at all when the page ends before.
    let p = try await Page(script.replacingOccurrences(of: "/*ORDER*/null", with: order)
        .replacingOccurrences(of: "page.log(`your page", with: "page.log(window.verdict = `your page"), steps: ["click", "move"])
    var log = ""
    p.live.onStep = { p.steps.append($0); steps(&things, $0) }
    p.live.onLog = { log = $0 }
    let window = Unseen(contentRect: NSRect(x: 0, y: 0, width: 100, height: 100), styleMask: .borderless, backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    window.contentView!.addSubview(try #require(p.live.view))
    var at = 1.0, before = CACurrentMediaTime()
    for _ in 0..<400 where p.live.state.on && p.told.isEmpty && p.verdict.isEmpty && !done(log) {
        // A faster clock moves on with each picture that the page has taken, so that a slow Mac only takes longer. The page
        // counts real time while no picture comes, so the clock is never slower than that.
        let now = CACurrentMediaTime()
        (at, before) = (at + max(faster > 1 ? 0.016 * faster : 0, now - before), now)
        p.live.look(squares(things), at: at)
        if faster > 1 { p.verdict = try await p.js("window.verdict") as? String ?? "" }
        try await Task.sleep(for: .milliseconds(16))
    }
    p.live.end("stopped")
    return p
}

@MainActor @Test func aLoopClicksEachThingAndLeavesAloneWhatStays() async throws {
    let p = try await loop("gone_ms:400", [(40, 40, 200), (200, 100, 200), (320, 20, 200)]) { things, c in
        // The one at 200, 100 does not react.
        things.removeAll { $0.x != 200 && abs(shown.minX + Double($0.x + 20) * 5 - c.x!) < 60 && abs(shown.minY + Double($0.y + 20) * 5 - c.y!) < 60 }
    }
    let places = p.steps.map { (($0.x! - shown.minX) / 100).rounded() }  // on a busy Mac a reaction can come after the second click
    #expect(places.count { $0 == 11 } == 3 && Set(places) == [3, 11, 17] && p.told.count == 1, "\(places) \(p.told)")
    #expect(p.told.first?.contains("Still there after its clicks, and left alone: (5") == true)
}

@MainActor @Test func aLoopTellsWhatItIsToClickFromWhatLooksLikeIt() async throws {
    let p = try await loop("gone_ms:400", marked: [(40, 40, 200), (200, 100, 110)], [(200, 40, 110), (100, 120, 200), (300, 100, 200)]) { things, c in
        things.removeAll { abs(shown.minX + Double($0.x + 20) * 5 - c.x!) < 60 && abs(shown.minY + Double($0.y + 20) * 5 - c.y!) < 60 }
    }
    #expect(Set(p.steps.map { (($0.x! - shown.minX) / 200).rounded() }) == [3, 8], "a late reaction gives a click twice, but only on the two: \(p.steps) \(p.told)")
    #expect(p.told.first?.contains("Nothing left to do") == true, "\(p.told)")
}

@MainActor @Test func aLoopSaysWhenItCannotTellTheMarkedThing() async throws {
    let p = try await loop("gone_ms:400", marked: [(40, 40, 40)], outer: 40, [(40, 40, 200)]) { _, _ in }
    #expect(p.steps.isEmpty && p.told.first?.contains("cannot tell the thing") == true, "\(p.told)")
}

@MainActor @Test func aRuleOnTheWidthFollowsABarThatGrows() async throws {
    let p = try await loop("do:[{when:'w>120',step:{action:'click',x:5,y:5}}]", marked: [(40, 40, 200)], [(40, 40, 200), (56, 40, 200)], until: { $0.contains("w>120") }) { _, _ in }
    #expect(p.steps.first?.action == "click", "\(p.told)")
}

@MainActor @Test func theNewestPictureIsLookedAtAfterABusyMoment() async throws {
    let p = try await Page("""
        <script>window.seen = []; page.on('find', s => seen.push(...s.things.map(t => Math.round(t.x))),
          {region: [0, 0, 1000, 500], look: {pic: '\(claudesPicture([(40, 40, 200)]))', box: [100, 100, 100, 100]}})</script>
        """, steps: [])
    try await Task.sleep(for: .milliseconds(100))
    for (i, x) in [40, 60, 80, 200].enumerated() { p.live.look(squares([(x, 40, 200)]), at: 1 + Double(i) / 60) }
    var last: Double?
    for _ in 0..<300 where abs((last ?? 0) - 550) > 5 {
        try await Task.sleep(for: .milliseconds(10))
        last = try await p.js("seen.at(-1)") as? Double
    }
    #expect(abs((last ?? 0) - 550) <= 5, "\(String(describing: last))")
    p.live.end("stopped")
}

/// A picture of a page of 1000 x 500 with dark lines of text on white, each with its top left corner at `x`, `y`, the last one in small letters.
private func written(_ lines: [(String, x: Int, y: Int)]) -> CVPixelBuffer {
    let c = CGContext(data: nil, width: 1000, height: 500, bitsPerComponent: 8, bytesPerRow: 1000, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
    c.setFillColor(gray: 1, alpha: 1)
    c.fill(CGRect(x: 0, y: 0, width: 1000, height: 500))
    c.translateBy(x: 0, y: 500)
    c.scaleBy(x: 1, y: -1)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: true)
    for (i, l) in lines.enumerated() { (l.0 as NSString).draw(at: CGPoint(x: l.x, y: l.y), withAttributes: [.font: NSFont.systemFont(ofSize: i > 0 && i == lines.count - 1 ? 13 : 24), .foregroundColor: NSColor.black]) }
    NSGraphicsContext.restoreGraphicsState()
    var b: CVPixelBuffer?
    CVPixelBufferCreate(nil, 1000, 500, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &b)
    CVPixelBufferLockBaseAddress(b!, [])
    defer { CVPixelBufferUnlockBaseAddress(b!, []) }
    let to = CVPixelBufferGetBaseAddressOfPlane(b!, 0)!, row = CVPixelBufferGetBytesPerRowOfPlane(b!, 0)
    for y in 0..<500 { memcpy(to + y * row, c.data! + y * 1000, 1000) }
    memset(CVPixelBufferGetBaseAddressOfPlane(b!, 1)!, 128, CVPixelBufferGetBytesPerRowOfPlane(b!, 1) * 250)
    return b!
}

@MainActor @Test func aPageReadsTheTextInItsRegion() async throws {
    let p = try await Page("<script>page.on('text', l => window.lines = l, {region: [500, 100, 500, 400]})</script>")
    func read(_ until: String) async throws -> [[String: Any]] {
        var got: [[String: Any]] = []
        // Half a minute, when another test makes macOS prepare its accurate reader in this process.
        for _ in 0..<6000 where !got.contains(where: { $0["text"] as? String == until }) {
            try await Task.sleep(for: .milliseconds(10))
            got = try await p.js("window.lines || []") as? [[String: Any]] ?? []
        }
        return got
    }
    try await Task.sleep(for: .milliseconds(100))
    p.live.look(written([("Orange", 600, 200), ("Window", 700, 300), ("Outside", 100, 200), ("Orange juice", 600, 400)]), at: 1)
    let first = try await read("Orange")
    #expect(Set(first.compactMap { $0["text"] as? String }) == ["Orange", "Window", "Orange juice"], "\(first)")
    let box = try #require(first.first { $0["text"] as? String == "Orange" })
    #expect(abs(box["x"] as! Double - 600) < 8 && abs(box["y"] as! Double - 204) < 10 && abs(box["w"] as! Double - 82) < 16, "\(box)")
    p.live.look(written([("Garden", 600, 200)]), at: 2)
    #expect(try await read("Garden").count == 1)
    p.live.end("stopped")
}

@MainActor @Test(arguments: [true, false]) func aBusyPageGetsTheLastPictureOfAStillScreen(busyBefore: Bool) async throws {
    // While macOS prepares its accurate reader, up to half a minute once in a process, the page's reader stands still.
    await Task.detached { _ = ThingFinder.reader }.value
    let p = try await Page("""
        <script>page.on('text', l => window.lines = l, {region: [500, 100, 500, 400]});
        page.on('heard', () => { const t = performance.now(); while (performance.now() - t < 100); })</script>
        """)
    try await Task.sleep(for: .milliseconds(100))
    func keepBusy() { for _ in 0..<10 { p.live.heard("word", done: false) } }
    if busyBefore { keepBusy() }
    p.live.look(written([("Orange", 600, 200)]), at: 1)
    if !busyBefore { keepBusy() }
    var lines = 0
    for _ in 0..<1000 where lines == 0 {
        try await Task.sleep(for: .milliseconds(10))
        lines = try await p.js("(window.lines || []).length") as? Int ?? 0
    }
    #expect(lines == 1)
    p.live.end("stopped")
}

@MainActor @Test func aPageTakesTheLoopsPlaceOnlyWhenItDoesBetter() async throws {
    // The loop's step does nothing for a thing on the left; a click brings it to the right.
    let rule = "do:[{when:'x<500',step:{action:'move',x:1,y:1},every:1000}]"
    for (page, wins) in [("page.act({action:'click',x:5,y:5})", true), ("page.act({action:'move',x:5,y:5})", false)] {
        let p = try await loop("\(rule),page:\"<script>\(page)<\\/script>\"", [(40, 40, 200)], faster: 4) { things, c in
            if c.action == "click" { things[0].x = 300 }
        }
        #expect(p.verdict.contains(wins ? "the page goes on" : "the loop goes on"), "\(p.verdict) \(p.told)")
    }
}

@MainActor @Test func aPageThatDoesNotFollowLosesItsTurnAfterASecond() async throws {
    let page = "let t0;page.on('screen',s=>{t0||=s.t;if(s.t-t0>4500)page.act({action:'click',x:5,y:5})})"
    let p = try await loop("do:'move',page:\"<script>\(page)<\\/script>\"", [(40, 40, 200)], faster: 4) { _, _ in }
    #expect(p.verdict.contains("the loop goes on") && !p.steps.contains { $0.action == "click" }, "\(p.verdict) \(p.told)")
}

@MainActor @Test func aLoopAsksWhenThingsThatLookDifferentFit() async throws {
    let two: [(x: Int, y: Int, inner: UInt8)] = [(40, 40, 200), (200, 100, 0)]
    let p = try await loop("gone_ms:400", two) { _, _ in }
    #expect(p.steps.isEmpty && p.told.first?.contains("clicked nothing") == true, "\(p.told)")
    let all = try await loop("gone_ms:400,all:true", two) { things, c in things.removeAll { abs(shown.minX + Double($0.x + 20) * 5 - c.x!) < 60 } }
    #expect(Set(all.steps.map(\.x)).count == 2, "\(all.steps) \(all.told)")
}

@MainActor @Test func aPageGoesOnWhileTheNextIsWrittenAndACorrectedOneKeepsItsLines() async throws {
    let p = try await Page("<script>page.draw('a',10,10);page.draw('a',200,200);page.lift('a')</script>", steps: ["press"])
    let inked = "(() => { const c = document.documentElement.querySelector('canvas'); return c ? c.getContext('2d').getImageData(0,0,c.width,c.height).data.some(v => v) : false })()"
    #expect(try await p.js(inked) as? Bool == true)
    p.live.prepare(LivePlan(), changing: true, screen: shown)
    #expect(p.live.state.changing && p.live.state.plan.title == "Test")
    _ = try await p.js("page.act({action:'press',x:5,y:5});0")
    try await p.until { p.steps.count == 1 }
    #expect(p.letGo.isEmpty)
    p.show("<p id=new>", steps: ["click"], keeps: true)
    try await p.until { p.ended != nil }
    try await Task.sleep(for: .milliseconds(200))
    #expect(try await p.js(inked) as? Bool == true)
    #expect(try await p.js("!!document.getElementById('new')") as? Bool == true)
    #expect(!p.live.state.changing && p.letGo == [false], "the button it held goes up")
    p.live.prepare(LivePlan(title: "Another"), changing: false, screen: shown)
    _ = try await p.js("page.act({action:'click',x:5,y:5});0")
    try await p.until { p.steps.count == 2 }
    #expect(p.live.state.ready && p.live.state.plan.title == "Test")
    p.show("<p>", steps: ["click"])
    try await p.until { p.ended != nil }
    #expect(try await p.js(inked) as? Bool == false, "another page starts empty")
    p.live.end("stopped")
}

@MainActor @Test func aPageLoadsNothingAndSendsNothingOut() async throws {
    let server = socket(AF_INET, SOCK_STREAM, 0)
    var a = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET), sin_port: 0, sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")), sin_zero: (0, 0, 0, 0, 0, 0, 0, 0))
    var size = socklen_t(MemoryLayout<sockaddr_in>.size)
    let port = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { p in
        bind(server, p, size) == 0 && listen(server, 16) == 0 && getsockname(server, p, &size) == 0
    } } ? UInt16(bigEndian: a.sin_port) : 0
    defer { close(server) }
    #expect(port > 0 && fcntl(server, F_SETFL, O_NONBLOCK) == 0)
    let u = "http://127.0.0.1:\(port)/x"
    let p = try await Page("""
        <img src="\(u)"><link rel=stylesheet href="\(u)"><iframe src="\(u)"></iframe><video src="\(u)" autoplay></video><form id=f action="\(u)"></form>
        <script>for (const f of [() => fetch('\(u)',{mode:'no-cors'}).catch(() => 0), () => navigator.sendBeacon('\(u)','a'), () => new WebSocket('\(u)'.replace('http','ws')),
          () => new Worker('\(u)'), () => window.open('\(u)'), () => import('\(u)').catch(() => 0), () => f.submit(), () => { location = '\(u)' }]) { try { f() } catch {} }</script>
        """)
    try await Task.sleep(for: .milliseconds(700))
    #expect(accept(server, nil, nil) == -1, "the page reached the network")
    #expect(try await p.js("typeof RTCPeerConnection + location.href") as? String == "undefinedhttps://live.invalid/", "it stays where it is")
    p.live.end("stopped")
}

@MainActor @Test func aPageThatNeverComesEnds() async throws {
    let l = Live()
    (l.shows, l.senses, l.patience) = (false, false, 0.2)
    l.prepare(LivePlan(title: "Soon"), changing: false, screen: shown)
    for _ in 0..<300 where l.state.on { try await Task.sleep(for: .milliseconds(10)) }
    #expect(l.state.why == "the page did not come" && l.state.failed)
}

// MARK: What a page sees of the screen

/// A still background of 400 by 300 with a textured square at `x`, 60 wide.
/// Squares of 40 on grey 40 of 400 x 300, 200 bright with a middle of another brightness.
private func squares(_ all: [(x: Int, y: Int, inner: UInt8)]) -> CVPixelBuffer {
    let b = picture(square: nil)
    CVPixelBufferLockBaseAddress(b, [])
    defer { CVPixelBufferUnlockBaseAddress(b, []) }
    let y = CVPixelBufferGetBaseAddressOfPlane(b, 0)!.assumingMemoryBound(to: UInt8.self), row = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
    for s in all { for v in 0..<40 { for u in 0..<40 {
        y[(s.y + v) * row + s.x + u] = (8..<32).contains(u) && (8..<32).contains(v) ? s.inner : 200
    } } }
    return b
}

/// The page as Claude saw it, 1000 x 500, as a data URL.
private func claudesPicture(_ all: [(x: Int, y: Int, inner: UInt8)], outer: UInt8 = 200) -> String {
    let c = CGContext(data: nil, width: 1000, height: 500, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    func fill(_ x: Int, _ y: Int, _ w: Int, _ h: Int, _ light: UInt8) {
        c.setFillColor(CGColor(srgbRed: Double(light) / 255, green: Double(light) / 255, blue: Double(light) / 255, alpha: 1))
        c.fill(CGRect(x: x, y: 500 - y - h, width: w, height: h))
    }
    fill(0, 0, 1000, 500, 40)
    for s in all { fill(s.x * 5 / 2, s.y * 5 / 2, 100, 100, outer); fill(s.x * 5 / 2 + 20, s.y * 5 / 2 + 20, 60, 60, s.inner) }
    return "data:image/png;base64," + NSBitmapImageRep(cgImage: c.makeImage()!).representation(using: .png, properties: [:])!.base64EncodedString()
}

private func picture(square x: Int?, light: UInt8 = 40) -> CVPixelBuffer {
    var b: CVPixelBuffer?
    CVPixelBufferCreate(nil, 400, 300, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &b)
    CVPixelBufferLockBaseAddress(b!, [])
    defer { CVPixelBufferUnlockBaseAddress(b!, []) }
    let y = CVPixelBufferGetBaseAddressOfPlane(b!, 0)!.assumingMemoryBound(to: UInt8.self), row = CVPixelBufferGetBytesPerRowOfPlane(b!, 0)
    for v in 0..<300 { for u in 0..<400 {
        let inside = x.map { (120..<180).contains(v) && ($0..<($0 + 60)).contains(u) } ?? false
        let tile = inside ? ((u - x!) / 10 + (v - 120) / 10 * 3) % 4 : 0
        y[v * row + u] = inside ? UInt8(tile * 25 + 150) : light
    } }
    memset(CVPixelBufferGetBaseAddressOfPlane(b!, 1)!, 128, CVPixelBufferGetBytesPerRowOfPlane(b!, 1) * 150)
    return b!
}

@Test func aPageSeesLightMovementAndTheThingItFollows() throws {
    var l = LiveLooks(page: CGSize(width: 800, height: 600))
    l.ask("screen", 1, region: [0, 0, 100, 100], width: 10)
    l.ask("moving", 2, region: [0, 0, 800, 600], width: 64)
    l.ask("follow", 3, region: [200, 240, 120, 120], width: 64)
    l.ask("screen", 4, region: [5000, 0, 10, 10], width: 10)
    let first = l.look(picture(square: 100), at: 1).values
    #expect(first.count == 3, "a region outside the page is not looked at")
    let part = try #require(first[1] as? [String: Any])
    #expect(part["w"] as? Int == 10 && part["h"] as? Int == 10 && abs(part["light"] as! Double - 40 / 255) < 0.03 && part["changed"] as? Double == 0)
    var last: (values: [Int: Any], followed: [Int]) = ([:], [])
    for i in 1...20 { last = l.look(picture(square: 100 + i * 4, light: i == 20 ? 42 : 40), at: 1 + Double(i) / 60) }
    let box = try #require(last.values[3] as? [String: Any])
    #expect(last.followed == [3] && abs(box["x"] as! Double - 360) < 6 && abs(box["y"] as! Double - 240) < 6, "\(box)")
    let things = try #require(last.values[2] as? [[String: Any]])
    #expect(things.count == 1 && abs((things[0]["x"] as! Double) + (things[0]["w"] as! Double) / 2 - 420) < 40, "\(things)")
    #expect((l.look(picture(square: nil, light: 200), at: 2).values[1] as? [String: Any])?["changed"] as? Double == 1)
}

@Test func movingThingsKeepTheirIdsAndAStillOneIsBackground() {
    let (w, h) = (100, 60)
    var m = Movers(), ids: Set<Int> = [], most = 0
    func frame(_ balls: [(Int, Int, [UInt8])]) -> [UInt8] {
        var p = [UInt8](repeating: 230, count: w * h * 3)
        for (x, y, c) in balls { for v in y..<(y + 6) { for u in x..<(x + 6) { for k in 0..<3 { p[(v * w + u) * 3 + k] = c[k] } } } }
        return p
    }
    var out: [Movers.Thing] = []
    for i in 0..<60 {
        out = m.add(frame([(5 + i, 10, [220, 40, 40]), (80 - i, 40, [40, 80, 220]), (45, 50, [0, 0, 0])]), w, h, at: Double(i) / 60)
        if i > 6 { ids.formUnion(out.map(\.id)); most = max(most, out.count) }
    }
    #expect(ids.count == 2 && most == 2, "\(ids)")
    #expect(out.contains { abs($0.box.midX - 67) < 1.5 && $0.color[0] > 200 } && out.contains { abs($0.box.midX - 24) < 1.5 && $0.color[2] > 200 }, "\(out)")
}

// MARK: Hands

/// An upright hand with its wrist at `x`, 0.8 and the named fingers stretched.
func testHand(_ x: Double = 0.9, up: Set<Int> = [1, 2]) -> Hand {
    let w = CGPoint(x: x, y: 0.8)
    let fingers = (0..<5).map { f -> [CGPoint] in
        let knuckle = CGPoint(x: x - 0.06 + Double(f) * 0.03, y: f == 0 ? 0.76 : 0.62)
        if f == 0 {
            return up.contains(0) ? (0..<4).map { CGPoint(x: knuckle.x - 0.05 * Double($0), y: 0.76 - 0.03 * Double($0)) }
                : [knuckle, CGPoint(x: x - 0.03, y: 0.72), CGPoint(x: x - 0.02, y: 0.68), CGPoint(x: x, y: 0.64)]
        }
        return up.contains(f) ? (0..<4).map { CGPoint(x: knuckle.x, y: 0.62 - 0.04 * Double($0)) }
            : [knuckle, CGPoint(x: knuckle.x, y: 0.58), CGPoint(x: knuckle.x, y: 0.61), CGPoint(x: knuckle.x, y: 0.65)]
    }
    return Hand(wrist: w, fingers: fingers)
}

@Test func aPageGetsTheHandInItsOwnPixels() throws {
    var r = HandReader(page: CGSize(width: 1440, height: 900), picture: CGSize(width: 1280, height: 720))
    func see(_ up: Set<Int>, _ t: Double, x: Double = 0.9) throws -> [String: Any] { try #require(r.see([testHand(x, up: up)], at: t).first?.value) }
    func up(_ v: [String: Any]) -> Set<Int> { Set(Hand.names.indices.filter { (v["up"] as! [String: Bool])[Hand.names[$0]]! }) }
    let v = try see([1, 2], 0)
    #expect(up(v) == [1, 2] && v["count"] as? Int == 2 && v["open"] as? Bool == false && v["fist"] as? Bool == false && v["side"] as? String == "right")
    let k = 900 / r.area.height
    #expect(abs(v["x"] as! Double - (0.87 - r.area.minX) * k) < 1 && abs(v["y"] as! Double - (0.5 - r.area.minY) * k) < 1)
    #expect((v["joints"] as! [String: Any]).count == 6)
    #expect(try up(see([1], 0.03)) == [1, 2] && up(see([1, 2], 0.06)) == [1, 2], "one picture changes nothing")
    _ = try see([1], 0.09)
    #expect(try up(see([1], 0.12)) == [1])
    for i in 5..<9 { _ = try see([], Double(i) * 0.03) }
    #expect(try see([], 0.3)["fist"] as? Bool == true)
    for i in 11..<15 { _ = try see([0, 1, 2, 3, 4], Double(i) * 0.03) }
    #expect(try see([0, 1, 2, 3, 4], 0.45)["open"] as? Bool == true)
    #expect(try see([1], 0.48, x: 0.95)["id"] as? Int == 1 && see([1], 1, x: 0.95)["id"] as? Int == 2, "out of view for longer than the gap")
}

// MARK: The capsule

@MainActor @Test func theCapsuleSaysWhatIsLiveAndThenOnlyTheRingIsLeft() async throws {
    let m = IslandModel()
    m.micBlocked = false
    (m.state.status, m.state.mic) = (.connected, true)
    #expect(m.glassState == .listening)
    m.state.live = LiveState(on: true, plan: LivePlan(title: "Following your hand", how: "Two fingers draw"))
    #expect(m.glassState == .live && m.liveTitle == "Following your hand" && m.liveDetail == "Two fingers draw")
    m.state.received("agent.status", ["phase": "acting", "goal": "Let me draw"])
    #expect(m.glassState == .live)
    m.state.received("agent.status", ["phase": "done"])
    m.state.live.ready = true
    #expect(m.glassState == .live, "for a moment")
    for _ in 0..<400 where m.glassState != .ready { try await Task.sleep(for: .milliseconds(10)) }
    #expect(m.glassState == .ready)
    m.show(reply: "Raise your hand.", error: false, streaming: false)
    #expect(m.glassState == .ready, "no card over the page")
    m.state.live.lost = true
    #expect(m.glassState == .live && m.liveDetail == "Your hand is out of view")
    m.state.live.lost = false
    m.state.live.changing = true
    #expect(m.liveDetail == "Changing it")
    m.state.live = LiveState(why: "no hand for a minute")
    #expect(m.glassState == .live && m.liveDetail == "Ended: no hand for a minute")
    m.state.live = LiveState(on: true, ready: true)
    m.state.live = LiveState(why: "stopped")
    #expect(m.glassState == .listening, "the user ended it and needs no word")
}

@Test func aStillFingerGivesAStillPoint() {
    var steady = Steady(), rough: [Double] = [], calm: [Double] = []
    var r = SystemRandomNumberGenerator()
    for i in 0..<300 {
        let p = CGPoint(x: 0.5 + Double.random(in: -0.003...0.003, using: &r), y: 0.5), q = steady(p, at: Double(i) / 30)
        if i > 30 {
            rough.append(abs(p.x - 0.5))
            calm.append(abs(q.x - 0.5))
        }
    }
    let calmSum: Double = calm.reduce(0, +), roughSum: Double = rough.reduce(0, +)
    #expect(calmSum < roughSum * 0.6)
}

@MainActor @Test func pageSnapshotsContainOnlyThePageAndCurrentMarks() async throws {
    let p = try await Page("<div style='position:fixed;inset:0;background:#103060;color:white'>Synthetic diagram</div>")
    defer { p.live.end("test ended") }
    let empty = await p.snapshot()
    #expect(empty["status"] as? String == "ok")
    #expect(empty["marks"] as? String == "empty" && empty["ink"] == nil)
    _ = try await p.js("page.draw('a',200,100,{color:'#00ff00'});page.draw('a',500,100,{color:'#00ff00'});page.lift('a');0")
    let first = await p.snapshot()
    #expect(first["status"] as? String == "ok" && first["marks"] as? String == "visible")
    #expect(first["ink"] != nil && first["jpeg"] as? String != empty["jpeg"] as? String)
    #expect(!p.live.watchesHands)
    p.live.heard("Clear.", done: false)
    #expect((await p.snapshot())["marks"] as? String == "visible")
    p.live.heard("Clear.", done: true)
    let cleared = await p.snapshot()
    #expect(cleared["marks"] as? String == "cleared" && cleared["ink"] == nil)
    _ = try await p.js("page.lift('a');0")
    #expect((await p.snapshot())["marks"] as? String == "cleared")
    _ = try await p.js("page.draw('a',600,200);page.draw('a',700,200);page.lift('a');0")
    let later = await p.snapshot()
    #expect(later["marks"] as? String == "visible" && later["ink"] as? String != first["ink"] as? String)
    p.live.clearMarks()
    #expect((await p.snapshot())["marks"] as? String == "cleared")
    if let path = ProcessInfo.processInfo.environment["MOONWALK_TEST_PAGE_SNAPSHOTS"] {
        let result: [String: Any] = ["empty": empty, "first": first, "cleared": cleared, "later": later]
        try JSONSerialization.data(withJSONObject: result).write(to: URL(filePath: path))
    }
}

@MainActor @Test(arguments: [false, true]) func clearMarksIsAccessibleAndClearsOnlyInk(custom: Bool) async throws {
    let draw = custom ? "g.fillRect(100,100,100,10)" : "page.draw('a',100,100);page.draw('a',200,100);page.lift('a')"
    let p = try await Page("""
        <canvas id=diagram width=1000 height=500></canvas><canvas id=marks width=1000 height=500></canvas>
        <script>diagram.getContext('2d').fillRect(50,50,50,50);const g=marks.getContext('2d');
        const clear=()=>g.clearRect(0,0,1000,500);\(draw);</script>
        """)
    defer { p.live.end("test ended") }
    let control = p.live.clearMarksPanel(NSRect(x: 0, y: 0, width: 120, height: 32))
    defer { control.close() }
    let button = try #require(control.contentView as? NSButton)
    let cell = try #require(button.accessibilityChildren()?.first as? NSButtonCell)
    #expect(!control.isVisible && !control.canBecomeKey && !control.ignoresMouseEvents)
    #expect(control.isAccessibilityElement() && control.accessibilityRole() == .window)
    #expect(cell.accessibilityTitle() == "Clear marks" && cell.accessibilityRole() == .button && cell.isAccessibilityElement())
    #expect((await p.snapshot())["marks"] as? String == (custom ? "empty" : "visible"))
    #expect(try await p.js("g.getImageData(100,100,1,1).data[3]") as? Int == (custom ? 255 : 0))
    let diagram = try await p.js("diagram.toDataURL()") as? String
    _ = cell.accessibilityPerformPress()
    #expect((await p.snapshot())["marks"] as? String == "cleared")
    #expect(try await p.js("g.getImageData(100,100,1,1).data[3]") as? Int == 0)
    #expect(try await p.js("diagram.toDataURL()") as? String == diagram)
}

@MainActor @Test func pageClearCancelsPendingRestoresAndEraserEndpoints() async throws {
    let p = try await Page("<p>Synthetic diagram</p>")
    defer { p.live.end("test ended") }
    _ = try await p.js("page.draw('a',100,100);page.draw('a',300,100);page.lift('a');window.saved=page._lines();page._draw(saved);page.clear();0")
    try await Task.sleep(for: .milliseconds(100))
    #expect((await p.snapshot())["marks"] as? String == "cleared")
    _ = try await p.js("page.draw('dot',100,100,{width:8});page.lift('dot');page.draw('erase',100,100,{width:30,erase:true});page.lift('erase');0")
    #expect((await p.snapshot())["marks"] as? String == "empty")
    _ = try await p.js("page.draw('dot',100,100,{width:8});page.lift('dot');saved=page._lines();page.clear();page._draw(saved);page.draw('erase',100,100,{width:30,erase:true});page.lift('erase');0")
    try await Task.sleep(for: .milliseconds(100))
    #expect((await p.snapshot())["marks"] as? String == "empty")
    _ = try await p.js("page.draw('a',200,200);page.clear();page.lift('a');0")
    #expect((await p.snapshot())["marks"] as? String == "cleared")
    _ = try await p.js("page.draw('a',400,200);page.lift('a');0")
    #expect((await p.snapshot())["marks"] as? String == "visible")
    p.live.heard("Clear the clipboard.", done: true)
    #expect((await p.snapshot())["marks"] as? String == "visible")
    var ended: Ended?
    p.live.show(LiveOrder(clear: true), screen: shown) { ended = $0 }
    try await p.until { ended != nil }
    #expect(ended == .ok("the drawing marks were cleared"))
    #expect(p.live.state.on)
    #expect((await p.snapshot())["marks"] as? String == "cleared")
}

@MainActor @Test func pageSnapshotsRejectReplacementAndClosure() async throws {
    let p = try await Page("<script>page.draw('a',10,10);page.draw('a',200,200)</script>")
    let old = await p.snapshot()
    let pending = Task {
        let result = await p.snapshot()
        return (result["status"] as? String, result["generation"] as? String)
    }
    await Task.yield()
    p.show("<p>Replacement</p>")
    let replaced = await pending.value
    #expect(replaced.0 != "ok" || replaced.1 != p.live.state.generation)
    try await p.until { p.ended != nil }
    let new = await p.snapshot()
    #expect(new["generation"] as? String != old["generation"] as? String)
    #expect(new["marks"] as? String == "empty" && new["ink"] == nil)
    let closing = Task { (await p.snapshot())["status"] as? String }
    await Task.yield()
    p.live.end("test ended")
    #expect(await closing.value != "ok")
    #expect((await p.snapshot())["status"] as? String == "closed")
}

@MainActor @Test func aSyntheticGestureClearsOnceAndInkResumesAfterSnapshots() async throws {
    let p = try await Page("""
        <script>
        let inside = false; window.clears = 0;
        page.on('hands', hands => {
          const h = hands[0], clear = !!h && h.x > 800 && h.y < 100;
          if (clear && !inside) { page.clear(); window.clears++; }
          inside = clear;
          if (!h || clear) return page.lift('hand');
          page.draw('hand', h.x, h.y, {erase:h.fist, width:h.fist ? 40 : 6});
        });
        </script>
        """)
    defer { p.live.end("test ended") }
    _ = try await p.js("page._in('hands',[{x:100,y:100}]);page._in('hands',[{x:300,y:100}]);page._in('hands',[]);0")
    #expect((await p.snapshot())["marks"] as? String == "visible")
    _ = try await p.js("page._in('hands',[{x:900,y:50}]);page._in('hands',[{x:900,y:50}]);0")
    #expect(try await p.js("window.clears") as? Int == 1)
    #expect((await p.snapshot())["marks"] as? String == "cleared")
    _ = try await p.js("page._pauseInk();page.draw('a',200,200);page.clear();page._resumeInk();0")
    #expect((await p.snapshot())["marks"] as? String == "cleared")
    _ = try await p.js("window.stroke=()=>{page.draw('moving',500,300);page.draw('moving',700,300)};stroke();window.timer=setInterval(stroke,16);0")
    #expect((await p.snapshot())["status"] as? String == "ok")
    _ = try await p.js("clearInterval(timer);page.lift('moving');0")
    #expect((await p.snapshot())["marks"] as? String == "visible")
    #expect(try await p.js("page._revision() >= 0") as? Bool == true)
}

@Test func aClearPageCommandNeedsNoReplacementHTML() throws {
    #expect(try parse(#"{"id":"c","action":"live","clear":true}"#) == .live(LiveOrder(clear: true)))
}

@MainActor @Test(arguments: ["closed", "paused", "idle", "locked"]) func pageSnapshotRequestsRespectSessionPermissions(boundary: String) async throws {
    let p = try await Page("<p>Synthetic page</p>")
    let s = testSession()
    s.use(p.live)
    defer { p.live.end("test ended") }
    _ = try await p.js("window.requests=0;const pause=page._pauseInk;page._pauseInk=()=>{window.requests++;pause()};0")
    s.q.sync {
        s.locked = { false }
        switch boundary {
        case "closed": s.closed = true
        case "paused": s.takenOver = true
        case "idle": s.idle.wake(at: 0); s.idle.update(at: 20, active: false)
        default: s.locked = { true }
        }
    }
    receive(s, #"{"type":"live.snapshot","id":"synthetic"}"#)
    try await Task.sleep(for: .milliseconds(100))
    #expect(try await p.js("window.requests") as? Int == 0)
    #expect(s.q.sync { !s.captureWanted && s.stream == nil })
    s.q.sync { s.closed = true }
}

@MainActor @Test func pageSnapshotFailureResumesDrawing() async throws {
    let p = try await Page("<p>Synthetic page</p>")
    defer { p.live.end("test ended") }
    _ = try await p.js("window.marks=page._marks;page._marks=()=>{throw Error('synthetic')};0")
    #expect((await p.snapshot())["status"] as? String == "unavailable")
    _ = try await p.js("page._marks=marks;page.draw('a',200,200);page.lift('a');0")
    #expect((await p.snapshot())["marks"] as? String == "visible")
}

@MainActor @Test func pageSnapshotShowsBlackAndWhiteMarksOnTransparency() async throws {
    let p = try await Page("<p>Synthetic page</p>")
    defer { p.live.end("test ended") }
    _ = try await p.js("page.draw('b',100,100,{color:'#000000',width:30});page.lift('b');page.draw('w',300,100,{color:'#ffffff',width:30});page.lift('w');0")
    let snapshot = await p.snapshot()
    let encoded = try #require(snapshot["ink"] as? String)
    let bitmap = try #require(Data(base64Encoded: encoded).flatMap { NSBitmapImageRep(data: $0) })
    let scale = Double(bitmap.pixelsWide) / 1000
    func brightness(_ x: Int, _ y: Int) throws -> CGFloat {
        try #require(bitmap.colorAt(x: Int(Double(x) * scale), y: Int(Double(y) * scale))?.usingColorSpace(.deviceRGB)).redComponent
    }
    #expect(try brightness(100, 100) < 0.1)
    #expect(try brightness(300, 100) > 0.9)
    #expect(try (0.3...0.7).contains(brightness(500, 100)))
}

@MainActor @Test func pageSnapshotFitsTheHTTPBodyLimit() async throws {
    let p = try await Page("""
        <canvas id=noise width=1000 height=500 style='width:100vw;height:100vh'></canvas>
        <script>const g=noise.getContext('2d'), p=g.createImageData(1000,500);let n=7;
        for(let i=0;i<p.data.length;i++) {n=(n*1664525+1013904223)>>>0;p.data[i]=i%4===3?255:n>>>24;}
        g.putImageData(p,0,0);page.draw('a',100,100);page.draw('a',900,100);page.lift('a');</script>
        """)
    defer { p.live.end("test ended") }
    let snapshot = await p.snapshot()
    #expect(snapshot["status"] as? String == "ok")
    #expect(try JSONSerialization.data(withJSONObject: snapshot).count < 900_000)
}

@MainActor @Test(arguments: ["heard", "clear", "override", "global"]) func customCanvasClearUsesThePagesHandler(hook: String) async throws {
    let registration = [
        "heard": "page.on('heard',(text,done)=>{if(done&&/clear/i.test(text))erase()})",
        "clear": "page.on('clear',erase)", "override": "page.clear=erase", "global": "window.clear=erase"
    ][hook]!
    let p = try await Page("""
        <canvas id=diagram width=1000 height=500></canvas><canvas id=marks width=1000 height=500></canvas>
        <script>diagram.getContext('2d').fillRect(50,50,50,50);const g=marks.getContext('2d');window.calls=0;
        const erase=()=>{window.calls++;g.clearRect(0,0,1000,500)};\(registration);</script>
        """)
    defer { p.live.end("test ended") }
    for action in ["voice", "native", "planner"] {
        _ = try await p.js("g.fillStyle='#00ff00';g.fillRect(100,100,100,10);0")
        switch action {
        case "voice": p.live.heard("Clear the board.", done: true)
        case "native": p.live.clearMarks()
        default:
            var result: Ended?
            p.live.show(LiveOrder(clear: true), screen: shown) { result = $0 }
            try await p.until { result != nil }
            guard case .ok(let detail) = result else { Issue.record("custom Clear failed"); return }
            #expect(detail?.contains("Cleared page canvases: 1") == true)
        }
        #expect(try await p.js("g.getImageData(100,100,1,1).data[3]") as? Int == 0)
        #expect(try await p.js("diagram.getContext('2d').getImageData(50,50,1,1).data[3]") as? Int == 255)
    }
    #expect(try await p.js("window.calls") as? Int == 3)
}

@MainActor @Test(arguments: ["none", "noop", "throw"]) func customCanvasWithoutAClearHookDoesNotReportSuccess(hook: String) async throws {
    let handler = hook == "none" ? "" : "page.on('clear',()=>{\(hook == "throw" ? "throw Error('synthetic')" : "")})"
    let p = try await Page("<canvas id=marks width=1000 height=500></canvas><script>marks.getContext('2d').fillRect(100,100,100,10);\(handler)</script>")
    defer { p.live.end("test ended") }
    var result: Ended?
    p.live.show(LiveOrder(clear: true), screen: shown) { result = $0 }
    try await p.until { result != nil }
    guard case .failed(let why) = result else { Issue.record("unverified custom Clear reported success"); return }
    #expect(why.contains(hook == "none" ? "no Clear handler" : hook == "noop" ? "unverified" : "failed"))
    #expect(try await p.js("marks.getContext('2d').getImageData(100,100,1,1).data[3]") as? Int == 255)
}

@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["MOONWALK_TEST_LEGACY_PAGE"] != nil))
func suppliedLegacyPageClearsItsOwnInkWithoutClearingTheDiagram() async throws {
    let path = try #require(ProcessInfo.processInfo.environment["MOONWALK_TEST_LEGACY_PAGE"])
    let fixture = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: URL(filePath: path))) as? [String: Any])
    let size = try #require(fixture["size"] as? [Double]), corner = try #require(fixture["corner"] as? [Double])
    let html = try #require(fixture["html"] as? String)
    let inkID = try #require(fixture["ink_id"] as? String), diagramID = try #require(fixture["diagram_id"] as? String)
    let ids = String(decoding: try JSONSerialization.data(withJSONObject: [inkID, diagramID]), as: UTF8.self)
    let p = try await Page(html, size: CGSize(width: size[0], height: size[1]), corner: CGPoint(x: corner[0], y: corner[1]), screen: CGRect(x: 0, y: 0, width: size[0], height: size[1]))
    defer { p.live.end("test ended") }
    _ = try await p.js("window.requestAnimationFrame=()=>0;window.testInk=document.getElementById(\(ids)[0]);window.testDiagram=document.getElementById(\(ids)[1]);0")
    _ = await p.snapshot()
    try await Task.sleep(for: .milliseconds(50))
    let diagram = try await p.js("testDiagram.toDataURL()") as? String
    let empty = await p.snapshot()
    var first: [String: Any] = [:], later: [String: Any] = [:], cleared: [String: Any] = [:]
    for (i, action) in ["voice", "native", "planner"].enumerated() {
        _ = try await p.js("page._in('hands',[{x:\(size[0]*0.5),y:\(size[1]*0.5),up:{index:true,middle:true,ring:false,little:false},count:2}]);page._in('hands',[{x:\(size[0]*0.55),y:\(size[1]*0.55),up:{index:true,middle:true,ring:false,little:false},count:2}]);page._in('hands',[]);0")
        #expect(try await p.js("testInk.getContext('2d').getImageData(0,0,testInk.width,testInk.height).data.some((n,i)=>i%4===3&&n>0)") as? Bool == true)
        let marked = await p.snapshot()
        #expect(marked["status"] as? String == "ok" && marked["ink"] == nil)
        if i == 0 { first = marked } else { later = marked }
        switch action {
        case "voice": p.live.heard("Clear.", done: true)
        case "native": p.live.clearMarks()
        default:
            var result: Ended?
            p.live.show(LiveOrder(clear: true), screen: shown) { result = $0 }
            try await p.until { result != nil }
            guard case .ok = result else { Issue.record("legacy page Clear failed"); return }
        }
        cleared = await p.snapshot()
        #expect(try await p.js("testInk.getContext('2d').getImageData(0,0,testInk.width,testInk.height).data.every((n,i)=>i%4!==3||n===0)") as? Bool == true)
        #expect(try await p.js("testDiagram.toDataURL()") as? String == diagram)
    }
    if let output = ProcessInfo.processInfo.environment["MOONWALK_TEST_CUSTOM_SNAPSHOTS"] {
        try JSONSerialization.data(withJSONObject: ["first": first, "later": later, "cleared": cleared, "empty": empty]).write(to: URL(filePath: output))
    }
}

@MainActor @Test func trackedInkClearsOverACustomDiagramWithoutAFalseFailure() async throws {
    let p = try await Page("""
        <canvas id=diagram width=1000 height=500></canvas><script>
        diagram.getContext('2d').fillRect(50,50,50,50);page.draw('a',200,200);page.draw('a',400,200);page.lift('a');</script>
        """)
    defer { p.live.end("test ended") }
    var result: Ended?
    p.live.show(LiveOrder(clear: true), screen: shown) { result = $0 }
    try await p.until { result != nil }
    guard case .ok(let detail) = result else { Issue.record("tracked ink Clear reported failure"); return }
    #expect(detail?.contains("tracked drawing marks cleared") == true)
    #expect((await p.snapshot())["marks"] as? String == "cleared")
    #expect(try await p.js("diagram.getContext('2d').getImageData(50,50,1,1).data[3]") as? Int == 255)
}
