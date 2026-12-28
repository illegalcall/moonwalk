import AppKit
import Testing
@testable import MoonwalkClient

private struct Random: RandomNumberGenerator {
    var s: UInt64
    mutating func next() -> UInt64 {
        s &+= 0x9E37_79B9_7F4A_7C15
        var z = s
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

/// Blobs of grey between `low` and `high`.
private func texture(_ seed: UInt64, _ low: CGFloat, _ high: CGFloat, size: Int = 400) -> CGImage {
    var r = Random(s: seed)
    let c = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
    for _ in 0..<700 {
        c.setFillColor(gray: .random(in: low...high, using: &r), alpha: 1)
        let d = CGFloat.random(in: 8...60, using: &r)
        c.fillEllipse(in: CGRect(x: .random(in: -20...CGFloat(size), using: &r), y: .random(in: -20...CGFloat(size), using: &r), width: d, height: d * 0.7))
    }
    return c.makeImage()!
}

private let area720 = CGRect(x: 0, y: 0, width: 1280, height: 720)
private let skin = texture(1, 0.3, 0.7), ground = texture(2, 0.35, 0.75), elsewhere = texture(3, 0, 1)

/// A frame of `area720`, or of its left `width` points, with `scale` pixels per point; `paint` draws from the top left.
private func frame(scale: CGFloat = 1, width: CGFloat = 1280, _ paint: (CGContext) -> Void) -> CVPixelBuffer {
    let w = Int(width * scale), h = Int(720 * scale)
    let c = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
    c.translateBy(x: 0, y: CGFloat(h))
    c.scaleBy(x: scale, y: -scale)
    paint(c)
    var b: CVPixelBuffer?
    CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, nil, &b)
    CVPixelBufferLockBaseAddress(b!, [])
    defer { CVPixelBufferUnlockBaseAddress(b!, []) }
    let to = CVPixelBufferGetBaseAddressOfPlane(b!, 0)!, row = CVPixelBufferGetBytesPerRowOfPlane(b!, 0)
    for y in 0..<h { memcpy(to + y * row, c.data! + y * w, w) }
    return b!
}

/// Where the ball is in frame `i`: it moves 12 points a frame and grows.
private func ball(_ i: Int) -> CGRect {
    let d = 180 * (1 + 0.01 * CGFloat(i))
    return CGRect(x: 200 + 12 * CGFloat(i) - d / 2, y: 300 + 4 * CGFloat(i) - d / 2, width: d, height: d)
}
private func video(_ i: Int, cut: Bool = false, scale: CGFloat = 0.5) -> CVPixelBuffer {
    frame(scale: scale) { c in
        c.draw(cut ? elsewhere : ground, in: area720)
        guard !cut else { return }
        c.addEllipse(in: ball(i)); c.clip(); c.draw(skin, in: ball(i))
    }
}
private var ballOutline: CGPath { CGPath(ellipseIn: ball(0), transform: nil) }

private func distance(_ a: CGRect, _ b: CGRect) -> CGFloat { hypot(a.midX - b.midX, a.midY - b.midY) }

/// One at a time and at low priority: without optimization these take whole cores, which the tests of timing need.
@Suite(.serialized) struct Following {
    @Test func trackerStaysOnAMovingAndGrowingThingAndNoticesACut() throws {
        var t = try #require(PictureTracker(Pyramid(video(0, scale: 1))!, outline: ballOutline))
        for i in 1...30 {
            let step = t.step(Pyramid(video(i, scale: 1))!)
            let m = try #require(step, "lost in frame \(i)")
            let at = ball(0).applying(m), truth = ball(i)
            #expect(distance(at, truth) < 1.5 && abs(at.width / truth.width - 1) < 0.03, "frame \(i): \(at), not \(truth)")
        }
        let lost = (31...40).first { t.step(Pyramid(video($0, cut: true, scale: 1))!) == nil }
        #expect(lost == 34)
    }

    @Test func trackerBearsAFrameOfAnotherSize() throws {
        func still(_ scale: CGFloat) -> Pyramid { Pyramid(frame(scale: scale) { $0.draw(ground, in: area720) })! }
        for scale in [0.5, 2] {
            var t = try #require(PictureTracker(still(1), outline: CGPath(rect: CGRect(x: 900, y: 450, width: 240, height: 180), transform: nil)))
            _ = t.step(still(scale))
            let back = t.step(still(1)), m = try #require(back)
            #expect(abs(m.tx) < 1 && abs(m.ty) < 1, "\(m)")
        }
    }

    @Test func trackerComparesOnlyWhatASmallerFrameShows() throws {
        // A read past the end of a row gives the black at the start of the next one.
        func still(_ width: CGFloat) -> Pyramid {
            Pyramid(frame(width: width) { c in c.draw(ground, in: area720); c.setFillColor(gray: 0, alpha: 1); c.fill(CGRect(x: 0, y: 0, width: 200, height: 720)) })!
        }
        var t = try #require(PictureTracker(still(1280), outline: CGPath(rect: CGRect(x: 840, y: 250, width: 240, height: 180), transform: nil)))
        let step = t.step(still(1000)), m = try #require(step)
        #expect(abs(m.tx) < 1 && abs(m.ty) < 1 && t.score > 0.5, "\(m) \(t.score)")
    }

    @Test func trackerNoticesASlowFadeIntoAnotherPicture() throws {
        func fade(_ a: CGFloat) -> Pyramid {
            Pyramid(frame { c in c.draw(ground, in: area720); c.setAlpha(a); c.draw(elsewhere, in: area720) })!
        }
        var t = try #require(PictureTracker(fade(0), outline: CGPath(rect: CGRect(x: 400, y: 200, width: 240, height: 180), transform: nil)))
        #expect((1...20).contains { t.step(fade(min(1, CGFloat($0) / 12))) == nil })
    }

    @Test func trackerFollowsAPlainShapeByItsEdges() throws {
        func plain(_ x: CGFloat) -> Pyramid {
            Pyramid(frame { c in
                c.setFillColor(gray: 0.8, alpha: 1); c.fill(area720)
                c.setFillColor(gray: 0.3, alpha: 1); c.fill(CGRect(x: x, y: 200, width: 200, height: 120))
            })!
        }
        var t = try #require(PictureTracker(plain(100), outline: CGPath(rect: CGRect(x: 100, y: 200, width: 200, height: 120), transform: nil)))
        var m: CGAffineTransform?
        for i in 1...20 { m = t.step(plain(100 + 14 * CGFloat(i))) }
        #expect(abs(try #require(m).tx - 280) < 1)
        // Nothing to hold on to.
        #expect(PictureTracker(plain(100), outline: CGPath(rect: CGRect(x: 800, y: 200, width: 200, height: 120), transform: nil)) == nil)
    }

    @Test func trackerKeepsUpWithAPageThatScrollsAtOnce() throws {
        var r = Random(s: 9)
        let letters = Array("abcdefghiklmnoprstuvw")
        let lines = (0..<60).map { _ in String((0..<90).map { _ in Int.random(in: 0..<6, using: &r) == 0 ? " " : letters.randomElement(using: &r)! }) }
        func page(_ y: CGFloat) -> Pyramid {
            Pyramid(frame { c in
                c.setFillColor(gray: 0.95, alpha: 1); c.fill(area720)
                NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: true)
                for (k, l) in lines.enumerated() { (l as NSString).draw(at: CGPoint(x: 40, y: 28 * CGFloat(k) - y), withAttributes: [.font: NSFont.systemFont(ofSize: 16)]) }
            })!
        }
        var t = try #require(PictureTracker(page(0), outline: CGPath(rect: CGRect(x: 100, y: 550, width: 220, height: 60), transform: nil)))
        for i in 1...20 {  // no run-up, then a jump
            let y = i < 15 ? 9 * CGFloat(i) : 9 * CGFloat(i) + 200, step = t.step(page(y))
            let m = try #require(step, "lost in frame \(i)")
            #expect(abs(m.ty + y) < 1 && abs(m.tx) < 1, "frame \(i): \(m)")
        }
    }

    @Test(arguments: [1, 2]) func trackerDoesNotJumpToARowThatLooksTheSame(repeats: Int) throws {
        let rows = ["Reply to this message", "Thursday at noon, room four", "Reply to this message", "Bring the printed agenda"]
        func page(_ y: CGFloat) -> Pyramid {
            Pyramid(frame { c in
                c.setFillColor(gray: 0.9, alpha: 1); c.fill(area720)
                c.clip(to: CGRect(x: 60, y: 150, width: 800, height: 500))  // the page ends below the top of the screen
                NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: true)
                for k in 0..<40 { (rows[k % 4] as NSString).draw(at: CGPoint(x: 80, y: 160 + 30 * CGFloat(k) - y), withAttributes: [.font: NSFont.systemFont(ofSize: 16)]) }
            })!
        }
        var t = try #require(PictureTracker(page(0), outline: CGPath(rect: CGRect(x: 76, y: 276, width: 190, height: 28), transform: nil)))
        var at: [CGFloat?] = []
        for i in 1...40 {  // a screen faster than the video shows each picture twice
            let now = page(5 * CGFloat(i))
            for _ in 1..<repeats { _ = t.step(now) }
            at.append(t.step(now)?.ty)
        }
        // It leaves the page in frame 25 to 31.
        for (i, y) in at.enumerated() where y != nil { #expect(abs(y! + 5 * CGFloat(min(i + 1, 29))) < 25, "frame \(i + 1): \(y!)") }
        #expect(at.suffix(5).allSatisfy { $0 == nil })
    }

    @Test(arguments: [false, true]) func trackerTakesBackALineOnlyWhenThePageHasItOnce(twice: Bool) throws {
        func y(_ i: Int) -> CGFloat { 200 * (1 - cos(CGFloat(i) * 0.03)) }
        func page(_ i: Int) -> Pyramid {
            Pyramid(frame { c in
                c.setFillColor(gray: 0.2, alpha: 1); c.fill(area720)
                c.clip(to: CGRect(x: 60, y: 100, width: 800, height: 540))
                c.setFillColor(gray: 0.97, alpha: 1); c.fill(area720)
                NSGraphicsContext.current = NSGraphicsContext(cgContext: c, flipped: true)
                for k in 8..<32 {
                    let text = k == 12 || (twice && k == 14) ? "Bring the printed agenda" : "Row \(k * k * 7919 % 9973) of the list"
                    (text as NSString).draw(at: CGPoint(x: 80, y: 120 + 30 * CGFloat(k) - y(i)), withAttributes: [.font: NSFont.systemFont(ofSize: 16)])
                }
            })!
        }
        var t = try #require(PictureTracker(page(62), outline: CGPath(rect: CGRect(x: 74, y: 474 - y(62), width: 200, height: 28), transform: nil)))
        var hidden = false, back = false
        for i in 63...130 where !back && (!t.lost || i % 4 == 2) {  // slowly out at the top of the page and back; what is hidden is looked for less often
            let now = page(i)
            for _ in 0..<(t.lost ? 1 : 2) {  // the screen shows each picture twice
                guard let m = t.step(now) else { hidden = true; continue }
                #expect(abs(m.ty + y(i) - y(62)) < 8, "frame \(i): \(m.ty), not \(y(62) - y(i))")
                back = hidden
            }
        }
        #expect(hidden && back == !twice)
    }

    /// Collects what a follower says.
    private final class Said: @unchecked Sendable {
        let f: Follower
        var last: [String: Followed] = [:]
        init(patience: Double = 5) {
            f = Follower(capture: false, patience: patience)
            f.onChange = { [weak self] c in self?.last.merge(c) { $1 } }
        }
        func place(_ id: String) -> CGRect? {
            f.q.sync { if case .moved(let m)? = last[id] { ball(0).applying(m) } else { nil } }
        }
        func state(_ id: String) -> Followed? { f.q.sync { last[id] } }
    }

    @Test func aDrawingFromAnOlderPictureCatchesUpAndGoesOn() throws {
        let s = Said()
        s.f.see(video(0), display: area720)
        s.f.still("a", video(0), display: area720)
        for i in 1...12 { s.f.see(video(i), display: area720) }  // while Claude looks at the picture
        s.f.follow([FollowedArea(id: "d1", outline: ballOutline, display: area720, still: "a"),
                    // Drawn where the thing is now, not where it was in the picture.
                    FollowedArea(id: "d2", outline: CGPath(ellipseIn: ball(12), transform: nil), display: area720)])
        #expect(distance(try #require(s.place("d1")), ball(12)) < 3)
        #expect(s.state("d2") == nil)
        for i in 13...20 { s.f.see(video(i), display: area720) }
        #expect(distance(try #require(s.place("d1")), ball(20)) < 3)
        guard case .moved(let m)? = s.state("d2") else { Issue.record("d2 did not move"); return }
        #expect(distance(ball(12).applying(m), ball(20)) < 3)
        // One that is no longer drawn is no longer followed.
        s.f.follow([FollowedArea(id: "d2", outline: ballOutline, display: area720)])
        s.f.see(video(21), display: area720)
        #expect(distance(try #require(s.place("d1")), ball(20)) < 3)
    }

    @Test func aThingOutOfSightHidesItsDrawingAndLaterRemovesIt() async throws {
        let s = Said(patience: 0.4)
        s.f.see(video(0), display: area720)
        s.f.follow([FollowedArea(id: "d1", outline: ballOutline, display: area720)])
        for _ in 1...4 { s.f.see(video(0, cut: true), display: area720) }
        #expect(s.state("d1") == .hidden)
        try await Task.sleep(for: .milliseconds(150))
        s.f.see(video(1), display: area720)  // back again
        #expect(distance(try #require(s.place("d1")), ball(1)) < 3)
        try await Task.sleep(for: .milliseconds(400))
        #expect(s.place("d1") != nil)
        for _ in 1...4 { s.f.see(video(0, cut: true), display: area720) }
        for _ in 0..<600 where s.state("d1") != .gone { try await Task.sleep(for: .milliseconds(50)) }
        #expect(s.state("d1") == .gone)
    }

    @Test func anElementThatShowsSomethingElseKeepsItsDrawing() {
        let s = Said()
        nonisolated(unsafe) var place = ball(0)
        s.f.locate = { $0 == .id("e1") ? place : nil }
        s.f.see(video(0), display: area720)
        s.f.follow([FollowedArea(id: "d1", outline: CGPath(rect: ball(0), transform: nil), display: area720, element: .id("e1"))])
        for _ in 1...4 { s.f.see(video(0, cut: true), display: area720) }
        #expect(s.state("d1") == nil)  // stays where it is
        s.f.q.sync { place = CGRect(x: 900, y: 600, width: 180, height: 180) }
        for _ in 1...4 { s.f.see(video(0), display: area720) }
        #expect(s.state("d1") == .hidden)
    }

    @MainActor @Test func drawingsMoveWithTheirThing() async throws {
        let o = testOverlay(displays: [area720], defaults: TestDefaults())
        defer { o.clear() }
        var areas: [FollowedArea] = [], heard: [Overlay.Drawing] = []
        o.onFollow = { areas = $0 }
        o.onChange = { heard = $0 }
        var fixed = OverlayShape(kind: .highlight, frame: CGRect(x: 900, y: 500, width: 100, height: 40))
        fixed.follow = false
        var kept = OverlayShape(kind: .ring, frame: CGRect(x: 1000, y: 100, width: 60, height: 60))
        kept.keep = true
        let square = [CGPoint(x: 200, y: 200), CGPoint(x: 300, y: 200), CGPoint(x: 300, y: 300), CGPoint(x: 200, y: 300)]
        o.show(.annotate([OverlayShape(kind: .path, text: "Ball", points: square, smooth: false, closed: true), fixed, kept,
                          OverlayShape(kind: .label, from: CGPoint(x: 600, y: 60), text: "Only text")], ms: 0))
        try await Task.sleep(for: .milliseconds(50))
        #expect(areas.map(\.id) == ["d1", "d3"])
        #expect(areas.first?.outline.contains(CGPoint(x: 250, y: 250)) == true)

        let text = try #require(o.pinned[0].textRect), close = o.pinned[0].panel.frame
        let m = CGAffineTransform(a: 1.5, b: 0, c: 0, d: 1.5, tx: 100, ty: 40)  // the middle goes from 250, 250 to 475, 415
        o.follow(["d1": .moved(m)])
        let p = o.pinned[0]
        #expect(p.region == CGRect(x: 400, y: 340, width: 150, height: 150))
        #expect(p.layers[0].convert(CGPoint(x: 200, y: 200), to: o.root) == CGPoint(x: 400, y: 340))
        // The text does not grow and keeps its distance to the edge beside it, the × to its corner.
        #expect(text.minX > 300 && p.textRect == text.offsetBy(dx: 250, dy: 1.5 * text.midY + 40 - text.midY) && p.layers[1].frame == p.textRect)
        #expect(p.panel.frame == close.offsetBy(dx: 250, dy: -140))
        try await Task.sleep(for: .milliseconds(600))
        #expect(heard.first?.frame == p.region)

        // Drawn again at another size, it stays with the thing.
        o.show(.textSize("large"))
        let again = try #require(o.pinned.first { $0.shape.id == "d1" })
        #expect(again.region == CGRect(x: 400, y: 340, width: 150, height: 150) && again.motion == .identity)
        o.follow(["d1": .moved(m.concatenating(CGAffineTransform(translationX: 10, y: 0)))])
        let moved = try #require(o.pinned.first { $0.shape.id == "d1" }).region
        #expect(abs(moved.minX - 410) < 0.001 && abs(moved.minY - 340) < 0.001)

        o.follow(["d1": .hidden, "d3": .hidden])
        #expect(o.pinned.filter { $0.layers[0].opacity == 0 }.map(\.shape.id).sorted() == ["d1", "d3"])
        #expect(o.drawings.map(\.id).sorted() == ["d2", "d4"] && !again.panel.isVisible)
        o.follow(["d1": .gone, "d3": .gone])
        #expect(o.pinned.map(\.shape.id).sorted() == ["d2", "d3", "d4"])  // the kept one waits for its thing
        o.follow(["d3": .moved(.identity)])
        #expect(o.drawings.map(\.id).sorted() == ["d2", "d3", "d4"])
    }

    @MainActor @Test func aNamedDrawingStaysInSightAndIsChangedWhereItIs() async throws {
        let o = testOverlay(displays: [area720])
        defer { o.clear() }
        var areas: [FollowedArea] = []
        o.onFollow = { areas = $0 }
        func show(_ more: [String: Any]) async throws {
            let shape = ["name": "bar", "kind": "highlight", "frame": [200, 200, 100, 100], "text": "1"].merging(more) { $1 }
            o.show(.annotateAppend(overlayShapes(["still": "s", "shapes": [shape]], resolve: { _ in nil }), ms: 0))
            try await Task.sleep(for: .milliseconds(50))
        }
        try await show([:])
        let first = try #require(areas.first).id
        o.follow([first: .moved(CGAffineTransform(translationX: 30, y: 0))])
        o.follow([first: .hidden])
        o.follow([first: .gone])
        #expect(o.drawings.map(\.id) == ["bar"] && o.pinned[0].layers[0].opacity == 1)
        try await show(["text": "2", "changed": ["text"]])
        #expect(o.drawings.first?.frame == CGRect(x: 230, y: 200, width: 100, height: 100) && areas.map(\.id) == [first])
        o.follow([first: .moved(CGAffineTransform(translationX: 40, y: 0))])
        #expect(o.drawings.first?.frame.minX == 240)
        // A new place is about another thing, read from the last still.
        try await show(["text": "2", "frame": [500, 200, 100, 100], "changed": ["frame"]])
        #expect(o.drawings.first?.frame.minX == 500 && areas.count == 1 && areas[0].id != first && areas[0].still == "s")
    }

    @Test func shapesSayWhatTheyAreTiedTo() {
        let shapes = overlayShapes(["still": "s1", "shapes": [
            ["kind": "ring", "frame": [10, 10, 40, 40]], ["kind": "ring", "target": "e1", "frame": [0, 0, 5, 5]],
            ["kind": "path", "points": [[0, 0], [100, 0]], "follow": false],
        ]]) { _ in CGRect(x: 70, y: 70, width: 20, height: 20) }
        #expect(shapes.map(\.still) == ["s1", nil, "s1"])  // an element is found where it is now
        #expect(shapes.map(\.element) == [nil, .id("e1"), nil])
        #expect(shapes.map(\.follow) == [true, true, false])
        #expect(shapes[2].followed == nil && shapes[0].followed?.boundingBoxOfPath == CGRect(x: 10, y: 10, width: 40, height: 40))
    }

    /// As the app connects them: the follower calls back on its own queue, the overlay is on the main actor.
    @MainActor @Test func theFollowerMovesTheOverlay() async throws {
        let o = testOverlay(displays: [area720]), f = Follower(capture: false)
        defer { o.clear() }
        o.follow(with: f)
        f.still("a", video(0), display: area720)  // so the order of drawing and frames does not matter
        let edge = (0..<16).map { (i: Int) -> CGPoint in
            let turn = CGFloat(i) * .pi / 8
            return CGPoint(x: 200 + 90 * cos(turn), y: 300 + 90 * sin(turn))
        }
        var shape = OverlayShape(kind: .path, text: "Ball", points: edge, closed: true)
        shape.still = "a"
        o.show(.annotate([shape], ms: 0))
        func picture(_ i: Int, _ name: String) throws {
            try preview(drawn(o, scale: 1) { c in
                c.draw(ground, in: area720)
                c.saveGState(); c.addEllipse(in: ball(i)); c.clip(); c.draw(skin, in: ball(i)); c.restoreGState()
            }, name)
        }
        try picture(0, "follow-0-drawn.png")
        try picture(25, "follow-1-without.png")
        for i in 1...25 { f.see(video(i), display: area720) }
        for _ in 0..<600 where distance(o.pinned[0].region, ball(25)) > 3 { try await Task.sleep(for: .milliseconds(50)) }
        #expect(distance(o.pinned[0].region, ball(25)) < 3)
        try picture(25, "follow-2-with.png")
    }
}
