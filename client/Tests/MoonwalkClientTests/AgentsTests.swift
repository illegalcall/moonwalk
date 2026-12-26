import AppKit
import Testing
@testable import MoonwalkClient

@MainActor @Test func aReplyListsTheAgentsThatNeedTheUserUntilTheNextReply() {
    let m = IslandModel()
    m.micBlocked = false
    m.state.received("agent.message", agentsReply([("Login", "Which way?", "asks", 40), ("Photos", "PR 41 is ready to merge", "ready", 90)], of: 14, more: 1))
    let agents = m.bubble?.agents
    #expect(agents?.title == "3 of 14 agents need you" && agents?.rows.map(\.name) == ["Login", "Photos"] && agents?.more == 1)
    #expect(m.glassState == .done && m.copyable == nil && m.replyDuration >= 5)
    m.state.received("agent.message", ["text": "It is late."])
    #expect(m.bubble?.agents == nil)
    m.state.received("agent.message", ["text": "None", "agents": ["title": "x", "rows": [["name": "no state"]]]])
    #expect(m.bubble?.agents == nil)
}

@Test func theWaitIsToldInTheLargestUnit() {
    let now = Date()
    let told: [(Double, String)] = [(59, "now"), (60, "1 min"), (3540, "59 min"), (10800, "3 h"), (90000, "1 day"), (176_400, "2 days")]
    for (seconds, text) in told { #expect(waited(since: now.addingTimeInterval(-seconds), now: now) == text) }
}
