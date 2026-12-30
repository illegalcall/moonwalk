import AppKit
import ApplicationServices
import Foundation
import SwiftUI
import Synchronization
import Testing
@testable import MoonwalkClient

// MARK: overlay

@Test func glideStartsAndEndsAtRestOnTheTarget() {
    let g = Glide(from: CGPoint(x: 100, y: 800), to: CGPoint(x: 1300, y: 200))
    #expect(g.point(0) == g.from && g.point(1) == g.to)
    #expect((0.14...0.4).contains(g.duration))
    let steps = (0..<100).map { i in
        let (a, b) = (g.point(Double(i) / 100), g.point(Double(i + 1) / 100))
        return hypot(b.x - a.x, b.y - a.y)
    }
    // Slow at both ends, fastest in the middle.
    #expect(steps.first! < 0.5 && steps.last! < 0.5)
    #expect((40...60).contains(steps.firstIndex(of: steps.max()!)!))
    // It bends, but stays near the straight line.
    let mid = g.point(0.5)
    let off = abs((g.to.x - g.from.x) * (g.from.y - mid.y) - (g.from.x - mid.x) * (g.to.y - g.from.y)) / hypot(1200, 600)
    #expect(off > 10 && off < 80)
    #expect(Glide(from: g.from, to: g.to, reduceMotion: true).duration == 0)
    #expect(Glide(from: g.from, to: g.from).point(0.5) == g.from)
}

@Test func arrowStopsAtTheTargetsEdge() {
    let target = CGRect(x: 400, y: 300, width: 100, height: 40)
    let box = arrowPath(from: CGPoint(x: 100, y: 320), to: target).boundingBox
    #expect(box.minX == 100 && box.maxX <= target.minX && box.maxX > target.minX - 10)
}

@Test func parsesAnnotations() {
    let msg: [String: Any] = ["shapes": [
        ["kind": "highlight", "target": "e1", "color": "#ff0000"],
        ["kind": "ring", "target": ["role": "AXButton", "name": "Send"], "text": "here"],
        ["kind": "arrow", "frame": [10.0, 20, 30, 40], "from": [1.0, 2]],
        ["kind": "callout", "target": "gone", "text": "dropped"],
        ["kind": "spiral", "frame": [0.0, 0, 1, 1]],
        ["kind": "callout", "frame": [0.0, 0, -5, 1]],
    ]]
    let shapes = overlayShapes(msg) { $0 == .id("gone") ? nil : CGRect(x: 5, y: 5, width: 50, height: 20) }
    #expect(shapes.map(\.kind) == [.highlight, .ring, .arrow])
    #expect(shapes[0].color == "#ff0000" && shapes[1].text == "here")
    #expect(shapes[2].frame == CGRect(x: 10, y: 20, width: 30, height: 40) && shapes[2].from == CGPoint(x: 1, y: 2))
}

@Test func captionsNameTheTarget() {
    #expect(caption(.click(.zero, .left, count: 1), name: "Send") == "Click Send")
    #expect(caption(.click(.zero, .left, count: 2), name: nil) == "Double-click")
    #expect(caption(.openApp("Notes"), name: nil) == "Open Notes")
    #expect(caption(.type("secret"), name: nil) == "Typing")
    #expect(caption(.move(.zero), name: String(repeating: "x", count: 99)).count == 40)
}

@MainActor @Test(.inTime) func drawingDoesNotHoldUpCommands() async {
    let o = testOverlay(), plain = testSession(), drawing = testSession()
    defer { o.window.orderOut(nil) }
    drawing.onOverlay = { e in DispatchQueue.main.async { MainActor.assumeIsolated { o.show(e) } } }
    // Milliseconds from receiving a click command to the point where it would be posted, one without drawing and one with
    // it in turn, so that a change of the load meets both.
    var ms: [[Double]] = [[], []]
    for i in 0..<202 {
        let t = CACurrentMediaTime()
        receive(i % 2 == 0 ? plain : drawing, #"{"type":"computer.commands","commands":[{"id":"c\#(i)","action":"click","x":\#(i / 2 * 9),"y":20}]}"#)
        ms[i % 2].append((CACurrentMediaTime() - t) * 1000)
        await Task.yield()
    }
    let p50 = ms.map { $0.sorted()[50] }
    print(String(format: "command to dispatch p50: %.3f ms without overlay, %.3f ms with it", p50[0], p50[1]))
    #expect(p50[1] - p50[0] < 1)
}

@MainActor @Test func quickClicksReadThePageUnderTheLabelOnceAtATime() async throws {
    let o = testOverlay()
    defer { o.window.orderOut(nil) }
    var read: [CGFloat] = [], running = 0, most = 0, held = false
    o.readBackdrop = { rect in
        read.append(rect.minX)
        (running, most) = (running + 1, max(most, running + 1))
        repeat { try? await Task.sleep(for: .milliseconds(2)) } while held
        running -= 1
        return 1
    }
    for i in 0..<50 { o.show(.act(.click(CGPoint(x: 100 + i * 10, y: 100), .left, count: 1), name: "")) }
    func until(_ done: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(30)
        while !done(), ContinuousClock.now < end { try await Task.sleep(for: .milliseconds(2)) }
    }
    try await until { read.count == 1 && running == 0 }
    #expect(read.count == 1)
    held = true
    o.show(.act(.click(CGPoint(x: 700, y: 100), .left, count: 1), name: ""))
    try await until { read.count == 2 }
    for x in [800, 900] { o.show(.act(.click(CGPoint(x: x, y: 100), .left, count: 1), name: "")) }
    held = false
    try await until { read.count == 3 && running == 0 }
    #expect(read.count == 3 && read[2] - read[1] == 200 && most == 1)
}

@MainActor @Test func overlayIsClickThroughAndTracksWhatItDraws() {
    let o = testOverlay()
    defer { o.window.orderOut(nil) }
    #expect(o.window.ignoresMouseEvents && !o.window.canBecomeKey && !o.window.isAccessibilityElement())
    o.show(.annotate([OverlayShape(kind: .highlight, frame: CGRect(x: 10, y: 10, width: 80, height: 20), text: "look"),
                      OverlayShape(kind: .arrow, frame: CGRect(x: 300, y: 300, width: 80, height: 20))], ms: 5000))
    #expect(o.shapes.count == 3)
    o.show(.act(.click(CGPoint(x: 300, y: 200), .left, count: 1), name: "Send"))
    #expect(o.cursor.position == CGPoint(x: 300, y: 200) && o.cursor.opacity == 1 && o.label.string as? String == "Click Send")
    o.show(.clear)
    #expect(o.shapes.isEmpty && o.cursor.opacity == 0)
}

// MARK: island

@Test func islandSnapsToTheCentreAndStaysOnScreen() {
    let v = CGRect(x: 0, y: 70, width: 1440, height: 800), size = CGSize(width: 200, height: 40)
    #expect(snapOrigin(CGPoint(x: 605, y: 300), size: size, visible: v, screen: v) == (CGPoint(x: 620, y: 300), true))
    #expect(snapOrigin(CGPoint(x: 590, y: 300), size: size, visible: v, screen: v) == (CGPoint(x: 590, y: 300), false))
    // The glass, glassMargin inside the panel, reaches the corner; the empty margin may lie beyond it.
    #expect(snapOrigin(CGPoint(x: -50, y: 2000), size: size, visible: v, screen: v) == (CGPoint(x: -22, y: 852), false))
}

/// The glass of a panel at `frame`: the drawn island, glassMargin inside the panel on every side.
private func glass(_ frame: CGRect) -> CGRect { frame.insetBy(dx: glassMargin, dy: glassMargin) }

@Test func theGlassReachesEveryEdgeOfTheUsableArea() {
    // A monitor with the menu bar at its top and the Dock at its left, and the laptop below it with its own.
    let monitor = CGRect(x: 0, y: 0, width: 2560, height: 1440), monitorVisible = CGRect(x: 72, y: 0, width: 2488, height: 1415)
    let laptop = CGRect(x: 309, y: -982, width: 1512, height: 982), laptopVisible = CGRect(x: 309, y: -982, width: 1512, height: 945)
    let mic = CGSize(width: 92, height: 92)  // the 48 point mic in its panel
    for (screen, v) in [(monitor, monitorVisible), (laptop, laptopVisible)] {
        func at(_ p: CGPoint) -> CGRect { CGRect(origin: snapOrigin(p, size: mic, visible: v, screen: screen).origin, size: mic) }
        #expect(glass(at(CGPoint(x: v.minX + 300, y: v.maxY + 500))).maxY == v.maxY)  // against the menu bar
        #expect(glass(at(CGPoint(x: v.minX - 500, y: v.midY))).minX == v.minX)
        #expect(glass(at(CGPoint(x: v.maxX + 500, y: v.midY))).maxX == v.maxX)
        #expect(glass(at(CGPoint(x: v.minX + 300, y: v.minY - 500))).minY == v.minY)
    }
}

@Test func aSavedPlaceComesBackOnItsDisplayEvenAgainstTheMenuBar() {
    let monitor = CGRect(x: 0, y: 0, width: 2560, height: 1440), laptop = CGRect(x: 309, y: -982, width: 1512, height: 982)
    let laptopVisible = CGRect(x: 309, y: -982, width: 1512, height: 945), mic = CGSize(width: 92, height: 92)
    // The glass touches the laptop's menu bar: the panel's top lies 22 points higher, on no display.
    let top = CGPoint(x: 700, y: laptopVisible.maxY + glassMargin)
    #expect(islandScreen(top, frames: [monitor, laptop]) == 1)
    let back = resizedFrame(top, to: mic, visible: laptopVisible, screen: laptop)
    #expect(back.midX == top.x && back.maxY == top.y && glass(back).maxY == laptopVisible.maxY)
    // A place saved by an older build, with the whole panel on the screen, comes back unchanged.
    let old = CGPoint(x: 1000, y: 1415)
    #expect(islandScreen(old, frames: [monitor, laptop]) == 0)
    #expect(resizedFrame(old, to: mic, visible: CGRect(x: 0, y: 0, width: 2560, height: 1415), screen: monitor).maxY == 1415)
    // Without its display the place is unknown, and the island starts at its first place instead.
    #expect(islandScreen(top, frames: [monitor]) == nil)
}

@Test func islandPreservesItsTopEdgeAndStaysOnScreen() {
    let visible = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let original = CGRect(x: 620, y: 750, width: 200, height: 40), home = CGPoint(x: 720, y: 790)
    let grown = resizedFrame(home, to: CGSize(width: 520, height: 120), visible: visible, screen: visible)
    #expect(grown.midX == original.midX && grown.maxY == original.maxY)
    #expect(resizedFrame(home, to: original.size, visible: visible, screen: visible) == original)
    // Put at the right edge, it grows into an answer with all of its glass on the screen, then goes back.
    let edge = CGPoint(x: visible.maxX - 46 + glassMargin, y: visible.maxY + glassMargin), mic = CGSize(width: 92, height: 92)
    let small = resizedFrame(edge, to: mic, visible: visible, screen: visible)
    #expect(glass(small).maxX == visible.maxX && glass(small).maxY == visible.maxY)
    let answer = resizedFrame(edge, to: CGSize(width: 416, height: 273), visible: visible, screen: visible)
    #expect(visible.contains(glass(answer)) && glass(answer).maxX == visible.maxX && glass(answer).maxY == visible.maxY)
    #expect(resizedFrame(edge, to: mic, visible: visible, screen: visible) == small)
}

@Test func confirmationShowsOnlyWhileTheCommandIsHeld() {
    var s = LauncherState()
    s.received("computer.safety.started", ["id": "c1", "what": "click \"Send\""])
    #expect(s.confirm == "click \"Send\"" && s.status == .held)
    s.received("computer.safety.finished", ["id": "c1", "allowed": false, "reason": "user"])
    #expect(s.confirm == nil && s.status == .thinking)
}

@Test func voiceOverFollowsTheState() {
    func after(_ change: (inout LauncherState) -> Void) -> String? {
        var a = LauncherState()
        (a.status, a.mic) = (.connected, false)
        var b = a
        change(&b)
        return cues(a, b)
    }
    #expect(after { $0.status = .thinking } == "Working")
    #expect(after { $0.mic = true } == "Listening")
    #expect(after { $0.confirm = "click Send" } == "Allow moonwalk to click Send?")
    #expect(after { $0.reply = "done" } == "done")
    #expect(after { $0.status = .takeover } == "Stopped")
    #expect(after { $0.transcript = "op" } == nil)
}

// MARK: session

final class Log<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [T] = []
    func add(_ x: T) { lock.withLock { items.append(x) } }
    var all: [T] { lock.withLock { items } }
}

/// Settings kept in memory. A named suite leaves a file in ~/Library/Preferences, even after its domain is removed.
final class TestDefaults: UserDefaults, @unchecked Sendable {
    private var values: [String: Any] = [:]
    override func object(forKey key: String) -> Any? { values[key] }
    override func set(_ value: Any?, forKey key: String) { values[key] = value }
    override func register(defaults: [String: Any]) { values.merge(defaults) { set, _ in set } }
}

func testSession() -> Session {
    let s = Session(url: URL(string: "http://127.0.0.1:1/session")!, live: false, mic: false, micTrack: true)
    s.frontMenus = { _ in MenuShortcuts(complete: true) }  // not the menus of whatever app is in front on this Mac
    stayInside(s)
    return s
}

func receive(_ s: Session, _ json: String) { s.q.sync { s.handle(Data(json.utf8)) } }

@Test func mouseIsFreeWhileTheUserIsAskedAndEscapeStops() {
    let s = testSession()
    let move = LocalInput(why: "move", move: true), key = LocalInput(why: "key"), escape = LocalInput(why: "esc", escape: true)
    receive(s, #"{"type":"computer.safety.started","id":"c7","what":"click \"Send\""}"#)
    s.q.sync { s.localInput(move); s.localInput(key) }
    #expect(sent(s).isEmpty)
    s.decide(true)
    #expect(sent(s).last as? NSDictionary == ["type": "computer.safety.decision", "id": "c7", "allowed": true])
    // Ordinary input does not answer the card or stop the approved task.
    receive(s, #"{"type":"computer.safety.finished","id":"c7","allowed":true}"#)
    s.q.sync { s.localInput(move) }
    #expect(sent(s).count == 1)
    s.q.sync { s.localInput(key) }
    #expect(sent(s).count == 1)

    let t = testSession()
    receive(t, #"{"type":"computer.safety.started","id":"c8","what":"click \"Send\""}"#)
    t.q.sync { t.localInput(escape) }
    #expect(sent(t).last?["type"] as? String == "user.takeover")
    t.decide(true)
    #expect(t.q.sync { t.state.confirm } == nil && sent(t).count == 1)

    // Escape also stops while the agent is still thinking; with nothing running it belongs to the app in front.
    let u = testSession()
    u.q.sync { u.localInput(escape) }
    #expect(sent(u).isEmpty)
    u.sendText("open Notes")
    u.q.sync { u.localInput(escape) }
    #expect(sent(u).last?["type"] as? String == "user.takeover")
}

@Test func confirmedCommandIsRefusedWhenAnotherAppCameToTheFront() {
    let s = testSession()
    receive(s, #"{"type":"computer.safety.started","id":"c1","what":"type"}"#)
    receive(s, #"{"type":"computer.safety.finished","id":"c1","allowed":true}"#)
    s.q.sync { s.heldApp = -5 }
    receive(s, #"{"type":"computer.commands","commands":[{"id":"c1","action":"wait","ms":1}]}"#)
    #expect(sent(s).last?["detail"] as? String == "app_changed")
}

@Test func commandsAndAnnotationsReachTheOverlay() {
    let s = testSession(), events = Log<OverlayEvent>()
    s.onOverlay = { events.add($0) }
    receive(s, #"{"type":"computer.commands","commands":[{"id":"c1","action":"click","x":10,"y":20}]}"#)
    receive(s, #"{"type":"overlay.annotate","shapes":[{"kind":"ring","frame":[1,2,3,4]}],"ms":900}"#)
    receive(s, #"{"type":"overlay.clear"}"#)
    receive(s, #"{"type":"overlay.look","frame":[0,0,1512,982.5]}"#)
    #expect(events.all == [.act(.click(CGPoint(x: 10, y: 20), .left, count: 1), name: nil),
                           .annotate([OverlayShape(kind: .ring, frame: CGRect(x: 1, y: 2, width: 3, height: 4))], ms: 900), .clear,
                           .look(CGRect(x: 0, y: 0, width: 1512, height: 982.5))])
    // A click under one of moonwalk's own windows runs: the window lets it through.
    s.q.sync { s.ownFrames = [CGRect(x: 0, y: 0, width: 50, height: 50)] }
    receive(s, #"{"type":"computer.commands","commands":[{"id":"c2","action":"click","x":10,"y":20}]}"#)
    #expect(events.all.count == 5 && sent(s).last?["detail"] as? String != "launcher_panel")
}

@Test func annotateAppendFlagSelectsTheOverlayEvent() {
    let s = testSession(), events = Log<OverlayEvent>()
    s.onOverlay = { events.add($0) }
    let ring = [OverlayShape(kind: .ring, frame: CGRect(x: 1, y: 2, width: 3, height: 4))]
    receive(s, #"{"type":"overlay.annotate","shapes":[{"kind":"ring","frame":[1,2,3,4]}],"ms":900,"append":true}"#)
    receive(s, #"{"type":"overlay.annotate","shapes":[{"kind":"ring","frame":[1,2,3,4]}],"ms":900,"append":false}"#)
    receive(s, #"{"type":"overlay.annotate","shapes":[{"kind":"ring","frame":[1,2,3,4]}]}"#)
    #expect(events.all == [.annotateAppend(ring, ms: 900), .annotate(ring, ms: 900), .annotate(ring, ms: 6000)])
}

/// Never opens the microphone: without a session on the server setMic does nothing.
@Test func microphoneStaysClosedUntilTheUserTalks() {
    let s = testSession()
    s.setMic(true)
    #expect(s.q.sync { s.micCapture == nil && !s.state.mic })
    s.setMic(false)
    #expect(s.q.sync { s.micCapture == nil })
    #expect(!processUsesAudioInput(getpid()))
}

@Test func lostConnectionIsReportedOnceAndNotAfterClose() {
    let calls = Log<Int>()
    let a = testSession(), b = testSession()
    for s in [a, b] { s.onClosed = { calls.add(1) } }
    a.q.sync { a.lost(); a.lost() }
    b.close()
    b.q.sync { b.lost() }
    #expect(calls.all.count == 1)
}

@Test func stateSnapshotAndAXRespectAllowApps() {
    let front = Mutex<FocusedApp?>(FocusedApp(pid: 200, name: "Orchestrator"))
    let s = Session(url: URL(string: "http://127.0.0.1:1/session")!, live: false, allowedApps: ["Calculator", "TextEdit"])
    s.frontmostApp = { front.withLock { $0?.name } }
    s.ax = AXTracker(
        app: { front.withLock { $0 } },
        allowedApps: s.allowedApps,
        reader: { app, _ in
            AXWindowSnapshot(window: AXUIElementCreateApplication(99_101), title: app.name,
                             elements: [(AXUIElementCreateApplication(99_102), node("AXButton", app.name))])
        }
    ) { text in s.q.async { s.axMessage(text) } }

    func tick() {
        s.ax.flush()
        s.q.sync { s.checkSnapshot(connected: true) }
    }

    // Disallowed frontmost app: neither ax.snapshot nor state_snapshot is sent.
    tick()
    #expect(sent(s).isEmpty)

    // Unknown (nil) frontmost app: still nothing sent.
    front.withLock { $0 = nil }
    tick()
    #expect(sent(s).isEmpty)

    // Allowed app: both ax.snapshot and state_snapshot are sent.
    front.withLock { $0 = FocusedApp(pid: 100, name: "Calculator") }
    tick()
    let afterAllowed = sent(s)
    #expect(afterAllowed.map { $0["type"] as! String } == ["ax.snapshot", "state_snapshot"])
    #expect(afterAllowed[0]["app"] as? String == "Calculator")
    #expect(afterAllowed[1]["frontmost_app"] as? String == "Calculator")

    // Switch back to disallowed app: nothing sent.
    front.withLock { $0 = FocusedApp(pid: 200, name: "Orchestrator") }
    tick()
    #expect(sent(s).count == 2)

    // Switch back to allowed app: fresh snapshots are sent.
    front.withLock { $0 = FocusedApp(pid: 100, name: "Calculator") }
    tick()
    #expect(sent(s).count == 4)
    #expect(sent(s)[2]["type"] as? String == "ax.snapshot")
    #expect(sent(s)[3]["type"] as? String == "state_snapshot")
}

@Test func takeoverAndPauseSuppressSnapshotsUntilResumed() {
    let front = Mutex<FocusedApp?>(FocusedApp(pid: 100, name: "Calculator"))
    let readApps = Mutex<[String]>([])
    let s = Session(url: URL(string: "http://127.0.0.1:1/session")!, live: false, allowedApps: nil)
    s.frontmostApp = { front.withLock { $0?.name } }
    s.ax = AXTracker(
        app: { front.withLock { $0 } },
        allowedApps: s.allowedApps,
        reader: { app, _ in
            readApps.withLock { $0.append(app.name) }
            return AXWindowSnapshot(window: AXUIElementCreateApplication(99_201), title: app.name,
                                    elements: [(AXUIElementCreateApplication(99_202), node("AXButton", app.name))])
        }
    ) { text in s.q.async { s.axMessage(text) } }
    s.ax.q.sync { s.ax.started = true }

    func tick() {
        s.ax.flush()
        s.q.sync { s.checkSnapshot(connected: true) }
    }

    // Active before takeover: snapshots flow normally.
    tick()
    #expect(sent(s).map { $0["type"] as! String } == ["ax.snapshot", "state_snapshot"])

    // User takes over (e.g. switches to Orchestrator chat).
    s.q.sync {
        s.armed = true
        s.userInput("mouse")
    }
    s.ax.q.sync {}
    let countAtTakeover = sent(s).count
    #expect(sent(s).last?["type"] as? String == "user.takeover")

    // After takeover: Orchestrator comes to front; neither ax.snapshot, ax.diff, nor state_snapshot is sent,
    // and any in-flight axMessage/axNotified is dropped too.
    front.withLock { $0 = FocusedApp(pid: 200, name: "Orchestrator") }
    tick()
    s.q.sync {
        s.axMessage(#"{"type":"ax.snapshot","app":"Orchestrator","window":"Chat","elements":[]}"#)
        s.axNotified()
    }
    #expect(sent(s).count == countAtTakeover)
    #expect(!readApps.withLock { $0 }.contains("Orchestrator"))

    // Next user instruction resumes snapshots, sending fresh ax.snapshot before input.text.append.
    front.withLock { $0 = FocusedApp(pid: 100, name: "Calculator") }
    s.sendText("compute 2 + 2")
    s.q.sync {}; s.ax.q.sync {}; s.q.sync {}
    let resumed = sent(s).dropFirst(countAtTakeover).map { $0["type"] as! String }
    #expect(resumed == ["ax.snapshot", "input.text.append"])

    // Launcher stop suppresses snapshots again; a final spoken transcript resumes them.
    s.stop()
    s.q.sync {}; s.ax.q.sync {}
    let countAtStop = sent(s).count
    front.withLock { $0 = FocusedApp(pid: 200, name: "Orchestrator") }
    tick()
    #expect(sent(s).count == countAtStop)
    #expect(!readApps.withLock { $0 }.contains("Orchestrator"))

    front.withLock { $0 = FocusedApp(pid: 100, name: "Calculator") }
    receive(s, #"{"type":"transcript.final","text":"open Calculator"}"#)
    s.ax.q.sync {}
    s.q.sync { s.checkSnapshot(connected: true) }
    let afterVoice = sent(s).dropFirst(countAtStop).map { $0["type"] as! String }
    #expect(afterVoice == ["ax.snapshot", "state_snapshot"])
}

@Test func stateSnapshotWindowFrameAndTabsRespectPrivacyGuards() {
    let front = Mutex<FocusedApp?>(FocusedApp(pid: 200, name: "Orchestrator"))
    let queriedApps = Mutex<[String]>([])
    let s = Session(url: URL(string: "http://127.0.0.1:1/session")!, live: false, allowedApps: ["Google Chrome", "Calculator"])
    s.frontmostApp = { front.withLock { $0?.name } }
    s.windowContext = { name in
        if let name { queriedApps.withLock { $0.append(name) } }
        if name == "Google Chrome" {
            return WindowContext(title: "Excalidraw", frame: [100, 80, 1200, 800],
                                 tabs: (1...15).map { $0 == 1 ? "Excalidraw" : "Tab \($0)" })
        }
        return WindowContext(title: name ?? "", frame: [200, 200, 320, 480], tabs: [])
    }

    // Disallowed frontmost app: no state_snapshot sent, and windowContext is NEVER queried.
    s.q.sync { s.checkSnapshot(connected: true) }
    #expect(sent(s).isEmpty && queriedApps.withLock { $0 }.isEmpty)

    // Allowed browser: window_title, window_frame, and tabs (capped at 12) are included.
    front.withLock { $0 = FocusedApp(pid: 100, name: "Google Chrome") }
    s.q.sync { s.checkSnapshot(connected: true) }
    let m1 = sent(s)
    #expect(m1.count == 1 && m1[0]["type"] as? String == "state_snapshot")
    #expect(m1[0]["window_title"] as? String == "Excalidraw")
    #expect(m1[0]["window_frame"] as? [Int] == [100, 80, 1200, 800])
    let tabs = m1[0]["tabs"] as? [String] ?? []
    #expect(tabs.count == 12 && tabs.first == "Excalidraw" && tabs.last == "Tab 12")

    // Switch to disallowed app: nothing sent, windowContext not queried for Orchestrator.
    front.withLock { $0 = FocusedApp(pid: 200, name: "Orchestrator") }
    s.q.sync { s.checkSnapshot(connected: true) }
    #expect(sent(s).count == 1 && !queriedApps.withLock { $0 }.contains("Orchestrator"))

    // Switch to another allowed app: tabs reset to [] so stale browser tabs do not linger.
    front.withLock { $0 = FocusedApp(pid: 101, name: "Calculator") }
    s.q.sync { s.checkSnapshot(connected: true) }
    #expect(sent(s).count == 2)
    #expect(sent(s)[1]["window_title"] as? String == "Calculator")
    #expect(sent(s)[1]["window_frame"] as? [Int] == [200, 200, 320, 480])
    #expect((sent(s)[1]["tabs"] as? [String])?.isEmpty == true)

    // Takeover suppresses state_snapshot and windowContext queries even on an allowed app.
    s.q.sync { s.armed = true; s.userInput("mouse") }
    let countAfterTakeover = sent(s).count
    let queriesBefore = queriedApps.withLock { $0.count }
    front.withLock { $0 = FocusedApp(pid: 100, name: "Google Chrome") }
    s.q.sync { s.checkSnapshot(connected: true) }
    receive(s, #"{"type":"transcript.partial","text":"draw a box"}"#)
    #expect(sent(s).count == countAfterTakeover && queriedApps.withLock { $0.count } == queriesBefore)
}

@Test func transcriptPartialPrewarmsStaleAXAndRespectsTakeover() {
    struct FakeState: @unchecked Sendable {
        var clock: CFTimeInterval = 100.0
        var changed = false
        var reads = 0
    }
    let st = Mutex(FakeState())
    let s = Session(url: URL(string: "http://127.0.0.1:1/session")!, live: false, allowedApps: ["Google Chrome"])
    s.frontmostApp = { "Google Chrome" }
    s.windowContext = { _ in WindowContext(title: "Excalidraw", frame: [0, 0, 1200, 800], tabs: ["Excalidraw"]) }
    s.now = { st.withLock { $0.clock } }
    s.ax = AXTracker(
        app: { FocusedApp(pid: 100, name: "Google Chrome") },
        allowedApps: s.allowedApps,
        reader: { _, _ in
            st.withLock { x in
                x.reads += 1
                var els = [(AXUIElementCreateApplication(99_401), node("AXButton", "Draw"))]
                if x.changed { els.append((AXUIElementCreateApplication(99_402), node("AXButton", "Undo"))) }
                return AXWindowSnapshot(window: AXUIElementCreateApplication(99_400), title: "Excalidraw", elements: els)
            }
        }
    ) { text in s.q.async { s.axMessage(text) } }
    s.ax.now = { st.withLock { $0.clock } }
    s.ax.q.sync { s.ax.started = true }

    // Initial snapshot at t=100.0.
    s.ax.flush()
    s.q.sync {}
    #expect(sent(s).map { $0["type"] as! String } == ["ax.snapshot"])

    // Partial at t=100.5 (> 400 ms stale) triggers proactive ax.diff.
    st.withLock { $0.clock = 100.5; $0.changed = true }
    receive(s, #"{"type":"transcript.partial","text":"click undo"}"#)
    s.ax.q.sync {}; s.q.sync {}
    #expect(sent(s).map { $0["type"] as! String } == ["ax.snapshot", "ax.diff"])

    // Partial 100 ms later (t=100.6) is throttled.
    let readsAfterFirstPartial = st.withLock { $0.reads }
    st.withLock { $0.clock = 100.6 }
    receive(s, #"{"type":"transcript.partial","text":"click undo now"}"#)
    s.ax.q.sync {}; s.q.sync {}
    #expect(st.withLock { $0.reads } == readsAfterFirstPartial)

    // After takeover, partials trigger zero AX reads and zero snapshots.
    s.q.sync { s.armed = true; s.userInput("key") }
    s.ax.q.sync {}
    st.withLock { $0.clock = 105.0 }
    receive(s, #"{"type":"transcript.partial","text":"never mind"}"#)
    s.ax.q.sync {}; s.q.sync {}
    #expect(st.withLock { $0.reads } == readsAfterFirstPartial)
}

// MARK: server

@Test func restartsBackOffAndGiveUp() {
    var p = RestartPolicy()
    #expect((0..<5).map { _ in p.ended(ranFor: 1) } == [1, 2, 4, 8, 16])
    #expect(p.ended(ranFor: 1) == nil)
    p = RestartPolicy()
    for _ in 0..<4 { _ = p.ended(ranFor: 1) }
    #expect(p.ended(ranFor: 120) == 1 && p.ended(ranFor: 1) == 2)
}

@Test func searchPathAddsWhereTheToolsAre() {
    let p = ServerSupervisor.searchPath(home: "/Users/x", inherited: "/usr/bin:/opt/homebrew/bin").split(separator: ":")
    #expect(p.first == "/Users/x/.local/bin" && p.last == "/usr/bin" && p.filter { $0 == "/opt/homebrew/bin" }.count == 1)
}

@Test func theAppBringsItsOwnUvAndPythonWhenItHasOne() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "mw-\(UUID().uuidString)"), app = dir.appending(path: "moonwalk.app"), support = dir.appending(path: "support")
    defer { try? FileManager.default.removeItem(at: dir) }
    func program(_ folder: URL) throws -> String {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: folder.appending(path: "uv").path, contents: nil, attributes: [.posixPermissions: 0o755])
        return folder.appending(path: "uv").path
    }
    #expect(ServerSupervisor.uv(path: "/usr/bin", app: app, support: support) == nil)
    let own = try program(dir.appending(path: "bin")), path = dir.appending(path: "bin").path
    let found = try #require(ServerSupervisor.uv(path: path, app: app, support: support))
    #expect(found.program == own && found.environment.isEmpty)
    let inside = try program(app.appending(path: "Contents/Helpers"))
    let ours = try #require(ServerSupervisor.uv(path: path, app: app, support: support))
    #expect(ours.program == inside && ours.environment["UV_PYTHON_PREFERENCE"] == "only-managed")
    #expect(["UV_CACHE_DIR", "UV_PYTHON_INSTALL_DIR"].allSatisfy { ours.environment[$0]?.hasPrefix(support.path) == true })
}

/// A server in a few lines of Python: /health needs the token, /die ends the process.
let fakeServer = """
import http.server, os, sys, threading
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        ok = self.headers.get("X-Moonwalk-Token") == os.environ["MOONWALK_TOKEN"]
        if self.path == "/die": os._exit(3)
        known = {"/health": b'{"ok":true}', "/providers/x/models": b'{"models":[{"id":"a","name":"A 1","description":"Fast."},{"id":"b","name":"B 1","description":"","more":true}],"current":"a"}'}
        self.send_response(403 if not ok else 200 if self.path in known else 404); self.end_headers()
        self.wfile.write(known.get(self.path, b"") if ok else b'{"type":"error","message":"no token"}')
    def log_message(self, *a): pass
def bye(): sys.stdin.read(); os._exit(0)
threading.Thread(target=bye, daemon=True).start()
print("pid", os.getpid(), flush=True)
http.server.HTTPServer(("127.0.0.1", int(os.environ["MOONWALK_PORT"])), H).serve_forever()
"""

@MainActor func until(_ seconds: Double = 30, _ ok: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end { if ok() { return true }; try? await Task.sleep(for: .milliseconds(20)) }
    return ok()
}

@MainActor @Test func supervisorStartsRestartsAndStopsTheServer() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "mw-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let s = ServerSupervisor(source: FileManager.default.temporaryDirectory, support: dir, command: ["/usr/bin/python3", "-c", fakeServer])
    var port = 0
    func ready() -> Bool { if case .ready(let p) = s.state, p != port { port = p; return true }; return false }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try "last run".write(to: s.logFile, atomically: true, encoding: .utf8)
    s.start()
    #expect(await until { ready() })
    #expect(try String(contentsOf: dir.appending(path: "server.log.1"), encoding: .utf8) == "last run")
    #expect(try FileManager.default.attributesOfItem(atPath: dir.path)[.posixPermissions] as? Int == 0o700)
    let first = s.process!.processIdentifier
    let api = ServerAPI(port: port, token: s.token)
    let list: ModelList = try await api.call("GET", "/providers/x/models")
    #expect(list.models.map(\.name) == ["A 1", "B 1"] && list.models.map(\.more) == [nil, true] && list.current == "a")
    await #expect(throws: ServerAPI.Failure.missing) { let _: ProviderList = try await api.call("GET", "/providers") }
    await #expect(throws: ServerAPI.Failure.refused("no token")) {
        let _: ModelList = try await ServerAPI(port: port, token: "x").call("GET", "/providers/x/models")
    }
    kill(first, SIGKILL)
    #expect(await until { ready() })
    let second = s.process!
    #expect(second.processIdentifier != first)
    s.stopAndWait()
    #expect(!second.isRunning && s.state == .stopped)
    try await Task.sleep(for: .milliseconds(1300))
    #expect(s.process == nil && s.state == .stopped)
}

@MainActor @Test func serverIsToldToUseTheAppsFolder() async {
    let user = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "moonwalk")
    #expect(AppController(source: user, defaults: TestDefaults(), environment: [:]).supervisor.support == user)
    let dir = FileManager.default.temporaryDirectory.appending(path: "mw-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let s = ServerSupervisor(source: FileManager.default.temporaryDirectory, support: dir, command: ["/bin/sh", "-c", "echo $MOONWALK_HOME; exec cat"])
    s.start()
    #expect(await until { (try? String(contentsOf: s.logFile, encoding: .utf8)) == dir.path + "\n" })
    s.stopAndWait()
}

@MainActor @Test func installingWaitsForTheInternetAndGoesOn() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "mw-\(UUID().uuidString)"), back = dir.appending(path: "back")
    defer { try? FileManager.default.removeItem(at: dir) }
    let s = ServerSupervisor(source: FileManager.default.temporaryDirectory, support: dir, command: ["/usr/bin/python3", "-c", fakeServer],
                             install: ["/bin/sh", "-c", "[ -e '\(back.path)' ] || { echo 'error: dns error'; exit 2; }"])
    var asked = 0, states = [ServerSupervisor.State]()
    s.online = { asked += 1; return FileManager.default.fileExists(atPath: back.path) }
    s.onState = { states.append($0) }
    s.start()
    #expect(await until { asked == 1 })
    #expect(s.state == .offline && s.process == nil)
    FileManager.default.createFile(atPath: back.path, contents: nil)
    #expect(await until { if case .ready = s.state { true } else { false } })
    #expect(states.dropLast() == [.installing, .offline, .installing, .starting] && asked == 2)
    s.stopAndWait()
}

@MainActor @Test(arguments: [
    ("error: Failed to download `toy==1.0`\n  cause: Request failed after 3 retries in 10.9s\n  cause: HTTP status server error (503 Service Unavailable)\n\nhint: `toy` was included",
     "Failed to download `toy==1.0`: HTTP status server error (503 Service Unavailable)"),
    ("error: Failed to download `toy==1.0`\n  cause: error decoding response body\n  cause: end of file before message length reached\n\nhint: `toy` was included",
     "Failed to download `toy==1.0`: end of file before message length reached"),
    ("No space left on device", "No space left on device"),
]) func installingThatKeepsFailingWithAConnectionSaysWhy(_ says: String, _ why: String) async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "mw-\(UUID().uuidString)"), out = dir.appending(path: "out"), runs = dir.appending(path: "runs")
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try says.write(to: out, atomically: true, encoding: .utf8)
    let s = ServerSupervisor(source: FileManager.default.temporaryDirectory, support: dir, install: ["/bin/sh", "-c", "echo >> '\(runs.path)'; cat '\(out.path)'; exit 2"])
    var states = [ServerSupervisor.State]()
    s.online = { true }
    s.onState = { states.append($0) }
    s.start()
    #expect(await until { s.installs.failures == 1 })
    s.installs.failures = 5  // the next one is the last
    #expect(await until { if case .failed = s.state { true } else { false } })
    #expect(states == [.installing, .failed("Could not get the parts moonwalk needs. " + why)])
    #expect(try Data(contentsOf: runs).count == 2)
}

@MainActor @Test func supervisorReportsAServerThatCannotStart() async {
    let dir = FileManager.default.temporaryDirectory.appending(path: "mw-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let s = ServerSupervisor(source: FileManager.default.temporaryDirectory, support: dir, command: ["/bin/sh", "-c", "echo broken module; exit 1"])
    s.start()
    s.policy.failures = 5
    #expect(await until { if case .failed = s.state { true } else { false } })
    #expect(s.state == .failed("The server keeps stopping. broken module"))
}

// MARK: settings

@MainActor @Test func settingsAreKeptAndOnboardingNeedsAgentAndPermissions() {
    let d = TestDefaults()
    let m = AppModel(defaults: d)
    #expect(m.overlay && !m.hideDockIcon && !m.voice && !m.onboarded)
    m.hideDockIcon = true
    let again = AppModel(defaults: d)
    #expect(again.hideDockIcon)

    m.server = .installing
    #expect(AgentPane.waiting(m).detail?.contains("internet") == true)
    m.server = .failed("no connection")
    #expect(AgentPane.waiting(m).detail == "no connection")
    #expect(!m.done(.agent))
    let claude = ProviderList.Provider(id: "claude-cli", title: "Claude", kind: "subscription", available: true, reason: "")
    m.providers = ProviderList(current: .init(id: nil), providers: [claude])
    m.server = .ready(port: 1)
    #expect(!m.done(.agent))
    m.providers!.current.id = "claude-cli"
    #expect(m.done(.agent) && !m.done(.permissions))
    m.granted = [.accessibility, .screen]
    #expect(!m.done(.permissions))

    // macOS opens the app again after Screen Recording: the window goes on behind the permissions, then where it was left.
    m.resumeSetup()
    #expect(m.setupStep == .permissions)
    let after = AppModel(defaults: d)
    after.granted = [.accessibility, .screen, .input]
    after.resumeSetup()
    #expect(after.setupStep == .agent && after.done(.permissions) && !after.done(.talking))
    after.setupStep = .talking
    let later = AppModel(defaults: d)
    later.resumeSetup()
    #expect(later.setupStep == .talking)
}

/// A server whose only agent is signed in after a while.
private final class SignInServer: URLProtocol {
    nonisolated(unsafe) static var ready = false, accepts = true, inUse = false, lists = 0, selected: [String] = [], agent = "claude-cli"
    override static func canInit(with r: URLRequest) -> Bool { r.url?.port == 5 }
    override static func canonicalRequest(for r: URLRequest) -> URLRequest { r }
    override func startLoading() {
        let select = request.url!.path == "/providers/select"
        if select { Self.selected.append(Self.agent) } else if request.url!.path == "/providers" { Self.lists += 1 }
        let current = Self.inUse || Self.accepts && !Self.selected.isEmpty ? "\"\(Self.agent)\"" : "null"
        let body = select ? "{}" : #"{"models":[],"current":{"id":\#(current)},"providers":[{"id":"\#(Self.agent)","title":"Claude","kind":"subscription","available":\#(Self.ready),"reason":"","problem":\#(Self.ready ? "null" : #""signed_out""#),"get":"claude auth login"}]}"#
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// The user signs in in Terminal and clicks nothing in moonwalk.
@MainActor @Test func anAgentThatTurnsReadyIsUsedOnce() async {
    URLProtocol.registerClass(SignInServer.self)
    for accepts in [false, true] {
        (SignInServer.ready, SignInServer.accepts, SignInServer.selected) = (false, accepts, [])
        let m = AppModel(defaults: TestDefaults())
        (m.server, m.api) = (.ready(port: 5), ServerAPI(port: 5, token: ""))
        m.setupStep = .agent
        await m.findAgent()
        #expect(SignInServer.selected.isEmpty && m.providers?.providers.first?.trouble == "Not signed in.")
        SignInServer.ready = true
        for _ in 0..<3 { await m.findAgent() }
        #expect(SignInServer.selected == ["claude-cli"] && m.done(.agent) == accepts && m.setupStep == (accepts ? .talking : .agent))
    }
    // Another agent that works waits for "Use", unless the user has opened its "Set up".
    (SignInServer.agent, SignInServer.selected) = ("opencode", [])
    let other = AppModel(defaults: TestDefaults())
    (other.server, other.api, other.setupStep) = (.ready(port: 5), ServerAPI(port: 5, token: ""), .agent)
    await other.findAgent()
    #expect(SignInServer.selected.isEmpty && !other.done(.agent) && other.setupStep == .agent)
    other.takes.insert("opencode")
    await other.findAgent()
    #expect(SignInServer.selected == ["opencode"] && other.done(.agent) && other.setupStep == .talking)
    SignInServer.agent = "claude-cli"

    // The agent in use was signed out and is ready again: it is started anew, once.
    (SignInServer.ready, SignInServer.inUse, SignInServer.selected) = (false, true, [])
    defer { SignInServer.inUse = false }
    let m = AppModel(defaults: TestDefaults())
    (m.server, m.api) = (.ready(port: 5), ServerAPI(port: 5, token: ""))
    await m.findAgent()
    #expect(SignInServer.selected.isEmpty && !m.done(.agent))
    SignInServer.ready = true
    for _ in 0..<3 { await m.provider("GET", "/providers") }
    #expect(SignInServer.selected == ["claude-cli"] && m.agent.text == "Connected")

    // A closed window keeps its view, but asks no more.
    (SignInServer.ready, SignInServer.lists) = (false, 0)
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 400), styleMask: .borderless, backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    window.contentView = NSHostingView(rootView: AgentPane(model: m, setup: true))
    defer { window.contentView = nil }
    try? await Task.sleep(for: .seconds(4))
    #expect(SignInServer.lists == 1)
    m.setupVisible = true
    try? await Task.sleep(for: .seconds(4))
    #expect(SignInServer.lists > 1)
}

@MainActor @Test func talkingSaysWhatItDownloads() {
    func voices(_ installed: Bool) -> VoiceModels { .init(models: [.init(id: "a", name: "A", note: "", size: 386_000_000, installed: installed)], chosen: "a", languages: ["en"]) }
    #expect(VoicePane.download(voices(false)).hasSuffix("a speech model, 386 MB.") && VoicePane.download(voices(true)).isEmpty)
    #expect(VoicePane.next(voices(false)).map(\.id) == ["a"])
    #expect(VoicePane.download(nil) == " This downloads a speech model.")
}

/// The agent in use, else the ready ones with Claude; the line for Terminal takes the place of the long reason.
@MainActor @Test func agentsAreListedByWhatHelps() {
    func agent(_ id: String, _ ready: Bool, get: String? = nil, problem: String? = nil) -> ProviderList.Provider {
        .init(id: id, title: id, kind: "subscription", available: ready, reason: ready ? "" : "why", problem: problem, fix: "Open it.", get: get, needs: "Needs a plan.")
    }
    let claude = agent("claude-cli", false, get: "a && b", problem: "missing"), codex = agent("codex-cli", true), other = agent("x", false, get: "https://example.com")
    let list = [claude, codex, other]
    func shown(_ current: ProviderList.Provider?, setup: Bool = false) -> [String] { AgentPane.shown(list, current, setup: setup).map(\.id) }
    #expect(shown(nil) == ["claude-cli", "codex-cli"] && shown(codex) == ["codex-cli"] && shown(codex, setup: true) == ["codex-cli", "claude-cli"])
    let local = ProviderList.Provider(id: "o", title: "O", kind: "local", available: false, reason: ""), key = ProviderList.Provider(id: "k", title: "K", kind: "api", available: false, reason: "")
    #expect(AgentPane.names([codex, local, key, key]) == "codex-cli, local models, API keys")
    let limit = ProviderList.Provider(id: "l", title: "L", kind: "subscription", available: true, reason: "", problem: "limit", fix: "L is at its limit.")
    #expect(shown(limit) == ["l", "claude-cli", "codex-cli"] && limit.trouble == "L is at its limit.")
    #expect(claude.trouble == "Not installed. Needs a plan." && other.trouble == "Open it.")
    #expect(agent("claude-cli", false, get: "b", problem: "signed_out").trouble == "Not signed in. Needs a plan.")
    for fix in [nil, ""] { #expect(ProviderList.Provider(id: "a", title: "a", kind: "api", available: false, reason: "why", fix: fix).trouble == "why") }
}

/// Messages as the other sides of the protocol write them.
/// macOS asks for Screen Recording once: the next click leads to System Settings.
@MainActor @Test func allowAlwaysLeadsSomewhere() {
    let m = AppModel(defaults: TestDefaults())
    var did: [String] = []
    func allow(_ p: Permission) { m.allow(p, ask: { did.append("ask \($0.rawValue)") }, open: { did.append($0.query() ?? "") }) }
    allow(.screen)
    allow(.screen)
    allow(.accessibility)
    allow(.accessibility)
    #expect(did == ["ask Screen Recording", "ask Screen Recording", "Privacy_ScreenCapture", "ask Accessibility", "ask Accessibility"])
}

private func macOS(_ major: Int, _ minor: Int = 0) -> OperatingSystemVersion { .init(majorVersion: major, minorVersion: minor, patchVersion: 0) }

@Test func thePermissionToClickHasTheNameOfTheSystem() {
    let names = [macOS(26, 6), macOS(27), macOS(27, 2), macOS(27, 3), macOS(27, 4), macOS(28)].map { Permission.accessibility.name(on: $0) }
    #expect(names == ["Accessibility"] + Array(repeating: "Device Control and Data Access", count: 2) + Array(repeating: "System & App Protection Override", count: 3))
    #expect(Permission.screen.name(on: macOS(28)) == "Screen Recording")
}

/// From 27.3 on, the question of macOS does not lead to the page.
@MainActor @Test func allowOpensThePageOfTheOverride() {
    let m = AppModel(defaults: TestDefaults())
    for (version, page) in [(macOS(27, 2), []), (macOS(27, 3), ["Privacy_Accessibility"])] {
        var opened: [String] = []
        m.system = version
        m.allow(.accessibility, ask: { _ in }, open: { opened.append($0.query() ?? "") })
        #expect(opened == page)
    }
}

/// Chosen apps only is a hint, never a reason to stop.
@MainActor @Test func chosenAppsHoldNobodyUp() {
    let m = AppModel(defaults: TestDefaults())
    (m.system, m.granted, m.chosenAppsOnly) = (macOS(27, 3), [.accessibility, .screen, .input], true)
    #expect(m.done(.permissions) && m.missing.isEmpty)
    #expect(AXIsProcessTrusted() || !mayControlEveryApp())
}

/// tccutil without an app's id clears the entries of every app.
@Test func onlyMoonwalksOwnEntriesAreCleared() {
    let v = macOS(27, 3)
    for p in Permission.allCases {
        for id in [nil, "", " ", "moonwalk", "local.moonwalk.app All", "-", "a..b", "local.*"] { #expect(p.clearing(id, on: v).isEmpty) }
        for call in p.clearing("local.moonwalk.app", on: v) { #expect(call.count == 3 && call[0] == "reset" && call[1] != "All" && call[2] == "local.moonwalk.app") }
    }
    #expect(Permission.accessibility.clearing("local.moonwalk.app", on: v).map { $0[1] } == ["Accessibility", "AccessibilityPerTarget"])
    #expect(Permission.accessibility.clearing("local.moonwalk.app", on: macOS(27, 2)).map { $0[1] } == ["Accessibility"])
}

@MainActor @Test func anOldEntryIsClearedAndAskedForAgain() async {
    let d = TestDefaults()
    d.set(true, forKey: "asked Accessibility")
    d.set(true, forKey: "asked Input Monitoring")
    d.set(true, forKey: "asked Screen Recording")
    func model(_ change: (AppModel) -> Void = { _ in }) -> AppModel {
        let m = AppModel(defaults: d)
        (m.system, m.granted) = (macOS(27, 3), [.screen])
        change(m)
        return m
    }
    let ran = Log<String>()
    var did: [String] = []
    func clear(_ m: AppModel, id: String? = "local.moonwalk.app", fails: String = "") async {
        await m.clearStale(id, run: { ran.add($0.joined(separator: " ")); return $0[1] != fails },
                           ask: { did.append("ask \($0.rawValue)") }, open: { did.append($0.query() ?? "") })
    }
    // What is granted stays, and chosen apps not being there is no fault.
    let m = model()
    #expect(m.stale == [.accessibility, .input])
    await clear(m, fails: "AccessibilityPerTarget")
    #expect(ran.all == ["reset Accessibility local.moonwalk.app", "reset AccessibilityPerTarget local.moonwalk.app", "reset ListenEvent local.moonwalk.app"])
    #expect(did == ["ask Accessibility", "Privacy_Accessibility"] && m.problem == nil && m.stale.isEmpty)

    let failed = model()
    await clear(failed, fails: "Accessibility")
    #expect(failed.problem?.contains("tccutil reset Accessibility local.moonwalk.app") == true && did.count == 2 && !failed.stale.isEmpty)
    let nameless = model()
    let before = ran.all.count
    await clear(nameless, id: nil)
    #expect(nameless.problem != nil && ran.all.count == before && did.count == 2)

    #expect(AppModel(defaults: TestDefaults()).stale.isEmpty)
}

/// Settings scroll to a group again when it is asked for a second time.
@MainActor @Test func settingsGoToTheSameGroupTwice() async throws {
    let m = AppModel(defaults: TestDefaults())
    let host = NSHostingView(rootView: SettingsPage(model: m).frame(width: 700, height: 300))
    let w = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 700, height: 300), styleMask: .borderless, backing: .buffered, defer: false)
    w.isReleasedWhenClosed = false
    w.contentView = host
    func find(_ v: NSView) -> NSScrollView? { v as? NSScrollView ?? v.subviews.lazy.compactMap(find).first }
    host.layoutSubtreeIfNeeded()
    let scroll = try #require(find(host))
    for _ in 0..<2 {
        m.tab = "Permissions"
        #expect(await until { host.layoutSubtreeIfNeeded(); return scroll.documentVisibleRect.minY > 300 })
        scroll.contentView.scroll(to: .zero)
    }
}

@MainActor @Test func settingsReadTheServersMessages() {
    let m = AppModel(defaults: TestDefaults()), s = testSession(), seen = Log<(String, Data)>()
    s.onMessage = { seen.add(($0, $1)) }
    receive(s, #"{"type":"voice.models","models":[{"id":"cohere-2-nano","name":"Cohere","note":"14 languages","size":527797280,"installed":false}],"selected":"cohere-2-nano","downloading":{"id":"cohere-2-nano","fraction":0.25,"waiting":true},"error":null,"languages":["en","hi"]}"#)
    receive(s, #"{"type":"memory.state","notes":[{"id":3,"text":"Lives in Pune","at":1797600000.0}],"tasks":[{"id":9,"instruction":"open Notes","state":"done","result":"","at":1.5}]}"#)
    receive(s, #"{"type":"memory.state","notes":"garbage"}"#)
    receive(s, #"{"type":"voice.models","selected":null,"models":[],"downloading":null,"error":null}"#)
    for (t, data) in seen.all.dropLast() { m.received(t, data) }
    #expect(m.voices?.downloading?.fraction == 0.25 && m.voices?.downloading?.waiting == true && m.voices?.models.first?.installed == false && m.voices?.languages == ["en", "hi"])
    m.received(seen.all.last!.0, seen.all.last!.1)
    #expect(m.voices?.models.isEmpty == true && m.voices?.languages == nil)
    #expect(m.memory?.notes.map(\.id) == [3] && m.memory?.tasks.first?.state == "done")
}

@Test func spokenStopListeningClosesTheMicrophone() {
    let s = testSession()
    s.q.sync { s.state.mic = true }
    receive(s, #"{"type":"voice.listening","on":false}"#)
    #expect(!s.q.sync { s.state.mic })
}

/// The app's session against a running server, without the app: MOONWALK_CHECK_SERVER=http://127.0.0.1:8799/session.
/// Nobody talks, so the input device must stay closed.
@Test(.enabled(if: ProcessInfo.processInfo.environment["MOONWALK_CHECK_SERVER"] != nil))
func connectedSessionKeepsTheMicrophoneClosed() async throws {
    let url = URL(string: ProcessInfo.processInfo.environment["MOONWALK_CHECK_SERVER"]!)!
    let s = Session(url: url, live: false, mic: false, micTrack: true)
    s.onClosed = {}
    try await s.start()
    var open = 0
    for _ in 0..<200 {
        if processUsesAudioInput(getpid()) { open += 1; break }
        try await Task.sleep(for: .milliseconds(50))
    }
    #expect(open == 0 && s.q.sync { s.sessionID != nil && s.micCapture == nil })
    s.close()
}

@MainActor @Test func hotkeyTakenByAnotherOwnerFallsBackToTheNext() {
    // Unlikely to be anyone's shortcut; within one process an exclusive registration also blocks the second.
    let a = Hotkeys(), b = Hotkeys()
    #expect(a.register(["ctrl+option+shift+f9"], name: "first") {} == "ctrl+option+shift+f9")
    #expect(b.register(["nonsense", "ctrl+option+shift+f9", "ctrl+option+shift+f10"], name: "second") {} == "ctrl+option+shift+f10")
    #expect(b.register(["ctrl+option+shift+f9"], name: "third") {} == nil)
    #expect(hotkeyLabel("ctrl+option+space") == "Control + Option + Space" && hotkeyLabel("cmd+shift+j") == "Command + Shift + J")
    #expect(menuKey("ctrl+option+space") == (" ", [.control, .option]))
}

/// These tests take keyboard focus, so they run only with MOONWALK_SCREEN_TESTS=1.
let screenTests = ProcessInfo.processInfo.environment["MOONWALK_SCREEN_TESTS"] == "1"

@MainActor @Test(.enabled(if: screenTests)) func islandTakesKeyboardFocusOnlyForTheTextField() {
    let island = Island()
    defer { island.panel.orderOut(nil) }
    island.show()
    #expect(!island.panel.canBecomeKey)
    island.compose()
    #expect(island.panel.canBecomeKey)
    island.handBack()
    #expect(!island.panel.canBecomeKey && !launcherFocused.load(ordering: .sequentiallyConsistent))
}

@MainActor @Test(.enabled(if: screenTests)) func islandHotkeysSubmitAndEscapePreserveFocusSafety() {
    let island = Island()
    let session = testSession()
    island.session = session
    defer { island.panel.orderOut(nil) }

    island.setHotkeys(talk: "ctrl+option+space", type: "cmd+shift+j")

    island.show()
    #expect(!island.panel.canBecomeKey && !launcherFocused.load(ordering: .sequentiallyConsistent))

    island.compose()
    #expect(island.model.composing && island.panel.canBecomeKey && launcherFocused.load(ordering: .sequentiallyConsistent))

    island.submit("Color this cat")
    #expect(!island.model.composing && !island.panel.canBecomeKey && !launcherFocused.load(ordering: .sequentiallyConsistent))
    #expect(sent(session).last?["type"] as? String == "input.text.append")
    #expect(sent(session).last?["text"] as? String == "Color this cat")

    // Submitting while active queues cleanly and still hands focus back.
    island.update(session.q.sync { session.state })
    island.compose()
    #expect(island.panel.canBecomeKey && island.model.submitButtonTitle == "Queue")
    island.submit("Draw the rest of the body")
    #expect(!island.model.composing && !island.panel.canBecomeKey && !launcherFocused.load(ordering: .sequentiallyConsistent))
    #expect(session.q.sync { session.state.queue } == ["Draw the rest of the body"])
    #expect(sent(session).last?["text"] as? String == "Draw the rest of the body")

    let model = IslandModel()
    model.state.status = .connected
    model.talkHotkey = "ctrl+option+space"
    model.typeHotkey = "cmd+shift+j"
    let compactHost = NSHostingView(rootView: IslandView(model: model, actions: IslandActions()))
    let compactSize = compactHost.fittingSize
    #expect(compactSize == CGSize(width: Look.ready.width + 2 * glassMargin, height: Look.ready.height + 2 * glassMargin))

    model.composing = true
    let composerHost = NSHostingView(rootView: IslandView(model: model, actions: IslandActions()))
    let composerSize = composerHost.fittingSize
    #expect(composerSize.width == Look.working.width + 2 * glassMargin && composerSize.height >= 60 && composerSize.height < 140)

    model.state.mic = true
    model.state.received("transcript.partial", ["text": "also draw the rest of the cat"])
    model.state.received("transcript.dropped", ["reason": "too_quiet", "dbfs": -34.0, "threshold_dbfs": -36.0])
    model.state.received("agent.status", [
        "phase": "acting",
        "goal": "Color this cat",
        "detail": "Planning next steps (call 2)…",
        "queue": ["Draw the rest of the body and color it"],
        "step_index": 2,
        "step_count": 3,
        "steps": [
            ["label": "Click Color", "status": "done"],
            ["label": "Drag canvas", "status": "running"],
            ["label": "Click Orange", "status": "pending"],
        ],
    ])
    let activeHost = NSHostingView(rootView: IslandView(model: model, actions: IslandActions()))
    let activeSize = activeHost.fittingSize
    #expect(activeSize.width == Look.working.width + 2 * glassMargin && activeSize.height <= 140)
}

@Test func sessionHandlesAgentStatusTranscriptDroppedAndComposerTakeoverRules() {
    let s = testSession()
    receive(s, #"{"type":"agent.status","phase":"acting","goal":"Color this cat","detail":"Dragging canvas","queue":["Draw body"],"step_index":2,"step_count":3,"steps":[{"label":"Click brush","status":"done"},{"label":"Drag canvas","status":"running"},{"label":"Click orange","status":"pending"}]}"#)
    let active = s.q.sync { s.state }
    #expect(active.status == .acting && active.goal == "Color this cat" && active.queue == ["Draw body"] && active.steps.count == 3)

    // Quiet speech drop is tracked and cleared when mic closes.
    receive(s, #"{"type":"transcript.dropped","reason":"too_quiet","dbfs":-34.2,"threshold_dbfs":-36.0}"#)
    #expect(s.q.sync { s.state.dropped?.reason == "too_quiet" && s.state.dropped?.dbfs == -34.2 })
    s.setMic(false)
    #expect(s.q.sync { s.state.dropped == nil })

    // Typing non-Escape keys while the launcher composer is focused does not kill the active task,
    // while Escape still stops the task.
    s.q.sync {
        s.armed = true
        s.ownFrames = [CGRect(x: 400, y: 700, width: 640, height: 180)]
    }
    s.q.sync {
        s.localInput(LocalInput(why: "composer key", key: true))
        s.localInput(LocalInput(why: "composer click", point: CGPoint(x: 500, y: 760)))
    }
    #expect(sent(s).isEmpty)

    s.q.sync { s.localInput(LocalInput(why: "esc", escape: true, key: true)) }
    #expect(sent(s).last?["type"] as? String == "user.takeover")
    #expect(s.q.sync { s.state.status == .takeover && s.state.queue.isEmpty && s.snapshotsSuppressed })
}

@Test func escapeLeavesTheDrawingsAndTheServerHearsWhatIsDrawn() {
    let s = testSession(), events = Log<OverlayEvent>()
    s.onOverlay = { events.add($0) }
    receive(s, #"{"type":"overlay.annotate","shapes":[{"kind":"ring","frame":[1,2,3,4],"keep":true}]}"#)
    s.q.sync { s.armed = true; s.userInput("escape") }
    #expect(events.all.count == 1)
    guard case .annotate(let shapes, _) = events.all[0] else { return #expect(Bool(false)) }
    #expect(shapes[0].keep)
    receive(s, #"{"type":"overlay.keep","ids":["d1"]}"#)
    receive(s, #"{"type":"overlay.clear","ids":["d2"]}"#)
    receive(s, #"{"type":"overlay.clear","all":true}"#)
    #expect(events.all.dropFirst() == [.keep(["d1"]), .remove(["d2"]), .clearAll])
    s.sendDrawings([Overlay.Drawing(id: "d1", kind: "ring", text: "", frame: CGRect(x: 1, y: 2.4, width: 3, height: 4), keep: true)])
    let d = (sent(s).last?["drawings"] as? [[String: Any]])?.first
    #expect(d?["id"] as? String == "d1" && d?["frame"] as? [Double] == [1, 2, 3, 4] && d?["keep"] as? Bool == true)
}

@Test func theMenuBarMarkFollowsTheState() {
    var s = LauncherState()
    s.status = .connected
    #expect(MenuBarMark(s) == .ready)
    s.status = .acting
    #expect(MenuBarMark(s) == .working)
    s.mic = true
    #expect(MenuBarMark(s) == .listening)
    #expect(Set(MenuBarMark.allCases.map { $0.image.tiffRepresentation }).count == 4)
    #expect(MenuBarMark.ready.image.isTemplate)
    // A clear point between the figure and each sign, and nothing cut off.
    let around = MenuBarMark.figure.strokedPath(StrokeStyle(lineWidth: 2)).cgPath
    for mark in MenuBarMark.allCases {
        #expect(!around.intersects(mark.sign.cgPath) && !MenuBarMark.figure.cgPath.intersects(mark.sign.cgPath))
        #expect(CGRect(x: 0, y: 0, width: 18, height: 18).contains(MenuBarMark.figure.union(mark.sign).boundingRect))
    }
}

/// A service that has accepted a key: port 2 without a chosen model, port 3 with a saved one, port 4 without a list.
private final class ServiceServer: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { [2, 3, 4].contains(request.url?.port) }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let port = request.url!.port!
        let body = switch request.url!.path {
        case "/providers": #"{"current":{"id":"claude-cli","model":"sonnet"},"providers":[{"id":"openai","title":"OpenAI","kind":"api","available":true,"reason":"","model":\#(port == 3 ? #""m1""# : "null")}]}"#
        case "/providers/openai/models": port == 4 ? #"{"models":[],"problem":"The models could not be loaded."}"# : #"{"models":[{"id":"m1","name":"M 1","description":""}],"problem":""}"#
        default: #"{"models":[]}"#
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor @Test func aServiceAsksForAModelOnceItsKeyIsAccepted() async {
    URLProtocol.registerClass(ServiceServer.self)
    for (port, asks) in [(2, true), (3, false), (4, false)] {
        let m = AppModel(defaults: TestDefaults())
        m.api = ServerAPI(port: port, token: "")
        #expect(await m.connect("openai", ["key": "k"]) == asks, "port \(port)")
        #expect(m.providers?.current.id == "claude-cli" && m.providers?.providers[0].needsModel == (port != 3))
        #expect(m.models["openai"]?.problem == (port == 4 ? "The models could not be loaded." : port == 2 ? "" : nil))
    }
}
