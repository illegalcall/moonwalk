import Foundation
import ApplicationServices
import CoreGraphics
import QuartzCore
import Synchronization
import Testing
@testable import MoonwalkClient

@Test func inputTapIsAlwaysListenOnly() {
    #expect(TakeoverTap.eventTapOptions == .listenOnly)
}

@Test func sixPointNudgeBetweenStepsDoesNotCancel() {
    let s = testSession()
    s.q.sync {
        s.armed = true
        s.pointer = PostedPointer()
        s.pointer.point.withLock { $0 = CGPoint(x: 444, y: 1455) }
        s.localInput(LocalInput(why: "nudge", move: true, point: CGPoint(x: 444, y: 1461)))
        s.localInput(LocalInput(why: "nudge", move: true, point: CGPoint(x: 444, y: 1462)))
    }
    #expect(!types(s).contains("user.takeover"))
    #expect(s.q.sync { s.armed && !s.takenOver })
}

@Test func typingInAnotherAppBetweenStepsDoesNotCancel() {
    let s = testSession()
    s.q.sync {
        s.armed = true
        s.localInput(LocalInput(why: "typing in another app", key: true))
    }
    #expect(!types(s).contains("user.takeover"))
    #expect(s.q.sync { s.armed && !s.takenOver })
}

@Test func clickChangingFrontWindowDoesNotCancel() {
    let s = testSession()
    s.q.sync {
        s.armed = true
        s.localInput(LocalInput(why: "switch window", down: true, point: CGPoint(x: 900, y: 400)))
    }
    #expect(!types(s).contains("user.takeover"))
    #expect(s.q.sync { s.armed && !s.takenOver })
}

@Test func quietPeriodIgnoresMovesAndScrolls() {
    var quiet = InputQuiet()
    quiet.observe(LocalInput(why: "up", release: true, control: 1000), at: 100)
    #expect(quiet.waiting(at: 100.69))
    #expect(!quiet.waiting(at: 100.71))
    quiet.observe(LocalInput(why: "move", move: true), at: 300)
    quiet.observe(LocalInput(why: "scroll", scroll: true), at: 300)
    #expect(!quiet.waiting(at: 300))
}

@Test(.inTime) func commandWaitsForQuietAndRestoresItsOriginalAppAndField() async throws {
    let s = planSession(live: false)
    let calls = Synchronization.Mutex([Bool]())
    s.q.sync {
        s.inputContext = InputContext(pid: 42)
        s.restoreContext = { context, typing in
            #expect(context.pid == 42)
            calls.withLock { $0.append(typing) }
            return true
        }
        s.armed = true
        s.localInput(LocalInput(why: "typing in another app", key: true))
    }
    deliver(s, #"{"type":"computer.commands","commands":[{"id":"c1","action":"type","text":"hello"}]}"#)
    _ = try await waitSent(s) { $0.contains { $0["type"] as? String == "computer.input.waiting" } }
    #expect(calls.withLock { $0.isEmpty })
    let messages = try await waitSent(s) { $0.contains { $0["type"] as? String == "computer.input.nack" } }
    #expect(calls.withLock { $0 } == [true])
    #expect(messages.first?["waiting"] as? Bool == true)
    #expect(messages.dropFirst().first?["waiting"] as? Bool == false)
    #expect(!messages.contains { $0["type"] as? String == "user.takeover" })
}

@Test(.inTime) func changedWindowThatCannotBeRestoredFailsBeforeDelivery() async throws {
    let s = planSession(live: false)
    s.q.sync {
        s.inputContext = InputContext(pid: 42)
        s.restoreContext = { _, _ in false }
        s.windowGuard = { WindowGuardState(pid: 7) }
        s.localInput(LocalInput(why: "window-changing click", down: true))
        s.inputQuiet.withLock { $0.lastAt -= 1 }
    }
    deliver(s, #"{"type":"computer.commands","commands":[{"id":"c1","action":"click","target":"e1"}]}"#)
    let messages = try await waitSent(s) { $0.contains { $0["type"] as? String == "computer.input.nack" } }
    #expect(messages.last?["reason"] as? String == "window_changed")
    #expect(messages.last?["reason"] as? String != "dry_run")
}

@Test(.inTime, arguments: ["click", "type"]) func aClickNeedsNoWindowBackWhenOnlyThisAppIsInFront(action: String) async throws {
    let s = planSession(live: false)
    s.q.sync {
        s.windowGuard = { WindowGuardState() }
        s.localInput(LocalInput(why: "click on this app", down: true))
        s.inputQuiet.withLock { $0.lastAt -= 1 }
    }
    deliver(s, #"{"type":"computer.commands","commands":[{"id":"c1","action":"\#(action)","x":5,"y":5,"text":"a"}]}"#)
    let messages = try await waitSent(s) { $0.contains { $0["type"] as? String == "computer.input.nack" } }
    #expect(messages.last?["reason"] as? String == (action == "click" ? "dry_run" : "window_changed"))
}

/// What has the focus in the window when the step runs, after the user pressed something in it.
enum FocusNow: CaseIterable { case none, newEachTime, same, otherField }

@Test(.inTime, arguments: [false, true], FocusNow.allCases)
func keysGoOnAfterTheUsersInputUnlessATextFieldIsInvolved(text: Bool, now: FocusNow) async throws {
    let s = planSession(), pressed = Mutex(0), made = Mutex(pid_t(97_000))
    nonisolated(unsafe) let meant = AXUIElementCreateApplication(96_900), other = AXUIElementCreateApplication(96_901)
    let focused: @Sendable () -> AXUIElement? = {
        switch now {
        case .none: nil
        case .newEachTime: AXUIElementCreateApplication(made.withLock { $0 += 1; return $0 })
        case .same: meant
        case .otherField: other
        }
    }
    s.post = { _, _ in pressed.withLock { $0 += 1 }; return true }
    s.q.sync {
        s.focused = focused
        s.role = { CFEqual($0, other) || text && CFEqual($0, meant) ? "AXTextField" : "AXWebArea" }
        s.windowGuard = { WindowGuardState(pid: 42) }
        s.captureContext = { InputContext(pid: 42, focus: focused()) }
        s.inputContext = InputContext(pid: 42, focus: now == .none && !text ? nil : meant, text: text)
        s.restoreContext = { context, typing in !typing || context.field.flatMap { f in focused().map { CFEqual($0, f) } } ?? false }
        s.localInput(LocalInput(why: "click in the same window", down: true))
        s.inputQuiet.withLock { $0.lastAt -= 1 }
    }
    let keys = ["left", "up", "space"].enumerated().map { #"{"id":"k\#($0)","action":"key","keys":["\#($1)"],"at_ms":\#($0 * 50)}"# }
    deliver(s, #"{"type":"computer.plan","plan_id":"p1","steps":[\#(keys.joined(separator: ","))]}"#)
    let m = try await waitSent(s) { $0.contains { $0["type"] as? String == "plan.completed" || $0["reason"] != nil } }
    let goes = now == .same || !text && now != .otherField
    #expect(pressed.withLock { $0 } == (goes ? 3 : 0))
    #expect(m.contains { $0["reason"] as? String == "window_changed" } == !goes)
}

@Test(.inTime) func textStillNeedsTheSameFocusAfterTheUsersInput() async throws {
    let s = planSession(), typed = Mutex(0)
    s.post = { _, _ in typed.withLock { $0 += 1 }; return true }
    s.q.sync {
        s.windowGuard = { WindowGuardState(pid: 42) }
        s.captureContext = { InputContext(pid: 42) }
        s.inputContext = InputContext(pid: 42)
        s.restoreContext = { _, typing in !typing }
        s.localInput(LocalInput(why: "click in the same window", down: true))
        s.inputQuiet.withLock { $0.lastAt -= 1 }
    }
    deliver(s, #"{"type":"computer.plan","plan_id":"p1","steps":[{"id":"c1","action":"type","text":"kiwi"}]}"#)
    let m = try await waitSent(s) { $0.contains { $0["reason"] != nil || $0["type"] as? String == "plan.completed" } }
    #expect(m.contains { $0["reason"] as? String == "window_changed" } && typed.withLock { $0 } == 0)
}

@Test(.inTime) func restoredWindowResolvesTargetAgainBeforeDelivery() async throws {
    let s = planSession(live: false)
    s.q.sync {
        s.windowGuard = { WindowGuardState(pid: 7) }
        s.inputContext = InputContext(pid: 42)
        s.restoreContext = { _, _ in
            s.ax.q.sync { _ = s.ax.state.update([]) }
            return true
        }
        s.localInput(LocalInput(why: "click", down: true))
        s.inputQuiet.withLock { $0.lastAt -= 1 }
    }
    deliver(s, #"{"type":"computer.commands","commands":[{"id":"c1","action":"click","target":"e1"}]}"#)
    let messages = try await waitSent(s) { $0.contains { $0["type"] as? String == "computer.input.nack" } }
    #expect(messages.last?["reason"] as? String == "target_not_found")
}

@Test func userInputDuringTypingResumesWithoutRepeatingCharacters() {
    var input = InputQuiet()
    var now = 1.0
    var expected = TypingField(value: "", selection: NSRange(location: 0, length: 0))
    var actual = expected
    var revision = 0
    var chunks: [String] = []
    let ok = type("a\nbc", allowed: {
        if input.waiting(at: now) { now += inputQuietSeconds + 0.01 }
        if revision != input.revision {
            guard actual == expected else { return false }
            revision = input.revision
        }
        return true
    }, byKeyCode: false, sendKey: { _, _ in actual.append("\n") }, sendUnicode: { text in
        actual.append(text)
        if actual.value == "a" { input.observe(LocalInput(why: "typing in another app", key: true), at: now) }
        return true
    }, pause: {}, completed: { text in
        chunks.append(text)
        expected.append(text)
    })
    #expect(ok && actual.value == "a\nbc")
    #expect(chunks == ["a", "\n", "bc"])
}

@Test func mixedUserTextStopsTypingWithoutRepeatingItsDeliveredPrefix() {
    var actual = TypingField(value: "", selection: NSRange(location: 0, length: 0))
    var expected = actual
    var chunks: [String] = []
    let prefix = String(repeating: "a", count: 20)
    let ok = type(prefix + "bc", allowed: { actual == expected }, byKeyCode: false, sendKey: { _, _ in }, sendUnicode: { text in
        actual.append(text)
        actual.append("USER")
        return true
    }, pause: {}, completed: { text in
        chunks.append(text)
        expected.append(text)
    })
    #expect(!ok && chunks == [prefix])
    #expect(actual.value == prefix + "USER")
}

@Test func pointerMotionDoesNotInterruptADragButButtonEdgesDo() {
    var input = InputQuiet()
    input.observe(LocalInput(why: "move", move: true), at: 1)
    input.observe(LocalInput(why: "scroll", scroll: true), at: 1)
    #expect(input.buttonRevision == 0)
    let profile = DragProfile(settle: 0, press: 0, liftStep: 0, travelStep: 0,
                              session: 0, hoverStep: 0, hover: 0, releaseWait: 0)
    var events: [(CGEventType, CGPoint)] = []
    var escaped = false
    let end = CGPoint(x: 500, y: 500)
    let result = dragGesture(from: .zero, to: end, profile: profile, interrupted: { input.buttonRevision != 0 }, send: { type, point, _ in
        events.append((type, point))
        if type == .leftMouseDragged {
            input.observe(LocalInput(why: "release", release: true, control: 1000), at: 1)
        }
    }, escape: { escaped = true }, started: { false })
    #expect(result == nil && escaped)
    #expect(events.last?.0 == .leftMouseUp && events.last?.1 != end)
}

@Test(.inTime) func heldInputSuspendsStepChecksPastTheirTimeout() async throws {
    let s = planSession()
    let repeats = keep(s, LocalInput(why: "held key", key: true, control: 4))
    s.q.sync { s.localInput(LocalInput(why: "held key", key: true, control: 4)) }
    // The check of a click that already ran, without posting the click; steps that send no input do not wait.
    let step = try Step(["id": "c1", "action": "click", "x": 10, "y": 10, "timeout_ms": 20, "check": ["appears": ["name": "Send"]]])
    s.q.sync {
        s.planRuns += 1
        (s.plan, s.busy) = (Session.PlanRun(id: "p1", steps: [step], next: 1, run: s.planRuns), true)
        s.check(s.planRuns, settleMs: 0, since: CACurrentMediaTime())
    }
    _ = try await waitSent(s) { $0.contains { $0["waiting"] as? Bool == true } }
    try await Task.sleep(for: .milliseconds(900))
    #expect(!types(s).contains("plan.check_failed") && !types(s).contains("plan.completed"))
    s.q.sync {
        repeats.cancel()
        s.localInput(LocalInput(why: "released key", key: true, release: true, control: 4))
        s.inputQuiet.withLock { $0.lastAt -= 1 }
    }
    let messages = try await waitSent(s) { $0.contains { $0["type"] as? String == "plan.completed" } }
    #expect(!messages.contains { $0["type"] as? String == "plan.check_failed" })
}

@Test(.inTime) func cancelDuringInputWaitNeverDeliversThePendingStep() async throws {
    let s = planSession(live: false)
    s.q.sync { s.localInput(LocalInput(why: "typing", key: true, control: 4)) }
    deliver(s, #"{"type":"computer.plan","plan_id":"p1","steps":[{"id":"c1","action":"type","text":"never"}]}"#)
    _ = try await waitSent(s) { $0.contains { $0["waiting"] as? Bool == true } }
    receive(s, #"{"type":"plan.cancel","plan_id":"p1"}"#)
    s.q.sync { s.inputQuiet.withLock { $0.lastAt -= 1 } }
    try await Task.sleep(for: .milliseconds(100))
    #expect(s.q.sync { s.plan == nil && !s.busy && s.waitingCommands.isEmpty })
    #expect(!types(s).contains("computer.input.nack") && !types(s).contains("plan.step_result"))
}

@Test func unicodeTypingChunkUsesOneTextEvent() throws {
    let event = try #require(unicodeTextEvent("é🙂"))
    #expect(event.type == .keyDown)
    var count = 0
    var units = [UniChar](repeating: 0, count: 16)
    event.keyboardGetUnicodeString(maxStringLength: units.count, actualStringLength: &count, unicodeString: &units)
    #expect(String(decoding: units.prefix(count), as: UTF16.self) == "é🙂")
}
