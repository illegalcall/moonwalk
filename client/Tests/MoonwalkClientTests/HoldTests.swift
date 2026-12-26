import AppKit
import Carbon.HIToolbox
import QuartzCore
import Synchronization
import Testing
@testable import MoonwalkClient

/// A session that notes what it holds, presses and releases, and when, instead of posting it.
private final class Held: @unchecked Sendable {
    let s = planSession(live: true)
    private let front = Mutex<pid_t>(7)
    func bringToFront(_ pid: pid_t) { front.withLock { $0 = pid } }
    private let log = Mutex<[(what: String, at: CFTimeInterval)]>([])
    var all: [(what: String, at: CFTimeInterval)] { log.withLock { $0 } }
    var what: [String] { all.map(\.what) }
    /// How long each reading of macOS's shortcuts took, in ms.
    let lists = Log<Double>()

    init() {
        let names = keyNames.merging([kVK_Shift: "shift", kVK_Option: "alt", kVK_Command: "cmd", kVK_Control: "ctrl"]) { $1 }
        @Sendable func note(_ w: String) { let t = CACurrentMediaTime(); log.withLock { $0.append((w, t)) } }
        s.perform = { a in
            if case .key(let k, _) = a { note("tap \(names[Int(k)]!)") } else { note("\(a)") }
        }
        s.held.sent = { e in
            let key = names[Int(e.getIntegerValueField(.keyboardEventKeycode))] ?? "?"
            let mods = cocoaModifiers(Int(e.flags.rawValue)).filter { $0 != "fn" }.joined(separator: "+")  // arrows carry fn themselves
            switch e.type {
            case .keyDown: note((e.getIntegerValueField(.keyboardEventAutorepeat) == 1 ? "again " : "down ") + (mods.isEmpty ? "" : mods + "+") + key)
            case .keyUp: note("up " + (mods.isEmpty ? "" : mods + "+") + key)
            case .flagsChanged: note("flags \(mods)")
            case .leftMouseDown: note("press \(Int(e.location.x)),\(Int(e.location.y))")
            case .leftMouseUp: note("lift \(Int(e.location.x)),\(Int(e.location.y))")
            default: break
            }
        }
        (s.held.repeatDelay, s.held.repeatInterval) = (10, 10)
        s.heldFront = { [unowned self] in front.withLock { $0 } }
        s.textFocused = { false }
        s.systemHotkeys = { [lists, read = s.systemHotkeys] in
            let t = CACurrentMediaTime()
            defer { lists.add((CACurrentMediaTime() - t) * 1000) }
            return read()
        }
    }

    func start(_ steps: String...) { deliver(s, plan(steps)) }
    func until(_ done: () -> Bool) async throws {
        for _ in 0..<300 where !done() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(done(), "\(what)")
    }
    func ended() async throws { _ = try await waitSent(s) { $0.contains { ["plan.completed", "computer.input.nack"].contains($0["type"] as? String) } } }
    /// Milliseconds from `a` to `b`.
    func ms(_ a: String, _ b: String) -> Double {
        let all = all
        guard let x = all.first(where: { $0.what == a }), let y = all.last(where: { $0.what == b }) else { return -1 }
        return (y.at - x.at) * 1000
    }
}

private func hold(_ keys: String, _ ms: Int, _ more: String = "", id: String = "h") -> String {
    #"{"id":"\#(id)","action":"key","keys":[\#(keys)],"hold_ms":\#(ms)\#(more)}"#
}

@Test(.inTime) func keysGoDownAndUpAsOnAKeyboard() async throws {
    let h = Held()
    h.start(hold(#""shift","right","up""#, 200), #"{"id":"c","action":"key","keys":["space"]}"#)
    try await h.ended()
    #expect(h.what == ["flags shift", "down shift+right", "down shift+up", "up shift+up", "up shift+right", "flags ", "tap space"])
    #expect((195..<260 + InTime.lateMs).contains(h.ms("down shift+right", "up shift+up")), "\(h.all)")
}

@Test(.inTime) func aHeldKeyRepeatsWithTheUsersSettings() async throws {
    let h = Held()
    (h.s.held.repeatDelay, h.s.held.repeatInterval) = (0.2, 0.05)
    h.start(hold(#""right","down""#, 480))
    try await h.ended()
    #expect(h.what.filter { $0 == "again down" }.count == 6 && !h.what.contains("again right"), "\(h.what)")
    #expect(abs((h.all.first { $0.what == "again down" }!.at - h.all[1].at) * 1000 - 200) < 30 + InTime.lateMs, "\(h.all)")
}

/// The client gives a page 1.5 s to begin. That time starts at the release, so a long hold does not use it up.
@Test(.inTime) func aPageIsAwaitedFromTheReleaseOfAHeldKey() async throws {
    let h = Held()
    h.s.pageReader = {
        guard let up = h.all.first(where: { $0.what == "up return" })?.at else { return PageState(url: "a", loaded: true) }
        let t = CACurrentMediaTime() - up
        return t < 0.8 ? PageState(url: "a", loaded: true) : PageState(area: AXUIElementCreateApplication(95_002), url: "b", loaded: t > 1.2)
    }
    h.start(hold(#""return""#, 1600))
    try await h.until { h.what.contains("down return") }
    h.s.q.sync { h.s.plan!.opensPage = true }
    try await h.until { h.what.contains("up return") }
    h.s.q.sync { (h.s.frames, h.s.axUpdates) = (h.s.frames + 1, h.s.axUpdates + 1) }
    let m = try await waitSent(h.s) { $0.contains { $0["type"] as? String == "plan.step_result" } }
    let load = m.first { $0["type"] as? String == "plan.step_result" }?["load"] as? [String: Any]
    #expect(load?["state"] as? String == "done" && (1150..<1700).contains(load?["ms"] as? Int ?? 0), "\(m)")
}

/// The repeats of a letter open the menu of accents in a text field.
@Test(.inTime, arguments: [(#""a""#, true, false), (#""shift","a""#, true, false), (#""a""#, false, true), (#""cmd","a""#, true, true),
                  (#""delete""#, true, true), (#""left""#, true, true)])
func aHeldLetterRepeatsOnlyOutsideTextFields(keys: String, text: Bool, repeats: Bool) async throws {
    let h = Held()
    (h.s.held.repeatDelay, h.s.held.repeatInterval) = (0.1, 0.05)
    h.s.textFocused = { text }
    h.start(hold(keys, 300), #"{"id":"c","action":"key","keys":["space"]}"#)
    try await h.ended()
    #expect(h.what.contains { $0.hasPrefix("again") } == repeats && h.what.last == "tap space", "\(h.what)")
}

@Test(.inTime) func aLateAnswerAboutTheFocusDelaysNoKeyAndRestartsNoRepeat() async throws {
    let h = Held()
    (h.s.held.repeatDelay, h.s.held.repeatInterval) = (0.05, 0.05)
    h.s.textFocused = { usleep(200_000); return false }
    h.start(hold(#""w""#, 500, #","at_ms":0"#), hold(#""right""#, 200, #","at_ms":50"#, id: "i"))
    try await h.ended()
    #expect(h.what.contains("again right") && !h.what.contains("again w") && h.ms("down w", "down right") < 100 + InTime.lateMs, "\(h.all)")
}

/// Another key ends the repeat for good, also when it is up again before the answer comes.
@Test(arguments: [(hold(#""right""#, 100, #","at_ms":50"#, id: "i"), "up right"), (#"{"id":"t","action":"key","keys":["space"],"at_ms":50}"#, "tap space")])
func anAnswerAfterAnotherKeyStartsNoRepeat(other: String, over: String) async throws {
    let h = Held()
    (h.s.held.repeatDelay, h.s.held.repeatInterval) = (0.05, 0.05)
    h.s.textFocused = {
        for _ in 0..<400 where !h.what.contains(over) { usleep(5_000) }
        return false
    }
    h.start(hold(#""w""#, 500, #","at_ms":0"#), other)
    try await h.ended()
    #expect(h.what.contains(over) && !h.what.contains("again w") && h.what.last == "up w", "\(h.all)")
}

@Test(.inTime) func timedStepsAndWhenRunDuringAHold() async throws {
    let h = Held()
    (h.s.held.repeatDelay, h.s.held.repeatInterval) = (0.05, 0.05)
    h.start(hold(#""right""#, 600, #","at_ms":0"#), #"{"id":"t","action":"key","keys":["space"],"at_ms":200}"#,
            hold(#""shift""#, 100, #","at_ms":300"#, id: "i"), #"{"id":"c","action":"key","keys":["a"]}"#)
    try await h.ended()
    // Another key ends the repeat, as on a keyboard.
    #expect(h.what.filter { !$0.hasPrefix("again") } == ["down right", "tap space", "flags shift", "flags ", "up right", "tap a"], "\(h.what)")
    #expect(h.what.contains("again right") && h.what.firstIndex(of: "tap space")! > h.what.lastIndex(of: "again right")!)
    let late = InTime.lateMs
    #expect((185 - late..<230 + late).contains(h.ms("down right", "tap space")) && (595..<650 + late).contains(h.ms("down right", "up right")), "\(h.all)")

    let w = Held()
    w.start(hold(#""right""#, 500, #","at_ms":0"#), #"{"id":"w","action":"when","seen":{"appears":{"name":"Send"}},"ms":2000}"#,
            #"{"id":"c","action":"click","x":5,"y":5}"#)
    try await w.ended()
    #expect(w.what.first == "down right" && w.what.last == "up right" && w.what.count == 3 && w.ms("down right", w.what[1]) < 200 + InTime.lateMs, "\(w.all)")
}

@Test(.inTime) func aLongPressStaysAtItsPoint() async throws {
    let h = Held()
    h.start(#"{"id":"c","action":"click","x":30,"y":40,"hold_ms":300}"#)
    try await Task.sleep(for: .milliseconds(100))
    h.bringToFront(8)  // a press can bring its own app to the front
    try await h.ended()
    #expect(h.what == ["press 30,40", "lift 30,40"] && (295..<360 + InTime.lateMs).contains(h.ms("press 30,40", "lift 30,40")), "\(h.all)")
}

@Test(.inTime) func whatTheUserDoesNeitherEndsNorChangesAHold() async throws {
    let h = Held()
    h.start(hold(#""shift","right""#, 1500))
    try await h.until { h.what.contains("down shift+right") }
    func user(_ code: Int, release: Bool) { h.s.q.sync { h.s.localInput(LocalInput(why: "user", key: true, release: release, control: Int64(code))) } }
    user(kVK_ANSI_A, release: false)
    user(kVK_ANSI_A, release: true)
    h.s.q.sync { h.s.localInput(LocalInput(why: "user", down: true, control: 1000)) }
    #expect(h.what == ["flags shift", "down shift+right"])
    // The same keys going up would end it for the app.
    user(kVK_RightArrow, release: true)
    user(kVK_RightShift, release: false)
    #expect(h.what.suffix(2) == ["down shift+right", "flags shift"], "\(h.what)")
    try await h.ended()
    #expect(h.what.suffix(2) == ["up shift+right", "flags "] && h.ms("flags shift", "flags ") >= 1495, "\(h.all)")
    #expect(results(h.s).last?["ok"] as? Bool == true, "\(results(h.s))")
}

@Test(.inTime, arguments: ["stop", "escape", "cancel", "new plan", "front app", "close", "lost", "step fails"]) func everyEndReleasesWhatIsHeld(way: String) async throws {
    let h = Held(), s = h.s
    let more = way == "step fails" ? [#"{"id":"x","action":"click","target":{"name":"Nothing"},"at_ms":200}"#] : []
    deliver(s, plan([hold(#""cmd","right""#, 5000, #","at_ms":0"#)] + more))
    try await h.until { h.what.contains("down cmd+right") }
    let t = CACurrentMediaTime()
    switch way {
    case "stop": s.stop()
    case "escape": s.q.sync { s.localInput(LocalInput(why: "user", escape: true, key: true)) }
    case "cancel": deliver(s, #"{"type":"plan.cancel","plan_id":"p1"}"#)
    case "new plan": deliver(s, plan([#"{"id":"n","action":"key","keys":["b"]}"#]).replacingOccurrences(of: "p1", with: "p2"))
    case "front app": h.bringToFront(8)
    case "close": s.close()
    case "lost": s.onClosed = {}; s.q.sync { s.lost() }
    default: break
    }
    try await h.until { h.what.contains("flags ") }
    #expect((h.all.last { $0.what == "flags " }!.at - t) * 1000 < (way == "step fails" ? 600 : 250) + InTime.lateMs)
    if way == "new plan" { try await h.until { h.what.contains("tap b") } }
    try await Task.sleep(for: .milliseconds(150))
    #expect(h.what.prefix(4) == ["flags cmd", "down cmd+right", "up cmd+right", "flags "] && !s.held.active, "\(h.what)")
    #expect(h.what.dropFirst(4) == (way == "new plan" ? ["tap b"] : []), "\(h.what)")
    if way == "front app" { #expect("\(sent(s))".contains("another app came to the front")) }
    if ["close", "lost"].contains(way) { #expect(!s.held.begin(Hold(keys: [0], ms: 100))) }
}

@Test(.inTime) func aSecondPressOfAHeldKeyEndsTheHold() async throws {
    let h = Held()
    h.start(hold(#""right""#, 2000, #","at_ms":0"#), #"{"id":"t","action":"key","keys":["right"],"at_ms":200}"#)
    try await h.ended()
    #expect(h.what == ["down right", "up right", "tap right"] && h.ms("down right", "up right") < 300 + InTime.lateMs,
            "came after \(h.ms("down right", "up right")) ms instead of 200, macOS's shortcuts took \(h.lists.all) ms, the Mac was \(InTime.lateMs) ms late, \(h.all)")
}

/// Reading them takes longer than the 150 ms that a timed step has for its guards.
@Test(.inTime, arguments: [[], [["space"]]]) func slowMacOSShortcutsDelayNoTimedKey(system: [[String]]) async throws {
    let h = Held()
    h.s.strictKeys = true
    h.s.systemHotkeys = { usleep(300_000); return system }
    h.start(#"{"id":"a","action":"key","keys":["right"],"at_ms":0}"#, #"{"id":"b","action":"key","keys":["space"],"at_ms":400}"#)
    try await h.ended()
    guard system.isEmpty else { return #expect(h.what == ["tap right"] && "\(sent(h.s))".contains("key_not_allowed"), "\(h.what)") }
    #expect(h.what == ["tap right", "tap space"] && h.ms("tap right", "tap space") < 450 + InTime.lateMs, "\(h.all) \(InTime.lateMs)")
}

@Test func holdsAreParsedAndLimited() throws {
    func parse(_ json: String) throws -> Action {
        try JSONDecoder().decode(Command.self, from: Data(json.utf8)).parse(screen: CGSize(width: 100, height: 100))
    }
    #expect(try parse(#"{"id":"c","action":"key","keys":["right"]}"#) == .key(CGKeyCode(kVK_RightArrow), []))
    #expect(try parse(#"{"id":"c","action":"key","keys":["right","up"]}"#) == .hold(Hold(keys: [CGKeyCode(kVK_RightArrow), CGKeyCode(kVK_UpArrow)], ms: 50)))
    #expect(try parse(#"{"id":"c","action":"key","keys":["shift"],"hold_ms":10000}"#) == .hold(Hold(flags: .maskShift, ms: 10000)))
    for bad in [#""keys":["right"],"hold_ms":10001"#, #""keys":["right"],"hold_ms":0"#, #""keys":["cmd"],"hold_ms":100"#, #""keys":["shift"]"#] {
        #expect(throws: CommandError.self) { try parse(#"{"id":"c","action":"key",\#(bad)}"#) }
    }
    #expect(throws: CommandError.self) { try parse(#"{"id":"c","action":"click","x":1,"y":1,"count":2,"hold_ms":100}"#) }
}

@Test(.inTime) func everyHeldKeyIsCheckedLikeAPress() async throws {
    let h = Held()
    h.start(hold(#""shift","cmd","right","q""#, 200))
    try await h.ended()
    #expect(h.what.isEmpty && "\(sent(h.s))".contains("key_not_allowed"), "\(h.what)")
}

@Test func aTapDuringAHeldModifierCarriesIt() {
    let events = keyEvents(CGKeyCode(kVK_ANSI_Z), .maskCommand, held: .maskShift)
    #expect(events.map(\.type) == [.flagsChanged, .keyDown, .keyUp, .flagsChanged])
    #expect(events[1].flags == [.maskShift, .maskCommand] && events.last!.flags == .maskShift)
}

/// The movements that were sent, with the kind of event and its place.
private func turns(_ h: Held) -> Log<(CGEventType, CGPoint, Int, Int)> {
    let log = Log<(CGEventType, CGPoint, Int, Int)>(), sent = h.s.held.sent
    h.s.held.sent = { e in
        let d = (Int(e.getIntegerValueField(.mouseEventDeltaX)), Int(e.getIntegerValueField(.mouseEventDeltaY)))
        if d != (0, 0) { log.add((e.type, e.location, d.0, d.1)) } else { sent?(e) }
    }
    h.s.pointerLocation = { CGPoint(x: 300, y: 200) }
    return log
}

@Test func aTurnIsMovementOnlyAndGoesPastTheScreensEdge() async throws {
    let h = Held(), log = turns(h)
    h.start(#"{"id":"t","action":"move","dx":5000,"dy":-333}"#)
    try await h.ended()
    let all = log.all
    #expect(all.map(\.2).reduce(0, +) == 5000 && all.map(\.3).reduce(0, +) == -333)
    #expect(all.allSatisfy { $0.0 == .mouseMoved && $0.1 == CGPoint(x: 300, y: 200) && abs($0.2) <= 40 && abs($0.3) <= 40 })
}

@Test func aTurnWithTheButtonDownIsADragThatStaysInItsPlace() async throws {
    let h = Held(), log = turns(h)
    h.start(#"{"id":"p","action":"click","x":50,"y":60,"hold_ms":600,"at_ms":0}"#, #"{"id":"t","action":"move","dx":200,"dy":0,"at_ms":100}"#)
    try await h.until { h.what.contains("lift 50,60") }
    #expect(log.all.map(\.2).reduce(0, +) == 200 && log.all.allSatisfy { $0.0 == .leftMouseDragged && $0.1 == CGPoint(x: 50, y: 60) }, "\(log.all)")
}

@Test func aTurnEndsAtOnceOnStop() async throws {
    let h = Held(), log = turns(h)
    // Ten turns take 20 s: a busy Mac can hold this test up for longer than one takes.
    h.start((0..<10).map { #"{"id":"t\#($0)","action":"move","dx":10000,"dy":0}"# }.joined(separator: ","))
    try await h.until { log.all.count > 5 }
    h.s.stop()
    try await Task.sleep(for: .milliseconds(100))
    let n = log.all.count
    try await Task.sleep(for: .milliseconds(200))
    #expect(log.all.count == n)
}
