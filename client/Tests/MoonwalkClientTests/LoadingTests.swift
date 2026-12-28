import ApplicationServices
import Foundation
import QuartzCore
import Synchronization
import Testing
@testable import MoonwalkClient

private func area(_ n: Int32) -> AXUIElement { AXUIElementCreateApplication(95_000 + n) }
private func page(_ n: Int32, _ url: String, loaded: Bool? = true, busy: Int = 0) -> PageState {
    PageState(area: area(n), url: url, loaded: loaded, busy: busy)
}
private let home = page(1, "http://test/home")

/// Runs the watch over states with their times.
private func watch(_ before: PageState, _ states: [(Double, PageState)]) -> LoadWatch {
    var w = LoadWatch(before: before)
    for (t, s) in states { w.update(s, at: t) }
    return w
}

// The sequences below were recorded from Chrome 159 and WebKit with local test pages.

@Test func aSlowPageLoadsUntilItSaysLoaded() {
    var w = watch(home, [(0.004, home), (0.07, PageState()), (0.096, page(2, "http://test/slowbody", loaded: false))])
    #expect(w.loading && w.finishedAt == nil)
    w.update(page(2, "http://test/slowbody"), at: 3.03)
    #expect(!w.loading && w.finishedAt == 3.03)
    w.update(page(2, "http://test/slowbody"), at: 4)
    #expect(w.finishedAt == 3.03, "the first time it was loaded")
}

@Test func aFastPageAndAReloadCountAsLoaded() {
    #expect(watch(home, [(0.04, page(2, "http://test/fast"))]).finishedAt == 0.04)
    #expect(watch(home, [(0.04, page(2, "http://test/home"))]).finishedAt == 0.04)
}

@Test func aSecondNavigationStartsAgain() {
    let w = watch(home, [(0.1, page(2, "http://test/login")), (0.5, page(3, "http://test/app", loaded: false))])
    #expect(w.loading)
}

@Test func withoutASignalNothingIsLoadingOrFinished() {
    // The server has not answered: the old page still says loaded.
    for states in [[(3.0, home)], [(0.002, page(1, "http://test/spa/next"))], [(1.0, PageState())]] {
        let w = watch(home, states)
        #expect(!w.started && w.finishedAt == nil)
    }
    // An app that does not report loading, and a new tab whose page has not arrived.
    #expect(!watch(page(1, "a", loaded: nil), [(1, page(2, "b", loaded: nil))]).started)
    #expect(watch(home, [(0.1, page(2, "about:blank"))]).finishedAt == nil)
    // The page was already loading before the step.
    let slow = page(1, "http://test/hang", loaded: false)
    #expect(!watch(slow, [(1, slow)]).started)
}

@Test func aSpinnerInAnyAppIsALoad() {
    let idle = PageState(), busy = PageState(busy: 1)
    #expect(watch(idle, [(0.02, busy)]).loading)
    #expect(watch(idle, [(0.02, busy), (2.0, idle)]).finishedAt == 2.0)
    #expect(!watch(busy, [(0.02, busy)]).started, "it was there before the step")
}

@Test func navigationIsExpectedFromTheAction() throws {
    func opens(_ json: String, link: String? = nil, addressField: Bool = false, browser: Bool = true, page: PageState = home) throws -> Bool {
        opensPage(try JSONDecoder().decode(Command.self, from: Data(json.utf8)), page: page, link: link.flatMap(URL.init(string:)),
                  browser: browser, addressField: addressField)
    }
    #expect(try opens(#"{"id":"c","action":"open_url","url":"https://example.com"}"#))
    #expect(try !opens(#"{"id":"c","action":"open_url","url":"mailto:a@example.com"}"#))
    #expect(try opens(#"{"id":"c","action":"shortcut","name":"reload"}"#))
    #expect(try !opens(#"{"id":"c","action":"shortcut","name":"copy"}"#))
    #expect(try !opens(#"{"id":"c","action":"shortcut","name":"back"}"#, browser: false), "Finder, or an app that shows web pages")
    #expect(try opens(#"{"id":"c","action":"key","keys":["return"]}"#, addressField: true))
    #expect(try !opens(#"{"id":"c","action":"key","keys":["return"]}"#))
    #expect(try !opens(#"{"id":"c","action":"key","keys":["return"]}"#, addressField: true, browser: false), "the search field of a mail app")
    #expect(try !opens(#"{"id":"c","action":"key","keys":["down"]}"#, addressField: true))
    let click = #"{"id":"c","action":"click","target":"e1"}"#
    #expect(try opens(click, link: "http://test/slow"))
    #expect(try !opens(click, link: "http://test/home#part") && !opens(click, link: "javascript:void(0)") && !opens(click))
}

@Test func settleHasNoFixedMinimumWhereTheStepNeedsNone() {
    #expect(settled(elapsed: 0, axChanged: true, frameChanged: true, sinceAX: 0.1, minimum: 0))
    #expect(!settled(elapsed: 0.3, axChanged: false, frameChanged: true, sinceAX: 1, sinceFrame: 0.3))
    #expect(settled(elapsed: 0.5, axChanged: false, frameChanged: true, sinceAX: 1, sinceFrame: 0.4), "only pixels changed, then quiet")
    #expect(settled(elapsed: 0.5, axChanged: true, frameChanged: false, sinceAX: 0.4, sinceFrame: 1), "only the tree changed, then quiet")
    #expect(!settled(elapsed: 1.4, axChanged: false, frameChanged: false, sinceAX: 9, sinceFrame: 9), "nothing happened yet")
}

/// A session that runs `wait` steps while `page` changes as given: (seconds after the start, state).
private func loadingSession(_ states: [(Double, PageState)]) -> Session {
    let s = planSession(), start = Mutex<CFTimeInterval?>(nil)
    s.pageReader = {
        let t0 = start.withLock { t in t = t ?? CACurrentMediaTime(); return t! }
        return states.last { $0.0 <= CACurrentMediaTime() - t0 }?.1 ?? home
    }
    return s
}

private func loadState(_ m: [String: Any]) -> String? { (m["load"] as? [String: Any])?["state"] as? String }
private func loadMs(_ m: [String: Any]) -> Int { (m["load"] as? [String: Any])?["ms"] as? Int ?? -1 }

private func run(_ s: Session, _ step: String, until type: String) async throws -> (message: [String: Any], seconds: Double) {
    let t = CACurrentMediaTime()
    deliver(s, #"{"type":"computer.plan","plan_id":"p1","steps":[\#(step)]}"#)
    let m = try await waitSent(s) { $0.contains { $0["type"] as? String == type } }
    return (try #require(m.first { $0["type"] as? String == type }), CACurrentMediaTime() - t)
}

/// One at a time, since each measures times and many at once slow down the other tests that do.
@Suite(.serialized) struct LoadingTests {
    @Test func aStepReturnsOnceThePageHasLoaded() async throws {
        let s = loadingSession([(0.02, page(2, "http://test/slow", loaded: false)), (0.8, page(2, "http://test/slow"))])
        s.q.sync { s.loadLimit = 60 }  // so that only the loaded page ends the step
        let (m, seconds) = try await run(s, #"{"id":"c1","action":"wait","ms":50}"#, until: "plan.step_result")
        #expect(seconds >= 0.8 && loadState(m) == "done", "\(seconds) s \(m)")
        #expect(loadMs(m) >= 650 && m["settle_ms"] as! Int >= loadMs(m), "the load is part of the settle time")
    }

    @Test(.inTime) func aStepReturnsSoonAfterThePageHasLoaded() async throws {
        let s = loadingSession([(0.02, page(2, "http://test/slow", loaded: false)), (0.8, page(2, "http://test/slow"))])
        let (m, seconds) = try await run(s, #"{"id":"c1","action":"wait","ms":50}"#, until: "plan.step_result")
        #expect((0.8..<1.6).contains(seconds), "took \(seconds) s")
        #expect(loadState(m) == "done" && (650..<1200).contains(loadMs(m)), "\(m)")
        #expect(m["settle_ms"] as! Int >= loadMs(m), "the load is part of the settle time")
        #expect((m["check_ms"] as! Int) < 100)
    }

    @Test func aPageThatNeverLoadsStopsAtTheLimit() async throws {
        let s = loadingSession([(0.02, page(2, "http://test/hang", loaded: false))])
        s.q.sync { s.loadLimit = 0.6 }
        let (m, seconds) = try await run(s, #"{"id":"c1","action":"wait","ms":50}"#, until: "plan.step_result")
        #expect((0.6..<1.4).contains(seconds) && loadState(m) == "loading" && loadMs(m) >= 600, "\(seconds) s \(m)")
    }

    @Test func aPassedCheckDoesNotWaitForTheRestOfTheLoad() async throws {
        let s = loadingSession([(0.02, page(2, "http://test/hang", loaded: false))])
        // The element the check asks for arrives after the action.
        s.q.asyncAfter(deadline: .now() + 0.3) {
            s.ax.q.sync { _ = s.ax.state.update([(area(9), node("AXButton", "Ready"))]) }
            s.axActivity()
        }
        let (m, seconds) = try await run(s, #"{"id":"c1","action":"wait","ms":50,"check":{"appears":{"name":"Ready"}}}"#, until: "plan.step_result")
        #expect((0.55..<1.4).contains(seconds), "took \(seconds) s")
        #expect(m["load"] == nil, "loading would tell the planner that the limit ran out")
    }

    @Test func aFailedCheckEndsOnceTheLoadedPageIsQuiet() async throws {
        let s = loadingSession([(0.02, page(2, "http://test/slow", loaded: false)), (0.4, page(2, "http://test/slow"))])
        let (m, seconds) = try await run(s, #"{"id":"c1","action":"wait","ms":50,"check":{"window_title_contains":"Other"},"timeout_ms":5000}"#,
                                         until: "plan.check_failed")
        #expect((1.3..<2.6).contains(seconds), "took \(seconds) s")
        #expect(m["early"] as? Bool == true && loadState(m) == "done" && m["check_ms"] is Int && m["settle_ms"] as! Int >= loadMs(m))
        #expect((m["observed"] as? [String: Any])?["url"] as? String == "http://test/slow")
    }

    @Test func anUntitledPageAtTheAskedAddressPassesATitleCheck() async throws {
        for (address, ok) in [("https://test/my-report/", true), ("https://test/other/my-report", false)] {
            let s = loadingSession([(0.02, page(2, address))])
            s.perform = { _ in }
            let (m, _) = try await run(s, #"{"id":"c1","action":"open_url","url":"http://test/my-report","check":{"window_title_contains":"My-report"},"timeout_ms":5000}"#,
                                       until: ok ? "plan.step_result" : "plan.check_failed")
            #expect(m["ok"] as? Bool == (ok ? true : nil), "\(m)")
        }
    }

    @Test func onlyTheAskedAddressCountsForATitle() {
        let file = FileManager.default.temporaryDirectory.appending(path: "a b \(UUID()).pdf")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: file) }
        func title(_ window: String, _ page: String, _ asked: String?) -> String {
            Screen(app: "", window: window, elements: [], value: { _ in nil }, focused: { nil }).titled(by: page, asked: asked).window
        }
        #expect(title("about:blank", file.absoluteString, file.path).contains(file.lastPathComponent))
        #expect(title("Scan 12", file.absoluteString, file.absoluteString).contains(file.lastPathComponent))
        #expect(title("Scan 12", file.absoluteString, "/tmp/a b.pdf") == "Scan 12")
        #expect(title("", "file:///tmp/missing.pdf", "/tmp/missing.pdf").isEmpty)
        #expect(title("", "https://example.com/cart/", "example.com/cart").contains("example.com/cart"))
        #expect(title("Not found", "https://example.com/cart", "https://example.com/cart") == "Not found")
        for asked in ["https://example.com/cart?id=1", "https://example.org/cart", "https://example.com", "cart", "", nil] {
            #expect(title("", "https://example.com/cart", asked).isEmpty, "\(asked ?? "nil")")
        }
    }

    @Test func aFailedCheckWithoutALoadingSignalKeepsItsTimeout() async throws {
        let s = loadingSession([])
        let (m, seconds) = try await run(s, #"{"id":"c1","action":"wait","ms":0,"check":{"window_title_contains":"Other"},"timeout_ms":1800}"#,
                                         until: "plan.check_failed")
        #expect(seconds >= 1.8 && m["early"] == nil && m["load"] == nil, "\(seconds) s \(m)")
    }

    @Test func aContentCheckKeepsItsTimeoutAfterTheLoad() async throws {
        // The page fetches its content later and shows nothing until then.
        let s = loadingSession([(0.02, page(2, "http://test/xhr"))])
        s.q.asyncAfter(deadline: .now() + 2.2) {
            s.ax.q.sync { _ = s.ax.state.update([(area(9), node("AXStaticText", "Results"))]) }
            s.axActivity()
        }
        let (m, _) = try await run(s, #"{"id":"c1","action":"wait","ms":50,"check":{"appears":{"name":"Results"}},"timeout_ms":4000}"#,
                                   until: "plan.step_result")
        #expect(m["ok"] as? Bool == true)
    }

    @Test func onlyTitleAndAppChecksAreOverAfterALoad() throws {
        let s = Screen(app: "Google Chrome", window: "Not found", elements: [], value: { _ in nil }, focused: { nil })
        func over(_ json: String) throws -> Bool { try check(json)!.isOverAfterLoad(s) }
        #expect(try over(#"{"window_title_contains":"Cart"}"#) && over(#"{"frontmost_app":"Safari"}"#))
        #expect(try !over(#"{"appears":{"name":"Cart"}}"#) && !over(#"{"disappears":{"name":"Cart"}}"#) && !over(#"{"contains":"x"}"#))
        #expect(try over(#"{"all":[{"window_title_contains":"Cart"},{"appears":{"name":"Pay"}}]}"#))
        #expect(try !over(#"{"any":[{"window_title_contains":"Cart"},{"appears":{"name":"Pay"}}]}"#), "the element may still come")
    }

    @Test func aStepThatOpensNothingEndsSoon() async throws {
        let s = loadingSession([])
        s.q.sync {
            s.planRuns = 1
            s.busy = true
            s.plan = Session.PlanRun(id: "p1", steps: [try! Step(["id": "c1", "action": "wait", "ms": 0])], next: 1, run: 1)
            let start = CACurrentMediaTime()
            (s.plan!.actedAt, s.plan!.opensPage, s.plan!.load) = (start, true, LoadWatch(before: home))
            s.settle(1, since: start, ax: s.axUpdates, frame: s.frames, still: true)
        }
        let m = try await waitSent(s) { $0.contains { $0["type"] as? String == "plan.step_result" } }[0]
        #expect((1450..<1800).contains(m["settle_ms"] as! Int + (m["check_ms"] as! Int)) && m["load"] == nil, "\(m)")
    }

    // Calculator names its result "fifteen point five five two" and has the digits as the value.
    @Test func aTextMatchesByItsValueToo() {
        let digits = Selector(role: "AXStaticText", name: "15.552")
        var display = node("AXStaticText", "fifteen point five five two")
        #expect(!digits.matches(display))
        display.value = .string("15.552")
        #expect(digits.matches(display) && Selector(role: nil, name: "fifteen").matches(display))
        var field = node("AXTextField", "Search")
        field.value = .string("15.552")
        #expect(!Selector(role: nil, name: "15.552").matches(field), "a field's text is read with value_of")
    }

    // A save panel's name field is named after its text, so typing renames it.
    @Test func valueOfFollowsAFieldThatTheStepRenamed() async throws {
        nonisolated(unsafe) let field = area(20)
        let text = Mutex("Untitled")
        let s = loadingSession([])
        s.ax.q.sync { _ = s.ax.state.update([(field, node("AXTextField", "Untitled"))]) }
        s.valueReader = { CFEqual($0, field) ? text.withLock { $0 } : nil }
        s.q.asyncAfter(deadline: .now() + 0.05) {
            text.withLock { $0 = "total" }
            s.ax.q.sync { _ = s.ax.state.update([(field, node("AXTextField", "total"))]) }
        }
        let (m, _) = try await run(s, #"{"id":"c1","action":"wait","ms":100,"check":{"value_of":{"role":"AXTextField","name":"Untitled"},"contains":"total"},"timeout_ms":500}"#,
                                   until: "plan.step_result")
        #expect(m["ok"] as? Bool == true)
    }

    // Chrome enables Stop about 1 s after a navigation starts, also while the server has not answered.
    @Test func anEnabledStopCommandKeepsTheStepWaiting() async throws {
        for (before, range, state) in [(false, 2150..<2700, "loading"), (true, 1450..<1800, nil)] as [(Bool, Range<Int>, String?)] {
            let s = loadingSession([])
            s.stopReader = { true }
            s.q.sync {
                s.loadLimit = 2.2
                s.planRuns = 1
                s.busy = true
                s.plan = Session.PlanRun(id: "p1", steps: [try! Step(["id": "c1", "action": "wait", "ms": 0])], next: 1, run: 1)
                let start = CACurrentMediaTime()
                (s.plan!.actedAt, s.plan!.opensPage, s.plan!.load) = (start, true, LoadWatch(before: home))
                s.plan!.stopBefore = before  // Safari's Stop is always enabled, so it says nothing there
                s.settle(1, since: start, ax: s.axUpdates, frame: s.frames, still: true)
            }
            let m = try await waitSent(s) { $0.contains { $0["type"] as? String == "plan.step_result" } }[0]
            // The time after the last look at the page counts as checking, and is long on a busy Mac.
            let settle = m["settle_ms"] as! Int, check = m["check_ms"] as! Int
            #expect(range.contains(settle + check) && settle > check && loadState(m) == state, "\(m)")
        }
    }

    /// Reading the page asks the app, which can take long: a group of timed steps reads it only after the last action.
    @Test func timedStepsDoNotReadThePageBeforeTheyAct() async throws {
        let when = #"{"id":"w","action":"when","seen":{"appears":{"name":"Send"}},"ms":3000}"#
        func click(_ id: Int, _ more: String) -> String { #"{"id":"c\#(id)","action":"click","x":10,"y":10\#(more)}"# }
        for (steps, timed) in [([click(1, #","at_ms":0"#), click(2, #","at_ms":150"#)], true), ([when, click(1, ""), click(2, #","at_ms":100"#)], true),
                               ([click(1, "")], false)] {
            let s = planSession(), order = Log<String>()
            s.pageReader = { order.add("read"); return home }
            s.perform = { _ in order.add("click") }
            deliver(s, #"{"type":"computer.plan","plan_id":"p1","steps":[\#(steps.joined(separator: ","))]}"#)
            let m = try await waitSent(s) { $0.contains { ["plan.completed", "plan.check_failed"].contains($0["type"] as? String) } }
            #expect(m.last?["type"] as? String == "plan.completed")
            #expect(order.all.first == (timed ? "click" : "read") && order.all.last == "read", "\(order.all)")
            #expect(order.all.lastIndex(of: "click")! < order.all.count - 1 && (!timed || Array(order.all.prefix(2)) == ["click", "click"]))
            #expect(m.allSatisfy { $0["load"] == nil })
        }
    }

    /// Waiting for a page would start the next step late, and a `when` step could miss what it is for.
    @Test(arguments: [#"{"id":"c2","action":"when","seen":{"appears":{"name":"Send"}},"ms":3000}"#, #"{"id":"c2","action":"click","x":10,"y":10,"at_ms":0}"#])
    func aStepBeforeATimedOneDoesNotWaitForAPage(next: String) async throws {
        let s = loadingSession([(0.02, page(1, "http://test/home", busy: 1))])  // a spinner that stays
        s.perform = { _ in s.q.async { (s.frames, s.axUpdates) = (s.frames + 1, s.axUpdates + 1) } }
        let (m, seconds) = try await run(s, #"{"id":"c1","action":"click","x":10,"y":10},\#(next)"#, until: "plan.completed")
        #expect(seconds < 1.2, "took \(seconds) s")
        #expect(m["type"] as? String == "plan.completed")
    }
}
