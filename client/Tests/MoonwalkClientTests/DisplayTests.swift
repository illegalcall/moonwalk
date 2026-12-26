import Foundation
import Synchronization
import Testing
@testable import MoonwalkClient

/// External 2560x1440 main display, built-in Retina display to its left and lower.
private let external = DisplayInfo(id: 1, name: "DELL U2720Q", bounds: CGRect(x: 0, y: 0, width: 2560, height: 1440), scale: 1, main: true)
private let builtIn = DisplayInfo(id: 2, name: "Built-in Retina Display", bounds: CGRect(x: -1512, y: 300, width: 1512, height: 982),
                                  scale: 2, builtIn: true)
private let right = DisplayInfo(id: 3, name: "LG HDR 4K", bounds: CGRect(x: 2560, y: 0, width: 1920, height: 1080), scale: 2)

private func command(_ fields: [String: Any]) throws -> Command {
    try JSONDecoder().decode(Command.self, from: JSONSerialization.data(withJSONObject: fields.merging(["id": "c1"]) { a, _ in a }))
}

@Test func pointsMayBeOnAnyDisplay() throws {
    let rects = [external, builtIn, right].map(\.bounds)
    #expect(try command(["action": "click", "x": -800, "y": 500]).parse(displays: rects) == .click(CGPoint(x: -800, y: 500), .left, count: 1))
    #expect(try command(["action": "click", "x": 3000, "y": 100]).parse(displays: rects) == .click(CGPoint(x: 3000, y: 100), .left, count: 1))
    #expect(try command(["action": "drag", "x": -100, "y": 400, "to_x": 2600, "to_y": 50]).parse(displays: rects)
        == .drag(from: CGPoint(x: -100, y: 400), to: CGPoint(x: 2600, y: 50)))
    // Below the built-in display and past the right one are on no display.
    for (x, y) in [(-800.0, 100.0), (-800, 1300), (4480, 10), (2600, 1200)] {
        #expect(throws: CommandError.invalid("point (\(x), \(y)) is outside every display")) {
            try command(["action": "move", "x": x, "y": y]).parse(displays: rects)
        }
    }
    // One display at the origin keeps the old message.
    #expect(throws: CommandError.invalid("point (2560.0, 10.0) is outside the screen 2560x1440")) {
        try command(["action": "move", "x": 2560, "y": 10]).parse(screen: CGSize(width: 2560, height: 1440))
    }
}

@Test func switchScreenParsesTheDisplay() throws {
    #expect(try command(["action": "switch_screen"]).parse(screen: CGSize(width: 10, height: 10)) == .switchScreen("next"))
    #expect(try command(["action": "switch_screen", "display": " built-in "]).parse(screen: CGSize(width: 10, height: 10))
        == .switchScreen("built-in"))
    let a = Action.switchScreen("main")
    #expect(a.points.isEmpty && isStill(a) && !isOpenApp(a))
}

@Test func displaysResolveByRoleIdAndName() {
    let all = [external, builtIn, right]
    #expect(resolveDisplay("next", displays: all, current: 1)?.id == 2)
    #expect(resolveDisplay("next", displays: all, current: 3)?.id == 1)
    #expect(resolveDisplay("main", displays: all, current: 2)?.id == 1)
    #expect(resolveDisplay("secondary", displays: all, current: 1)?.id == 2)
    for w in ["built-in", "Laptop", "retina"] { #expect(resolveDisplay(w, displays: all, current: 1)?.id == 2, "\(w)") }
    #expect(resolveDisplay("external", displays: all, current: 1)?.id == 1)
    #expect(resolveDisplay("3", displays: all, current: 1)?.id == 3)
    #expect(resolveDisplay("lg", displays: all, current: 1)?.id == 3)
    #expect(resolveDisplay("projector", displays: all, current: 1) == nil)
}

/// The front app's name (also its window title) and window frame.
private final class FrontWindow: Sendable {
    let value: Mutex<(String, [Int])>
    init(_ app: String, _ frame: [Int]) { value = Mutex((app, frame)) }
    func set(_ app: String, _ frame: [Int]) { value.withLock { $0 = (app, frame) } }
}

private func displaySession(_ all: [DisplayInfo], window: FrontWindow) -> Session {
    let s = testSession()
    s.frontmostApp = { window.value.withLock { $0.0 } }
    s.windowContext = { _ in window.value.withLock { WindowContext(title: $0.0, frame: $0.1) } }
    s.displays = { all }
    s.capturedDisplayID = 1
    return s
}

@Test func stateSnapshotDescribesEveryDisplayAndTheVideoFollowsTheFrontWindow() throws {
    let window = FrontWindow("Notes", [100, 100, 800, 600])
    let s = displaySession([external, builtIn], window: window)
    s.q.sync { s.checkSnapshot(connected: true) }
    var snap = try #require(sent(s).last { $0["type"] as? String == "state_snapshot" })
    #expect(snap["screen"] as? NSDictionary == ["id": 1, "name": "DELL U2720Q", "main": true, "active": true, "x": 0, "y": 0,
                                                "width": 2560, "height": 1440, "scale": 1])
    let listed = try #require(snap["displays"] as? [[String: Any]])
    #expect(listed.map { $0["id"] as? Int } == [1, 2] && listed.map { $0["active"] as? Bool } == [true, false])
    #expect(listed[1]["x"] as? Double == -1512 && listed[1]["scale"] as? Double == 2)

    // The window moves to the built-in display: the video and the reported screen follow it.
    window.set("Safari", [-1400, 400, 900, 500])
    s.q.sync { s.checkSnapshot(connected: true) }
    snap = try #require(sent(s).last { $0["type"] as? String == "state_snapshot" })
    #expect(s.q.sync { s.capturedDisplayID } == 2 && (snap["screen"] as? [String: Any])?["id"] as? Int == 2)
}

@Test func switchScreenPinsTheDisplayUntilTheFrontWindowChanges() {
    let window = FrontWindow("Notes", [100, 100, 800, 600])
    let s = displaySession([external, builtIn], window: window)
    s.q.sync {
        s.checkSnapshot(connected: true)
        guard case .ok(_, let detail?, _) = s.switchScreen("built-in") else { Issue.record("switch failed"); return }
        #expect(detail == "switched view to Built-in Retina Display (1512x982)")
        // The front window is still on the external display, but the user asked for the other one.
        s.checkSnapshot(connected: true)
        #expect(s.capturedDisplayID == 2)
    }
    window.set("Safari", [200, 200, 800, 600])
    s.q.sync {
        s.checkSnapshot(connected: true)
        #expect(s.capturedDisplayID == 1 && s.pinnedScreen == nil)
    }

    let one = displaySession([external], window: window)
    one.q.sync {
        guard case .failed(let why) = one.switchScreen("next") else { Issue.record("expected failure"); return }
        #expect(why == "only one display is connected")
    }
}
