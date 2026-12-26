import Foundation
import Testing
@testable import MoonwalkClient

/// Waits for a change that comes by time; the main thread can be busy with other tests.
@MainActor private func soon(_ done: () -> Bool) async throws {
    for _ in 0..<600 where !done() { try await Task.sleep(for: .milliseconds(50)) }
}

private func does(_ kind: String, _ text: String) -> [String: Any] { ["kind": kind, "text": text] }

@Test func anActivityIsReadFromTheStatus() {
    #expect(Activity(does("search", "Searching for speed of sound")) == Activity(kind: .search, text: "Searching for speed of sound"))
    #expect(Activity(does("juggle", "Juggling"))?.kind == .work, "a kind this build does not know")
    #expect(Activity(does("read", " ")) == nil && Activity(nil) == nil)
    var s = LauncherState()
    s.received("agent.status", ["phase": "acting", "goal": "a", "activity": does("click", "Clicking Send")])
    #expect(s.activity?.text == "Clicking Send")
    s.received("agent.status", ["phase": "held"])
    #expect(s.activity?.text == "Clicking Send")
    s.received("agent.status", ["phase": "planning", "goal": "b"])
    #expect(s.activity == nil, "the next request starts without the last one's line")
    s.received("agent.status", ["phase": "acting", "activity": does("type", "Typing")])
    s.received("agent.status", ["phase": "done"])
    #expect(s.activity == nil)
}

@Test func aLineStaysASecondAndAShortStepDoesNotChangeIt() {
    let t = Date(timeIntervalSince1970: 0)
    func act(_ text: String) -> Activity { Activity(kind: .work, text: text) }
    var line = CalmLine()
    line.begin(at: t)
    line.take(act("a"), at: t + 0.1)
    #expect(line.shown == nil && line.waits && line.due == t + 1.2, "the words of the request stay first")
    line.take(nil, at: t + 1.2)
    #expect(line.shown == act("a") && !line.waits)
    line.take(act("b"), at: t + 1.3)
    #expect(line.due == t + 2.2, "a stays for a second")
    line.take(act("c"), at: t + 1.9)
    line.take(act("c"), at: t + 2.3)
    #expect(line.shown == act("a") && line.due == t + 2.6, "b was short, c is new")
    line.take(nil, at: t + 2.6)
    #expect(line.shown == act("c"))
    line.take(act("d"), at: t + 9)
    #expect(line.shown == act("c") && line.due == t + 9.7)
    line.take(act("c"), at: t + 9.5)
    #expect(!line.waits, "d was short")
}

@MainActor @Test func theGlassShowsTheRequestThenWhatRunsAtOneSize() async throws {
    let m = IslandModel()
    m.micBlocked = false
    m.state.status = .connected
    m.state.received("agent.status", ["phase": "planning", "goal": "What does Wikipedia say?", "activity": does("think", "Thinking")])
    #expect(m.glassState == .heard && m.activity == nil)
    m.state.received("agent.status", ["phase": "acting", "activity": does("open", "Opening wikipedia.org"), "step_index": 1, "step_count": 2,
                                      "steps": [["label": "Open wikipedia.org", "status": "running"], ["label": "Read the page", "status": "pending"]]])
    #expect(m.glassState == .heard, "the request can still be read")
    try await soon { m.activity != nil }
    #expect(m.glassState == .working && m.stepTitle == "Opening wikipedia.org" && m.activity?.kind == .open)
    #expect(m.stepDetail == nil, "no count in the closed capsule")
    let width = m.glassWidth
    m.state.received("agent.status", ["phase": "acting", "activity": does("read", "Reading the page")])
    try await soon { m.activity?.kind == .read }
    #expect(m.stepTitle == "Reading the page" && m.glassWidth == width)
    m.stepsOpen = true
    #expect(m.glassState == .steps && m.stepDetail == "Step 1 of 2" && m.glassWidth == width)
    m.state.received("agent.status", ["phase": "done"])
    #expect(m.activity == nil && !m.stepsOpen && m.glassState == .ready)
}

@MainActor @Test func aQuickTaskShowsNoLine() async throws {
    let m = IslandModel()
    m.state.status = .connected
    m.state.received("agent.status", ["phase": "acting", "goal": "Open Notes", "activity": does("open", "Opening Notes")])
    try await Task.sleep(for: .milliseconds(400))
    m.state.received("agent.status", ["phase": "done"])
    try await Task.sleep(for: .milliseconds(1100))
    #expect(m.activity == nil && m.glassState == .ready)
}

@MainActor @Test func wordsThatMayBeForSomeoneElseShowDotsAndNoWords() async throws {
    let m = IslandModel()
    m.micBlocked = false
    (m.state.status, m.state.mic) = (.connected, true)
    m.state.received("transcript.final", ["text": ""])
    m.state.received("agent.status", ["phase": "planning", "activity": does("think", "Thinking")])
    #expect(m.glassState == .listening && !m.waitingDots)
    let width = m.glassWidth
    try await soon { m.waitingDots }
    #expect(m.waitingDots && m.glassState == .listening && m.glassWidth == width && m.activity == nil)
    m.state.received("transcript.partial", ["text": ""])
    #expect(!m.waitingDots, "the wave is back when the user speaks on")
    m.state.received("transcript.final", ["text": ""])
    try await soon { m.waitingDots }
    #expect(m.waitingDots)
    m.state.received("transcript.dropped", ["reason": "not_directed"])
    m.state.received("agent.status", ["phase": "listening"])
    #expect(!m.waitingDots && m.glassState == .listening && m.glassWidth == width)
}
