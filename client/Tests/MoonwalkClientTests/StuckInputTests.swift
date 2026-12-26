import CoreGraphics
import Foundation
import QuartzCore
import Testing
@testable import MoonwalkClient

/// fn went down for Murmur Desk, which swallowed its release.
private let fnDown = LocalInput(why: "fn down", key: true, control: 63)

@Test func aKeyWithoutReleaseOrRepeatsIsNotInUse() {
    var q = InputQuiet()
    q.observe(LocalInput(why: "A down", key: true, control: 0), at: 0)
    #expect(q.waiting(at: 0.1))
    #expect(!q.waiting(at: 1))  // macOS can report key code 0 as down for hours
    q.observe(fnDown, at: 2)
    #expect(!q.waiting(at: 3))
}

@Test func aHeldKeyIsInUseWhileItRepeatsAndAButtonWhileItDrags() {
    var q = InputQuiet()
    for i in 0..<100 {
        q.observe(LocalInput(why: "repeat", key: true, control: 4), at: Double(i) * 0.1)
        #expect(q.waiting(at: Double(i) * 0.1 + 0.09))
    }
    #expect(!q.waiting(at: 11))
    q.observe(LocalInput(why: "down", down: true, control: 1000), at: 20)
    q.observe(LocalInput(why: "dragged"), at: 21)
    #expect(q.waiting(at: 21.5) && !q.waiting(at: 22))
}

/// Repeats `input` every 50 ms until the returned timer is cancelled. A task may not get a thread in time.
func keep(_ s: Session, _ input: LocalInput...) -> any DispatchSourceTimer {
    let timer = DispatchSource.makeTimerSource(queue: s.q)
    timer.schedule(deadline: .now(), repeating: .milliseconds(50))
    timer.setEventHandler { input.forEach(s.localInput) }
    timer.resume()
    return timer
}

@Test(.inTime, arguments: ["computer.plan", "computer.commands"])
func aCommandRunsWithinTheLimitWhileTheUserKeepsMovingClickingAndTyping(type: String) async throws {
    let s = planSession(live: false)
    s.q.sync { s.restoreContext = { _, _ in true }; s.inputContext = InputContext(pid: 42); s.windowGuard = { WindowGuardState(pid: 42) } }
    let user = keep(s, LocalInput(why: "move", move: true), LocalInput(why: "click", down: true, control: 1000),
                    LocalInput(why: "click", release: true, control: 1000), LocalInput(why: "held key", key: true, control: 4))
    defer { user.cancel() }
    try await Task.sleep(for: .milliseconds(100))
    let step = #"[{"id":"c1","action":"click","x":10,"y":10}]"#
    deliver(s, type == "computer.plan" ? #"{"type":"computer.plan","plan_id":"p1","steps":\#(step)}"# : #"{"type":"computer.commands","commands":\#(step)}"#)
    #expect(try await commandNack(s)?["reason"] as? String == "dry_run")
    // Counted, not timed: a poll takes longer on a busy Mac.
    #expect(s.q.sync { s.inputWait.polls } == inputWaitPolls)
}

@Test func theLimitCountsForTheWholeCommandNotForEachWait() {
    let s = testSession()
    s.q.sync {
        for _ in 0..<1000 where s.keepWaiting("c1") { s.finishInputWait("c1") }
        #expect(!s.keepWaiting("c1"))
        #expect(s.keepWaiting("c2"))
    }
}

@Test(.inTime) func openingAnAppWaitsForTypingButNotForTheMouse() async throws {
    let s = planSession(live: false)
    let mouse = keep(s, LocalInput(why: "click", down: true, control: 1000), LocalInput(why: "dragged"))
    try await Task.sleep(for: .milliseconds(100))
    deliver(s, #"{"type":"computer.commands","commands":[{"id":"c1","action":"open_app","app":"Calculator"}]}"#)
    _ = try await commandNack(s)
    #expect(!types(s).contains("computer.input.waiting"))
    mouse.cancel()
    s.q.sync { s.localInput(LocalInput(why: "key", key: true, control: 4)) }
    deliver(s, #"{"type":"computer.commands","commands":[{"id":"c2","action":"open_app","app":"Calculator"}]}"#)
    _ = try await waitSent(s) { $0.contains { $0["type"] as? String == "computer.input.nack" && $0["id"] as? String == "c2" } }
    #expect(types(s).contains("computer.input.waiting"))
}

@Test func typedTextReleasesTheKeyItPresses() {
    var posted: [(CGEventType, Int64)] = []
    #expect(postUnicodeText("é", post: { posted.append(($0!.type, $0!.getIntegerValueField(.keyboardEventKeycode))) }))
    #expect(posted.map(\.0) == [.keyDown, .keyUp] && posted.allSatisfy { $0.1 == 0 })
}

private func commandNack(_ s: Session) async throws -> [String: Any]? {
    let m = try await waitSent(s) { $0.contains { $0["type"] as? String == "computer.input.nack" } }
    return m.last { $0["type"] as? String == "computer.input.nack" }
}

@Test(.inTime) func aCommandRunsAfterAMissedReleaseAlsoAfterAStop() async throws {
    let s = planSession(live: false)
    s.inputQuiet.withLock { $0.observe(fnDown, at: CACurrentMediaTime() - 5) }
    deliver(s, #"{"type":"computer.plan","plan_id":"p1","steps":[{"id":"c1","action":"click","x":10,"y":10}]}"#)
    // It runs instead of waiting: dry-run refuses it, or the guard does when the window it started in is not there.
    #expect(["dry_run", "window_changed"].contains(try await commandNack(s)?["reason"] as? String ?? ""))
    s.stop()
    s.sendText("click it again")
    deliver(s, #"{"type":"computer.plan","plan_id":"p2","steps":[{"id":"c2","action":"click","x":10,"y":10}]}"#)
    let m = try await waitSent(s) { $0.contains { $0["id"] as? String == "c2" && $0["type"] as? String == "computer.input.nack" } }
    #expect(m.contains { $0["id"] as? String == "c2" && ["dry_run", "window_changed"].contains($0["reason"] as? String ?? "") })
    #expect(!types(s).contains("computer.input.waiting"))
}

@Test(.inTime) func stepsThatSendNoInputDoNotWaitForTheUser() async throws {
    let s = planSession(live: true)
    s.inputQuiet.withLock { $0.observe(LocalInput(why: "key", key: true, release: true, control: 0), at: CACurrentMediaTime()) }
    deliver(s, #"{"type":"computer.plan","plan_id":"p1","steps":[{"id":"c1","action":"wait","ms":0}]}"#)
    _ = try await waitSent(s) { $0.contains { $0["type"] as? String == "plan.completed" } }
    #expect(!types(s).contains("computer.input.waiting"))
}

@Test func aHandOffInHandsFreeDiscardsTheUnfinishedSpeech() {
    let free = testSession()
    free.q.sync {
        free.micCapture = MicCapture { _ in }
        #expect(free.handOffMic(to: (42, "Murmur Desk")))
    }
    #expect(sent(free).first { $0["type"] as? String == "voice.listening" }?["discard"] as? Bool == true)
    // With the talk key held the speech was for moonwalk, so it is finalized.
    let held = testSession()
    held.q.sync {
        held.micCapture = MicCapture { _ in }
        held.pttActive = true
        #expect(held.handOffMic(to: (42, "Murmur Desk")))
    }
    let off = sent(held).filter { $0["type"] as? String == "voice.listening" }
    #expect(!off.isEmpty && off.allSatisfy { $0["discard"] == nil })
}
