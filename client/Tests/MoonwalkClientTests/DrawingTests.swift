import AppKit
import Testing
@testable import MoonwalkClient

/// The overlay's first display with the × panels that show over `background`, as pixels of a screen with `scale`.
@MainActor func drawn(_ o: Overlay, scale: CGFloat, background: (CGContext) -> Void) -> CGImage {
    let size = o.root.bounds.size
    let ctx = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.translateBy(x: 0, y: size.height * scale)
    ctx.scaleBy(x: scale, y: -scale)
    background(ctx)
    o.window.contentView!.layer!.render(in: ctx)
    for p in o.pinned where p.panel.isVisible {
        ctx.saveGState()
        ctx.translateBy(x: p.closeRect.minX, y: p.closeRect.maxY)
        ctx.scaleBy(x: 1, y: -1)
        p.panel.contentView!.layer!.render(in: ctx)
        ctx.restoreGState()
    }
    return ctx.makeImage()!
}

/// Writes `image` to the folder in MOONWALK_OVERLAY_PREVIEW, if set.
func preview(_ image: CGImage, _ name: String) throws {
    guard let dir = ProcessInfo.processInfo.environment["MOONWALK_OVERLAY_PREVIEW"] else { return }
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    try pngData(image)!.write(to: URL(filePath: dir).appending(path: name))
}

let blob = (0..<14).map { i -> CGPoint in
    let a = CGFloat(i) / 14 * 2 * .pi, r: CGFloat = 100 + 18 * sin(3 * a)
    return CGPoint(x: 420 + r * cos(a), y: 420 + r * sin(a))
}
/// Things on screen and drawings that point at them.
let scene: [OverlayShape] = [
    OverlayShape(kind: .path, frame: CGRect(x: 302, y: 302, width: 236, height: 236), text: "Orange ball", points: blob, closed: true),
    OverlayShape(kind: .label, frame: CGRect(x: 640, y: 380, width: 90, height: 90), text: "Green box", color: "#ffffff"),
    OverlayShape(kind: .ring, frame: CGRect(x: 760, y: 390, width: 60, height: 60), text: "Small red dot"),
    OverlayShape(kind: .highlight, frame: CGRect(x: 900, y: 140, width: 260, height: 40), text: "Search field"),
    OverlayShape(kind: .pill, frame: CGRect(x: 60, y: 120, width: 180, height: 40), text: "Navigation"),
    OverlayShape(kind: .callout, frame: CGRect(x: 1000, y: 620, width: 200, height: 60), text: "Send button",
                 subtitle: "Sends the message to everyone in this chat."),
]

@MainActor func paintScene(_ ctx: CGContext, _ size: CGSize) {
    ctx.setFillColor(CGColor(gray: 0.93, alpha: 1))
    ctx.fill(CGRect(origin: .zero, size: size))
    ctx.setFillColor(CGColor(srgbRed: 0.92, green: 0.55, blue: 0.2, alpha: 1))
    ctx.addPath(smoothPath(points: blob, closed: true)); ctx.fillPath()
    for (s, c) in zip(scene.dropFirst(), ["#4c9f5e", "#c94141", "#ffffff", "#c9ced8", "#3f66d6"]) {
        ctx.setFillColor(cgColor(c)); ctx.fill(s.frame)
    }
}

@MainActor @Test func rendersLabelledSceneForTheMonitorAndTheLaptop() throws {
    for (name, size, scale) in [("monitor", CGSize(width: 2560, height: 1440), CGFloat(1)), ("laptop", CGSize(width: 1512, height: 982), 2)] {
        let o = testOverlay(displays: [CGRect(origin: .zero, size: size)])
        defer { o.clear() }
        o.show(.annotate(scene, ms: 0))
        try preview(drawn(o, scale: scale) { paintScene($0, size) }, "scene-\(name).png")
    }
}

@MainActor private func overlaps(_ o: Overlay) -> [String] {
    let texts = o.pinned.compactMap(\.textRect)
    var out: [String] = []
    for (i, r) in texts.enumerated() {
        for q in texts[..<i] where r.intersects(q) { out.append("text \(r) on text \(q)") }
        for p in o.pinned where r.intersects(p.shape.region) { out.append("text \(r) on \(p.shape.kind) \(p.shape.region)") }
        if !o.root.bounds.contains(r) { out.append("text \(r) off screen") }
    }
    return out
}

@MainActor @Test func labelsKeepOffEachOtherAndWhatTheyPointAtInEverySize() {
    for size in [CGSize(width: 2560, height: 1440), CGSize(width: 1512, height: 982)] {
        for name in ["small", "normal", "large", "huge"] {
            let o = testOverlay(displays: [CGRect(origin: .zero, size: size)])
            defer { o.clear() }
            o.show(.annotate(scene.map { var s = $0; s.size = TextSize(rawValue: name); return s }, ms: 0))
            #expect(o.pinned.compactMap(\.textRect).count == scene.count)
            #expect(overlaps(o) == [], "\(name) on \(size)")
            o.show(.clear)
            for s in scene { o.show(.annotateAppend([s], ms: 0)) }  // one at a time, as they stream in
            #expect(o.pinned.count == scene.count && overlaps(o) == [], "\(name) on \(size), streamed")
        }
    }
}

@MainActor @Test func crowdedLabelsFindFreeSpaceFurtherAway() {
    let o = testOverlay(displays: [CGRect(x: 0, y: 0, width: 1512, height: 982)])
    defer { o.clear() }
    let row = (0..<12).map { OverlayShape(kind: .label, frame: CGRect(x: 500 + CGFloat($0 % 4) * 40, y: 400 + CGFloat($0 / 4) * 40, width: 30, height: 30), text: "Button number \($0)") }
    o.show(.annotate(row, ms: 0))
    #expect(overlaps(o) == [])
}

@MainActor @Test func textSizeStaysForLaterDrawingsAndAfterARestart() throws {
    let d = TestDefaults()
    let label = OverlayShape(kind: .label, frame: CGRect(x: 300, y: 300, width: 40, height: 40), text: "Here")
    let o = testOverlay(displays: [CGRect(x: 0, y: 0, width: 1512, height: 982)], defaults: d)
    defer { o.clear() }
    o.show(.annotate([label], ms: 0))
    let normal = o.pinned[0].textRect!.height
    o.show(.textSize("larger"))  // what is on screen is drawn again
    let larger = o.pinned[0].textRect!.height
    #expect(o.pinned.count == 1 && larger > normal * 1.2)
    o.show(.annotate([label], ms: 0))
    #expect(o.pinned[0].textRect!.height == larger)

    let restarted = testOverlay(displays: [CGRect(x: 0, y: 0, width: 1512, height: 982)], defaults: d)
    defer { restarted.clear() }
    var small = label
    small.size = .small
    restarted.show(.annotate([label, small], ms: 0))
    #expect(restarted.pinned[0].textRect!.height == larger && restarted.pinned[1].textRect!.height < normal)
    restarted.show(.textSize("smaller"))
    restarted.show(.annotate([label], ms: 0))
    #expect(restarted.pinned[0].textRect!.height == normal)
    for _ in 0..<20 { restarted.show(.textSize("larger")) }
    #expect(restarted.textScale == 3)
    restarted.show(.textSize("nonsense"))
    #expect(restarted.textScale == 3)
}

@Test func parsesSizeAndLabelsWithOnlyASpot() {
    let shapes = overlayShapes(["shapes": [
        ["kind": "label", "frame": [1, 2, 3, 4], "text": "A", "size": "huge"], ["kind": "label", "from": [50, 60], "text": "B", "size": 7],
    ]]) { _ in nil }
    #expect(shapes.map(\.size) == [.huge, nil] && shapes[1].from == CGPoint(x: 50, y: 60) && shapes[1].region.isEmpty)
}

@MainActor @Test func aLabelWithOnlyASpotIsCentredOnIt() {
    let o = testOverlay(displays: [CGRect(x: 0, y: 0, width: 1512, height: 982)])
    defer { o.clear() }
    o.show(.annotate([OverlayShape(kind: .label, from: CGPoint(x: 700, y: 400), text: "Hello")], ms: 0))
    let r = o.pinned[0].textRect!
    #expect(abs(r.midX - 700) < 1 && abs(r.midY - 400) < 1)
}

// MARK: - Drawings that stay

private let ring1 = OverlayShape(kind: .ring, frame: CGRect(x: 100, y: 100, width: 40, height: 40), text: "One")
private let ring2 = OverlayShape(kind: .ring, frame: CGRect(x: 600, y: 100, width: 40, height: 40), text: "Two")

@MainActor private func laptop() -> Overlay { testOverlay(displays: [CGRect(x: 0, y: 0, width: 1512, height: 982)]) }
@MainActor private func texts(_ o: Overlay) -> [String] { o.drawings.map(\.text) }

@MainActor @Test func aNewSetReplacesAllButTheKeptDrawings() {
    let o = laptop()
    defer { o.clear() }
    var kept = ring1
    kept.keep = true
    o.show(.annotate([kept, ring2], ms: 0))
    o.show(.annotate([OverlayShape(kind: .label, frame: CGRect(x: 300, y: 500, width: 50, height: 50), text: "Three")], ms: 0))
    #expect(texts(o) == ["One", "Three"])
    o.show(.clear)
    #expect(texts(o) == ["One"])
    o.show(.clearAll)
    #expect(o.drawings.isEmpty)
}

@MainActor @Test func drawingsAreKeptAndRemovedById() {
    let o = laptop()
    defer { o.clear() }
    o.show(.annotate([ring1, ring2], ms: 0))
    let ids = o.drawings.map(\.id)
    #expect(Set(ids).count == 2)
    o.show(.textSize("normal"))  // drawn again with the same ids
    #expect(o.drawings.map(\.id) == ids)
    o.show(.keep([ids[0]]))
    #expect(o.drawings.map(\.keep) == [true, false])
    o.show(.remove([ids[0], "d999"]))
    #expect(texts(o) == ["Two"])
}

@MainActor @Test func theVisibleDrawingsAreReportedOnEveryChange() async throws {
    let o = laptop()
    defer { o.clear() }
    var reports: [[Overlay.Drawing]] = []
    o.onChange = { reports.append($0) }
    func settled() async throws { try await Task.sleep(for: .milliseconds(30)) }
    o.show(.annotate([ring1, ring2], ms: 0))
    try await settled()
    #expect(reports.count == 1 && reports[0].map(\.text) == ["One", "Two"])
    #expect(reports[0][0].kind == "ring" && reports[0][0].frame == CGRect(x: 100, y: 100, width: 40, height: 40))
    o.dismiss(o.pinned[0].id)  // the user's ×
    try await settled()
    #expect(reports.last?.map(\.text) == ["Two"])
    o.clearAllPanel?.onClick()
    o.show(.clear)
    try await settled()
    #expect(reports.count == 3 && reports.last?.isEmpty == true)
}

@MainActor @Test func drawingsOnASecondDisplayAreWhereTheirCoordinatesSay() {
    let second = CGRect(x: 2560, y: 200, width: 1512, height: 982)
    let o = testOverlay(displays: [CGRect(x: 0, y: 0, width: 2560, height: 1440), second])
    defer { o.clear() }
    o.show(.annotate([OverlayShape(kind: .path, points: [CGPoint(x: 2700, y: 400), CGPoint(x: 2900, y: 400)]),
                      OverlayShape(kind: .pill, frame: CGRect(x: 3200, y: 700, width: 80, height: 30), text: "Queue")], ms: 0))
    for p in o.pinned {
        let l = p.layers[0]
        #expect(l.convert(CGPoint(x: 2700, y: 400), to: o.displays[1].root) == CGPoint(x: 2700, y: 400), "\(p.shape.kind)")
    }
}

/// Shapes as they come from the server.
private func sent(_ shapes: [String: Any]...) -> OverlayEvent {
    .annotateAppend(overlayShapes(["shapes": shapes], resolve: { _ in nil }), ms: 0)
}
private var bar: [String: Any] { ["name": "bar", "kind": "highlight", "frame": [900, 200, 24, 400], "text": "+0.3", "color": "#ffffff"] }
private func bar(_ changed: [String: Any]) -> [String: Any] {
    bar.merging(changed) { $1 }.merging(["changed": Array(changed.keys)]) { $1 }
}

@MainActor @Test func aNamedDrawingStaysUntilItIsRemovedByName() {
    let o = laptop()
    defer { o.clear() }
    o.show(sent(bar, ["name": "tip", "kind": "pill", "frame": [500, 300, 60, 60], "text": "Go here"]))
    o.show(.annotate([ring1, ring2], ms: 0))
    o.show(.annotate([OverlayShape(kind: .pill, frame: CGRect(x: 500, y: 300, width: 60, height: 60), text: "Go here")], ms: 0))
    #expect(o.drawings.map(\.id).sorted() == ["bar", "d3", "tip"] && o.drawings.filter(\.keep).count == 2)
    o.show(.clear)
    #expect(o.drawings.map(\.id) == ["bar", "tip"])
    o.show(.remove(["tip"]))
    #expect(o.drawings.map(\.id) == ["bar"])
}

@MainActor @Test func aNamedDrawingChangesWithoutTheOthers() throws {
    let o = laptop()
    defer { o.clear() }
    o.show(sent(bar))
    o.show(.annotateAppend([ring1, ring2], ms: 0))
    let others = o.pinned.dropFirst().map(\.id), place = o.pinned[0].textRect
    let before = drawn(o, scale: 1) { paintScene($0, CGSize(width: 1512, height: 982)) }
    o.show(sent(bar(["text": "+1.5"])))
    #expect(o.pinned.dropLast().map(\.id) == others && Set(texts(o)) == ["One", "Two", "+1.5"])
    let p = try #require(o.pinned.last)
    #expect(p.shape.frame == CGRect(x: 900, y: 200, width: 24, height: 400) && p.shape.color == "#ffffff")
    #expect(abs(p.textRect!.midX - place!.midX) < 8 && abs(p.textRect!.midY - place!.midY) < 1)
    #expect(p.layers.allSatisfy { $0.animationKeys() == nil })  // no drawing in again
    try preview(before, "named-1.png")
    try preview(drawn(o, scale: 1) { paintScene($0, CGSize(width: 1512, height: 982)) }, "named-2.png")
    o.show(.textSize("normal"))
    #expect(Set(texts(o)) == ["One", "Two", "+1.5"])
    o.dismiss(try #require(o.pinned.first { $0.shape.id == "bar" }).id)  // the user's ×
    o.show(sent(bar(["text": "+2"])))
    #expect(Set(texts(o)) == ["One", "Two"])
    o.show(sent(bar))
    #expect(o.drawings.contains { $0.id == "bar" })
}
