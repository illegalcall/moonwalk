import ApplicationServices
import CoreGraphics
import Foundation
import Synchronization
import Testing
@testable import MoonwalkClient

@Test func backgroundDeliveryNeedsTheToggleAnAXActionAndAnEditableNativeField() {
    let button = BackgroundTarget(role: "AXButton", actions: [kAXPressAction, kAXShowMenuAction])
    let p = CGPoint(x: 10, y: 10)
    #expect(canDeliverInBackground(.click(p, .left, count: 1), target: button, enabled: true))
    #expect(canDeliverInBackground(.click(p, .right, count: 1), target: button, enabled: true))
    #expect(!canDeliverInBackground(.click(p, .left, count: 1), target: button, enabled: false))
    #expect(!canDeliverInBackground(.click(p, .left, count: 2), target: button, enabled: true))
    #expect(!canDeliverInBackground(.click(p, .middle, count: 1), target: button, enabled: true))
    // A raw-point click has no target; a canvas element has no AXPress.
    #expect(!canDeliverInBackground(.click(p, .left, count: 1), target: nil, enabled: true))
    #expect(!canDeliverInBackground(.click(p, .left, count: 1), target: BackgroundTarget(role: "AXGroup"), enabled: true))
    #expect(!canDeliverInBackground(.click(p, .right, count: 1), target: BackgroundTarget(role: "AXButton", actions: [kAXPressAction]), enabled: true))

    let field = BackgroundTarget(role: "AXTextField", textSettable: true)
    #expect(canDeliverInBackground(.type("hello"), target: field, enabled: true))
    #expect(!canDeliverInBackground(.type("hello\n"), target: field, enabled: true))
    #expect(!canDeliverInBackground(.type("hello"), target: BackgroundTarget(role: "AXTextField", textSettable: false), enabled: true))
    #expect(!canDeliverInBackground(.type("hello"), target: BackgroundTarget(role: "AXTextField", textSettable: true, web: true), enabled: true))
    #expect(!canDeliverInBackground(.type("pw"), target: BackgroundTarget(role: "AXSecureTextField", textSettable: true), enabled: true))
    for a: Action in [.key(36, []), .shortcut(.newTab), .drag(from: p, to: p), .scroll(p, dx: 0, dy: 5), .zoom(.in, p), .openApp("Notes")] {
        #expect(!canDeliverInBackground(a, target: button, enabled: true), "\(a)")
    }
}

@Test func backgroundAndForegroundStepsStopOnlyOnEscape() {
    for background in [true, false] {
        let s = testSession()
        s.q.sync {
            s.armed = true
            s.backgroundInput = background
            s.localInput(LocalInput(why: "move", move: true))
            s.localInput(LocalInput(why: "key", key: true))
            s.localInput(LocalInput(why: "click", down: true))
        }
        #expect(types(s).isEmpty)
        s.q.sync { s.localInput(LocalInput(why: "escape", escape: true)) }
        #expect(types(s) == ["user.takeover"])
    }
}

@Test func preActionGuardRefusesNewModalsAndMovedWindows() {
    let win = CGRect(x: 0, y: 0, width: 800, height: 600)
    let base = WindowGuardState(pid: 10, windowFrame: win)
    let sheet = CGRect(x: 200, y: 0, width: 400, height: 200)
    let inSheet = CGPoint(x: 300, y: 100), outside = CGPoint(x: 100, y: 500)
    let click = Action.click(outside, .left, count: 1)
    var modal = base
    modal.modals = [sheet]

    #expect(preActionAbort(click, at: outside, raw: true, baseline: base, now: base, openedApp: false) == nil)
    #expect(preActionAbort(click, at: outside, raw: false, baseline: base, now: modal, openedApp: false)?.reason == "unexpected_modal")
    #expect(preActionAbort(.click(inSheet, .left, count: 1), at: inSheet, raw: false, baseline: base, now: modal, openedApp: false) == nil)
    // Keys and text go to the focused element: inside the sheet they are expected, behind it they are not.
    modal.focus = inSheet
    #expect(preActionAbort(.type("name"), at: nil, raw: false, baseline: base, now: modal, openedApp: false) == nil)
    modal.focus = outside
    #expect(preActionAbort(.type("name"), at: nil, raw: false, baseline: base, now: modal, openedApp: false)?.reason == "unexpected_modal")
    // A sheet that was already there when the plan began is not new.
    #expect(preActionAbort(click, at: outside, raw: true, baseline: modal, now: modal, openedApp: false) == nil)
    var alert = base
    alert.systemAlerts = 1
    #expect(preActionAbort(.key(36, []), at: nil, raw: false, baseline: base, now: alert, openedApp: false)?.reason == "unexpected_modal")
    #expect(preActionAbort(.wait(ms: 5), at: nil, raw: false, baseline: base, now: alert, openedApp: false) == nil)

    var other = base
    other.pid = 11
    var moved = base
    moved.windowFrame = win.offsetBy(dx: 120, dy: 0)
    var nudged = base
    nudged.windowFrame = win.offsetBy(dx: 30, dy: 30)
    var closed = base
    closed.windowFrame = nil
    for now in [other, moved, closed] {
        #expect(preActionAbort(click, at: outside, raw: true, baseline: base, now: now, openedApp: false)?.reason == "window_changed")
        // Resolved targets are read from AX again, and open_app switches apps on purpose.
        #expect(preActionAbort(click, at: outside, raw: false, baseline: base, now: now, openedApp: false) == nil)
        #expect(preActionAbort(click, at: outside, raw: true, baseline: base, now: now, openedApp: true) == nil)
    }
    #expect(preActionAbort(click, at: outside, raw: true, baseline: base, now: nudged, openedApp: false) == nil)
}

/// The step captures the baseline, then the window changes before the guard looks again. Dry-run ends the plan at its first step.
func guardedPlan(_ later: WindowGuardState) async throws -> (nack: [String: Any]?, types: [String]) {
    let s = planSession(live: false)
    s.ax.q.sync { s.ax.started = true }
    let calls = Mutex(0)
    let base = WindowGuardState(pid: 10, windowFrame: CGRect(x: 0, y: 0, width: 800, height: 600))
    s.windowGuard = { calls.withLock { $0 += 1; return $0 == 1 ? base : later } }
    deliver(s, #"{"type":"computer.plan","plan_id":"p1","steps":[{"id":"c1","action":"click","x":100,"y":500},{"id":"c2","action":"wait","ms":0}]}"#)
    let m = try await waitSent(s) { $0.contains { $0["type"] as? String == "computer.input.nack" } }
    try await Task.sleep(for: .milliseconds(100))
    #expect(!types(s).contains("plan.completed") && calls.withLock { $0 } == 2)
    return (m.first { $0["type"] as? String == "computer.input.nack" }, types(s))
}

@Test func planStopsBeforeInputWhenAModalAppearsOrTheWindowMoves() async throws {
    var modal = WindowGuardState(pid: 10, windowFrame: CGRect(x: 0, y: 0, width: 800, height: 600))
    modal.modals = [CGRect(x: 200, y: 0, width: 400, height: 200)]
    let a = try await guardedPlan(modal)
    #expect(a.nack?["id"] as? String == "c1" && a.nack?["reason"] as? String == "unexpected_modal" && a.nack?["detail"] != nil)
    // The planner gets the current window before the refusal.
    #expect(a.types == ["ax.snapshot", "computer.input.nack"])
    let b = try await guardedPlan(WindowGuardState(pid: 11, windowFrame: CGRect(x: 0, y: 0, width: 800, height: 600)))
    #expect(b.nack?["reason"] as? String == "window_changed" && b.types.first == "ax.snapshot")
    // Unchanged: the step goes on to the dry-run refusal as before.
    let c = try await guardedPlan(WindowGuardState(pid: 10, windowFrame: CGRect(x: 0, y: 0, width: 800, height: 600)))
    #expect(c.nack?["reason"] as? String == "dry_run" && c.types == ["computer.input.nack"])
}

@Test func theFirstOtherAppInFrontBecomesTheBaseline() async throws {
    let (s, _) = recording()
    let calls = Mutex(0)
    s.windowGuard = { calls.withLock { $0 += 1; return WindowGuardState(pid: $0 == 1 ? 0 : 10) } }
    deliver(s, plan([click(1), #"{"id":"w","action":"wait","ms":400}"#, click(2), #"{"id":"v","action":"wait","ms":400}"#]))
    _ = try await waitSent(s) { $0.contains { $0["id"] as? String == "c2" } }
    #expect(calls.withLock { $0 } == 2)
}

@Test func snapshotsCarryAnIncreasingViewToken() {
    let msgs = Mutex<[[String: Any]]>([])
    let tracker = AXTracker(
        app: { FocusedApp(pid: 100, name: "Calculator") },
        reader: { _, _ in AXWindowSnapshot(window: nil, title: "Calc", elements: []) }
    ) { m in msgs.withLock { $0.append(try! JSONSerialization.jsonObject(with: Data(m.utf8)) as! [String: Any]) } }
    tracker.flush()
    tracker.flush()  // nothing changed: no new snapshot
    tracker.snapshotNow()
    let views = msgs.withLock { $0 }.filter { $0["type"] as? String == "ax.snapshot" }.map { $0["view"] as? Int }
    #expect(views == [1, 2])

    let s = testSession()
    let title = Mutex("one")
    s.frontmostApp = { "TextEdit" }
    s.windowContext = { _ in WindowContext(title: title.withLock { $0 }) }
    s.q.sync { s.checkSnapshot(connected: true) }
    title.withLock { $0 = "two" }
    s.q.sync { s.checkSnapshot(connected: true) }
    let v = sent(s).filter { $0["type"] as? String == "state_snapshot" }.compactMap { $0["view"] as? Int }
    #expect(v.count == 2 && v[1] > v[0])
}

@Test func serverModelIsPassedOnlyWhenSet() {
    #expect(serverEnvironment(voice: true, inherited: [:]) == ["MOONWALK_STT": "1"])
    #expect(serverEnvironment(voice: false, inherited: ["MOONWALK_MODEL": "codex-cli"])["MOONWALK_MODEL"] == "codex-cli")
}

@MainActor @Test func backgroundInputSettingDefaultsOnAndPersists() {
    let d = TestDefaults()
    let m = AppModel(defaults: d)
    #expect(m.backgroundInput)
    m.backgroundInput = false
    #expect(!d.bool(forKey: "backgroundInput") && !AppModel(defaults: d).backgroundInput)
}
