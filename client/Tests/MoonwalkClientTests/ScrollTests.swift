import ApplicationServices
import CoreVideo
import QuartzCore
import Synchronization
import Testing
@testable import MoonwalkClient

private let area = CGRect(x: 0, y: 0, width: 1200, height: 960)

/// Three rows that a scroll of `dy` moves up by `moved` points.
private func trace(_ dy: CGFloat, picture: Bool = true) -> ScrollTrace {
    let rows = (0..<3).map { (AXUIElementCreateApplication(pid_t(91_000 + $0)), CGRect(x: 0, y: 100 * CGFloat($0), width: 200, height: 20)) }
    return ScrollTrace(places: rows, picture: picture ? glance(0) : nil, area: area, dx: 0, dy: dy)
}

private func glance(_ changed: Int) -> Glance {
    var cells = [UInt8](repeating: 200, count: 100 * 80 * 3)
    for i in 0..<changed { cells[i] = 20 }
    return Glance(t: Double(changed + 1), cells: cells)
}

private func glances(_ changed: Int) -> Glances {
    var g = Glances(bounds: area)
    _ = g.add(glance(0))
    if changed > 0 { _ = g.add(glance(changed)) }
    return g
}

private func share(_ t: ScrollTrace, moved: [CGFloat?], changed: Int = 0) -> Double? {
    t.share(glances(changed)) { e in
        let i = t.places.firstIndex { CFEqual($0.0, e) }!
        return moved[i].map { t.places[i].1.offsetBy(dx: 0, dy: -$0) }
    }
}

@Test func aScrollIsMeasuredByWhatMoved() {
    #expect(share(trace(300), moved: [300, 300, 300], changed: 500) == 1)
    #expect(share(trace(300), moved: [0, 300, 300], changed: 500) == 1, "a header stays")
    #expect(share(trace(2000), moved: [320, 320, 320], changed: 500) == 0.16)
    #expect(share(trace(-400), moved: [-100, -100, -100], changed: 500) == 0.25)
}

@Test func nothingMovedOnlyWhenThePictureSaysSoToo() {
    #expect(share(trace(300), moved: [0, 0, 0]) == 0)
    #expect(share(trace(300), moved: [0, 0, 0], changed: 20) == 0, "a spinner turns")
    #expect(share(trace(300), moved: [0, 0, 0], changed: 2000) == nil, "a map moves and its buttons stay")
    #expect(share(trace(300, picture: false), moved: [0, 0, 0]) == nil, "no pictures")
    #expect(share(trace(300), moved: [nil, nil, nil], changed: 2000) == nil, "the rows were replaced")
    #expect(share(trace(300), moved: [-40, -40, -40], changed: 500) == nil, "something came in above")
}

/// Runs a scroll of 300 whose rows move by `moved` points, and gives its result.
private func scroll(moved: CGFloat, page: PageState = PageState(), check: String = "null", until: String = "plan.step_result") async throws -> [String: Any] {
    let s = planSession(names: ["One", "Two"]), acted = Mutex(false)
    s.pageReader = { page }
    s.perform = { _ in acted.withLock { $0 = true } }
    s.frameReader = { _ in CGRect(x: 0, y: acted.withLock { $0 } ? 400 - moved : 400, width: 100, height: 20) }
    s.q.sync { (s.captureWanted, s.glances) = (true, glances(0)) }
    deliver(s, #"{"type":"computer.plan","plan_id":"p1","steps":[{"id":"c1","action":"scroll","x":50,"y":50,"dx":0,"dy":300,"timeout_ms":300,"check":\#(check)}]}"#)
    return try #require(try await waitSent(s) { $0.contains { $0["type"] as? String == until } }.first { $0["type"] as? String == until })
}

@Test func aScrollStepSaysWhetherItMoved() async throws {
    let web = PageState(area: AXUIElementCreateApplication(92_000), url: "http://test/list", loaded: true)
    let full = try await scroll(moved: 300)
    #expect(full["ok"] as? Bool == true && full["detail"] == nil, "a normal scroll needs no words: \(full)")
    let end = try #require(try await scroll(moved: 60)["detail"] as? String)
    #expect(end.contains("20%") && end.contains("end"), "\(end)")
    let lagging = try await scroll(moved: 60, page: web)
    #expect(lagging["detail"] == nil, "Chrome reports places late, so a part of the way says nothing: \(lagging)")
    let still = try await scroll(moved: 0, page: web), said = try #require(still["detail"] as? String)
    #expect(still["ok"] as? Bool == true && said.contains("nothing moved") && said.contains("loading") && said.contains(#"["cmd","="]"#) && said.contains(#"["cmd","0"]"#), "\(said)")
    let app = try #require(try await scroll(moved: 0)["detail"] as? String)
    #expect(app.contains("nothing moved") && !app.contains("cmd"), "page zoom is for web pages: \(app)")
    var busy = web
    busy.busy = 1
    let loading = try #require(try await scroll(moved: 0, page: busy)["detail"] as? String)
    #expect(loading.contains("still loading") && !loading.contains("cmd"), "\(loading)")
    let failed = try await scroll(moved: 0, check: #"{"appears":{"name":"Three"}}"#, until: "plan.check_failed")
    #expect((failed["detail"] as? String)?.contains("nothing moved") == true, "\(failed)")
}

@Test func aScrollIsComparedWithTheNewestPicture() {
    let s = planSession()
    s.q.sync {
        (s.captureWanted, s.glances) = (true, glances(0))
        s.glances.bounds = s.displays()[0].bounds
        // The screen changed while no plan ran, so that picture was not noted.
        var b: CVPixelBuffer?
        CVPixelBufferCreate(nil, 1200, 960, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, nil, &b)
        s.lastFrame = (b!, s.displays()[0].id, 5)
        s.lastRealFrameAt = 5
        s.plan = Session.PlanRun(id: "p1", steps: [], next: 0, run: 1)
        s.traceScroll(0, 300, at: CGPoint(x: 50, y: 50))
        #expect(s.plan?.scroll?.picture?.t == 5)
        s.plan = nil
    }
}

@Test func pageZoomKeysAreReadFromTheMenus() {
    // As Chrome and Safari list Zoom In.
    #expect(menuItemKeys(char: "+", virtualKey: nil, modifiers: 0) == ["cmd", "="])
}

@Test func aScrollMovesInSmallStepsWithASoftStartAndEnd() {
    for (dx, dy) in [(0, 300), (0, -2000), (7, -120), (-40, 3), (0, 1), (Int32.max, Int32.min)] as [(Int32, Int32)] {
        var sent: [(x: Int32, y: Int32)] = []
        let start = CACurrentMediaTime()
        #expect(smoothScroll(dx, dy, interrupted: { false }) { sent.append(($0, $1)) })
        #expect(sent.reduce(0) { $0 + Int($1.x) } == Int(dx) && sent.reduce(0) { $0 + Int($1.y) } == Int(dy), "the whole way: \(dx), \(dy)")
        #expect(CACurrentMediaTime() - start >= scrollSeconds(dx, dy) - 0.01 || sent.count == 1)
    }
    #expect(scrollSeconds(0, 60) < 0.07 && scrollSeconds(0, 5000) == 0.09)
    var ways: [Int32] = []
    _ = smoothScroll(0, 900, interrupted: { false }) { ways.append($1) }
    let most = ways.max()!
    #expect(ways.count < 6 || ways.first! < most / 2 && ways.last! < most / 2, "\(ways)")  // fewer on a busy Mac
}

@Test func aStoppedScrollSendsNothingMore() {
    var sent: [Int32] = [], whole = true
    // On a busy Mac the first step can be the whole way: then there was nothing to stop.
    for _ in 0..<20 where sent.isEmpty || sent == [900] {
        sent = []
        whole = smoothScroll(0, 900, interrupted: { sent.count == 1 }) { sent.append($1) }
    }
    #expect(!whole && sent.count == 1 && sent[0] < 900, "\(sent)")
}

@Test func aWheelEventScrollsAtItsPoint() throws {
    let e = try #require(wheelEvent(3, -40, at: CGPoint(x: 120, y: 80)))
    #expect(e.location == CGPoint(x: 120, y: 80))
    #expect(e.getIntegerValueField(.scrollWheelEventPointDeltaAxis1) == 40 && e.getIntegerValueField(.scrollWheelEventPointDeltaAxis2) == -3)
}
