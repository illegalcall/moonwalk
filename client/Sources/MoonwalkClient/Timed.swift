import CoreMedia
import Foundation
import QuartzCore
import ScreenCaptureKit
import Synchronization

/// Steps that can carry `at_ms`, and after which a wait counts from the step itself.
let timedActions: Set<String> = ["click", "key", "drag", "move", "scroll", "watch"]

/// The clock of consecutive steps with `at_ms`. It starts when the first of them happens.
struct TimedRun {
    let zero: CFTimeInterval
    /// `at_ms` of the first step.
    let first: Int
    /// How far later steps moved because one was held up.
    var late: CFTimeInterval = 0
    /// `at_ms` of the step before, and when it happened.
    var last: (atMs: Int, t: CFTimeInterval)?

    func due(_ atMs: Int) -> CFTimeInterval { zero + Double(atMs - first) / 1000 + late }

    /// `t` on this clock, in the milliseconds of `at_ms`.
    func ms(_ t: CFTimeInterval) -> Int { first + Int(((t - zero) * 1000).rounded()) }

    /// When the step at `atMs` is to happen. If its time has passed because the step before was held up, this and the
    /// later steps move so that the gaps stay as asked, by whole intervals when they follow something regular.
    mutating func next(_ atMs: Int, now: CFTimeInterval, interval: Double?) -> CFTimeInterval {
        if let last, due(atMs) < now - 0.02 {
            let behind = last.t + Double(atMs - last.atMs) / 1000 - due(atMs)
            if behind > 0.02 { late += interval.map { (behind / $0).rounded(.up) * $0 } ?? behind }
        }
        return due(atMs)
    }

    /// Notes that the step due at `atMs` happened at `t`. Returns its time on this clock.
    mutating func ran(_ atMs: Int, at t: CFTimeInterval) -> Int {
        last = (atMs, t)
        return ms(t)
    }
}

/// Picks evenly spaced pictures out of the frames of a changing screen.
struct WatchPicker {
    /// When the pictures still to pick are wanted.
    private(set) var wanted: ArraySlice<CFTimeInterval>
    /// When the newest frame appeared on the display.
    private var shown: CFTimeInterval

    init(from zero: CFTimeInterval, ms: Int, frames: Int, shown: CFTimeInterval) {
        wanted = (0..<frames).map { zero + Double(ms) / 1000 * Double($0) / Double(max(1, frames - 1)) }[...]
        self.shown = shown
    }

    /// A frame appeared at `t`. Returns a time for each picture that the frame before it gives: when that frame
    /// appeared, or the wanted time when the screen had stood still since.
    mutating func take(before t: CFTimeInterval) -> [CFTimeInterval] {
        var times: [CFTimeInterval] = []
        while let want = wanted.first, want < t {
            times.append(want - shown < 0.03 ? shown : want)
            wanted.removeFirst()
        }
        shown = t
        return times
    }
}

/// A running `watch` step.
struct Watch {
    var id: String
    var clock: TimedRun
    var picker: WatchPicker
    var posting = 0, sent = 0, ended = false
    var done: @Sendable (Session.Outcome) -> Void
}

private let machTicksPerSecond: Double = {
    var i = mach_timebase_info_data_t()
    mach_timebase_info(&i)
    return 1e9 * Double(i.denom) / Double(i.numer)
}()

/// Blocks this thread until `t` on the clock of CACurrentMediaTime.
func sleep(until t: CFTimeInterval) {
    if t > CACurrentMediaTime() { mach_wait_until(UInt64(t * machTicksPerSecond)) }
}

/// When a captured frame appeared on the display.
func shownAt(_ info: [SCStreamFrameInfo: Any]) -> CFTimeInterval? {
    (info[.displayTime] as? UInt64).map { Double($0) / machTicksPerSecond }
}

/// A value that is read in the background from now on. `value` waits for it.
final class Ahead<T: Sendable>: Sendable {
    private let read = Mutex<T?>(nil), done = DispatchGroup()
    init(_ get: @escaping @Sendable () -> T) {
        DispatchQueue.global(qos: .userInteractive).async(group: done) { let v = get(); self.read.withLock { $0 = v } }
    }
    var value: T { done.wait(); return read.withLock { $0! } }
}

extension Session {
    /// Whether the command or plan with this token still runs.
    func runs(_ token: Int) -> Bool { !takenOver && !closed && planRuns == token }

    /// Calls `body` on `q` at `t`, or within 50 ms after `token` ended.
    func wake(at t: CFTimeInterval, _ token: Int, _ body: @escaping @Sendable () -> Void) {
        let now = CACurrentMediaTime()
        guard runs(token), t > now else { return body() }
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: q)  // asyncAfter may be 10 % late
        timer.schedule(deadline: .now() + min(t - now, 0.05), leeway: .nanoseconds(0))
        timer.setEventHandler {
            timer.cancel()
            self.wake(at: t, token, body)
        }
        timer.resume()
    }

    /// Blocks `execQ` until `t`. False when `token` ended meanwhile. Does not wait for `q`, which can be busy.
    func hold(until t: CFTimeInterval, _ token: Int) -> Bool {
        while CACurrentMediaTime() < t - 0.05, liveRun.load(ordering: .acquiring) == token { sleep(until: min(t - 0.05, CACurrentMediaTime() + 0.05)) }
        sleep(until: t)
        return liveRun.load(ordering: .acquiring) == token
    }

    /// Sets the frame rate of the running stream, then calls `body` on `q`.
    func capture(fps: Int32, _ body: @escaping @Sendable () -> Void) {
        capturedFast = fps > captureFps
        guard let stream, let config = captureConfig else { return body() }
        config.minimumFrameInterval = CMTime(value: 1, timescale: fps)
        stream.updateConfiguration(config) { error in
            if let error { log("frame rate not changed: \(error.localizedDescription)") }
            self.q.async(execute: body)
        }
    }

    /// Runs a `watch` step from now on: sends `frames` evenly spaced pictures of the captured display to the server.
    func watch(_ cmd: Command, _ token: Int, done: @escaping @Sendable (Outcome) -> Void) {
        guard let id = cmd.watch_id, let ms = cmd.ms, let frames = cmd.frames, (100...10_000).contains(ms), (2...12).contains(frames) else {
            return done(.failed("watch needs ms from 100 to 10000 and frames from 2 to 12"))
        }
        if let g = scopeGuard, let front = focusedApp(), g.foreignChrome(front) { return done(.nack(reason: "safety", detail: "outside_test_scope")) }
        guard stream != nil, lastFrame?.display == capturedDisplayID else {
            // The capture sleeps, restarts or moves: the watch begins with its first picture.
            return afterFirstFrame({
                guard self.runs(token) else { return done(.nack(reason: "user_takeover", detail: nil)) }  // stopped or replaced meanwhile
                self.watch(cmd, token, done: done)
            }, else: { done(.failed("the screen is not being captured")) })
        }
        let zero = CACurrentMediaTime()
        actedAt = zero
        watching = Watch(id: id, clock: plan?.clock ?? TimedRun(zero: zero, first: plan?.running?.atMs ?? 0),
                         picker: WatchPicker(from: zero, ms: ms, frames: frames, shown: lastRealFrameAt), done: done)
        // A frame reaches this process a little after it was on the display.
        wake(at: zero + Double(ms) / 1000 + 0.05, token) {
            if self.runs(token) { self.sendWatched(before: .infinity) }
            self.watching?.ended = true
            self.endWatch()
        }
    }

    /// Sends the pictures `lastFrame` gives, before a frame shown at `t` replaces it.
    func sendWatched(before t: CFTimeInterval) {
        guard let times = watching?.picker.take(before: t), let w = watching else { return }
        for time in times {
            guard let req = stillRequest(w.id, atMs: w.clock.ms(time)) else { log("no picture to send"); continue }
            watching?.posting += 1
            URLSession.shared.dataTask(with: req) { _, resp, error in
                let ok = (resp as? HTTPURLResponse)?.statusCode == 200
                if !ok { log("picture not taken: \(error?.localizedDescription ?? "refused")") }
                self.q.async {
                    guard self.watching?.id == w.id else { return }
                    self.watching?.posting -= 1
                    if ok { self.watching?.sent += 1 }
                    self.endWatch()
                }
            }.resume()
        }
    }

    private func endWatch() {
        guard let w = watching, w.ended, w.posting == 0 else { return }
        watching = nil
        w.done(w.sent > 0 ? .ok(detail: "\(w.sent) pictures") : .failed("no picture of the screen came"))
    }
}
