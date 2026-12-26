import ApplicationServices
import Foundation
import QuartzCore
import Synchronization
import Testing
@testable import MoonwalkClient

func check(_ json: String) throws -> Check? {
    try Check.parse(JSONSerialization.jsonObject(with: Data(json.utf8), options: .fragmentsAllowed))
}

/// A System Settings window with made-up apps.
func recordedScreen(repeat n: Int = 1) throws -> Screen {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appending(path: "../Fixtures/ax_snapshot_system_settings.json")
    let d = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
    let one = (d["elements"] as! [[String: Any]]).map { e in
        let f = e["frame"] as! [Int]
        return AXNode(role: e["role"] as! String, name: e["name"] as! String,
                      frame: CGRect(x: f[0], y: f[1], width: f[2], height: f[3]), enabled: e["enabled"] as! Bool)
    }
    let els = Array(repeating: one, count: n).flatMap { $0 }
    return Screen(app: d["app"] as! String, window: d["window"] as! String, elements: els,
                  value: { els[$0].role == "AXTextField" ? "bluetooth" : els[$0].role == "AXCheckBox" ? "1" : nil },
                  focused: { Focused(role: "AXTextField", name: "Search", value: "Wi-Fi") })
}

@Test(arguments: [("final.txt.txt", false), ("report-final.txt", false), ("old_final.txt", false), ("final.txt", true), ("FINAL.TXT", true),
                  ("Saved as final.txt.", true), ("\u{201c}final.txt\u{201d}, 3 KB", true), ("final.txt.txt and final.txt", true)])
func aLongerNameDoesNotShowThatTheNameAppeared(shown: String, appears: Bool) {
    let node = AXNode(role: "AXTextField", name: shown, frame: .zero, enabled: true), sel = Selector(role: nil, name: "final.txt")
    #expect(sel.shown(by: node) == appears && sel.matches(node))
}

@Test(arguments: [("final.txt", "final"), ("report.pdf", "report"), ("www.example.com", "example.com"), ("https://www.allegro.pl", "allegro.pl"), ("9:00AM", "9:00"), ("Asha's birthday", "Asha"),
                  ("\u{d30c}\u{c77c}\u{c744} \u{c800}\u{c7a5}", "\u{d30c}\u{c77c}"), ("final.txt\u{b97c} \u{c800}\u{c7a5}", "final.txt"), ("Downloads", "Down"),
                  ("Cafe\u{301}.txt", "Caf\u{e9}.txt"), ("docs/final.txt, 3 KB", "final.txt"), ("To", "")])
func everyOtherPartOfANameShowsIt(text: String, name: String) {
    #expect(holdsName(text, name))
}

@Test func parsesEveryCheck() throws {
    #expect(try check("null") == nil)
    #expect(try check(#"{"appears":{"role":"AXTextField","name":"To"}}"#) == .appears(try Selector(json: ["role": "AXTextField", "name": "To"])))
    #expect(try check(#"{"disappears":{"name":"Sending"}}"#) == .disappears(try Selector(json: ["name": "Sending"])))
    #expect(try check(#"{"value_of":{"role":"AXTextField"},"contains":"bob"}"#) == .valueOf(try Selector(json: ["role": "AXTextField"]), contains: "bob"))
    #expect(try check(#"{"contains":"bob"}"#) == .valueOf(nil, contains: "bob"))
    #expect(try check(#"{"value_of":null,"contains":"bob"}"#) == .valueOf(nil, contains: "bob"))
    #expect(try check(#"{"frontmost_app":"Mail"}"#) == .frontmostApp("Mail"))
    #expect(try check(#"{"window_title_contains":"New Message"}"#) == .windowTitleContains("New Message"))
    #expect(try check(#"{"any":[{"frontmost_app":"Mail"},{"all":[{"frontmost_app":"Notes"},null]}]}"#)
            == .any([.frontmostApp("Mail"), .all([.frontmostApp("Notes"), .all([])])]))
    #expect(try check(#"{"enabled":{"name":"Send"}}"#) == .enabled(try Selector(json: ["name": "Send"]), true))
    #expect(try check(#"{"disabled":{"name":"Send"}}"#) == .enabled(try Selector(json: ["name": "Send"]), false))
    for bad in [#"{"blinks":{"name":"x"}}"#, #"{"appears":{}}"#, #"{"appears":"Send"}"#, #"{"contains":5}"#,
                #"{"value_of":{"name":"To"}}"#, #"{"any":{"frontmost_app":"Mail"}}"#, #"{"all":[5]}"#, #""Mail""#] {
        #expect(throws: PlanError.self, "\(bad)") { try check(bad) }
    }
}

@Test func enabledLooksAtTheElementThatATargetWouldFind() throws {
    func passes(_ json: String, _ elements: [(String, Bool)]) throws -> Bool {
        let nodes = elements.map { AXNode(role: "AXButton", name: $0.0, frame: CGRect(x: 0, y: 0, width: 10, height: 10), enabled: $0.1) }
        return try check(json)!.passes(Screen(app: "", window: "", elements: nodes, value: { _ in nil }, focused: { nil }))
    }
    let on = #"{"enabled":{"role":"AXButton","name":"next"}}"#, off = #"{"disabled":{"role":"AXButton","name":"next"}}"#
    #expect(try passes(on, [("Next", true)]) && !passes(off, [("Next", true)]))
    #expect(try !passes(on, [("Next", false)]) && passes(off, [("Next", false)]))
    #expect(try !passes(on, [("Next month", true), ("Next", false)]) && passes(off, [("Next month", true), ("Next", false)]))
    #expect(try passes(on, [("Next (3)", true)]))
    #expect(try !passes(on, []) && !passes(off, []), "it has to be there for both")
}

@Test func evaluatesEveryCheckType() throws {
    let s = try recordedScreen()
    func passes(_ json: String) throws -> Bool { try check(json)!.passes(s) }
    #expect(try passes(#"{"appears":{"role":"AXButton","name":"bluetooth"}}"#))
    #expect(try passes(#"{"appears":{"role":"axcheckbox"}}"#))
    #expect(try passes(#"{"appears":{"name":"AUDIO RECORDING ONLY"}}"#))
    #expect(try !passes(#"{"appears":{"role":"AXTextField","name":"Bluetooth"}}"#))
    #expect(try !passes(#"{"appears":{"name":"Zoom"}}"#))
    #expect(try passes(#"{"disappears":{"name":"Zoom"}}"#))
    #expect(try !passes(#"{"disappears":{"role":"AXButton","name":"wi-fi"}}"#))
    #expect(try passes(#"{"value_of":{"role":"AXTextField","name":"search"},"contains":"BLUE"}"#))
    #expect(try !passes(#"{"value_of":{"role":"AXTextField","name":"search"},"contains":"red"}"#))
    #expect(try !passes(#"{"value_of":{"role":"AXButton","name":"Search"},"contains":"blue"}"#), "a button has no value")
    #expect(try passes(#"{"value_of":{"role":"AXCheckBox"},"contains":"1"}"#))
    #expect(try passes(#"{"contains":"wi-fi"}"#))
    #expect(try !passes(#"{"contains":"ethernet"}"#))
    #expect(try passes(#"{"frontmost_app":"system settings"}"#))
    #expect(try !passes(#"{"frontmost_app":"System"}"#), "frontmost_app is not a substring match")
    #expect(try passes(#"{"window_title_contains":"audio recording"}"#))
    #expect(try !passes(#"{"window_title_contains":"Wi-Fi"}"#))
    #expect(try passes(#"{"any":[{"frontmost_app":"Mail"},{"appears":{"name":"Battery"}}]}"#))
    #expect(try !passes(#"{"any":[{"frontmost_app":"Mail"},{"appears":{"name":"Zoom"}}]}"#))
    #expect(try passes(#"{"all":[{"frontmost_app":"System Settings"},{"appears":{"name":"Battery"}}]}"#))
    #expect(try !passes(#"{"all":[{"frontmost_app":"System Settings"},{"appears":{"name":"Zoom"}}]}"#))
    #expect(try !passes(#"{"any":[]}"#) && passes(#"{"all":[]}"#))

    var noFocus = s
    noFocus.focused = { nil }
    #expect(try !check(#"{"contains":""}"#)!.passes(noFocus), "no focused element fails value_of")
}

@Test func parsesSteps() throws {
    let s = try Step(["id": "c1", "action": "click", "target": "e12"])
    #expect(s.command.target == .id("e12") && s.check == nil && s.timeoutMs == 2000 && s.checkJSON is NSNull)
    let t = try Step(["id": "c1", "action": "wait", "ms": 10, "check": ["frontmost_app": "Mail"], "timeout_ms": 500])
    #expect(t.check == .frontmostApp("Mail") && t.timeoutMs == 500)
    #expect(throws: PlanError.self) { try Step(["id": "c1", "action": "wait", "ms": "10"]) }
    #expect(throws: PlanError.self) { try Step(["id": "c1", "action": "wait", "ms": 10, "timeout_ms": -1]) }
    #expect(throws: PlanError.self) { try Step(["id": "c1", "action": "wait", "ms": 10, "check": ["blinks": 1]]) }
}

@Test func settleRule() {
    #expect(!settled(elapsed: 0.14, axChanged: true, frameChanged: true, sinceAX: 0.2), "min 150 ms")
    #expect(settled(elapsed: 0.15, axChanged: true, frameChanged: true, sinceAX: 0.1))
    #expect(!settled(elapsed: 0.5, axChanged: true, frameChanged: true, sinceAX: 0.05), "100 ms quiet")
    #expect(!settled(elapsed: 1.0, axChanged: false, frameChanged: true, sinceAX: 1))
    #expect(!settled(elapsed: 1.0, axChanged: true, frameChanged: false, sinceAX: 1))
    #expect(settled(elapsed: 1.5, axChanged: false, frameChanged: false, sinceAX: 0), "max 1500 ms")
    // Fast canvas strokes settle in ~40 ms without waiting for AX notifications.
    #expect(!settled(elapsed: 0.03, axChanged: false, frameChanged: false, sinceAX: 0, fastStroke: true))
    #expect(settled(elapsed: 0.04, axChanged: false, frameChanged: false, sinceAX: 0, fastStroke: true))
}

@Test func batchedCanvasDragsUseFastModeOutsideFinder() throws {
    let click = try Step(["id": "c0", "action": "click", "x": 10, "y": 10])
    let d1 = try Step(["id": "c1", "action": "drag", "x": 100, "y": 100, "to_x": 200, "to_y": 200])
    let d2 = try Step(["id": "c2", "action": "drag", "x": 200, "y": 200, "to_x": 300, "to_y": 100])
    let dChecked = try Step(["id": "c3", "action": "drag", "x": 100, "y": 100, "to_x": 200, "to_y": 200,
                             "check": ["frontmost_app": "Google Chrome"]])
    let dFast = try Step(["id": "c4", "action": "drag", "x": 100, "y": 100, "to_x": 200, "to_y": 200, "fast": true])
    let dFiles = try Step(["id": "c5", "action": "drag", "files": ["/tmp/a.txt"], "to_x": 200, "to_y": 200, "fast": true])

    // Consecutive non-file drags with check == nil use fast stroke outside Finder; click keeps normal mode.
    let canvasPlan = [click, d1, d2]
    #expect(!isFastStrokeStep(canvasPlan, at: 0, frontmostApp: "Google Chrome"))
    #expect(isFastStrokeStep(canvasPlan, at: 1, frontmostApp: "Google Chrome"))
    #expect(isFastStrokeStep(canvasPlan, at: 2, frontmostApp: "Google Chrome"))

    // Finder ALWAYS preserves reliable dwell timing, even for consecutive or fast:true drags.
    #expect(!isFastStrokeStep(canvasPlan, at: 1, frontmostApp: "Finder"))
    #expect(!isFastStrokeStep([dFast], at: 0, frontmostApp: "Finder"))

    // Isolated drag without fast:true keeps standard timing; explicit fast:true enables fast stroke outside Finder.
    #expect(!isFastStrokeStep([d1], at: 0, frontmostApp: "Google Chrome"))
    #expect(isFastStrokeStep([dFast], at: 0, frontmostApp: "Google Chrome"))

    // Steps with checks (unless fast:true) and file drops never enter fast stroke mode.
    #expect(!isFastStrokeStep([d1, dChecked], at: 0, frontmostApp: "Google Chrome"))
    #expect(!isFastStrokeStep([d1, dChecked], at: 1, frontmostApp: "Google Chrome"))
    #expect(!isFastStrokeStep([dFiles, d2], at: 0, frontmostApp: "Google Chrome"))
    #expect(!isFastStrokeStep([dFiles, d2], at: 1, frontmostApp: "Google Chrome"))
}

@Test(.inTime) func fastStrokeSettleCompletesNear40msWithoutAXNotifications() async throws {
    let s = planSession()
    let step = try Step(["id": "c1", "action": "wait", "ms": 0])
    s.q.sync {
        s.planRuns += 1
        s.plan = Session.PlanRun(id: "p1", steps: [step], next: 1, run: s.planRuns)
        s.busy = true
        s.settle(s.planRuns, since: s.now(), ax: s.axUpdates, frame: s.frames, still: false, fastStroke: true)
    }
    let m = try await waitSent(s) { $0.contains { $0["type"] as? String == "plan.completed" } }
    let res = m.first { $0["type"] as? String == "plan.step_result" }!
    let ms = res["settle_ms"] as! Int
    #expect((35...130).contains(ms), "expected ~40 ms fast stroke settle, got \(ms) ms")
}

@Test func checkTimingOnRecordedSnapshot() throws {
    for n in [1, 6] {
        let s = try recordedScreen(repeat: n)
        var lines: [String] = []
        for json in [#"{"appears":{"role":"AXStaticText","name":"Screen & System Audio"}}"#,
                     #"{"appears":{"name":"Zoom"}}"#,
                     #"{"disappears":{"role":"AXButton","name":"Remove"}}"#,
                     #"{"value_of":{"role":"AXTextField","name":"Search"},"contains":"blue"}"#,
                     #"{"contains":"wi-fi"}"#,
                     #"{"window_title_contains":"recording"}"#,
                     #"{"any":[{"frontmost_app":"Mail"},{"appears":{"name":"Zoom"}},{"appears":{"role":"AXButton","name":"Go Back"}}]}"#] {
            let c = try check(json)!
            var us: [Double] = []
            for _ in 0..<2000 {
                let t = ContinuousClock.now
                _ = c.passes(s)
                let d = ContinuousClock.now - t
                us.append(Double(d.components.attoseconds) / 1e12 + Double(d.components.seconds) * 1e6)
            }
            us.sort()
            lines.append(String(format: "  median %6.2f us  p95 %6.2f us  %@", us[1000], us[1900], json))
        }
        print("check evaluation on \(s.elements.count) recorded elements:\n" + lines.joined(separator: "\n"))
    }
}

/// A session whose tracker knows `names` as AXButtons and has no app, so flush() walks nothing.
func planSession(live: Bool = true, allowedApps: Set<String>? = nil, names: [String] = ["Send"]) -> Session {
    let s = Session(url: URL(string: "http://127.0.0.1:1/session")!, live: live, allowedApps: allowedApps)
    stayInside(s)
    s.ax = AXTracker(app: { nil }) { text in s.q.async { s.axMessage(text) } }
    s.ax.focused = { _ in nil }
    s.ax.q.sync {
        s.ax.pid = 0
        _ = s.ax.state.update(names.enumerated().map { (AXUIElementCreateApplication(pid_t(90_000 + $0.offset)), node("AXButton", $0.element)) })
    }
    return s
}

func deliver(_ s: Session, _ json: String) {
    s.q.async { s.handle(Data(json.utf8)) }
}

func sent(_ s: Session) -> [[String: Any]] {
    s.q.sync { s.outbox }.map { try! JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
}

func types(_ s: Session) -> [String] { sent(s).map { $0["type"] as! String } }

/// Waits up to 6 s for `done`.
func waitSent(_ s: Session, _ done: ([[String: Any]]) -> Bool) async throws -> [[String: Any]] {
    for _ in 0..<300 {
        let m = sent(s)
        if done(m) { return m }
        try await Task.sleep(for: .milliseconds(20))
    }
    Issue.record("timed out, sent \(types(s))")
    return sent(s)
}

// Plans below use only `wait` steps, or record their clicks, so a live session posts no events.

@Test(.inTime) func planRunsStepsSettlesAndCompletes() async throws {
    let s = planSession()
    s.perform = { _ in }
    deliver(s, #"{"type":"computer.plan","plan_id":"p1","steps":[{"id":"c1","action":"click","x":10,"y":10,"check":{"appears":{"name":"send"}}},{"id":"c2","action":"wait","ms":0,"check":null}]}"#)
    // AX activity during the first 500 ms holds c1 until 100 ms after it; a wait does not settle.
    s.q.asyncAfter(deadline: .now() + 0.05) { s.axMessage(#"{"type":"ax.diff","added":[],"changed":[],"removed":[]}"#) }
    for i in 2...10 { s.q.asyncAfter(deadline: .now() + 0.05 * Double(i)) { s.frames += 1; s.axActivity() } }
    let m = try await waitSent(s) { $0.contains { $0["type"] as? String == "plan.completed" } }
    let results = m.filter { $0["type"] as? String == "plan.step_result" }
    #expect(types(s) == ["ax.diff", "plan.step_result", "plan.step_result", "plan.completed"])
    #expect(results.map { $0["id"] as! String } == ["c1", "c2"] && results.allSatisfy { $0["ok"] as? Bool == true && $0["plan_id"] as? String == "p1" })
    let settle = results.map { $0["settle_ms"] as! Int }
    let late = Int(InTime.lateMs)
    #expect((400..<850 + late).contains(settle[0]) && (0..<100 + late).contains(settle[1]), "settle_ms \(settle)")
    #expect(results.allSatisfy { ($0["check_ms"] as! Int) < 20 + late })
    print("plan p1 step results: \(results)")
}

@Test func failedCheckSendsDiffThenCheckFailedAndStops() async throws {
    let s = planSession()
    deliver(s, #"{"type":"computer.plan","plan_id":"p1","steps":[{"id":"c1","action":"wait","ms":0,"check":{"appears":{"name":"Sent"}},"timeout_ms":100},{"id":"c2","action":"wait","ms":0,"check":null}]}"#)
    let m = try await waitSent(s) { $0.contains { $0["type"] as? String == "plan.check_failed" } }
    try await Task.sleep(for: .milliseconds(200))
    #expect(types(s) == ["ax.diff", "plan.check_failed"], "the forced walk removes e1, then check_failed, then nothing")
    let f = m.last!
    #expect(f["plan_id"] as? String == "p1" && f["id"] as? String == "c1")
    #expect(f["check"] as? [String: [String: String]] == ["appears": ["name": "Sent"]])
    let o = f["observed"] as! [String: Any]
    #expect(o["frontmost_app"] is String && o["window"] is String && (o["focused"] as? [String: String])?.keys.sorted() == ["name", "role", "value"])
}

@Test(.inTime) func aNewPlanTakesThePlaceOfARunningCheckButNotOfItsAction() async throws {
    let s = planSession()
    s.perform = { _ in }
    let cancel = #"{"type":"plan.cancel","plan_id":"p1","waiting":"c1"}"#
    deliver(s, #"{"type":"computer.plan","plan_id":"p1","steps":[{"id":"c1","action":"click","x":10,"y":10,"check":{"appears":{"name":"Sent"}},"timeout_ms":5000},{"id":"c2","action":"wait","ms":0,"check":null}]}"#)
    try await Task.sleep(for: .milliseconds(100))
    deliver(s, cancel)
    s.q.sync {}
    #expect(s.q.sync { s.plan != nil }, "the click is still settling")
    try await Task.sleep(for: .milliseconds(1700))
    deliver(s, cancel)
    let m = try await waitSent(s) { $0.contains { $0["type"] as? String == "computer.input.nack" } }
    #expect(m.last?["reason"] as? String == "replaced" && m.last?["id"] as? String == "c1")
    try await Task.sleep(for: .milliseconds(100))
    #expect(s.q.sync { s.plan == nil && !s.busy })
}

@Test func guardRefusalsEndThePlan() async throws {
    for (s, reason) in [(planSession(allowedApps: ["NoSuchApp"]), "safety"), (planSession(live: false), "dry_run")] {
        deliver(s, #"{"type":"computer.plan","plan_id":"p1","steps":[{"id":"c1","action":"wait","ms":0},{"id":"c2","action":"wait","ms":0}]}"#)
        _ = try await waitSent(s) { !$0.isEmpty }
        try await Task.sleep(for: .milliseconds(300))
        let m = sent(s)
        #expect(m.count == 1 && m[0]["type"] as? String == "computer.input.nack" && m[0]["id"] as? String == "c1" && m[0]["reason"] as? String == reason)
    }
    let s = planSession()
    deliver(s, #"{"type":"computer.plan","plan_id":"p1","steps":[{"id":"c1","action":"click","target":"e9"},{"id":"c2","action":"wait","ms":0}]}"#)
    _ = try await waitSent(s) { !$0.isEmpty }
    try await Task.sleep(for: .milliseconds(300))
    #expect(sent(s).map { "\($0["id"]!) \($0["reason"]!)" } == ["c1 target_not_found"])
}

// Dry-run, so nothing is opened: open_app passes the app guard only for an allowed app, whatever is frontmost.
@Test func openAppNeedsAnAllowedAppNotAnAllowedFrontmostApp() async throws {
    for (app, reason) in [("Calculator", "app_not_allowed"), ("NoSuchApp", nil)] {
        let s = planSession(live: false, allowedApps: ["NoSuchApp"])
        deliver(s, #"{"type":"computer.plan","plan_id":"p1","steps":[{"id":"c1","action":"open_app","app":"\#(app)"}]}"#)
        let m = try await waitSent(s) { !$0.isEmpty }
        #expect(m[0]["reason"] as? String == (reason == nil ? "dry_run" : "safety") && m[0]["detail"] as? String == reason, "\(m)")
    }
}

@Test func takeoverEndsThePlanAndFreesTheExecutor() async throws {
    let s = planSession()
    deliver(s, #"{"type":"computer.plan","plan_id":"p1","steps":[{"id":"c1","action":"wait","ms":0,"check":{"appears":{"name":"Sent"}},"timeout_ms":300},{"id":"c2","action":"wait","ms":0}]}"#)
    s.q.asyncAfter(deadline: .now() + 0.2) { s.userInput("test") }
    try await Task.sleep(for: .milliseconds(2200))
    #expect(types(s) == ["user.takeover"])
    // A plan while taken over is refused; after the next instruction, plans run again.
    deliver(s, #"{"type":"computer.plan","plan_id":"p2","steps":[{"id":"c3","action":"wait","ms":0}]}"#)
    s.sendText("go on")
    deliver(s, #"{"type":"computer.plan","plan_id":"p3","steps":[{"id":"c4","action":"wait","ms":0}]}"#)
    let m = try await waitSent(s) { $0.contains { $0["type"] as? String == "plan.completed" } }
    #expect(types(s) == ["user.takeover", "computer.input.nack", "input.text.append", "plan.step_result", "plan.completed"])
    #expect(m[1]["id"] as? String == "c3" && m[1]["reason"] as? String == "user_takeover" && m.last!["plan_id"] as? String == "p3")
}

@Test func cancelEndsThePlanSilently() async throws {
    let s = planSession()
    s.perform = { _ in }
    deliver(s, #"{"type":"computer.plan","plan_id":"p1","steps":[{"id":"c1","action":"click","x":10,"y":10},{"id":"c2","action":"click","x":10,"y":10}]}"#)
    s.q.asyncAfter(deadline: .now() + 0.03) { s.handle(Data(#"{"type":"plan.cancel","plan_id":"other"}"#.utf8)) }
    s.q.asyncAfter(deadline: .now() + 0.08) { s.handle(Data(#"{"type":"plan.cancel","plan_id":"p1"}"#.utf8)) }
    try await Task.sleep(for: .milliseconds(1800))
    #expect(types(s).isEmpty, "c1 was still running, so nothing is sent for p1")
    deliver(s, #"{"type":"computer.plan","plan_id":"p2","steps":[{"id":"c3","action":"wait","ms":0}]}"#)
    let m = try await waitSent(s) { $0.contains { $0["type"] as? String == "plan.completed" } }
    #expect(m.map { $0["plan_id"] as? String } == ["p2", "p2"])
}

@Test func badStepRejectsThePlanBeforeRunning() async throws {
    let s = planSession()
    deliver(s, #"{"type":"computer.plan","plan_id":"p1","steps":[{"id":"c1","action":"wait","ms":0},{"id":"c2","action":"wait","ms":0,"check":{"blinks":1}}]}"#)
    let m = try await waitSent(s) { !$0.isEmpty }
    try await Task.sleep(for: .milliseconds(200))
    #expect(sent(s).count == 1)
    #expect(m[0]["type"] as? String == "plan.step_result" && m[0]["id"] as? String == "c2" && m[0]["ok"] as? Bool == false)
    #expect((m[0]["error"] as? String)?.contains("unknown check") == true)
}


@Test func changedControlWaitsAfterCheckPasses() async throws {
    let s = planSession()
    s.q.sync {
        let step = try! Step(["id": "c1", "action": "wait", "ms": 0, "check": ["appears": ["name": "Send"]]])
        s.planRuns = 1
        s.busy = true
        s.plan = Session.PlanRun(id: "p1", steps: [step], next: 1, run: 1, requiresControlQuiet: true)
        s.check(1, settleMs: 170, since: s.now())
    }
    s.q.asyncAfter(deadline: .now() + 0.1) { s.axActivity() }
    let messages = try await waitSent(s) { $0.contains { $0["type"] as? String == "plan.completed" } }
    let result = messages.first { $0["type"] as? String == "plan.step_result" }!
    let ms = result["check_ms"] as! Int
    #expect(ms >= 490, "expected 400 ms quiet after the later AX activity, got \(ms)")
    print("changed control post-check wait: \(ms) ms")
}

@Test func controlQuietAppliesOnlyToUnsatisfiedControlValues() throws {
    let popup = node("AXPopUpButton", "Location")
    let field = node("AXTextField", "Title")
    let before = Screen(app: "", window: "", elements: [popup, field], value: { _ in "old" }, focused: { nil })
    let after = Screen(app: "", window: "", elements: [popup, field], value: { _ in "new" }, focused: { nil })
    let value = Check.valueOf(Selector(role: "AXPopUpButton", name: "Location"), contains: "new")
    #expect(value.pendingControlValue(before))
    #expect(!value.pendingControlValue(after))
    #expect(!Check.valueOf(Selector(role: "AXTextField", name: "Title"), contains: "new").pendingControlValue(before))
    #expect(!Check.windowTitleContains("new").pendingControlValue(before))
    #expect(!Check.appears(Selector(role: "AXButton", name: "Ready")).pendingControlValue(before))
    #expect(Check.all([value, .windowTitleContains("new")]).pendingControlValue(before))
    #expect(!settled(elapsed: 0.399, axChanged: true, frameChanged: true, sinceAX: 1, minimum: controlChangeSettleSeconds, quiet: controlChangeSettleSeconds))
    #expect(!settled(elapsed: 0.4, axChanged: true, frameChanged: true, sinceAX: 0.2, minimum: controlChangeSettleSeconds, quiet: controlChangeSettleSeconds))
    #expect(settled(elapsed: 0.5, axChanged: true, frameChanged: true, sinceAX: 0.4, minimum: controlChangeSettleSeconds, quiet: controlChangeSettleSeconds))
    #expect(settled(elapsed: 1.5, axChanged: true, frameChanged: true, sinceAX: 0, minimum: controlChangeSettleSeconds, quiet: controlChangeSettleSeconds))
}

@Test func changedControlRechecksAfterValueReverts() async throws {
    let s = planSession()
    s.q.sync {
        let step = try! Step(["id": "c1", "action": "wait", "ms": 0, "check": ["appears": ["name": "Send"]]])
        s.planRuns = 1
        s.busy = true
        s.plan = Session.PlanRun(id: "p1", steps: [step], next: 1, run: 1, requiresControlQuiet: true)
        s.check(1, settleMs: 170, since: s.now())
    }
    s.q.asyncAfter(deadline: .now() + 0.05) {
        s.ax.q.sync { _ = s.ax.state.update([]) }
        s.axActivity()
    }
    s.q.asyncAfter(deadline: .now() + 0.25) {
        s.ax.q.sync { _ = s.ax.state.update([(AXUIElementCreateApplication(90_000), node("AXButton", "Send"))]) }
        s.axActivity()
    }
    let messages = try await waitSent(s) { $0.contains { $0["type"] as? String == "plan.completed" } }
    let ms = messages.first { $0["type"] as? String == "plan.step_result" }!["check_ms"] as! Int
    #expect(ms >= 640, "expected a fresh quiet interval after the check passed again, got \(ms)")
}

// MARK: a click that changed nothing

/// A picture of a 240 x 240 point display, every cell grey but those in `light`.
private func glance(_ t: CFTimeInterval, light: Set<Int> = []) -> Glance {
    let n = 20 * 20
    var cells = [UInt8](repeating: 100, count: n * 3)
    for c in light { cells[c] = 200 }
    return Glance(t: t, cells: cells)
}

@Test func aClickChangesThePictureOnlyWhereNothingMovedBefore() {
    let s = planSession(live: false)
    let t = CACurrentMediaTime(), area = CGRect(x: 0, y: 0, width: 240, height: 240)
    s.q.sync {
        s.glances = Glances(bounds: area)
        // A cell that blinks by itself before and after the click is no sign of it.
        for (i, dt) in [-1.5, -1.0, -0.5].enumerated() { _ = s.glances.add(glance(t + dt, light: i % 2 == 0 ? [5] : [])) }
        _ = s.glances.add(glance(t + 0.3))
        #expect(s.newInPicture(area, since: t) == [])
        _ = s.glances.add(glance(t + 0.6, light: [5, 210]))
        #expect(s.newInPicture(area, since: t) == [210])
        #expect(s.newInPicture(area, since: t + 1) == nil, "no picture after it")
    }
}

@Test func onlyAChangeWhereNothingMovedBeforeIsTheStepsOwn() {
    let area = CGRect(x: 0, y: 0, width: 240, height: 240)
    func own(_ pictures: [(Double, Set<Int>)]) -> CFTimeInterval? {
        var g = Glances(bounds: area)
        for (t, light) in pictures { _ = g.add(glance(10 + t, light: light)) }
        return g.ownChange(since: 10, start: 10)
    }
    let blinks: [(Double, Set<Int>)] = [(-1.5, [5]), (-1, []), (-0.5, [5]), (-0.1, [])]
    #expect(own(blinks) == nil && own(blinks + [(0.3, [5]), (0.6, [])]) == nil, "moved before and goes on")
    #expect(own(blinks + [(0.2, [5, 210]), (0.5, [210]), (0.8, [5, 210])]) == 10.2, "the last change of its own")
    #expect(own(blinks + [(0.2, [5, 210]), (0.5, [])]) == 10.5)
    #expect(own(blinks + [(0.3, [6])]) == nil, "right next to what moves")
    // What the step before changed once is not moving.
    #expect(own([(-1, []), (-0.3, [210]), (-0.1, [210, 211]), (0.2, [])]) == 10.2)
    #expect(own([(0.2, []), (0.4, [210])]) == nil, "no picture from before")
}

/// The settling time of a click at (100, 100) beside a cell that blinks all the time. Cell 210 changes at `changes`, in
/// seconds after the start of the plan.
private func settleBesideMotion(_ changes: [Double]) async throws -> Int {
    let s = planSession()
    s.perform = { _ in }
    s.windowEntries = { [] }
    s.focused = { nil }
    s.displays = { [DisplayInfo(id: 1, name: "One", bounds: CGRect(x: 0, y: 0, width: 240, height: 240), scale: 1, main: true)] }
    let t = CACurrentMediaTime()
    s.q.sync {
        s.capturedDisplayID = 1
        s.glances = Glances(bounds: CGRect(x: 0, y: 0, width: 240, height: 240))
        for i in -15 ... -1 { _ = s.glances.add(glance(t + Double(i) / 10, light: i % 2 == 0 ? [5] : [])) }
    }
    deliver(s, #"{"type":"computer.plan","plan_id":"p1","steps":[{"id":"c1","action":"click","x":100,"y":100,"check":null}]}"#)
    for i in 1...20 {
        s.q.asyncAfter(deadline: .now() + Double(i) / 10) {
            let lit = changes.count { $0 <= Double(i) / 10 } % 2 == 1
            s.lastRealFrameAt = CACurrentMediaTime()
            s.frames += 1
            _ = s.glances.add(glance(s.lastRealFrameAt, light: Set((i % 2 == 0 ? [5] : []) + (lit ? [210] : []))))
        }
    }
    let m = try await waitSent(s) { m in m.contains { ["plan.completed", "plan.stopped"].contains($0["type"] as? String) } }
    return try #require(m.first { $0["type"] as? String == "plan.step_result" }?["settle_ms"] as? Int)
}

@Test(arguments: [(-1.6, true), (-0.5, false)])
func aLoadIsOverBesideWhatMovedBefore(changed: Double, over: Bool) throws {
    let s = planSession(), step = try Step(["id": "c1", "action": "key", "keys": ["return"]])
    #expect(s.q.sync {
        let t = CACurrentMediaTime(), old = PageState(url: "http://test/")
        s.glances = Glances(bounds: CGRect(x: 0, y: 0, width: 240, height: 240))
        // One cell blinks all the time, the page changes another one.
        for i in -30 ... 0 { _ = s.glances.add(glance(t + Double(i) / 10, light: Set((i % 2 == 0 ? [5] : []) + (Double(i) / 10 >= changed ? [210] : [])))) }
        s.plan = Session.PlanRun(id: "p1", steps: [step], next: 1, run: 1)
        (s.plan!.startedAt, s.plan!.actedAt, s.plan!.load) = (t - 2, t - 2, LoadWatch(before: old))
        s.plan!.load.update(PageState(area: AXUIElementCreateApplication(95_000), url: "http://test/2", loaded: true), at: 0.4)
        (s.axAt, s.lastRealFrameAt) = (t - 1.5, t)
        return s.loadIsOver(at: t)
    } == over)
}

@Test(.inTime) func whatMovedBeforeTheStepDoesNotHoldItUp() async throws {
    let once = try await settleBesideMotion([0.2])
    let late = Int(InTime.lateMs)
    #expect((550..<800 + late).contains(once), "0.4 s after its own change, got \(once)")
    let nothing = try await settleBesideMotion([])
    #expect(nothing >= 1500, "nothing of its own yet, got \(nothing)")
    let goesOn = try await settleBesideMotion((2...20).map { Double($0) / 10 })
    #expect(goesOn >= 1500, "its own change goes on, got \(goesOn)")
}

/// A recorded click at (100, 100) of a plan whose screen shows nothing new, then `after` as the next step.
private func unchangedClick(_ after: String, changes: Bool = false, focusedTarget: Bool = false) async throws -> [[String: Any]] {
    let s = planSession()
    s.perform = { _ in }
    s.windowEntries = { [] }
    nonisolated(unsafe) let target = s.ax.q.sync { s.ax.state.order.first.flatMap { s.ax.state.keys[$0] } }
    s.focused = { focusedTarget ? target : nil }
    s.displays = { [DisplayInfo(id: 1, name: "One", bounds: CGRect(x: 0, y: 0, width: 240, height: 240), scale: 1, main: true)] }
    let t = CACurrentMediaTime()
    s.q.sync {
        s.capturedDisplayID = 1
        s.glances = Glances(bounds: CGRect(x: 0, y: 0, width: 240, height: 240))
        // Cell 3 blinks by itself before the click.
        _ = s.glances.add(glance(t - 1.0, light: [3]))
        _ = s.glances.add(glance(t - 0.5))
    }
    // The test's button lies at 0, 0, 10 x 10.
    let click = focusedTarget ? #"{"id":"c1","action":"click","x":5,"y":5,"check":null}"# : #"{"id":"c1","action":"click","x":100,"y":100,"check":null}"#
    deliver(s, #"{"type":"computer.plan","plan_id":"p1","steps":["# + click + "," + after + "]}")
    s.q.asyncAfter(deadline: .now() + 0.4) { _ = s.glances.add(glance(CACurrentMediaTime(), light: changes ? [210] : [3])) }
    let m = try await waitSent(s) { m in m.contains { ["plan.completed", "plan.stopped", "plan.check_failed"].contains($0["type"] as? String) } }
    return m
}

@Test func aPlanStopsAfterAClickThatChangedNothing() async throws {
    let m = try await unchangedClick(#"{"id":"c2","action":"type","text":"hello","check":null}"#)
    let r = try #require(m.first { $0["type"] as? String == "plan.step_result" })
    #expect(r["id"] as? String == "c1" && r["changed"] as? Bool == false && (r["detail"] as? String)?.contains("nothing changed") == true)
    #expect(m.last?["type"] as? String == "plan.stopped" && m.last?["reason"] as? String == "unchanged")
    #expect(!m.contains { $0["type"] as? String == "plan.step_result" && $0["id"] as? String == "c2" }, "the next step does not run")
}

@Test func aClickThatChangedSomethingOrNeededNoChangeGoesOn() async throws {
    // The picture changed where nothing moved before.
    var m = try await unchangedClick(#"{"id":"c2","action":"wait","ms":0,"check":null}"#, changes: true)
    #expect(m.last?["type"] as? String == "plan.completed" && !m.contains { $0["changed"] as? Bool == false })
    // Into what had the focus already: nothing had to change.
    m = try await unchangedClick(#"{"id":"c2","action":"type","text":"hello","check":null}"#, focusedTarget: true)
    #expect(!m.contains { $0["type"] as? String == "plan.stopped" } && !m.contains { $0["changed"] as? Bool == false })
    // The next step has a check of its own: that tells whether to go on.
    m = try await unchangedClick(#"{"id":"c2","action":"type","text":"hello","check":{"appears":{"name":"Send"}},"timeout_ms":300}"#)
    #expect(!m.contains { $0["type"] as? String == "plan.stopped" })
    #expect(m.first { $0["id"] as? String == "c1" }?["changed"] as? Bool == false)
}

/// A click that changes nothing around it, with a second display right of the first. `other` gives the picture of that
/// display for a time before (negative) or after the click.
private func clickWithSecondDisplay(_ other: @escaping @Sendable (CFTimeInterval) -> Set<Int>, windows: Bool = false, readable: Bool = true,
                                    next: String = #"{"id":"c2","action":"type","text":"hello","check":null}"#) async throws -> [String: Any] {
    let s = planSession()
    s.perform = { _ in }
    s.displays = { [DisplayInfo(id: 1, name: "One", bounds: CGRect(x: 0, y: 0, width: 240, height: 240), scale: 1, main: true),
                    DisplayInfo(id: 2, name: "Two", bounds: CGRect(x: 240, y: 0, width: 240, height: 240), scale: 1)] }
    nonisolated(unsafe) var acted = false
    s.windowEntries = { windows && acted ? [WindowEntry(app: "Notes", title: "Draft", display: 2)] : [] }
    s.windowRows = { [[kCGWindowOwnerPID as String: 1, kCGWindowOwnerName as String: "Viewer", kCGWindowName as String: "Plants", kCGWindowLayer as String: 0,
                       kCGWindowBounds as String: CGRect(x: 240, y: 0, width: 240, height: 240).dictionaryRepresentation]] }
    let t = CACurrentMediaTime()
    s.q.sync {
        s.capturedDisplayID = 1
        s.glances = Glances(bounds: CGRect(x: 0, y: 0, width: 240, height: 240))
        _ = s.glances.add(glance(t - 1.0, light: [3]))
        _ = s.glances.add(glance(t - 0.5))
        var o = Glances(bounds: CGRect(x: 240, y: 0, width: 240, height: 240))
        for dt in [-1.5, -1.0, -0.5] { _ = o.add(glance(t + dt, light: other(dt))) }
        s.elsewhere = [2: OtherDisplay(glances: o, first: t - 1.5, last: t - 0.5)]
    }
    s.otherPicture = { _, _, _ in !readable ? nil : glance(0, light: other(CACurrentMediaTime() - t)).cells }
    deliver(s, #"{"type":"computer.plan","plan_id":"p1","steps":[{"id":"c1","action":"click","x":100,"y":100,"check":null},"# + next + "]}")
    s.q.asyncAfter(deadline: .now() + 0.2) { acted = true }
    s.q.asyncAfter(deadline: .now() + 0.3) { _ = s.glances.add(glance(CACurrentMediaTime(), light: [3])) }
    let m = try await waitSent(s) { m in m.contains { ["plan.completed", "plan.stopped", "plan.check_failed"].contains($0["type"] as? String) } }
    return try #require(m.first { $0["id"] as? String == "c1" && $0["type"] as? String == "plan.step_result" })
}

/// Cells of a 20 x 20 grid: a panel at the top right.
private let panel: Set<Int> = [17, 18, 19, 37, 38, 39]

@Test func aClickThatShowsSomethingOnlyOnAnotherDisplaySaysWhereAndStops() async throws {
    let r = try await clickWithSecondDisplay { $0 < 0 ? [] : panel }
    #expect(r["detail"] as? String == #"nothing changed around it, but something new at the top right on the other display Two, in the window "Plants" of Viewer after it"#)
    #expect(r["changed"] == nil)
    let w = try await clickWithSecondDisplay({ _ in [] }, windows: true)
    #expect(w["detail"] as? String == #"nothing changed around it, but a new window of Notes "Draft" on the other display Two after it"#)
}

@Test func whatWasMovingOnAnotherDisplayIsNoSignOfTheClick() async throws {
    // A video: other cells of one place are light in every picture.
    let r = try await clickWithSecondDisplay { t in Int((t + 9) * 2) % 2 == 0 ? panel : [] }
    #expect(r["detail"] as? String == "nothing changed on the screen after it" && r["changed"] as? Bool == false)
    // A display that cannot be read counts as changed: nothing is said.
    let unread = try await clickWithSecondDisplay({ _ in [] }, readable: false)
    #expect(unread["detail"] == nil && unread["changed"] == nil)
    // The video goes on and a panel shows elsewhere.
    let both = try await clickWithSecondDisplay { t in (Int((t + 9) * 2) % 2 == 0 ? panel : []).union(t < 0 ? [] : [360, 361, 362, 363]) }
    #expect((both["detail"] as? String)?.contains("something new at the bottom left on the other display Two") == true)
}

@Test func aPictureKeepsThePointerAndAStillDisplayOutOfTheChange() {
    let s = planSession(live: false)
    let t = CACurrentMediaTime(), area = CGRect(x: 0, y: 0, width: 240, height: 240)
    s.q.sync {
        s.glances = Glances(bounds: area)
        _ = s.glances.add(glance(t - 1))
        #expect(s.newInPicture(area, since: t) == nil, "no frame since the click")
        s.lastRealFrameAt = t + 0.1
        #expect(s.newInPicture(area, since: t) == [], "the frame after it was equal")
        var moved = glance(t + 0.2, light: [210])  // column 10, row 10
        moved.pointer = CGPoint(x: 126, y: 126)
        _ = s.glances.add(moved)
        #expect(s.newInPicture(area, since: t) == [], "only the pointer moved")
    }
}

@Test func theFocusLeavingAFieldIsNoEffectOfAClickAndItsOwnLookIsNotAll() {
    let s = planSession()
    let t = CACurrentMediaTime(), area = CGRect(x: 0, y: 0, width: 240, height: 240)
    s.windowEntries = { [] }
    s.perform = { _ in }
    deliver(s, #"{"type":"computer.plan","plan_id":"p1","steps":[{"id":"c1","action":"wait","ms":2000,"check":null}]}"#)
    s.q.sync {}
    func effect(_ light: Set<Int>, focus: Bool = false, flash: Bool = false) -> ClickEffect {
        s.q.sync {
            s.glances = Glances(bounds: area)
            _ = s.glances.add(glance(t - 1))
            _ = s.glances.add(glance(t + 0.1, light: light))
            if flash { _ = s.glances.add(glance(t + 0.3)) }
            s.inputs = [(t, [CGPoint(x: 100, y: 100)], true)]
            nonisolated(unsafe) let old = AXUIElementCreateApplication(90_100)
            var nodes = s.ax.elements().map(\.0)
            if focus { nodes[0].focused = true }
            // The target covers columns and rows 8 to 9, the field columns 0 to 4 of row 2.
            let w = ClickWatch(step: "c1", point: CGPoint(x: 100, y: 100), focus: old, windows: [], needless: false, elements: nodes.map(\.unfocused),
                               target: CGRect(x: 97, y: 97, width: 22, height: 22), field: CGRect(x: 1, y: 25, width: 58, height: 10))
            return s.clickEffect(w, ax: focus ? -1 : s.axUpdates)
        }
    }
    #expect(effect([41, 42], focus: true) == .nothing, "the field lost its focus ring, and an update says so")
    #expect(effect([41, 168, 169]) == .onlyItself)
    #expect(effect([168, 169], flash: true) == .nothing, "the button was lit by the press")
    // Whether the button is quiet is asked of its own place: a video elsewhere goes on.
    s.q.sync {
        s.glances = Glances(bounds: area)
        for (dt, light) in [(-0.5, [168]), (-0.3, [168, 5]), (-0.1, [168, 6])] as [(Double, Set<Int>)] { _ = s.glances.add(glance(t + dt, light: light)) }
        let button = CGRect(x: 97, y: 97, width: 22, height: 22)
        #expect(s.glances.new(in: button, since: t - 0.2, history: 0) == [])
        _ = s.glances.add(glance(t, light: [5]))
        #expect(s.glances.new(in: button, since: t - 0.2, history: 0) == [168])
    }
    #expect(effect([41, 168, 300]) == .something)
}

// MARK: a window with more elements than the walk lists

/// A session on such a window. `there` tells whether its unlisted part shows the text, by the number of the read.
private func fullSession(names: Int = walkLimit, _ there: @escaping @Sendable (Int) -> Bool) -> (Session, reads: () -> Int, posted: () -> Int) {
    let s = planSession(names: (0..<names).map { "Row \($0)" }), reads = Mutex(0), posted = Mutex(0)
    s.unlistedReader = { texts in there(reads.withLock { $0 += 1; return $0 }) ? texts : [] }
    s.perform = { _ in posted.withLock { $0 += 1 } }
    return (s, { reads.withLock { $0 } }, { posted.withLock { $0 } })
}

private func ends(_ s: Session, _ step: String) async throws -> String {
    deliver(s, #"{"type":"computer.plan","plan_id":"p1","steps":[\#(step)]}"#)
    let m = try await waitSent(s) { $0.contains { ["plan.completed", "plan.check_failed"].contains($0["type"] as? String) } }
    return m.last { ["plan.completed", "plan.check_failed"].contains($0["type"] as? String) }?["type"] as? String ?? ""
}

private func waits(_ check: String, _ ms: Int) -> String { #"{"id":"c1","action":"wait","ms":0,"check":\#(check),"timeout_ms":\#(ms)}"# }
private let hello = #"{"appears":{"name":"hello"}}"#

@Test func aTextThatComesAfterTheListedElementsPassesTheCheck() async throws {
    let (s, reads, _) = fullSession { $0 >= 3 }
    #expect(try await ends(s, waits(hello, 5000)) == "plan.completed")
    #expect(reads() == 3)
    #expect(!"\(sent(s))".contains("hello"), "Claude's list stays as it is")
}

@Test func aTextThatWasThereBeforeTheStepDoesNotCountAsNew() async throws {
    let (s, reads, _) = fullSession { _ in true }
    #expect(try await ends(s, waits(hello, 700)) == "plan.check_failed")
    #expect(reads() == 1, "there is nothing left to look for")
}

@Test(.inTime) func theUnlistedPartIsReadAboutTwiceASecond() async throws {
    let (s, reads, _) = fullSession { _ in false }
    #expect(try await ends(s, waits(hello, 2000)) == "plan.check_failed")
    #expect((3...6).contains(reads()), "\(reads()) reads")
}

@Test(arguments: [(walkLimit - 1, hello), (walkLimit, #"{"disappears":{"name":"hello"}}"#), (walkLimit, #"{"disappears":{"name":"Row 1"}}"#),
                  (walkLimit, #"{"appears":{"name":"Row 1"}}"#), (walkLimit, "null")])
func otherStepsReadNoMore(names: Int, check: String) async throws {
    let (s, reads, _) = fullSession(names: names) { _ in true }
    _ = try await ends(s, waits(check, 300))
    #expect(reads() == 0)
}

@Test(.inTime, arguments: ["button", "server"]) func aStopDuringTheReadBeforeAStepPostsNothing(how: String) async throws {
    let (s, reads, posted) = fullSession { _ in usleep(300_000); return false }
    deliver(s, #"{"type":"computer.plan","plan_id":"p1","steps":[{"id":"c1","action":"click","x":5,"y":5,"check":\#(hello)}]}"#)
    for _ in 0..<200 where reads() == 0 { try await Task.sleep(for: .milliseconds(5)) }
    if how == "button" { s.stop() } else { deliver(s, #"{"type":"plan.cancel","plan_id":"p1"}"#) }
    let t = CACurrentMediaTime()
    for _ in 0..<200 where s.q.sync(execute: { s.plan != nil }) { try await Task.sleep(for: .milliseconds(1)) }
    #expect(CACurrentMediaTime() - t < 0.2, "the stop waited for the read")
    try await Task.sleep(for: .milliseconds(500))
    #expect(reads() == 1 && posted() == 0 && s.q.sync { !s.busy })
}

@Test(.inTime) func aStopDuringALaterReadEndsTheStepAtOnce() async throws {
    let (s, reads, _) = fullSession { n in if n > 1 { usleep(400_000) }; return n > 1 }
    deliver(s, #"{"type":"computer.plan","plan_id":"p1","steps":[\#(waits(hello, 5000))]}"#)
    for _ in 0..<200 where reads() < 2 { try await Task.sleep(for: .milliseconds(5)) }
    deliver(s, #"{"type":"plan.cancel","plan_id":"p1"}"#)
    let t = CACurrentMediaTime()
    for _ in 0..<200 where s.q.sync(execute: { s.plan != nil || s.busy }) { try await Task.sleep(for: .milliseconds(1)) }
    #expect(CACurrentMediaTime() - t < 0.2, "the stop waited for the read")
    deliver(s, #"{"type":"computer.plan","plan_id":"p2","steps":[{"id":"c1","action":"wait","ms":700}]}"#)
    try await Task.sleep(for: .milliseconds(550))
    #expect(s.q.sync { s.busy && s.plan?.id == "p2" }, "the late answer does not touch the next plan")
    #expect(!types(s).contains("plan.completed"))
}
