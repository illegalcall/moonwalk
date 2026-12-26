import AppKit
import CoreVideo
import Foundation
import QuartzCore
import Synchronization
import Testing
@testable import MoonwalkClient

/// A picture of 768 cells at rest, with some of them set.
private func picture(_ set: [Int: Float] = [:]) -> [Float] {
    var c = [Float](repeating: 40, count: 768)
    for (i, v) in set { c[i] = v }
    return c
}

private extension Glimpses.Repeat {
    var last: Double { rhythm.at(Double(rhythm.count)) }
}

/// Feeds 60 frames a second of `show(seconds)` and returns the first repeat found and when that was.
private func repeats(count: Int = 4, for seconds: Double = 8, _ show: (Double) -> [Float]) -> (Glimpses.Repeat, Double)? {
    var glimpses = Glimpses()
    for f in 0..<Int(seconds * 60) {
        let t = Double(f) / 60 + 0.004
        glimpses.add(show(t), at: t)
        if f % 2 == 0, let c = glimpses.repeats(count, at: t) { return (c, t) }
    }
    return nil
}

/// Seconds since the last of four pulses began, nil between and after them.
private func pulse(_ t: Double, every: Double, first: Double = 0.7, count: Int = 4) -> Double? {
    let k = ((t - first) / every).rounded(.down)
    return k >= 0 && k < Double(count) ? t - first - k * every : nil
}

@Test(arguments: [1.0, 0.72, 0.56, 0.43]) func pulsesAreFoundAtAnyInterval(every: Double) throws {
    let shows: [(String, (Double) -> [Float])] = [
        ("flash", { t in picture((pulse(t, every: every) ?? 1) < 0.1 ? [5: 200, 6: 180] : [:]) }),
        ("fade", { t in picture(pulse(t, every: every).map { [5: 40 + 160 * Float(max(0, 1 - $0 / (every * 0.9)))] } ?? [:]) }),
        ("half", { t in picture((pulse(t, every: every) ?? 9) < every / 2 ? [5: 200] : [:]) }),
        ("turns", { t in picture((pulse(t, every: every) ?? 9) < 0.15 ? [20 * Int((t - 0.7) / every): 200] : [:]) }),
        // The button that started it goes away, and a clock runs in the same region.
        ("start", { t in picture([1: t < 0.2 ? 255 : 40, 2: t < 0.2 ? 255 : 40, 9: 40 + Float(Int(t * 10) % 7), 5: (pulse(t, every: every) ?? 1) < 0.1 ? 200 : 40]) }),
    ]
    for (name, show) in shows {
        let (c, at) = try #require(repeats(show), "\(name) every \(every) s")
        #expect(c.times.count == 4 && abs(c.rhythm.interval - every) < 0.009, "\(name) \(c)")
        #expect(abs(c.last - (0.7 + 3 * every)) < 0.02 && at - c.last < 0.06, "\(name) \(c) found at \(at)")
    }
}

@Test func stepsThatNeverComeBackRepeatToo() throws {
    // Like a number that counts down.
    let (c, _) = try #require(repeats(count: 3) { t in picture([Int(max(0, t + 0.5)): 200, 30: 90 + 20 * Float(Int(max(0, t + 0.5)))]) })
    #expect(c.times.count == 3 && abs(c.rhythm.interval - 1) < 0.02 && abs(c.last - 2.5) < 0.03)
}

@Test func fewerThanAskedForStillGiveTheInterval() throws {
    let (c, at) = try #require(repeats { t in picture((pulse(t, every: 0.6, count: 3) ?? 1) < 0.1 ? [5: 200] : [:]) })
    #expect(c.times.count == 3 && abs(c.rhythm.interval - 0.6) < 0.01 && at - c.last < 0.9)
}

@Test func aStillOrIrregularRegionDoesNotRepeat() {
    #expect(repeats { _ in picture() } == nil)
    let on = [0.5, 0.9, 1.9, 2.1, 3.6, 4.0, 5.5, 5.8, 7.0]
    #expect(repeats { t in picture(on.contains { t >= $0 && t < $0 + 0.08 } ? [5: 200] : [:]) } == nil)
    #expect(repeats { t in picture([Int(t * 60) % 600: 200]) } == nil, "a thing that moves all the time does not repeat")
}

/// A BGRA picture of 640 x 480 points, or of `view`, grey with rectangles of other colours. Small, since a debug build is slow.
/// `down` is the scale of its height, `scale` if nil.
private func bgra(_ rects: [(CGRect, r: UInt8, g: UInt8, b: UInt8)] = [], scale: Double = 0.1, down: Double? = nil, view: CGRect = CGRect(x: 0, y: 0, width: 640, height: 480)) -> CVPixelBuffer {
    var made: CVPixelBuffer?
    let down = down ?? scale
    CVPixelBufferCreate(nil, Int(view.width * scale), Int(view.height * down), kCVPixelFormatType_32BGRA, nil, &made)
    CVPixelBufferLockBaseAddress(made!, [])
    let base = CVPixelBufferGetBaseAddress(made!)!.assumingMemoryBound(to: UInt8.self), row = CVPixelBufferGetBytesPerRow(made!)
    memset(base, 120, row * Int(view.height * down))
    for (f, r, g, b) in rects.map({ ($0.0.intersection(view).offsetBy(dx: -view.minX, dy: -view.minY), $0.r, $0.g, $0.b) }) where !f.isNull {
        for y in Int(f.minY * down)..<Int(f.maxY * down) { for x in Int(f.minX * scale)..<Int(f.maxX * scale) { (base[y * row + x * 4], base[y * row + x * 4 + 1], base[y * row + x * 4 + 2]) = (b, g, r) } }
    }
    CVPixelBufferUnlockBaseAddress(made!, [])
    return made!
}

private func box(_ x: Double, _ y: Double, _ size: Double = 40) -> CGRect { CGRect(x: x, y: y, width: size, height: size) }

/// A session whose `when` steps see `show(seconds since the call)` at 60 pictures a second.
private func watching(for seconds: Double = 5, _ show: @escaping @Sendable (Double) -> CVPixelBuffer) -> (Session, () -> [Done], CFTimeInterval) {
    let (s, done) = recording(), start = CACurrentMediaTime()
    s.displays = { [DisplayInfo(id: 1, name: "a", bounds: CGRect(x: 0, y: 0, width: 640, height: 480), scale: 1, main: true)] }
    s.openEye = { eye in
        let feed = DispatchQueue(label: "feed")
        for f in 0..<Int(seconds * 60) {
            feed.asyncAfter(deadline: .now() + Double(f) / 60) { let t = CACurrentMediaTime(); eye.show(show(t - start), at: t) }
        }
    }
    return (s, done, start)
}

private func when(_ more: String) -> String { #"{"id":"w","action":"when","region":[0,0,640,480],"ms":3000,\#(more)}"# }

private func ended(_ s: Session) async throws -> [[String: Any]] {
    try await waitSent(s) { $0.contains { ["plan.completed", "computer.input.nack"].contains($0["type"] as? String) || $0["ok"] as? Bool == false } }
}

@Test(.inTime, arguments: [#""seen":"change""#, ##""seen":{"color":"#e02020"}"##]) func anInputFollowsAtOnceWhatIsSeenWhereItIs(seen: String) async throws {
    // Something grey moves all the time in the second case, which does not matter to a colour.
    let colored = seen.contains("color")
    let (s, done, start) = watching { t in bgra((colored ? [(box(Double(Int(t * 300) % 500), 20), r: 60, g: 60, b: 60)] : []) + (t > 0.7 ? [(box(400, 300), r: 230, g: 40, b: 30)] : [])) }
    deliver(s, plan([when(seen), #"{"id":"c1","action":"click","target":"seen"}"#, #"{"id":"c2","action":"key","keys":["space"],"at_ms":300}"#]))
    _ = try await ended(s)
    let d = done()
    try #require(d.count == 2, "\(s.q.sync { s.outbox })")
    #expect((0.7..<1.2).contains(d[0].at - start) && (0.98..<1.4).contains(d[1].at - start), "\(d.map { ($0.at - start, $0.action) }) \(results(s))")
    guard case .click(let p, _, _) = d[0].action else { Issue.record("\(d)"); return }
    #expect(abs(p.x - 420) < 12 && abs(p.y - 320) < 12, "\(p)")
    #expect((results(s)[1]["at_ms"] as? Int).map { (0..<500).contains($0) } == true, "\(results(s))")
}

@Test(.inTime) func aColourThatComesRightAfterAClickIsSeen() async throws {
    let click = Mutex(0.0)
    let (s, done, start) = watching { t in bgra(click.withLock { $0 > 0 && t > $0 + 0.05 } ? [(box(400, 300), r: 230, g: 40, b: 30)] : []) }
    let perform = s.perform
    s.perform = { a in
        click.withLock { if $0 == 0 { $0 = CACurrentMediaTime() - start } }
        perform?(a)
    }
    deliver(s, plan([#"{"id":"c0","action":"click","x":60,"y":60,"at_ms":0}"#, when(##""seen":{"color":"#e02020"}"##), #"{"id":"c1","action":"click","target":"seen"}"#]))
    _ = try await ended(s)
    let d = done()
    #expect(d.count == 2 && d[1].at - d[0].at < 0.5, "\(d.map(\.at)) \(results(s))")
}

@Test(.inTime) func aMovingThingIsClickedWhereItIsBy() async throws {
    let x: @Sendable (Double) -> Double = { 60 + 220 * $0 }
    let (s, done, start) = watching(for: 2.4) { t in bgra([(box(x(t), 200), r: 230, g: 40, b: 30)]) }
    deliver(s, plan([when(#""seen":"change""#), #"{"id":"c1","action":"click","target":"seen","at_ms":900}"#]))
    _ = try await ended(s)
    let d = try #require(done().first)
    guard case .click(let p, _, _) = d.action else { Issue.record("\(d)"); return }
    #expect(abs(p.x - x(d.at - start) - 20) < 25 && abs(p.y - 220) < 12, "\(p.x) for \(x(d.at - start) + 20)")
}

@Test(.inTime, arguments: [#""seen":"change""#, ##""seen":{"color":"#e02020"}"##]) func aMovingThingIsClickedAtOnceWhereItIs(seen: String) async throws {
    // The captured display shows it too, as it was a tenth of a second ago.
    let x: @Sendable (Double) -> Double = { 60 + 260 * $0 }
    let (s, done, start) = watching(for: 2) { t in bgra([(box(x(t), 200), r: 230, g: 40, b: 30)], scale: 0.4, down: 0.1) }
    s.displays = { [DisplayInfo(id: 1, name: "a", bounds: CGRect(x: 0, y: 0, width: 640, height: 480), scale: 1, main: true)] }
    s.q.sync {
        s.glances = Glances(bounds: CGRect(x: 0, y: 0, width: 640, height: 480))
        for k in 0..<4 {
            var cells = [UInt8](repeating: 128, count: 54 * 40 * 3)
            for i in 0..<9 { let c = (17 + i / 3) * 54 + 1 + k + i % 3; (cells[c], cells[2160 + 2 * c], cells[2161 + 2 * c]) = (100, 90, 220) }
            _ = s.glances.add(Glance(t: start - 0.35 + Double(k) / 10, cells: cells))
        }
        s.pictureAt = start - 0.35
    }
    deliver(s, plan([when(seen), #"{"id":"c1","action":"click","target":"seen","at_ms":0}"#]))
    _ = try await ended(s)
    let d = try #require(done().first)
    guard case .click(let p, _, _) = d.action else { Issue.record("\(d)"); return }
    #expect(abs(p.x - x(d.at - start) - 20) < 14 && abs(p.y - 220) < 12 && d.at - start < 0.6, "\(p) for \(x(d.at - start) + 20) after \(d.at - start)")
}

/// An eye that began `seconds` before the time 0 and has seen a box of 48 points with its centre at `at(time)`. `other` stands still and
/// looks the same. What came between the first picture and the last 0.2 s is left out, since it is not used.
private func eye(_ seen: Seen, _ region: CGRect, for seconds: Double, other: CGRect? = nil, _ at: (Double) -> CGPoint?) -> Eye {
    let eye = Eye(region: region, seen: seen, screen: CGRect(x: 0, y: 0, width: 640, height: 480))
    for f in [-Int(seconds * 60)] + Array(-12...0) {
        let t = Double(f) / 60, p = at(t)
        let boxes = [other, p.map { CGRect(x: $0.x - 24, y: $0.y - 24, width: 48, height: 48) }].compactMap(\.self)
        eye.show(bgra(boxes.map { ($0, r: 230, g: 40, b: 30) }, scale: 0.5, view: eye.view), at: t)
    }
    return eye
}

private let red = Seen.color(Hue("#e02020")!), all = CGRect(x: 0, y: 0, width: 640, height: 480)
private let strip = CGRect(x: 0, y: 200, width: 640, height: 50), column = CGRect(x: 300, y: 0, width: 60, height: 480)

/// One after the other: they draw many pictures without a pause, and the timed tests need the threads.
@Suite(.serialized) struct FollowingTests {
    @Test(arguments: [(red, all, 190, 110), (.change, all, -60, 230), (red, strip, 260, 30), (.change, strip, 190, 110),
                                   (red, column, -60, 230), (.change, column, 260, 30)] as [(Seen, CGRect, Double, Double)])
    func aMovingThingIsPlacedWhereItIsBy(seen: Seen, region: CGRect, vx: Double, vy: Double) throws {
        let at = { (t: Double) in CGPoint(x: 325 + vx * t, y: 215 + vy * t) }
        let p = try #require(eye(seen, region, for: 0.4, at).place(at: 0.06)), to = at(0.06)
        #expect(hypot(p.x - to.x, p.y - to.y) < 5, "\(p) for \(to)")
    }

    @Test func whatComesInIsNotMistakenForAnotherThingOfItsColourInTheMargin() throws {
        let at = { (t: Double) in CGPoint(x: 300 + 150 * t, y: 262 - 150 * t) }
        let p = try #require(eye(red, strip, for: 0.4, other: CGRect(x: 10, y: 138, width: 60, height: 40), at).place(at: 0.06)), to = at(0.06)
        #expect(hypot(p.x - to.x, p.y - to.y) < 5, "\(p) for \(to)")
    }

    @Test(arguments: [red, .change]) func afterATurnAMovingThingIsPlacedOnItsNewWay(seen: Seen) throws {
        // Pictures of a display 1700 points wide, of which each cell of the region is 34 points.
        let screen = CGRect(x: 0, y: 0, width: 1700, height: 900), region = CGRect(x: 30, y: 300, width: 960, height: 60)
        for (turn, start) in [(0.085, 100.0), (0.12, 111), (0.3, 122), (1, 133)] {
            let at = { (t: Double) in CGPoint(x: start + 170 * abs(t + turn), y: 310 + 90 * t) }, eye = Eye(region: region, seen: seen, screen: screen)
            for f in [-36] + Array(-12...0) {
                let c = at(Double(f) / 60)
                eye.show(bgra([(CGRect(x: c.x - 24, y: c.y - 24, width: 48, height: 48), r: 230, g: 40, b: 30)], scale: 1, view: eye.view), at: Double(f) / 60)
            }
            let p = try #require(eye.place(at: 0.06)), to = at(0.06)
            #expect(hypot(p.x - to.x, p.y - to.y) < 6, "turn \(turn), start \(start): \(p) for \(to)")
        }
    }

    @Test(arguments: [red, .change]) func onlyWhatMovesIsWaitedFor(seen: Seen) throws {
        let wait = { (seconds: Double, at: (Double) -> CGPoint?) in eye(seen, strip, for: seconds, at).untilFollowed(now: 0) }
        #expect(wait(1) { $0 >= 0 ? CGPoint(x: 300, y: 220) : nil } == 0)
        #expect(wait(1) { $0 >= -0.05 ? CGPoint(x: 300, y: 220) : nil } == 0)
        // It came into the region from above, long after the wait began.
        #expect(wait(1) { CGPoint(x: 300, y: 160 + 300 * $0) } == 0)
        #expect((0.01...0.12).contains(wait(1) { $0 > -0.06 ? CGPoint(x: 300, y: 200 + 300 * $0) : nil }))
    }

    @Test func whatStandsStillIsClickedInItsRegionEvenIfMoreChanged() throws {
        let eye = Eye(region: CGRect(x: 0, y: 100, width: 40, height: 40), seen: .change, screen: CGRect(x: 0, y: 0, width: 640, height: 480))
        eye.show(bgra(view: eye.view), at: 0)
        eye.show(bgra([(CGRect(x: 0, y: 0, width: 640, height: 480), r: 20, g: 90, b: 230)], view: eye.view), at: 0.5)
        #expect(eye.untilFollowed(now: 0.5) == 0)
        let p = try #require(eye.place(at: 0.56))
        #expect(abs(p.x - 20) < 2 && abs(p.y - 120) < 2, "\(p)")
    }

    /// An eye that has seen this box of 48 points, its lower half in another colour if `two`, in pictures at these times.
    private func eyeOf(_ seen: Seen, pictures: [Double], two: Bool = false, _ at: (Double) -> CGPoint?) -> Eye {
        let eye = Eye(region: all, seen: seen, screen: all)
        for t in pictures { show(eye, t, two: two, at(t)) }
        return eye
    }

    private func show(_ eye: Eye, _ t: Double, two: Bool = false, _ p: CGPoint?) {
        let box = p.map { [(CGRect(x: $0.x - 24, y: $0.y - 24, width: 48, height: 48), r: UInt8(230), g: UInt8(40), b: UInt8(30)),
                           (CGRect(x: $0.x - 24, y: $0.y, width: 48, height: two ? 24 : 0), r: 30, g: 60, b: 220)] }
        eye.show(bgra(box ?? [], scale: 0.5, view: eye.view), at: t)
    }

    private func off(_ eye: Eye, at t: Double, _ to: CGPoint) throws -> Double {
        let p = try #require(eye.place(at: t))
        return hypot(p.x - to.x, p.y - to.y)
    }

    @Test(arguments: [(red, false), (.change, false), (.change, true)] as [(Seen, Bool)], [0.033, 0.04, 0.06, 0.1])
    func fewPicturesOfAMovingThingAreEnough(what: (seen: Seen, two: Bool), gap: Double) throws {
        let at = { (t: Double) in CGPoint(x: 80 + 260 * t, y: 220) }
        var t = gap
        let eye = eyeOf(what.seen, pictures: [0, t], two: what.two, at)
        while eye.untilFollowed(now: t + 0.01) > 0, t < 0.5 { t += gap; show(eye, t, two: what.two, at(t)) }
        #expect(t < 0.17, "followed after \(t) s")
        #expect(try off(eye, at: t + 0.03, at(t + 0.03)) < 8)
    }

    @Test(arguments: [red, .change]) func aLateCaptureIsNotTakenForStandingStill(seen: Seen) throws {
        let at = { (t: Double) in CGPoint(x: 325 + 190 * t, y: 215) }, pictures = [-0.4] + (-12...0).map { Double($0) / 60 }
        let late = eyeOf(seen, pictures: pictures, at)
        #expect((0.01...0.1).contains(late.untilFollowed(now: 0.11)) && late.untilFollowed(now: 0.16) == 0)
        #expect(try off(late, at: 0.18, at(0.18)) < 8)
        let stopped = eyeOf(seen, pictures: pictures, at)
        for f in 1...6 { stopped.show(nil, at: Double(f) / 60) }
        #expect(stopped.untilFollowed(now: 0.11) == 0)
        #expect(try off(stopped, at: 0.13, at(0)) < 5)
    }

    @Test(arguments: [red, .change]) func whatJumpsAndStandsIsClickedAtOnceAtItsNewPlace(seen: Seen) throws {
        let eye = eyeOf(seen, pictures: [0, 0.5]) { CGPoint(x: $0 < 0.5 ? 100 : 500, y: 220) }
        #expect(eye.untilFollowed(now: 0.51) == 0)
        #expect(try off(eye, at: 0.53, CGPoint(x: 500, y: 220)) < 5)
    }

    @Test(arguments: [red, .change]) func whatStoodAndThenMovesIsFollowed(seen: Seen) throws {
        let at = { (t: Double) in CGPoint(x: 100 + 260 * max(0, t), y: 220) }
        let eye = eyeOf(seen, pictures: [-1, 0.017, 0.033], at)
        #expect(eye.untilFollowed(now: 0.04) > 0)
        for f in 3...8 { show(eye, Double(f) / 60, at(Double(f) / 60)) }
        #expect(eye.untilFollowed(now: 0.14) == 0)
        #expect(try off(eye, at: 0.16, at(0.16)) < 8)
    }

    /// An eye for #95c3e8 that has seen a page in another shade of it, with a thing of 40 points in its own shade at `at(time)`.
    private func eyeOnItsShade(_ pictures: [Double], page: (UInt8, UInt8, UInt8) = (0x2b, 0x87, 0xd1), _ at: (Double) -> CGPoint?) -> Eye {
        let eye = Eye(region: all, seen: .color(Hue("#95c3e8")!), screen: all)
        for t in pictures {
            let box = at(t).map { [(CGRect(x: $0.x - 20, y: $0.y - 20, width: 40, height: 40), r: UInt8(0x95), g: UInt8(0xc3), b: UInt8(0xe8))] } ?? []
            eye.show(bgra([(all, r: page.0, g: page.1, b: page.2)] + box, scale: 0.5, view: eye.view), at: t)
        }
        return eye
    }

    @Test func theNearestShadeIsTheThingAndNotAPageOfItsColour() throws {
        #expect(try off(eyeOnItsShade([0, 0.5]) { _ in CGPoint(x: 68, y: 163) }, at: 0.56, CGPoint(x: 68, y: 163)) < 5)
        let at = { (t: Double) in CGPoint(x: 325 + 190 * t, y: 215 + 60 * t) }
        #expect(try off(eyeOnItsShade([-0.4] + (-12...0).map { Double($0) / 60 }, at), at: 0.06, at(0.06)) < 5)
        // Nothing nearer is there, so the shade that fills the region is what was asked for.
        #expect(try off(eyeOnItsShade([0, 0.5]) { _ in nil }, at: 0.56, CGPoint(x: 320, y: 240)) < 12)
    }

    @Test(.inTime, arguments: [true, false]) func aThingThatComesOnAPageOfItsColourIsSeen(comes: Bool) async throws {
        let start = CACurrentMediaTime(), told = Mutex<[Bool]>([])
        let eye = eyeOnItsShade([start - 0.1]) { _ in nil }
        eye.begin(grace: 0, limit: 0.5) { sight in told.withLock { $0.append(sight != nil) } }
        try await Task.sleep(for: .milliseconds(100))
        let box = (CGRect(x: 48, y: 143, width: 40, height: 40), r: UInt8(0x95), g: UInt8(0xc3), b: UInt8(0xe8))
        eye.show(bgra([(all, r: 0x2b, g: 0x87, b: 0xd1)] + (comes ? [box] : []), scale: 0.5, view: eye.view), at: CACurrentMediaTime())
        for _ in 0..<100 where told.withLock({ $0.isEmpty }) { try await Task.sleep(for: .milliseconds(10)) }
        #expect(told.withLock { $0 } == [comes])
    }

    @Test func aThingThatStoppedIsNotFollowedFurther() throws {
        let eye = eye(red, all, for: 0.4) { CGPoint(x: 300 + 300 * min(-0.15, $0), y: 200) }
        #expect(try abs(#require(eye.place(at: 0.06)).x - 255) < 3)
    }
}

@Test(.inTime) func stillIsSeenWhenTheChangesEnd() async throws {
    let (s, done, start) = watching { t in bgra([(CGRect(x: 0, y: 200, width: 640 * min(1, t / 0.8), height: 30), r: 20, g: 90, b: 230)]) }
    deliver(s, plan([when(#""seen":"still","quiet_ms":300"#), click(1)]))
    _ = try await ended(s)
    let t = try #require(done().first).at - start
    #expect((1.08..<1.35).contains(t), "\(t)")
}

@Test(.inTime) func stepsFollowARepeatInItsIntervals() async throws {
    let every = 0.45, first = 0.6, late = Mutex<[Double: Double]>([:])
    let (s, done, start) = watching { t in
        let k = ((t - first) / every).rounded(.down), after = t - first - k * every
        guard k >= 0, k < 4, after < 0.1 else { return bgra() }
        late.withLock { $0[k] = $0[k] ?? after }
        return bgra([(box(100, 100), r: 255, g: 255, b: 255)])
    }
    deliver(s, plan([when(#""seen":"repeat""#)] + (1...4).map { click($0, #","at_interval":\#($0)"#) }))
    _ = try await waitSent(s) { $0.contains { $0["type"] as? String == "plan.step_result" } }
    let told = CACurrentMediaTime() - start
    _ = try await ended(s)
    // The app can only follow the beats as they were shown, on the straight line through them.
    let shown = late.withLock { $0 }, by = shown.values.reduce(0, +) / Double(shown.count)
    let slope = shown.reduce(0) { $0 + ($1.key - 1.5) * $1.value } / 5
    func gaps(_ later: Int) -> [Double] {
        done().enumerated().map { let k = Double(4 + later + $0); return ($1.at - start - first - k * every - by - slope * (k - 1.5)) * 1000 }
    }
    // Told too late for the next beat, it joins a later one.
    let missed = max(0, Int(((told + 0.05 - first) / every - 4).rounded(.up)))
    let off = (0...missed).map(gaps).min { $0.map(abs).max() ?? 0 < $1.map(abs).max() ?? 0 }!
    #expect(off.count == 4 && off.map(abs).sorted()[2] < 30, "\(off) \(shown), told at \(told)")  // on a busy Mac one can be held up
    #expect((results(s)[0]["detail"] as? String)?.hasPrefix("changes at ms -1") == true, "\(results(s)[0])")
}

@Test(.inTime) func stepsKeepUpWithABeatThatSlowsDown() async throws {
    let on: @Sendable (Int) -> Double = { 0.6 + 0.36 * (Double($0) + 0.002 * Double($0 * $0)) }
    let (s, done, start) = watching(for: 7) { t in
        bgra((0..<13).contains { t >= on($0) && t < on($0) + 0.1 } ? [(box(100, 100), r: 255, g: 255, b: 255)] : [])
    }
    deliver(s, plan([when(#""seen":"repeat""#)] + (1...8).map { click($0, #","at_interval":\#($0)"#) }))
    _ = try await ended(s)
    let off = done().enumerated().map { ($1.at - start - on(4 + $0)) * 1000 }
    #expect(off.count == 8 && off.map(abs).sorted()[6] < 35, "\(off)")
}

/// How far each of eight clicks is from its beat, in ms, when they follow four beats of 0.6 s seen at 60 pictures a second.
/// `shown`: whether beat `k` is shown, and when, for a click at the given time.
private func followed(_ shown: (Int, Double) -> Double?) throws -> [Double] {
    func seen(_ t: Double) -> Double { (t * 60).rounded(.up) / 60 }
    func add(_ g: inout Glimpses, _ t: Double) {
        g.add(picture([5: 200]), at: seen(t))
        g.add(picture(), at: seen(t + 0.1))
    }
    var glimpses = Glimpses(), clicks: [Double] = []
    glimpses.add(picture(), at: 0)
    for k in 0..<4 { add(&glimpses, 0.707 + 0.6 * Double(k)) }
    var r = try #require(glimpses.repeats(4, at: 2.7))
    return (4..<12).map { k in
        glimpses.follow(&r, inputs: clicks)
        clicks.append(r.rhythm.at(Double(k)))
        if let t = shown(k, clicks.last!) { add(&glimpses, t) }
        return (clicks.last! - 0.707 - 0.6 * Double(k)) * 1000
    }
}

@Test func aBeatThatIsMissingOrLateMovesNoStepFar() throws {
    let off = try followed { k, _ in k == 6 ? nil : 0.707 + 0.6 * Double(k) + (k == 8 ? 0.05 : 0) }
    #expect(off.allSatisfy { abs($0) < 30 }, "\(off)")
}

@Test(arguments: [0.02, 0.09]) func aLightThatOnlyAnswersOurClicksDoesNotSlowThemDown(after: Double) throws {
    let off = try followed { $1 + after }
    #expect(off.allSatisfy { abs($0) < 30 }, "\(off)")
}

@Test(.inTime) func whatIsNotSeenEndsThePlanAndStopEndsTheWait() async throws {
    let (s, done, _) = watching { _ in bgra() }
    deliver(s, plan([#"{"id":"w","action":"when","region":[0,0,640,480],"ms":300}"#, click(1)]))
    let m = try await ended(s)
    #expect("\(m)".contains("not seen within 300 ms") && done().isEmpty && s.q.sync { s.eyes.isEmpty && !s.busy })
    deliver(s, plan([when(#""seen":"change""#), click(1)]).replacingOccurrences(of: "p1", with: "p2"))
    try await Task.sleep(for: .milliseconds(300))
    s.q.async { s.handle(Data(#"{"type":"plan.cancel","plan_id":"p2"}"#.utf8)) }
    try await Task.sleep(for: .milliseconds(100))
    #expect(done().isEmpty && s.q.sync { s.eyes.isEmpty && !s.busy })
}

/// A light in a page that is loaded again: `colours` one after the other, each from a time in seconds.
private func light(_ t: Double, _ colours: [(from: Double, r: UInt8, g: UInt8, b: UInt8)]) -> CVPixelBuffer {
    let c = colours.last { $0.from <= t } ?? colours[0]
    return bgra([(box(300, 200, 100), r: c.r, g: c.g, b: c.b)])
}

private let greenSeen = ##""seen":{"color":"#22bb22"}"##

@Test(.inTime, arguments: [false, true]) func aColourThatWasThereCountsWhenItComesBack(waitsForRedFirst: Bool) async throws {
    // Green still from before the click, white while the page loads, red, green.
    let (s, done, start) = watching(for: 2) { t in light(t, [(0, 34, 187, 34), (0.3, 255, 255, 255), (0.4, 204, 34, 34), (1.2, 34, 187, 34)]) }
    let red = when(##""seen":{"color":"#cc2222"}"##).replacingOccurrences(of: #""w""#, with: #""r""#)
    deliver(s, plan([#"{"id":"c0","action":"click","x":60,"y":60,"at_ms":0}"#] + (waitsForRedFirst ? [red] : []) + [when(greenSeen), click(1)]))
    _ = try await ended(s)
    let d = done()
    #expect(d.count == 2 && (1.2..<1.6).contains(d[1].at - start), "\(d.map { $0.at - start }) \(results(s))")
}

@Test(.inTime) func aColourThatIsGoneForAMomentIsNotNew() async throws {
    let (s, done, _) = watching(for: 1.6) { t in light(t, [(0, 34, 187, 34), (0.4, 255, 255, 255), (0.55, 34, 187, 34)]) }
    deliver(s, plan([#"{"id":"c0","action":"click","x":60,"y":60,"at_ms":0}"#, when(greenSeen).replacingOccurrences(of: "3000", with: "1200"), click(1)]))
    _ = try await ended(s)
    #expect(done().count == 1, "\(results(s))")
}

@Test(.inTime, arguments: [false, true]) func aColourThatIsThereCountsOnlyIfClaudeCouldNotSeeIt(claudeSawIt: Bool) async throws {
    let (s, done, start) = watching(for: 1) { t in light(t, [(0, 34, 187, 34)]) }
    s.q.sync {
        s.pictureAt = start - 1
        s.glances = Glances(bounds: CGRect(x: 0, y: 0, width: 640, height: 480))
        _ = s.glances.add(Glance(t: start - (claudeSawIt ? 1 : 0.5), cells: [UInt8](repeating: 128, count: 54 * 40 * 3)))
    }
    deliver(s, plan([when(greenSeen).replacingOccurrences(of: "3000", with: "700"), click(1)]))
    _ = try await ended(s)
    #expect(done().count == (claudeSawIt ? 0 : 1) && done().allSatisfy { $0.at - start < 0.4 }, "\(results(s))")
}

@Test func aTextMayEndInASign() {
    for (text, line) in [("10.", "10.6"), ("3:", "3:05 left"), ("99%", "Loading 99% done"), ("99%", "99%"), ("level 10", "Level 10 done"), ("$5", "for $5")] {
        #expect(wholeWords(text, in: line) != nil, "\(text) in \(line)")
    }
    for (text, line) in [("10.", "110.6"), ("10", "105"), ("3:", "13:05"), ("99%", "199%"), ("ready", "already")] {
        #expect(wholeWords(text, in: line) == nil, "\(text) in \(line)")
    }
}

@Test(.inTime) func aButtonIsPressedAsSoonAsItCanBe() async throws {
    // Its name and place change when it can be pressed, and no notification tells of it.
    let (s, done) = recording(), start = CACurrentMediaTime()
    let now: @Sendable () -> AXNode = {
        let on = CACurrentMediaTime() - start > 0.6
        return AXNode(role: "AXButton", name: on ? "Skip" : "Skip in 1", frame: CGRect(x: on ? 100 : 200, y: 50, width: 40, height: 20), enabled: on)
    }
    s.ax = AXTracker(app: { FocusedApp(pid: 42, name: "Notes") },
                     reader: { _, _ in AXWindowSnapshot(window: nil, title: "", elements: [(AXUIElementCreateApplication(90_051), now())]) },
                     elementReader: { _ in now() }) { [s] text in s.q.async { s.axMessage(text) } }
    s.ax.snapshotNow()
    deliver(s, plan([#"{"id":"w","action":"when","seen":{"enabled":{"role":"AXButton","name":"Skip"}},"ms":3000}"#,
                     #"{"id":"c1","action":"click","target":{"role":"AXButton","name":"Skip"}}"#]))
    _ = try await ended(s)
    let d = try #require(done().first, "\(s.q.sync { s.outbox })")
    guard case .click(let p, _, _) = d.action else { Issue.record("\(d)"); return }
    #expect((0.6..<0.9).contains(d.at - start) && p == CGPoint(x: 120, y: 60), "\(d.at - start) \(p)")
}

/// Runs `step` on an element that is on `after` seconds from now, with another name then if `on` is given: the results, the
/// clicks and when all began. `looked` hears of each look at the element, and whether it was on.
private func clickOn(_ role: String, after: Double, on: String = "Move to Trash", _ step: String, looked: @escaping @Sendable (Bool) -> Void = { _ in }) async throws -> ([[String: Any]], [Done], CFTimeInterval) {
    let (s, done) = recording(), start = CACurrentMediaTime()
    let now: @Sendable () -> AXNode = {
        let isOn = CACurrentMediaTime() - start >= after
        looked(isOn)
        return AXNode(role: role, name: isOn ? on : "Move to Trash", frame: CGRect(x: 100, y: 50, width: 40, height: 20), enabled: isOn)
    }
    s.ax = AXTracker(app: { FocusedApp(pid: 42, name: "Notes") },
                     reader: { _, _ in AXWindowSnapshot(window: nil, title: "", elements: [(AXUIElementCreateApplication(90_052), now())]) },
                     elementReader: { _ in now() }) { [s] text in s.q.async { s.axMessage(text) } }
    s.ax.snapshotNow()
    deliver(s, plan([step]))
    return (try await ended(s), done(), start)
}

@Test(.inTime, arguments: ["AXButton", "AXMenuItem"]) func aClickWaitsUntilItsTargetIsOn(role: String) async throws {
    let step = #"{"id":"c1","action":"click","target":{"role":"\#(role)","name":"Move to Trash"}}"#
    let looks = Mutex((off: 0, on: 0))
    let (_, done, start) = try await clickOn(role, after: 0.6, step) { isOn in looks.withLock { if isOn { $0.on += 1 } else { $0.off += 1 } } }
    let at = try #require(done.first).at - start, (off, on) = looks.withLock { $0 }
    #expect(done.count == 1 && at >= 0.6, "\(at)")
    // Looks, not seconds: about 28 while it is off, and the first that sees it on clicks. The rest can come after the click.
    #expect(off >= 5 && on <= 3, "\(off) looks while it was off, \(on) after")
}

@Test(.inTime, arguments: ["\"e1\"", #"{"name":"Move to Trash"}"#]) func aTargetThatGetsANewNameWhenItIsOnIsStillClicked(target: String) async throws {
    let step = #"{"id":"c1","action":"click","target":\#(target)}"#
    let (_, done, start) = try await clickOn("AXButton", after: 0.6, on: "Put in Trash", step)
    #expect(done.count == 1)
    #expect(try #require(done.first).at - start >= 0.6)
    let (m, other, _) = try await clickOn("AXButton", after: 0.6, on: "Buy", step)
    #expect(other.isEmpty && m.contains { $0["reason"] as? String == "target_not_found" }, "\(m)")
}

@Test(.inTime) func aTargetThatStaysOffIsNotClickedAndTheStepSaysSoAtOnce() async throws {
    let step = #"{"id":"c1","action":"click","target":{"name":"Move to Trash"},"check":{"appears":{"name":"Gone"}},"timeout_ms":8000}"#
    let (m, done, start) = try await clickOn("AXButton", after: 60, step)
    #expect(done.isEmpty && (1.5..<2.5).contains(CACurrentMediaTime() - start))
    #expect(m.contains { ($0["error"] as? String)?.contains(#"AXButton "Move to Trash" is off"#) == true }, "\(m)")
}

@Test(.inTime) func onlyAClickOnAControlWaits() async throws {
    // A drawn thing can say that it is off without meaning it, and a right click is for the menu.
    for (role, more) in [("AXImage", ""), ("AXButton", #","button":"right""#)] {
        let (_, done, start) = try await clickOn(role, after: 60, #"{"id":"c1","action":"click","target":{"name":"Move to Trash"}\#(more)}"#)
        #expect(try #require(done.first).at - start < 0.5, "\(role)\(more)")
    }
}

private let replace = #"{"type":"plan.cancel","plan_id":"p1","waiting":"w"}"#

@Test(.inTime) func aNewPlanTakesTheRestOnlyWhileItStillWaits() async throws {
    let (s, done, _) = watching { _ in bgra() }
    deliver(s, plan([when(#""seen":"change""#), click(1)]))
    try await Task.sleep(for: .milliseconds(200))
    s.q.async { s.handle(Data(replace.replacingOccurrences(of: #""w""#, with: #""c1""#).utf8)) }
    try await Task.sleep(for: .milliseconds(50))
    #expect(s.q.sync { s.plan != nil }, "another step is the one that waits")
    s.q.async { s.handle(Data(replace.utf8)) }
    let m = try await ended(s)
    #expect(m.last?["reason"] as? String == "replaced" && m.last?["id"] as? String == "w")
    deliver(s, plan([click(2)]).replacingOccurrences(of: "p1", with: "p2"))
    _ = try await waitSent(s) { $0.contains { $0["type"] as? String == "plan.completed" } }
    #expect(done().count == 1)
}

@Test(.inTime) func whatWasSeenIsClickedAlsoWhenANewPlanComesThen() async throws {
    // It moves, so the click follows it for a moment before it comes.
    let (s, done, start) = watching(for: 2) { t in bgra([(box(60 + 260 * t, 200), r: 230, g: 40, b: 30)]) }
    s.displays = { [DisplayInfo(id: 1, name: "a", bounds: CGRect(x: 0, y: 0, width: 640, height: 480), scale: 1, main: true)] }
    s.q.sync {
        s.glances = Glances(bounds: CGRect(x: 0, y: 0, width: 640, height: 480))
        for k in 0..<4 {
            var cells = [UInt8](repeating: 128, count: 54 * 40 * 3)
            for i in 0..<9 { let c = (17 + i / 3) * 54 + 1 + k + i % 3; (cells[c], cells[2160 + 2 * c], cells[2161 + 2 * c]) = (100, 90, 220) }
            _ = s.glances.add(Glance(t: start - 0.35 + Double(k) / 10, cells: cells))
        }
        s.pictureAt = start - 0.35
    }
    deliver(s, plan([when(#""seen":"change""#), #"{"id":"c1","action":"click","target":"seen","at_ms":0}"#]))
    // It comes before the session has heard what the eye saw.
    @Sendable func comes() {
        guard let eye = s.lastEye else { return s.q.asyncAfter(deadline: .now() + 0.001, execute: comes) }
        while !eye.fired { usleep(200) }
        s.handle(Data(replace.utf8))
    }
    s.q.async(execute: comes)
    let m = try await ended(s)
    #expect(done().count == 1 && m.last?["type"] as? String == "plan.completed", "\(m)")
}

@Test(.inTime) func aCheckNeedsNoPicture() async throws {
    let (s, done) = recording()
    deliver(s, plan([#"{"id":"w","action":"when","seen":{"appears":{"name":"Ready"}},"ms":3000}"#, click(1)]))
    try await Task.sleep(for: .milliseconds(200))
    #expect(done().isEmpty)
    s.ax.q.sync { _ = s.ax.state.update([(AXUIElementCreateApplication(90_050), node("AXButton", "Ready"))]) }
    _ = try await ended(s)
    #expect(done().count == 1)
}

@Test(.inTime) func whatCameUpDuringTheWaitDoesNotRefuseTheNextStep() async throws {
    let (s, _) = recording()
    s.openEye = { $0.show(bgra(), at: CACurrentMediaTime()) }
    deliver(s, plan([when(#""seen":"change""#), when(#""seen":"change""#).replacingOccurrences(of: #""w""#, with: #""v""#)]))
    try await Task.sleep(for: .milliseconds(200))
    let gone = CGRect(x: -9999, y: -9999, width: 5, height: 5)
    let eye = try #require(s.q.sync { s.plan!.baseline?.modals = [gone]; return s.lastEye })
    eye.show(bgra([(box(400, 300), r: 230, g: 40, b: 30)]), at: CACurrentMediaTime())
    _ = try await waitSent(s) { $0.contains { $0["id"] as? String == "w" } }
    #expect(s.q.sync { s.plan!.baseline.map { !$0.modals.contains(gone) } } == true)
}

@Test func wordsAreReadInAPicture() throws {
    let b = bgra(scale: 1)
    CVPixelBufferLockBaseAddress(b, [])
    let c = try #require(CGContext(data: CVPixelBufferGetBaseAddress(b), width: 640, height: 480, bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(b),
                                   space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue))
    c.textPosition = CGPoint(x: 300, y: 100)
    CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: "Level 10 done", attributes: [.font: NSFont.systemFont(ofSize: 30)])), c)
    CVPixelBufferUnlockBaseAddress(b, [])
    let at = try #require(find("level 10", in: b))
    #expect(abs(at.x * 640 - 355) < 40 && abs(at.y * 480 - 370) < 25, "\(at)")
    #expect(find("1", in: b) == nil && find("ready", in: b) == nil)
}

@Test func aColourMatchesItsShades() throws {
    let red = try #require(Hue("#e02020"))
    #expect(red.matches(Hue(200, 40, 50)) && red.matches(Hue(255, 60, 40)) && !red.matches(Hue(230, 140, 30)) && !red.matches(Hue(200, 200, 200)) && Hue("red") == nil)
    let white = try #require(Hue("#ffffff"))
    #expect(white.matches(Hue(240, 242, 245)) && !white.matches(Hue(120, 120, 120)))
    let blue = try #require(Hue("#95c3e8"))
    #expect(blue.nearness(blue) > blue.nearness(Hue(0x2b, 0x87, 0xd1)) && blue.nearness(Hue(0x2b, 0x87, 0xd1)) > 0 && blue.nearness(Hue(200, 40, 50)) == 0)
}
