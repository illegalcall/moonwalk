import ApplicationServices
import Foundation
import Synchronization
import Testing
@testable import MoonwalkClient

@Test func snapshotsPreserveSurvivorsAndNeverReuseRemovedIDs() async throws {
    struct State: @unchecked Sendable {
        let window = AXUIElementCreateApplication(91_000)
        let first = AXUIElementCreateApplication(91_001)
        let survivor = AXUIElementCreateApplication(91_002)
        let replacement = AXUIElementCreateApplication(91_003)
        var next = false
    }
    let data = Mutex(State())
    let messages = Mutex<[String]>([])
    let tracker = AXTracker(app: { FocusedApp(pid: 91_000, name: "Test") }, reader: { _, _ in
        data.withLock { s in
            AXWindowSnapshot(window: s.window, title: s.next ? "Updated" : "Original", elements: s.next
                ? [(s.survivor, node("AXButton", "Keep")), (s.replacement, node("AXButton", "Other"))]
                : [(s.first, node("AXLink", "Video")), (s.survivor, node("AXButton", "Keep"))])
        }
    }, elementReader: { ref in
        data.withLock { s in
            if ref == s.survivor { return node("AXButton", "Keep") }
            if ref == s.replacement && s.next { return node("AXButton", "Other") }
            return nil
        }
    }) { m in messages.withLock { $0.append(m) } }
    tracker.snapshotNow()
    let first = data.withLock { $0.first }
    let survivor = data.withLock { $0.survivor }
    let replacement = data.withLock { $0.replacement }
    let ids = tracker.q.sync { (tracker.state.ids[first]!, tracker.state.ids[survivor]!) }
    data.withLock { $0.next = true }
    tracker.snapshotNow()
    let current = tracker.q.sync { tracker.state }
    #expect(current.find(.id(ids.0)) == .notFound)
    #expect(current.find(.id(ids.1)) == .id(ids.1))
    #expect(current.ids[replacement] != ids.0)
    #expect(current.ids[survivor] == ids.1)
    if case .found(let resolved) = tracker.resolve(.id(ids.1)) {
        #expect(resolved.node.name == "Keep")
    } else { Issue.record("surviving element stopped resolving") }
    let session = planSession(live: false)
    session.ax = tracker
    deliver(session, "{\"type\":\"computer.commands\",\"commands\":[{\"id\":\"old\",\"action\":\"click\",\"target\":\"\(ids.0)\",\"x\":5,\"y\":5}]}")
    let replies = try await waitSent(session) { $0.contains { $0["id"] as? String == "old" } }
    #expect(replies.first { $0["id"] as? String == "old" }?["reason"] as? String == "target_not_found")
    let last = try! JSONSerialization.jsonObject(with: Data(messages.withLock { $0.last! }.utf8)) as! [String: Any]
    #expect((last["elements"] as! [[String: Any]]).count == 2)
    tracker.setPaused(true, sync: true)
    tracker.setPaused(false, sync: true)
    let gone = tracker.q.sync { tracker.state.find(.id(ids.0)) }
    #expect(gone == .notFound)
}

@Test func reusedNodeWithNewMeaningInvalidatesItsOldID() {
    var state = AXState<String>()
    _ = state.update([("same", node("AXSlider", "Seek slider"))])
    _ = state.update([("same", node("AXButton", "Pause"))])
    #expect(state.find(.id("e1")) == .notFound)
    let button = state.order[0]
    _ = state.update([("same", node("AXButton", "Different action"))])
    #expect(state.find(.id(button)) == .notFound)
}

@Test func harmlessCounterChangesKeepTheElementID() {
    var state = AXState<String>()
    _ = state.update([("same", node("AXButton", "Inbox (3)"))])
    _ = state.update([("same", node("AXButton", "Inbox (4)"))])
    #expect(state.find(.id("e1")) == .id("e1"))
}

@Test func aWindowThatComesBackKeepsItsIDs() {
    var state = AXState<String>()
    let page = [("a", node("AXButton", "Next")), ("b", node("AXButton", "Next")), ("c", node("AXTextField", ""))]
    _ = state.update(page, in: ["window", "page"])
    let dialog = state.update([("ok", node("AXButton", "OK")), ("next", node("AXButton", "Next"))], in: ["dialog"])
    #expect(dialog.added == ["e4", "e5"] && state.find(.id("e1")) == .notFound, "never an element of another window")
    #expect(state.update(page, in: ["window", "page"]).added == ["e1", "e2", "e3"])
}

@Test func anElementBuiltAgainKeepsItsIDOnlyWhenNoneIsAlike() {
    func after(_ first: [(String, AXNode)], _ second: [(String, AXNode)], in place: [String] = ["window", "page"]) -> AXState<String> {
        var state = AXState<String>()
        _ = state.update(first, in: ["window", "page"])
        _ = state.update(second, in: place)
        return state
    }
    let send = node("AXButton", "Send")
    #expect(after([("a", send)], [("b", send)]).ids["b"] == "e1")
    #expect(after([("a", send)], [("b", send), ("c", send)]).find(.id("e1")) == .notFound, "two now")
    #expect(after([("a", send), ("c", send)], [("b", send)]).find(.id("e1")) == .notFound, "two before")
    #expect(after([("a", send)], [("b", node("AXButton", "Send all"))]).find(.id("e1")) == .notFound)
    #expect(after([("a", send)], [("b", node("AXLink", "Send"))]).find(.id("e1")) == .notFound)
    #expect(after([("a", node("AXButton", ""))], [("b", node("AXButton", ""))]).find(.id("e1")) == .notFound)
    #expect(after([("a", send)], [("b", send)], in: ["window", "next page"]).find(.id("e1")) == .notFound)
    let name = node("AXTextField", "Name")
    #expect(after([("a", name)], [("b", name)]).find(.id("e1")) == .notFound, "it can be the name of another person")
    let secret = node("AXSecureTextField", "Password")
    #expect(after([("a", secret)], [("b", secret)]).find(.id("e1")) == .notFound)
    var state = after([("a", name)], [])
    #expect(state.update([("a", name)], in: ["window", "page"]).added == ["e1"], "the same field")
}

@Test func liveRepurposedElementDoesNotResolveUnderItsOldID() {
    for replacement in [node("AXButton", "Pause"), node("AXSlider", "Volume")] {
        let ref = AXUIElementCreateApplication(91_100)
        let old = node("AXSlider", "Seek slider")
        let live = Mutex(old)
        let tracker = AXTracker(elementReader: { _ in live.withLock { $0 } }) { _ in }
        tracker.q.sync { _ = tracker.state.update([(ref, old)]) }
        live.withLock { $0 = replacement }
        if case .found = tracker.resolve(.id("e1")) { Issue.record("stale id resolved to a repurposed element") }
        live.withLock { $0 = old }
        if case .found = tracker.resolve(.id("e1")) { Issue.record("retired id resolved again") }
    }
}

@Test func liveCounterAndValueChangesStillResolve() {
    let ref = AXUIElementCreateApplication(91_101)
    let tracker = AXTracker(elementReader: { _ in node("AXButton", "Inbox (4)") }) { _ in }
    tracker.q.sync { _ = tracker.state.update([(ref, node("AXButton", "Inbox (3)"))]) }
    if case .found = tracker.resolve(.id("e1")) {} else { Issue.record("counter change rejected") }
    var field = node("AXTextField", "typed text")
    field.value = .string("typed text")
    #expect(sameElementMeaning(node("AXTextField", "placeholder"), field))
}

@Test func harmlessIDCannotReachAnApprovalSensitiveReplacement() async throws {
    for replacement in [node("AXButton", "Send"), node("AXButton", "Delete"),
                        node("AXButton", "Buy"), node("AXMenuButton", "Send")] {
        let ref = AXUIElementCreateApplication(91_200)
        let tracker = AXTracker(elementReader: { _ in replacement }) { _ in }
        tracker.q.sync { _ = tracker.state.update([(ref, node("AXButton", "Open panel"))]) }
        let session = planSession(live: false)
        session.ax = tracker
        deliver(session, #"{"type":"computer.commands","commands":[{"id":"approved","action":"click","target":"e1","x":5,"y":5}]}"#)
        let replies = try await waitSent(session) { $0.contains { $0["id"] as? String == "approved" } }
        let result = replies.first { $0["id"] as? String == "approved" }!
        #expect(result["type"] as? String == "computer.input.nack")
        #expect(result["reason"] as? String == "target_not_found")
    }
}
