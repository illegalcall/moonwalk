import Foundation
import QuartzCore
import Testing
@testable import MoonwalkClient

private let monitor = DisplayInfo(id: 2, name: "Monitor 27", bounds: CGRect(x: 0, y: 0, width: 2560, height: 1440), scale: 1, main: true)
private let laptop = DisplayInfo(id: 1, name: "Built-in Retina Display", bounds: CGRect(x: 309, y: 1440, width: 1512, height: 982),
                                 scale: 2, builtIn: true)

/// Chrome plays YouTube on the monitor while the video shows the laptop's still wallpaper.
@Test func activityOnAnotherDisplayIsNoChangeOnTheCapturedOne() {
    let s = testSession()
    s.displays = { [monitor, laptop] }
    s.frontmostApp = { "Google Chrome" }
    s.windowContext = { _ in WindowContext(title: "(11) YouTube", frame: [100, 100, 1800, 1200]) }
    s.q.sync {
        s.capturedDisplayID = 2
        s.checkSnapshot(connected: true)
        _ = s.switchScreen("laptop")
        // The last change came before the restarted stream's only frame, a second ago.
        (s.lastScreenChangeAt, s.lastRealFrameAt) = (CACurrentMediaTime() - 2, CACurrentMediaTime() - 1)
        s.axActivity()
        s.checkSnapshot(connected: true)
        #expect(s.capturedDisplayID == 1)
        #expect(!videoStale(now: CACurrentMediaTime() + 5, lastRealFrame: s.lastRealFrameAt, lastScreenChange: s.lastScreenChangeAt))
    }
    // With the front window on the captured display, its activity counts.
    let t = testSession()
    t.displays = { [monitor, laptop] }
    t.frontmostApp = { "Google Chrome" }
    t.windowContext = { _ in WindowContext(title: "(11) YouTube", frame: [100, 100, 1800, 1200]) }
    t.q.sync {
        t.capturedDisplayID = 2
        t.checkSnapshot(connected: true)
        t.lastRealFrameAt = CACurrentMediaTime() - 10
        t.axActivity()
        #expect(videoStale(now: CACurrentMediaTime() + 5, lastRealFrame: t.lastRealFrameAt, lastScreenChange: t.lastScreenChangeAt))
    }
}

private func cgWindow(_ pid: Int, _ owner: String, _ title: String, _ x: Double, _ y: Double, _ w: Double = 800, _ h: Double = 600,
                      layer: Int = 0, alpha: Double = 1) -> [String: Any] {
    [kCGWindowOwnerPID as String: pid, kCGWindowOwnerName as String: owner, kCGWindowName as String: title,
     kCGWindowLayer as String: layer, kCGWindowAlpha as String: alpha,
     kCGWindowBounds as String: ["X": x, "Y": y, "Width": w, "Height": h]]
}

@Test func visibleWindowsAreListedFrontToBackWithTheirDisplay() {
    let own = getpid()
    let list = [cgWindow(10, "Google Chrome", "(11) YouTube", 100, 100),
                cgWindow(Int(own), "moonwalk", "", 900, 10, 600, 80),
                cgWindow(11, "Dock", "", 0, 0, 2560, 1440, layer: 20),
                cgWindow(12, "Google Chrome", "", 300, 300, 20, 20),
                cgWindow(13, "Finder", "Downloads", 500, 1600),
                cgWindow(14, "Ghost", "x", 100, 100, alpha: 0),
                cgWindow(15, "Orchestrator", "moonwalk", 1200, 200)]
    // moonwalk's own ordinary window is listed like any app's.
    let w = visibleWindows(list, displays: [monitor, laptop])
    #expect(w.map(\.app) == ["Google Chrome", "moonwalk", "Finder", "Orchestrator"])
    #expect(w.map(\.display) == [2, 2, 1, 2] && w[2].title == "Downloads" && !w[2].minimized)
}

@Test func windowListAppliesAllowAppsScopeAndACap() {
    let visible = [WindowEntry(app: "Google Chrome", title: "Bank statement", display: 2),
                   WindowEntry(app: "TextEdit", title: String(repeating: "a", count: 200), display: 1)]
    let minimized = [WindowEntry(app: "Notes", title: "Groceries", display: 1, minimized: true)]
    let all = windowList(visible: visible, minimized: minimized, allowedApps: nil, hideTitle: { _ in false })
    #expect(all.map(\.app) == ["Google Chrome", "TextEdit", "Notes"] && all[2].minimized && all[1].title.count == 80)
    #expect(windowList(visible: visible, minimized: minimized, allowedApps: ["TextEdit"], hideTitle: { _ in false }).map(\.app) == ["TextEdit"])
    #expect(windowList(visible: visible, minimized: [], allowedApps: nil, hideTitle: { $0 == "Google Chrome" })[0].title == "")
    let many = (0..<40).map { WindowEntry(app: "App \($0)", title: "", display: 2) }
    #expect(windowList(visible: many, minimized: minimized, allowedApps: nil, hideTitle: { _ in false }).count == 24)
    #expect(all[2].json == ["app": "Notes", "title": "Groceries", "display": 1, "minimized": true])
}

@Test func windowsAreSentOnlyWhenTheyChange() {
    let s = testSession()
    var list = [WindowEntry(app: "Google Chrome", title: "(11) YouTube", display: 2)]
    s.windowEntries = { [list] in list }
    s.q.sync { s.checkWindows(connected: true); s.checkWindows(connected: true) }
    #expect(sent(s).filter { $0["type"] as? String == "windows" }.count == 1)
    list.append(WindowEntry(app: "Finder", title: "Downloads", display: 1))
    s.windowEntries = { [list] in list }
    s.q.sync { s.checkWindows(connected: true) }
    let w = sent(s).filter { $0["type"] as? String == "windows" }
    #expect(w.count == 2 && (w[1]["windows"] as? [[String: Any]])?.count == 2)
    s.q.sync { s.takenOver = true; s.checkWindows(connected: true) }
    #expect(sent(s).filter { $0["type"] as? String == "windows" }.count == 2)
}

private func command(_ fields: [String: Any]) throws -> Action {
    let data = try JSONSerialization.data(withJSONObject: fields.merging(["id": "c1"]) { a, _ in a })
    return try JSONDecoder().decode(Command.self, from: data).parse(displays: [monitor.bounds, laptop.bounds])
}

@Test func moveWindowNamesAWindowADisplayAndAPlace() throws {
    #expect(try command(["action": "move_window", "app": "Google Chrome", "display": "laptop", "position": "left"])
        == .moveWindow(app: "Google Chrome", title: nil, display: "laptop", position: .left))
    #expect(try command(["action": "move_window", "title": "New Tab", "display": "2"])
        == .moveWindow(app: nil, title: "New Tab", display: "2", position: nil))
    #expect(throws: CommandError.invalid("move_window needs display")) { try command(["action": "move_window", "app": "Notes"]) }
    #expect(throws: CommandError.invalid("position must be left, right or full")) {
        try command(["action": "move_window", "display": "main", "position": "top"])
    }
    let a = Action.moveWindow(app: nil, title: nil, display: "main", position: nil)
    #expect(a.points.isEmpty && isStill(a) && isOpenApp(a))
    #expect(moveWindow(app: "No Such App 4821", title: nil, to: laptop, position: nil, front: nil)
        == .failed("No Such App 4821 has no window to move"))
}

@Test func placementFitsTheDisplaysVisibleArea() {
    let v = CGRect(x: 309, y: 1465, width: 1512, height: 900)
    #expect(placement(size: CGSize(width: 800, height: 600), in: v, position: .left) == CGRect(x: 309, y: 1465, width: 756, height: 900))
    #expect(placement(size: CGSize(width: 800, height: 600), in: v, position: .right) == CGRect(x: 1065, y: 1465, width: 756, height: 900))
    #expect(placement(size: CGSize(width: 800, height: 600), in: v, position: .full) == v)
    // Kept size, centered; a window larger than the display is shrunk to it.
    #expect(placement(size: CGSize(width: 800, height: 600), in: v, position: nil) == CGRect(x: 665, y: 1615, width: 800, height: 600))
    #expect(placement(size: CGSize(width: 2400, height: 1300), in: v, position: nil) == v)
}

@Test func windowOnDisplayCheck() throws {
    let c = try #require(try Check.parse(["window_on_display": ["app": "Chrome", "display": "laptop"]]))
    #expect(c == .windowOnDisplay(app: "Chrome", title: nil, display: "laptop"))
    #expect(throws: PlanError.self) { try Check.parse(["window_on_display": ["app": "Chrome"]]) }
    func screen(_ windows: [WindowEntry]) -> Screen {
        var s = Screen(app: "Google Chrome", window: "New Tab", elements: [], value: { _ in nil }, focused: { nil })
        (s.windows, s.displays, s.shownDisplay) = ({ windows }, [monitor, laptop], 2)
        return s
    }
    let onLaptop = WindowEntry(app: "Google Chrome", title: "New Tab", display: 1)
    #expect(c.passes(screen([WindowEntry(app: "Google Chrome", title: "(11) YouTube", display: 2), onLaptop])))
    #expect(!c.passes(screen([WindowEntry(app: "Google Chrome", title: "(11) YouTube", display: 2)])))
    #expect(!c.passes(screen([WindowEntry(app: "Google Chrome", title: "New Tab", display: 1, minimized: true)])))
    // Without app, the front app's windows; title narrows it down.
    #expect(Check.windowOnDisplay(app: nil, title: "new tab", display: "1").passes(screen([onLaptop])))
    #expect(!Check.windowOnDisplay(app: nil, title: "YouTube", display: "1").passes(screen([onLaptop])))
}

@Test func moveMicNamesAPlaceADisplayOrADistance() throws {
    #expect(try command(["action": "move_mic", "position": "top left", "display": "laptop"])
        == .moveMic(MicMove(position: ["top", "left"], display: "laptop")))
    #expect(try command(["action": "move_mic", "dx": -150]) == .moveMic(MicMove(by: CGVector(dx: -150, dy: 0))))
    for bad in [[:], ["position": "full"], ["position": "left right"], ["dx": 0]] as [[String: Any]] {
        #expect(throws: CommandError.self) { try command(bad.merging(["action": "move_mic"]) { a, _ in a }) }
    }
    let a = Action.moveMic(MicMove(position: ["left"]))
    #expect(a.points.isEmpty && isStill(a) && isOpenApp(a) && noInputActions.contains("move_mic"))
}

@Test func theMicGoesWhereItIsToldAndStaysOnTheScreen() {
    let one = CGRect(x: 0, y: 0, width: 1512, height: 982), room = CGRect(x: 0, y: 70, width: 1512, height: 880)
    let two = CGRect(x: 1512, y: -200, width: 2560, height: 1440), wide = CGRect(x: 1512, y: -200, width: 2560, height: 1415)
    let size = CGSize(width: Look.ready.width + 2 * glassMargin, height: Look.ready.height + 2 * glassMargin)
    let first = islandInitialFrame(size: size, visible: room, screen: one, safeTop: 0)
    let top = CGPoint(x: first.midX, y: first.maxY)
    func go(_ p: Set<String>, from: CGPoint, by: CGVector = .zero) -> CGPoint {
        movedTop(from, MicMove(position: p, by: by), from: room, to: room, screen: one)
    }
    #expect(go(["top", "center"], from: top) == top && micSpot(top, visible: room) == "top")
    // The side it is told, at the height it had.
    let right = go(["right"], from: top)
    #expect(right == CGPoint(x: 1512 - 6 - 22, y: top.y) && micSpot(right, visible: room) == "top right")
    let lower = go(["right"], from: right, by: CGVector(dx: 0, dy: 150))
    #expect(lower == CGPoint(x: right.x, y: right.y - 150) && micSpot(lower, visible: room) == "right")
    #expect(go(["left"], from: lower) == CGPoint(x: 28, y: lower.y))
    let corner = go(["bottom", "left"], from: lower)
    #expect(corner == CGPoint(x: 28, y: 70 + 6 + 44 + glassMargin) && micSpot(corner, visible: room) == "bottom left")
    #expect(micSpot(go(["center"], from: corner), visible: room) == "")
    let dock = CGRect(x: 72, y: 0, width: 1440, height: 950)
    #expect(movedTop(lower, MicMove(position: ["center"]), from: dock, to: dock, screen: one).x == one.midX)
    // Never off the screen.
    #expect(go([], from: right, by: CGVector(dx: 5000, dy: -5000)) == CGPoint(x: 1512 - 22, y: 950 + glassMargin))
    // The same place on another display.
    func over(_ p: CGPoint) -> CGPoint { movedTop(p, MicMove(display: "next"), from: room, to: wide, screen: two) }
    #expect(over(top).x == two.midX && micSpot(over(top), visible: wide) == "top" && micSpot(over(corner), visible: wide) == "bottom left")
}

@Test func theMicIsInTheListOfOpenWindows() {
    let s = testSession(), mic = WindowEntry(app: "moonwalk", title: "your floating mic, top", display: 1)
    s.setOwnFrames([], mic: mic)
    #expect(s.q.sync { s.liveWindowList().first } == mic)
    s.setOwnFrames([])
    #expect(s.q.sync { s.liveWindowList().first } != mic)
}

@Test func theWindowsAtAPointAreNamedDownToTheFirstNormalOne() {
    let window = { (id: Int, owner: String, layer: Int, f: CGRect) -> [String: Any] in
        [kCGWindowNumber as String: id, kCGWindowOwnerName as String: owner, kCGWindowLayer as String: layer, kCGWindowBounds as String: f.dictionaryRepresentation]
    }
    let list = [window(9, "moonwalk", 25, CGRect(x: 0, y: 0, width: 800, height: 600)), window(4, "Safari", 0, CGRect(x: 400, y: 0, width: 400, height: 600)),
                window(7, "Google Chrome", 0, CGRect(x: 0, y: 0, width: 800, height: 600))]
    #expect(windowsAt(CGPoint(x: 100, y: 100), in: list) == "window 9 of moonwalk, layer 25; window 7 of Google Chrome")
    #expect(windowsAt(CGPoint(x: 500, y: 100), in: list) == "window 9 of moonwalk, layer 25; window 4 of Safari")
    #expect(windowsAt(CGPoint(x: 900, y: 100), in: list) == "no window")
}
