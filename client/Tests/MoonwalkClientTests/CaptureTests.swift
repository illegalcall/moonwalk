import Synchronization
import CoreVideo
import Foundation
import QuartzCore
import Testing
@testable import MoonwalkClient

private func pixelBuffer() -> CVPixelBuffer {
    var b: CVPixelBuffer?
    CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA, nil, &b)
    return b!
}

@Test func repeatedFramesDoNotCountAsFresh() {
    let s = testSession()
    let buffer = pixelBuffer()
    s.q.sync {
        s.emit(buffer, display: 1, fresh: false)
        #expect(s.lastRealFrameAt == 0 && s.frames == 0 && s.lastFrame != nil)
        s.emit(buffer, display: 1, fresh: true)
        let t = s.lastRealFrameAt
        #expect(t > 0 && s.frames == 1)
        s.lastFrame!.sentAt -= 1  // due for a repeat
        s.repeatFrame()
        s.closed = true  // the next scheduled repeat stops
        #expect(s.lastRealFrameAt == t && s.frames == 1 && s.lastFrame!.sentAt > t)
    }
}

@Test func videoIsStaleOnlyWhenTheScreenChangedAndNoFrameCame() {
    #expect(videoStale(now: 105, lastRealFrame: 100, lastScreenChange: 103))
    // A frame came after the change.
    #expect(!videoStale(now: 105, lastRealFrame: 104, lastScreenChange: 103))
    // Nothing changed after the last frame: a static screen sends no frames.
    #expect(!videoStale(now: 200, lastRealFrame: 100, lastScreenChange: 99))
    // Changed, but frames may still be on their way.
    #expect(!videoStale(now: 102, lastRealFrame: 100, lastScreenChange: 101))
    #expect(!videoStale(now: 200.1, lastRealFrame: 100, lastScreenChange: 200))
}

@Test func screenChangesAreTrackedFromAppTitleAndAX() {
    let s = testSession()
    s.q.sync {
        s.noteScreen("Safari\nYouTube")
        let t = s.lastScreenChangeAt
        #expect(t > 0)
        s.noteScreen("Safari\nYouTube")
        #expect(s.lastScreenChangeAt == t)
        s.axActivity()
        #expect(s.lastScreenChangeAt == t, "the first change that no frame has shown")
        s.lastRealFrameAt = t
        s.noteScreen("Orchestrator\n")
        #expect(s.lastScreenChangeAt > t)
        s.lastScreenChangeAt = 0
        s.axActivity()
        #expect(s.lastScreenChangeAt > t)
        // Before start() there is no capture to restart.
        #expect(s.restartDue == nil)
    }
}

@Test func activeDisplayFollowsTheFrontWindowCenter() {
    let main = CGDirectDisplayID(1), built = CGDirectDisplayID(2)
    let displays = [(id: main, bounds: CGRect(x: 0, y: 0, width: 2560, height: 1440)),
                    (id: built, bounds: CGRect(x: 2560, y: 200, width: 1512, height: 982))]
    #expect(activeDisplayID(frontWindowFrame: CGRect(x: 100, y: 100, width: 800, height: 600), displays: displays, main: main) == main)
    #expect(activeDisplayID(frontWindowFrame: CGRect(x: 2700, y: 300, width: 800, height: 600), displays: displays, main: main) == built)
    // Mostly on the main display although it starts on the other one.
    #expect(activeDisplayID(frontWindowFrame: CGRect(x: 2000, y: 100, width: 1000, height: 600), displays: displays, main: main) == main)
    #expect(activeDisplayID(frontWindowFrame: nil, displays: displays, main: main) == main)
    #expect(activeDisplayID(frontWindowFrame: CGRect(x: -5000, y: 0, width: 10, height: 10), displays: displays, main: built) == built)
}

@Test func captureRestartsCoalesceAndBackOff() {
    let s = testSession()
    s.q.sync {
        s.restartCapture(reason: "wake")
        #expect(s.restartDue == nil)  // start() not called
        s.captureWanted = true
        s.restartCapture(reason: "wake", delay: 60)
        let first = s.restartDue
        s.restartCapture(reason: "Space changed", delay: 0)
        #expect(first != nil && s.restartDue === first)
        s.restartDue?.cancel()
        var delays: [Double] = []
        for n in [0, 1, 3, 10] {
            s.captureFailures = n
            delays.append(s.restartDelay)
        }
        #expect(delays == [0.5, 2, 8, 60])
    }
}

/// A full-range NV12 buffer whose luma is `x + y` and chroma `x - y`, with padded rows.
private func nv12Buffer(_ w: Int, _ h: Int) -> CVPixelBuffer {
    var b: CVPixelBuffer?
    CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                        [kCVPixelBufferBytesPerRowAlignmentKey: 256] as CFDictionary, &b)
    CVPixelBufferLockBaseAddress(b!, [])
    for plane in 0..<2 {
        let base = CVPixelBufferGetBaseAddressOfPlane(b!, plane)!.assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRowOfPlane(b!, plane)
        for y in 0..<(plane == 0 ? h : h / 2) { for x in 0..<w { base[y * row + x] = UInt8(truncatingIfNeeded: plane == 0 ? x + y : x - y) } }
    }
    CVPixelBufferUnlockBaseAddress(b!, [])
    return b!
}

@Test func aStillIsTheLastFrameAtNativeSizeWithItsDisplay() throws {
    let s = testSession()
    let laptop = DisplayInfo(id: 7, name: "Laptop", bounds: CGRect(x: 0, y: 0, width: 50, height: 30), scale: 2, main: true, builtIn: true)
    let monitor = DisplayInfo(id: 8, name: "Monitor", bounds: CGRect(x: 50, y: -20, width: 200, height: 100), scale: 1, main: false, builtIn: false)
    s.displays = { [laptop, monitor] }
    s.pointerLocation = { CGPoint(x: 60.7, y: -3) }
    try s.q.sync {
        #expect(s.stillRequest("a") == nil)  // no frame yet
        s.capturedDisplayID = 7
        s.emit(nv12Buffer(100, 60), display: 7, fresh: true)
        let r = try #require(s.stillRequest("a"))
        #expect(r.url?.absoluteString
            == "http://127.0.0.1:1/still?id=a&width=100&height=60&x=0&y=0&points_wide=50&points_high=30&pointer_x=60&pointer_y=-3")
        let body = try #require(r.httpBody)
        #expect(body.count == 100 * 60 * 3 / 2)  // rows without padding
        #expect(body[3 * 100 + 5] == 8 && body[6000 + 2 * 100 + 9] == 7)
        // The frame on hand still shows the display the video just left.
        s.capturedDisplayID = 8
        #expect(s.stillRequest("b") == nil)
        s.emit(nv12Buffer(200, 100), display: 8, fresh: true)
        #expect(s.stillRequest("b")?.url?.query()?.hasSuffix("x=50&y=-20&points_wide=200&points_high=100&pointer_x=60&pointer_y=-3") == true)
    }
}

@Test func aStillAskedWhileTheCaptureRestartsComesWithItsFirstPicture() {
    let s = testSession()
    let laptop = DisplayInfo(id: 7, name: "Laptop", bounds: CGRect(x: 0, y: 0, width: 50, height: 30), scale: 2, main: true, builtIn: true)
    let monitor = DisplayInfo(id: 8, name: "Monitor", bounds: CGRect(x: 50, y: -20, width: 200, height: 100), scale: 1, main: false, builtIn: false)
    s.displays = { [laptop, monitor] }
    s.q.sync {
        s.capturedDisplayID = 7
        s.emit(nv12Buffer(100, 60), display: 7, fresh: true)
        s.capturedDisplayID = 8  // the capture switches; the last picture is of the laptop
    }
    receive(s, #"{"type":"screen.still","id":"c"}"#)
    #expect(sent(s).contains { $0["type"] as? String == "screen.still.pending" && $0["id"] as? String == "c" })
    #expect(s.q.sync { s.onFirstFrame.count } == 1)
    s.q.sync { s.emit(nv12Buffer(100, 60), display: 7, fresh: true) }  // a late picture of the old display: still waiting
    #expect(s.q.sync { s.onFirstFrame.count } == 1)
    s.q.sync { s.emit(nv12Buffer(200, 100), display: 8, fresh: true) }
    #expect(s.q.sync { s.onFirstFrame.isEmpty })
    // A capture that restarts on the same display has no picture until its first frame.
    s.q.sync { s.lastFrame = nil }
    receive(s, #"{"type":"screen.still","id":"d"}"#)
    #expect(s.q.sync { s.onFirstFrame.count } == 1)
    s.q.sync { s.emit(nv12Buffer(200, 100), display: 8, fresh: true) }
    #expect(s.q.sync { s.onFirstFrame.isEmpty })
}

@Test func aWatchThatStartsWhileTheCaptureSleepsWaitsForItsFirstPicture() async throws {
    let s = testSession()
    let cmd = try JSONDecoder().decode(Command.self, from: Data(#"{"id":"w","action":"watch","watch_id":"v","ms":300,"frames":3}"#.utf8))
    final class Box: @unchecked Sendable { var outcome: Session.Outcome? }  // read and written on s.q
    let box = Box()
    s.q.sync {
        s.lastFrame = nil  // asleep, or just restarted
        s.watch(cmd, 0) { o in box.outcome = o }
    }
    #expect(s.q.sync { s.onFirstFrame.count == 1 && box.outcome == nil })  // waiting, not failed
    try await Task.sleep(for: .milliseconds(1200))
    guard case .failed(let why)? = s.q.sync(execute: { box.outcome }) else { Issue.record("watch did not fail after 1 s"); return }
    #expect(why == "the screen is not being captured" && s.q.sync { s.onFirstFrame.isEmpty })
    // A plan stopped or replaced during the wait does not start its watch at the first picture.
    s.q.sync {
        box.outcome = nil
        s.capturedDisplayID = 7
        s.watch(cmd, s.planRuns) { o in box.outcome = o }
        s.planRuns += 1
        s.emit(nv12Buffer(100, 60), display: 7, fresh: true)
    }
    guard case .nack(let reason, _)? = s.q.sync(execute: { box.outcome }) else { Issue.record("watch of a gone plan not ended"); return }
    #expect(reason == "user_takeover" && s.q.sync { s.watching == nil && s.onFirstFrame.isEmpty })
}

@Test func thePointerIsSentWhenAsked() {
    let s = testSession()
    s.pointerLocation = { CGPoint(x: 1600.4, y: -20) }
    receive(s, #"{"type":"pointer.get"}"#)
    #expect(sent(s).last as? NSDictionary == ["type": "pointer", "x": 1600, "y": -20])
}

@Test func videoIsScaledDownFromTheNativeFrame() {
    let v = videoBuffer(nv12Buffer(2560, 1440))
    #expect(v.width == 1280 && v.height == 720)
    let l = videoBuffer(nv12Buffer(3024, 1964))
    #expect(l.width == 1184 && l.height == 768)
}

private let screenAsk = #"{"type":"screen.still","id":"s1"}"#

/// A session on one display. `why` takes the screen away: "no_display" or "locked".
private func leaving() -> (s: Session, done: () -> [Done], leave: (String?) -> Void) {
    let (s, done) = recording(), why = Mutex<String?>(nil)
    let one = DisplayInfo(id: 8, name: "Monitor", bounds: CGRect(x: 0, y: 0, width: 200, height: 100), scale: 1, main: true)
    s.displays = { why.withLock { $0 } == "no_display" ? [] : [one] }
    s.locked = { why.withLock { $0 } == "locked" }
    s.q.sync {
        s.capturedDisplayID = 8
        s.emit(nv12Buffer(200, 100), display: 8, fresh: true)
    }
    return (s, done, { w in
        why.withLock { $0 = w }
        s.q.sync { s.checkDisplay() }
    })
}

@Test(arguments: ["no_display", "locked"]) func noStepRunsWithoutAScreenAndTheNextPictureIsANewOne(why: String) async throws {
    let (s, done, leave) = leaving()
    leave(why)
    deliver(s, #"{"type":"computer.plan","plan_id":"p1","steps":[\#(click(1)),\#(click(2))]}"#)
    let m = try await waitSent(s) { $0.contains { $0["type"] as? String == "computer.input.nack" } }
    #expect(m.contains { $0["id"] as? String == "c1" && $0["reason"] as? String == "screen_away" })
    receive(s, screenAsk)
    func pending() -> [[String: Any]] { sent(s).filter { $0["type"] as? String == "screen.still.pending" } }
    try await Task.sleep(for: .seconds(3))
    #expect(pending().count == 1 && pending()[0]["away"] as? String == why && done().isEmpty)
    s.q.sync { s.emit(nv12Buffer(200, 100), display: 8, fresh: true) }  // a late one from before
    leave(nil)
    _ = try await waitSent(s) { _ in pending().last?["away"] as? String == "no_picture" }
    s.q.sync { s.emit(nv12Buffer(200, 100), display: 8, fresh: true) }
    _ = try await waitSent(s) { _ in pending().last?["away"] as? Bool == false }
    deliver(s, #"{"type":"computer.plan","plan_id":"p2","steps":[\#(click(3))]}"#)
    _ = try await waitSent(s) { $0.contains { $0["type"] as? String == "plan.completed" } }
    #expect(done().count == 1)
}

@Test func aWaitEndsWhenTheScreenGoesAndNothingAfterItRuns() async throws {
    let (s, done, leave) = leaving()
    deliver(s, #"{"type":"computer.plan","plan_id":"p1","steps":[{"id":"w","action":"wait","ms":3000},\#(click(1))]}"#)
    while s.q.sync(execute: { s.plan?.running == nil }) { try await Task.sleep(for: .milliseconds(5)) }
    leave("no_display")
    leave(nil)  // back before the wait is over
    let m = try await waitSent(s) { $0.contains { $0["type"] as? String == "computer.input.nack" } }
    #expect(m.contains { $0["id"] as? String == "w" && $0["reason"] as? String == "screen_away" })
    try await Task.sleep(for: .milliseconds(3200))
    #expect(done().isEmpty)
}

@Test func aDisplayThatIsBackDoesNotWaitForTheNextTry() {
    let s = testSession()
    s.q.sync {
        (s.captureWanted, s.captureFailures) = (true, 10)
        s.restartCapture(reason: "retry", delay: 60)
        let late = s.restartDue
        s.captureAgain("displays changed")
        #expect(late?.isCancelled == true && s.restartDue != nil && s.restartDue !== late)
        s.restartDue?.cancel()
    }
}

@Test func aRequestAfterTheScreenCameBackFindsAPictureAndDoesNotWait() {
    let (s, _, leave) = leaving()
    leave("locked")
    leave(nil)
    s.q.sync { s.emit(nv12Buffer(200, 100), display: 8, fresh: true) }  // the one taken on return
    receive(s, screenAsk)
    #expect(!types(s).contains("screen.still.pending") && s.q.sync { !s.screenLeft && s.pictureAt > 0 })
}

@Test(arguments: ["no_display", "locked"]) func aCommandOfItsOwnRunsAtOnceWhenTheScreenIsBack(why: String) async throws {
    let (s, done, leave) = leaving()
    receive(s, #"{"type":"screen.still","id":"a"}"#)
    leave(why)
    deliver(s, #"{"type":"computer.commands","commands":[\#(click(1))]}"#)
    _ = try await waitSent(s) { $0.contains { $0["id"] as? String == "c1" && $0["reason"] as? String == "screen_away" } }
    leave(nil)
    deliver(s, #"{"type":"computer.commands","commands":[\#(click(2))]}"#)
    _ = try await waitSent(s) { $0.contains { $0["id"] as? String == "c2" && $0["ok"] as? Bool == true } }
    deliver(s, #"{"type":"computer.plan","plan_id":"replay","steps":[\#(click(3))]}"#)
    _ = try await waitSent(s) { $0.contains { $0["type"] as? String == "plan.completed" } }
    #expect(done().count == 2)
}

@Test func whatWasPlannedOnAPictureFromBeforeTheGapIsRefusedAfterIt() async throws {
    let (s, done, leave) = leaving()
    receive(s, #"{"type":"screen.still","id":"a"}"#)
    leave("locked")
    leave(nil)
    s.q.sync { s.emit(nv12Buffer(200, 100), display: 8, fresh: true) }
    func refused(_ id: String) async throws {
        _ = try await waitSent(s) { $0.contains { $0["id"] as? String == id && $0["reason"] as? String == "screen_away" } }
    }
    deliver(s, #"{"type":"computer.plan","plan_id":"p1","still":"a","steps":[\#(click(1))]}"#)
    try await refused("c1")
    receive(s, #"{"type":"screen.still","id":"b"}"#)  // another task's
    deliver(s, #"{"type":"computer.commands","still":"a","commands":[\#(click(2))]}"#)
    try await refused("c2")
    #expect(done().isEmpty)
    deliver(s, #"{"type":"computer.plan","plan_id":"p2","still":"b","steps":[\#(click(3))]}"#)
    _ = try await waitSent(s) { $0.contains { $0["type"] as? String == "plan.completed" } }
    #expect(done().count == 1)
}

@Test func aPlanThatRanWhenTheScreenLeftDoesNotGoOnAfterIt() async throws {
    let (s, done, leave) = leaving()
    nonisolated(unsafe) let away = leave
    s.perform = { [perform = s.perform] a in
        perform?(a)
        away("locked")
        away(nil)
    }
    deliver(s, #"{"type":"computer.plan","plan_id":"p1","steps":[\#(click(1)),\#(click(2))]}"#)
    _ = try await waitSent(s) { $0.contains { $0["id"] as? String == "c2" && $0["reason"] as? String == "screen_away" } }
    #expect(done().count == 1)
}

/// Takes the offer of a session and gives no answer to it.
private final class OfferServer: URLProtocol {
    static let offers = Log<Int>()
    override static func canInit(with r: URLRequest) -> Bool { r.url?.port == 6 }
    override static func canonicalRequest(for r: URLRequest) -> URLRequest { r }
    override func startLoading() {
        Self.offers.add(1)
        client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
    }
    override func stopLoading() {}
}

/// macOS answers no request for the screen while its own question is open.
@Test func theSessionConnectsWhileMacOSStillAsksForTheScreen() async throws {
    URLProtocol.registerClass(OfferServer.self)
    let s = Session(url: URL(string: "http://127.0.0.1:6/session")!, live: false, mic: false, micTrack: true)
    stayInside(s)
    let asked = Log<Int>(), answered = Log<Int>()
    s.content = {
        asked.add(1)
        while answered.all.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        throw URLError(.noPermissionsToReadFile)
    }
    s.contentLimit = 0.3
    let start = Task { try? await s.start() }
    #expect(await until { !OfferServer.offers.all.isEmpty }, "the offer waits for the screen")
    #expect(await until { s.q.sync { s.state.screenWaits } })
    s.q.sync { s.captureAgain("displays changed") }
    try await Task.sleep(for: .milliseconds(100))
    #expect(asked.all.count == 1, "it asks again while the question is open")
    answered.add(1)
    #expect(await until { s.q.sync { !s.state.screenWaits } })
    // An answer in time says nothing.
    s.q.sync { s.restartDue?.cancel(); s.restartNow("test") }
    try await Task.sleep(for: .milliseconds(500))
    #expect(!s.q.sync { s.state.screenWaits } && asked.all.count == 2)
    s.close()
    await start.value
}
