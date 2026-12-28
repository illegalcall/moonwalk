import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import MoonwalkClient

// MARK: - Parsing

@Test func parsesPillPathLabelAndLegacyShapes() {
    let msg: [String: Any] = [
        "shapes": [
            // Pill via target id
            ["kind": "pill", "target": "e12", "from": [18, 130], "text": "Navigation & sessions"],
            // Pill via explicit frame + color
            ["kind": "pill", "frame": [40, 120, 220, 40], "text": "Projects", "color": "#22d3ee"],
            // Pill via `from` only (no frame/target)
            ["kind": "pill", "from": [500, 300], "text": "Anchor only"],
            // Empty-text pill dropped
            ["kind": "pill", "frame": [40, 120, 220, 40], "text": "   "],
            // Path without frame (computes bounds from points)
            [
                "kind": "path",
                "points": [[600, 300], [640.5, 400], [740, 410]],
                "smooth": true,
                "closed": true,
                "width": 3.5,
                "glow": true,
                "color": "#38bdf8",
            ],
            // Path with width clamped and glow false
            ["kind": "path", "points": [[10, 10], [20, 20]], "width": 99, "glow": false],
            // Invalid <2 point path dropped
            ["kind": "path", "points": [[10, 10]]],
            // Floating label (defaults to white)
            ["kind": "label", "frame": [500, 620, 260, 32], "text": "moonwalk's built-in screen annotations"],
            // Empty label dropped
            ["kind": "label", "frame": [500, 620, 260, 32], "text": ""],
            // Ring in its default color
            ["kind": "ring", "frame": [10, 20, 30, 40]],
        ]
    ]

    let shapes = overlayShapes(msg) { t in
        t == .id("e12") ? CGRect(x: 20, y: 110, width: 180, height: 40) : nil
    }
    #expect(shapes.count == 7)

    #expect(shapes[0].kind == .pill && shapes[0].frame == CGRect(x: 20, y: 110, width: 180, height: 40))
    #expect(shapes[0].from == CGPoint(x: 18, y: 130) && shapes[0].text == "Navigation & sessions" && shapes[0].color == "#38bdf8")

    #expect(shapes[1].kind == .pill && shapes[1].color == "#22d3ee" && shapes[1].text == "Projects")
    #expect(shapes[2].kind == .pill && shapes[2].frame == CGRect(x: 500, y: 300, width: 0, height: 0))

    #expect(shapes[3].kind == .path && shapes[3].points.count == 3 && shapes[3].smooth && shapes[3].closed)
    #expect(shapes[3].lineWidth == 3.5 && shapes[3].glow && shapes[3].color == "#38bdf8")
    #expect(shapes[3].frame == CGRect(x: 600, y: 300, width: 140, height: 110))

    #expect(shapes[4].kind == .path && shapes[4].lineWidth == 24 && !shapes[4].glow)
    #expect(shapes[5].kind == .label && shapes[5].color == "#ffffff" && shapes[5].text == "moonwalk's built-in screen annotations")
    #expect(shapes[6].kind == .ring && shapes[6].color == "#3b82f6")

    // JSONSerialization numbers 0 and 1 must parse as coordinates, while JSON booleans are rejected.
    let rawJSON = #"{"shapes":[{"kind":"path","points":[[0,1],[1,0]],"width":1},{"kind":"ring","frame":[0,1,1,2]},{"kind":"ring","frame":[true,1,2,3]}]}"#
    let parsedObj = try! JSONSerialization.jsonObject(with: Data(rawJSON.utf8)) as! [String: Any]
    let fromJSON = overlayShapes(parsedObj) { _ in nil }
    #expect(fromJSON.count == 2)
    #expect(fromJSON[0].points == [CGPoint(x: 0, y: 1), CGPoint(x: 1, y: 0)] && fromJSON[0].lineWidth == 1)
    #expect(fromJSON[1].frame == CGRect(x: 0, y: 1, width: 1, height: 2))
}

@Test func parsesHexColorsIncludingShortAndAlpha() {
    let shortWhite = cgColor("#fff")
    #expect(shortWhite.components?.prefix(3).allSatisfy { abs($0 - 1.0) < 0.01 } == true)

    let cyan = cgColor("#38bdf8")
    #expect(abs((cyan.components?[0] ?? 0) - 56.0 / 255.0) < 0.01)
    #expect(abs((cyan.components?[1] ?? 0) - 189.0 / 255.0) < 0.01)
    #expect(abs((cyan.components?[2] ?? 0) - 248.0 / 255.0) < 0.01)

    let semi = cgColor("#38bdf880")
    #expect(abs(semi.alpha - 128.0 / 255.0) < 0.02)
}

// MARK: - Smooth Path Geometry

@Test func smoothPathGeometryCoversOpenClosedAndTwoPointLines() {
    #expect(smoothPath(points: []).isEmpty)
    #expect(smoothPath(points: [CGPoint(x: 10, y: 20)]).isEmpty)

    // 2-point segment produces a crisp straight line.
    let line = smoothPath(points: [CGPoint(x: 10, y: 20), CGPoint(x: 50, y: 60)], smooth: true, closed: false)
    #expect(line.boundingBox == CGRect(x: 10, y: 20, width: 40, height: 40))

    // Multi-point open smooth curve uses cubic Bezier curves.
    let pts = [CGPoint(x: 100, y: 200), CGPoint(x: 150, y: 120), CGPoint(x: 220, y: 180), CGPoint(x: 280, y: 110)]
    let curved = smoothPath(points: pts, smooth: true, closed: false)
    var curveCount = 0
    var closeCount = 0
    curved.applyWithBlock { el in
        if el.pointee.type == .addCurveToPoint { curveCount += 1 }
        if el.pointee.type == .closeSubpath { closeCount += 1 }
    }
    #expect(curveCount == 3 && closeCount == 0)

    // Closed Catmull-Rom star emits curves for every segment and closes cleanly.
    let closedStar = smoothPath(points: starPoints(center: CGPoint(x: 400, y: 300), outer: 100, inner: 42), smooth: true, closed: true)
    var starCurves = 0
    var starClose = 0
    closedStar.applyWithBlock { el in
        if el.pointee.type == .addCurveToPoint { starCurves += 1 }
        if el.pointee.type == .closeSubpath { starClose += 1 }
    }
    #expect(starCurves == 10 && starClose == 1)
    #expect(closedStar.boundingBox.width > 160 && closedStar.boundingBox.height > 160)

    // Non-smooth closed polygon uses straight lines only.
    let poly = smoothPath(points: pts, smooth: false, closed: true)
    var polyCurves = 0, polyLines = 0, polyClose = 0
    poly.applyWithBlock { el in
        if el.pointee.type == .addCurveToPoint { polyCurves += 1 }
        if el.pointee.type == .addLineToPoint { polyLines += 1 }
        if el.pointee.type == .closeSubpath { polyClose += 1 }
    }
    #expect(polyCurves == 0 && polyLines == 3 && polyClose == 1)
}

// MARK: - Anti-Overlap Pill Layout & Leader Line

@Test func placeLabelKeepsClusteredLabelsApartAndOnScreen() {
    let bounds = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let pillSize = CGSize(width: 190, height: 36)
    var occupied: [CGRect] = []

    // 8 targets clustered tightly on the same spot must all resolve to non-overlapping on-screen rects.
    let targets = (0..<8).map { i in
        CGRect(x: 320 + CGFloat(i % 3) * 8, y: 260 + CGFloat(i / 3) * 8, width: 60, height: 28)
    }
    for t in targets {
        let (r, tip) = placeLabel(pillSize, target: t, from: CGPoint(x: t.midX, y: t.midY), occupied: occupied, in: bounds)
        #expect(bounds.contains(r), "pill \(r) escaped bounds")
        #expect(!t.contains(tip) && hypot(tip.x - t.midX, tip.y - t.midY) < 60)
        for existing in occupied {
            #expect(!r.intersects(existing), "pill \(r) overlapped existing \(existing)")
        }
        occupied.append(r)
    }

    // Point targets at the corners stay inside the screen and point at the point.
    let corners = [
        CGPoint(x: 4, y: 4),
        CGPoint(x: 1436, y: 4),
        CGPoint(x: 4, y: 896),
        CGPoint(x: 1436, y: 896),
    ]
    for c in corners {
        let (r, tip) = placeLabel(pillSize, target: CGRect(origin: c, size: .zero), from: c, occupied: [], in: bounds)
        #expect(bounds.contains(r) && tip == c, "corner \(c) -> \(r)")
    }

    // Leader line starts outside pill and ends at anchor; nil when anchor is inside pill.
    let pill = CGRect(x: 200, y: 100, width: 180, height: 36)
    let anchor = CGPoint(x: 100, y: 220)
    let leader = pillLeaderPath(from: pill, to: anchor)
    #expect(leader != nil && leader!.currentPoint == anchor)
    #expect(pillLeaderPath(from: pill, to: CGPoint(x: pill.midX, y: pill.midY)) == nil)
}

// MARK: - Streaming Append & Offscreen Visual Render Verification

@MainActor @Test func overlayAnnotateAppendStreamsWithoutClearingAndDeOverlaps() {
    let o = testOverlay()
    defer { o.window.orderOut(nil) }
    o.root.frame = CGRect(x: 0, y: 0, width: 1280, height: 800)

    let p1 = OverlayShape(kind: .pill, frame: CGRect(x: 120, y: 180, width: 140, height: 32), text: "Navigation & sessions", color: "#38bdf8")
    // Anchors more than 24 pt apart: distinct things whose pills would overlap without de-overlap.
    let p2 = OverlayShape(kind: .pill, frame: CGRect(x: 160, y: 215, width: 140, height: 32), text: "Projects", color: "#38bdf8")
    let p3 = OverlayShape(kind: .pill, frame: CGRect(x: 200, y: 250, width: 140, height: 32), text: "Agent response", color: "#38bdf8")
    let ink = OverlayShape(kind: .path, color: "#38bdf8", points: [CGPoint(x: 500, y: 300), CGPoint(x: 600, y: 350), CGPoint(x: 680, y: 280)])
    let lbl = OverlayShape(kind: .label, frame: CGRect(x: 450, y: 420, width: 320, height: 32), text: "Streaming overlay", color: "#ffffff")

    o.show(.annotate([p1, p2], ms: 5000))
    #expect(o.shapes.count == 2 && o.occupiedPillRects.count == 2)
    #expect(!o.occupiedPillRects[0].intersects(o.occupiedPillRects[1]))

    // Streaming append preserves existing layers and de-overlaps the new pill against earlier pills.
    o.show(.annotateAppend([p3, ink, lbl], ms: 5000))
    #expect(o.shapes.count == 5 && o.occupiedPillRects.count == 3)
    for i in 0..<o.occupiedPillRects.count {
        for j in (i + 1)..<o.occupiedPillRects.count {
            #expect(!o.occupiedPillRects[i].intersects(o.occupiedPillRects[j]))
        }
    }

    // Non-append annotate replaces existing shapes and resets occupied rects.
    o.show(.annotate([p1], ms: 5000))
    #expect(o.shapes.count == 1 && o.occupiedPillRects.count == 1)

    o.show(.clear)
    #expect(o.shapes.isEmpty && o.occupiedPillRects.isEmpty)
}

@MainActor @Test func overlayOffscreenRendersStarAndPillReferenceLayouts() throws {
    let o = testOverlay()
    defer { o.window.orderOut(nil) }
    let canvasSize = CGSize(width: 1280, height: 800)
    o.window.setFrame(CGRect(origin: .zero, size: canvasSize), display: false)
    o.window.contentView?.frame = CGRect(origin: .zero, size: canvasSize)
    o.root.frame = CGRect(origin: .zero, size: canvasSize)

    func renderPNG(background: CGColor) -> (nonBgPixels: Int, png: Data) {
        let w = Int(canvasSize.width), h = Int(canvasSize.height)
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(background)
        ctx.fill(CGRect(origin: .zero, size: canvasSize))
        // Render the real flipped OverlayView backing layer into the top-left oriented bitmap.
        ctx.translateBy(x: 0, y: canvasSize.height)
        ctx.scaleBy(x: 1, y: -1)
        o.window.contentView!.layer!.render(in: ctx)

        let bytes = ctx.data!.assumingMemoryBound(to: UInt8.self)
        var diff = 0
        for idx in stride(from: 0, to: w * h * 4, by: 4) {
            if bytes[idx] != bytes[0] || bytes[idx + 1] != bytes[1] || bytes[idx + 2] != bytes[2] { diff += 1 }
        }
        let img = ctx.makeImage()!
        let rep = NSBitmapImageRep(cgImage: img)
        return (diff, rep.representation(using: .png, properties: [:])!)
    }

    let previewDir = ProcessInfo.processInfo.environment["MOONWALK_OVERLAY_PREVIEW"].map { URL(filePath: $0) }
    if let previewDir { try FileManager.default.createDirectory(at: previewDir, withIntermediateDirectories: true) }

    // Reference Style 1: Glowing cyan star + yellow sparkle '+' marks + crisp white floating label.
    let star = OverlayShape(kind: .path, color: "#38bdf8",
                            points: starPoints(center: CGPoint(x: 640, y: 360), outer: 118, inner: 48),
                            smooth: true, closed: true, lineWidth: 4.5, glow: true)
    let sparkleSpecs: [(CGPoint, CGFloat)] = [
        (CGPoint(x: 470, y: 270), 14),
        (CGPoint(x: 810, y: 260), 16),
        (CGPoint(x: 830, y: 440), 12),
        (CGPoint(x: 490, y: 465), 13),
    ]
    var sparkles: [OverlayShape] = []
    for (center, r) in sparkleSpecs {
        sparkles.append(OverlayShape(kind: .path, color: "#facc15",
                                     points: [CGPoint(x: center.x - r, y: center.y), CGPoint(x: center.x + r, y: center.y)],
                                     smooth: false, closed: false, lineWidth: 3.0, glow: true))
        sparkles.append(OverlayShape(kind: .path, color: "#facc15",
                                     points: [CGPoint(x: center.x, y: center.y - r), CGPoint(x: center.x, y: center.y + r)],
                                     smooth: false, closed: false, lineWidth: 3.0, glow: true))
    }
    let captionLabel = OverlayShape(kind: .label, frame: CGRect(x: 400, y: 515, width: 480, height: 34),
                                    text: "moonwalk's built-in screen annotations", color: "#ffffff")
    o.show(.annotate([star] + sparkles + [captionLabel], ms: 10_000))
    let r1 = renderPNG(background: CGColor(srgbRed: 0.11, green: 0.12, blue: 0.14, alpha: 1))
    #expect(r1.nonBgPixels > 15_000)
    if let previewDir { try r1.png.write(to: previewDir.appending(path: "1-glowing-ink-star.png")) }

    // Reference Style 2: Streaming 6-pill semantic UI annotations with angled cyan leader lines.
    let pills: [OverlayShape] = [
        OverlayShape(kind: .pill, frame: CGRect(x: 30, y: 110, width: 180, height: 50), from: CGPoint(x: 90, y: 135), text: "Navigation & sessions", color: "#38bdf8"),
        OverlayShape(kind: .pill, frame: CGRect(x: 30, y: 310, width: 180, height: 50), from: CGPoint(x: 110, y: 335), text: "Projects", color: "#38bdf8"),
        OverlayShape(kind: .pill, frame: CGRect(x: 410, y: 200, width: 320, height: 80), from: CGPoint(x: 520, y: 240), text: "Agent response", color: "#38bdf8"),
        OverlayShape(kind: .pill, frame: CGRect(x: 940, y: 220, width: 220, height: 60), from: CGPoint(x: 1020, y: 250), text: "Changed file", color: "#38bdf8"),
        OverlayShape(kind: .pill, frame: CGRect(x: 420, y: 660, width: 380, height: 60), from: CGPoint(x: 610, y: 690), text: "Message composer", color: "#38bdf8"),
        OverlayShape(kind: .pill, frame: CGRect(x: 1060, y: 640, width: 160, height: 50), from: CGPoint(x: 1140, y: 665), text: "Account panel", color: "#38bdf8"),
    ]
    o.show(.annotate([pills[0]], ms: 10_000))
    for pill in pills.dropFirst() {
        o.show(.annotateAppend([pill], ms: 10_000))
    }
    #expect(o.shapes.count == 6 && o.occupiedPillRects.count == 6)
    for i in 0..<o.occupiedPillRects.count {
        for j in (i + 1)..<o.occupiedPillRects.count {
            #expect(!o.occupiedPillRects[i].intersects(o.occupiedPillRects[j]))
        }
    }
    let r2 = renderPNG(background: CGColor(srgbRed: 0.12, green: 0.13, blue: 0.16, alpha: 1))
    #expect(r2.nonBgPixels > 25_000)
    if let previewDir { try r2.png.write(to: previewDir.appending(path: "2-streaming-pills.png")) }
}

// MARK: - Sticky annotations and close buttons

@MainActor private func pinnedOverlay(_ shapes: [OverlayShape]) -> Overlay {
    let o = testOverlay()
    o.root.frame = CGRect(x: 0, y: 0, width: 1280, height: 800)
    o.show(.annotate(shapes, ms: 500))
    return o
}

private let threePills = [
    OverlayShape(kind: .pill, frame: CGRect(x: 120, y: 180, width: 140, height: 32), text: "Navigation"),
    OverlayShape(kind: .pill, frame: CGRect(x: 600, y: 300, width: 140, height: 32), text: "Projects"),
    OverlayShape(kind: .pill, frame: CGRect(x: 1000, y: 600, width: 140, height: 32), text: "Composer"),
]

@MainActor @Test func annotationsStayPastTheirMsAndCursorStaysTransient() async throws {
    let o = pinnedOverlay([threePills[0], OverlayShape(kind: .ring, frame: CGRect(x: 400, y: 400, width: 40, height: 40))])
    defer { o.clear(); o.window.orderOut(nil) }
    o.show(.act(.click(CGPoint(x: 300, y: 200), .left, count: 1), name: "Send"))
    try await Task.sleep(for: .milliseconds(1200))  // the old auto-hide fired after max(ms, 500)
    #expect(o.pinned.count == 2 && o.shapes.allSatisfy { $0.superlayer === o.root })
    #expect(o.clearAllPanel?.isVisible == true)
    #expect(o.hideCursor != nil && o.hideCursor?.isCancelled == false)  // act feedback still has its timer
}

@MainActor @Test func closePanelsTakeClicksWhileTheOverlayStaysClickThrough() {
    let o = pinnedOverlay(threePills)
    defer { o.clear(); o.window.orderOut(nil) }
    #expect(o.window.ignoresMouseEvents && !o.window.canBecomeKey)
    for p in o.pinned.map(\.panel) + [o.clearAllPanel!] {
        #expect(!p.ignoresMouseEvents && !p.canBecomeKey && !p.canBecomeMain)
        #expect(p.styleMask.contains(.nonactivatingPanel) && p.level.rawValue > o.window.level.rawValue)
        #expect(p.contentView?.isAccessibilityElement() == true && p.contentView?.accessibilityRole() == .button)
    }
    for item in o.pinned {
        #expect(item.panel.frame.size == CGSize(width: 22, height: 22))
        #expect(item.panel.frame == o.screenRect(item.closeRect))
    }
    #expect(o.pinned.map(\.pillRect) == o.occupiedPillRects.map { Optional($0) })
    #expect(o.pinned.map(\.closeRect) == o.occupiedPillRects.map(pillCloseRect))  // a pill's × sits inside its capsule
    #expect(o.pinned.allSatisfy { !$0.panel.hasShadow })
}

@MainActor @Test func dismissingOneAnnotationRemovesOnlyIt() {
    let o = pinnedOverlay(threePills)
    defer { o.clear(); o.window.orderOut(nil) }
    let before = o.pinned, rects = o.occupiedPillRects
    #expect(before.count == 3 && rects.count == 3)

    before[1].panel.onClick()  // what a click on its × does
    #expect(o.pinned.map(\.id) == [before[0].id, before[2].id])
    #expect(o.occupiedPillRects == [rects[0], rects[2]])
    #expect(before[1].layers.allSatisfy { $0.superlayer == nil } && !before[1].panel.isVisible)
    #expect(o.clearAllPanel?.isVisible == true)

    // Down to one: "Clear all" goes. Closing the last leaves nothing drawn and no panel.
    let clearAll = o.clearAllPanel!
    _ = before[0].panel.contentView!.accessibilityPerformPress()
    #expect(o.pinned.count == 1 && o.clearAllPanel == nil && !clearAll.isVisible)
    before[2].panel.onClick()
    #expect(o.pinned.isEmpty && o.shapes.isEmpty && o.occupiedPillRects.isEmpty)
    #expect(before.allSatisfy { !$0.panel.isVisible } && o.root.sublayers?.filter { $0 !== o.cursor }.isEmpty == true)
    o.dismiss(before[0].id)  // already gone: no effect
    #expect(o.pinned.isEmpty)
}

@MainActor @Test func clearAllClearAndDisablingCloseEveryPanel() {
    let shapes = threePills + [
        OverlayShape(kind: .path, color: "#38bdf8", points: [CGPoint(x: 500, y: 300), CGPoint(x: 600, y: 350)]),
        OverlayShape(kind: .label, frame: CGRect(x: 450, y: 420, width: 320, height: 32), text: "Label"),
        OverlayShape(kind: .arrow, frame: CGRect(x: 300, y: 300, width: 80, height: 20), text: "Here"),
        OverlayShape(kind: .highlight, frame: CGRect(x: 10, y: 10, width: 80, height: 20)),
    ]
    let o = pinnedOverlay(shapes)
    defer { o.window.orderOut(nil) }
    #expect(o.pinned.count == 7 && o.shapes.count == 8)  // the arrow's text box is part of the arrow's item
    var panels = o.pinned.map(\.panel) + [o.clearAllPanel!]
    o.clearAllPanel!.onClick()
    #expect(o.pinned.isEmpty && o.clearAllPanel == nil && panels.allSatisfy { !$0.isVisible })

    o.show(.annotate(threePills, ms: 0))
    o.show(.annotateAppend([OverlayShape(kind: .pill, frame: CGRect(x: 300, y: 650, width: 90, height: 30), text: "Account")], ms: 0))
    #expect(o.pinned.count == 4)
    panels = o.pinned.map(\.panel) + [o.clearAllPanel!]
    o.show(.annotate([threePills[1]], ms: 0))  // replacing closes the old panels too
    #expect(o.pinned.count == 1 && o.clearAllPanel == nil && panels.allSatisfy { !$0.isVisible })

    panels = o.pinned.map(\.panel)
    o.show(.clear)
    #expect(o.pinned.isEmpty && panels.allSatisfy { !$0.isVisible })

    o.show(.annotate(threePills, ms: 0))
    panels = o.pinned.map(\.panel) + [o.clearAllPanel!]
    o.enabled = false
    #expect(o.pinned.isEmpty && o.clearAllPanel == nil && panels.allSatisfy { !$0.isVisible })
    o.show(.annotate(threePills, ms: 0))
    #expect(o.pinned.isEmpty)
}

@MainActor @Test func releasingTheOverlayClosesItsPanels() async {
    weak var gone: Overlay?
    var panels: [ClosePanel] = []
    do {
        let o = pinnedOverlay(threePills)
        panels = o.pinned.map(\.panel) + [o.clearAllPanel!]
        gone = o
    }
    await Task.yield()
    #expect(gone == nil && panels.allSatisfy { !$0.isVisible })
}

@MainActor @Test func pillsUseLargeTypeAndHoldTheirCloseButtonInside() {
    let o = pinnedOverlay([OverlayShape(kind: .pill, frame: CGRect(x: 600, y: 300, width: 140, height: 32), text: "Search bar")])
    defer { o.clear(); o.window.orderOut(nil) }
    let pill = o.occupiedPillRects[0], close = o.pinned[0].closeRect
    let textW = ceil(NSAttributedString(string: "Search bar", attributes: [.font: PillMetrics.font(1)]).size().width)
    #expect(PillMetrics.font(1).pointSize == 24 && pill.height >= 42)
    #expect(pill.width >= PillMetrics.padX + textW + PillMetrics.trailing)
    // The × is inside the right end, vertically centred, clear of the text.
    #expect(pill.contains(close) && abs(close.midY - pill.midY) <= 0.5 && close.size == CGSize(width: 22, height: 22))
    #expect(close.minX >= pill.minX + PillMetrics.padX + textW)
    #expect(pill.maxX - close.maxX <= PillMetrics.closeInset + 0.5)
    #expect(o.pinned[0].panel.contentView?.accessibilityLabel() == "Close Search bar")

    let clearAll = o.clearAllRect()
    #expect(clearAll.height == 32 && clearAll.width > 90 && o.root.bounds.contains(clearAll))
}

@MainActor @Test func appendedPillsReplaceOnesForTheSameThing() {
    let search = OverlayShape(kind: .pill, frame: CGRect(x: 600, y: 300, width: 140, height: 32), text: "Search bar")
    let like = OverlayShape(kind: .pill, frame: CGRect(x: 900, y: 600, width: 60, height: 28), from: CGPoint(x: 930, y: 614), text: "Like and share")
    let o = pinnedOverlay([search, like])
    defer { o.clear(); o.window.orderOut(nil) }
    let first = o.pinned

    // Same text, any spacing or case: replaced, not stacked.
    o.show(.annotateAppend([OverlayShape(kind: .pill, frame: like.frame, from: like.from, text: "  like AND   share ")], ms: 0))
    #expect(o.pinned.count == 2 && o.pinned[0].id == first[0].id && o.pinned[1].id != first[1].id)
    #expect(first[1].layers.allSatisfy { $0.superlayer == nil } && !first[1].panel.isVisible)

    // A different name for the same spot (anchor 10 pt away, overlapping target): replaced.
    o.show(.annotateAppend([OverlayShape(kind: .pill, frame: CGRect(x: 605, y: 305, width: 140, height: 32), text: "YouTube search")], ms: 0))
    #expect(o.pinned.count == 2 && !o.pinned.contains { $0.id == first[0].id })
    #expect(o.pinned.compactMap(\.pill?.text) == ["like and share", "youtube search"])

    // Two buttons 20 pt apart with their own frames: both stay.
    let share = OverlayShape(kind: .pill, frame: CGRect(x: 965, y: 600, width: 18, height: 28), text: "Share")
    o.show(.annotateAppend([share], ms: 0))
    #expect(o.pinned.count == 3 && o.clearAllPanel?.isVisible == true)
    for i in 0..<o.occupiedPillRects.count {
        for j in (i + 1)..<o.occupiedPillRects.count { #expect(!o.occupiedPillRects[i].intersects(o.occupiedPillRects[j])) }
    }

    // Duplicates inside one message collapse too.
    o.show(.annotate([search, search, like, like], ms: 0))
    #expect(o.pinned.count == 2)
}

@Test func samePillMatchesTextOrSpot() {
    func key(_ text: String, _ frame: CGRect, from: CGPoint? = nil) -> PillKey {
        PillKey(OverlayShape(kind: .pill, frame: frame, from: from, text: text))
    }
    let a = key("Playlist queue", CGRect(x: 100, y: 100, width: 80, height: 30))
    #expect(samePill(a, key("playlist  QUEUE", CGRect(x: 900, y: 700, width: 10, height: 10))))
    #expect(samePill(a, key("Up next", CGRect(x: 110, y: 105, width: 80, height: 30))))
    #expect(!samePill(a, key("Up next", CGRect(x: 160, y: 100, width: 80, height: 30))))  // 60 pt away
    #expect(!samePill(key("Like", CGRect(x: 100, y: 100, width: 18, height: 18)), key("Share", CGRect(x: 120, y: 100, width: 18, height: 18))))
    #expect(samePill(key("Like", .zero, from: CGPoint(x: 50, y: 50)), key("Thumbs up", .zero, from: CGPoint(x: 60, y: 60))))
}

@Test func closeButtonSitsOnTheTopRightCornerInsideTheScreen() {
    let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let r = closeButtonRect(for: CGRect(x: 100, y: 200, width: 180, height: 34), in: screen)
    #expect(r == CGRect(x: 269, y: 189, width: 22, height: 22))
    for box in [CGRect(x: 1400, y: 0, width: 40, height: 30), CGRect(x: -50, y: -40, width: 20, height: 20),
                CGRect(x: 1430, y: 890, width: 60, height: 60), CGRect(x: 0, y: 880, width: 1440, height: 20)] {
        let c = closeButtonRect(for: box, in: screen)
        #expect(screen.insetBy(dx: 4, dy: 4).contains(c) && c.size == CGSize(width: 22, height: 22), "\(box) -> \(c)")
    }
}

@MainActor @Test func rendersPinnedAnnotationsWithCloseButtonsOnLightAndDark() throws {
    let o = testOverlay()
    defer { o.clear(); o.window.orderOut(nil) }
    let size = CGSize(width: 1280, height: 800)
    o.window.setFrame(CGRect(origin: .zero, size: size), display: false)
    o.window.contentView?.frame = CGRect(origin: .zero, size: size)
    o.root.frame = CGRect(origin: .zero, size: size)
    o.show(.annotate([
        OverlayShape(kind: .pill, frame: CGRect(x: 30, y: 110, width: 180, height: 50), from: CGPoint(x: 90, y: 135), text: "Navigation & sessions"),
        OverlayShape(kind: .pill, frame: CGRect(x: 410, y: 200, width: 320, height: 80), from: CGPoint(x: 520, y: 240), text: "Agent response"),
        OverlayShape(kind: .path, color: "#38bdf8", points: starPoints(center: CGPoint(x: 900, y: 480), outer: 110, inner: 46),
                     smooth: true, closed: true, lineWidth: 4.5),
        OverlayShape(kind: .label, frame: CGRect(x: 700, y: 640, width: 400, height: 34), text: "Pinned until you close it", color: "#ffffff"),
    ], ms: 0))
    let previewDir = ProcessInfo.processInfo.environment["MOONWALK_OVERLAY_PREVIEW"].map { URL(filePath: $0) }
    if let previewDir { try FileManager.default.createDirectory(at: previewDir, withIntermediateDirectories: true) }

    for (name, bg) in [("light", CGColor(srgbRed: 0.96, green: 0.96, blue: 0.97, alpha: 1)),
                       ("dark", CGColor(srgbRed: 0.11, green: 0.12, blue: 0.14, alpha: 1))] {
        let ctx = CGContext(data: nil, width: Int(size.width) * 2, height: Int(size.height) * 2, bitsPerComponent: 8,
                            bytesPerRow: Int(size.width) * 8, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(bg)
        ctx.fill(CGRect(x: 0, y: 0, width: size.width * 2, height: size.height * 2))
        ctx.translateBy(x: 0, y: size.height * 2)
        ctx.scaleBy(x: 2, y: -2)
        o.window.contentView!.layer!.render(in: ctx)
        // The × panels are their own windows; draw each where it sits on screen.
        let panels = o.pinned.map { ($0.panel, $0.closeRect) } + [(o.clearAllPanel!, o.clearAllRect())]
        for (panel, rect) in panels {
            ctx.saveGState()
            ctx.translateBy(x: rect.minX, y: rect.maxY)
            ctx.scaleBy(x: 1, y: -1)  // panel views are not flipped
            panel.contentView!.layer!.render(in: ctx)
            ctx.restoreGState()
        }
        // Each × badge is drawn: dark fill with a light cross at its centre.
        let bytes = ctx.data!.assumingMemoryBound(to: UInt8.self)
        func pixel(_ p: CGPoint) -> (Int, Int, Int) {
            let i = Int(p.y * 2) * Int(size.width) * 8 + Int(p.x * 2) * 4
            return (Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2]))
        }
        for item in o.pinned {
            let r = item.closeRect
            let centre = pixel(CGPoint(x: r.midX, y: r.midY)), fill = pixel(CGPoint(x: r.midX + 6, y: r.midY))
            #expect(centre.0 > 200 && fill.0 < 60, "\(name) × at \(r): centre \(centre), fill \(fill)")
        }
        if let previewDir {
            let png = NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .png, properties: [:])!
            try png.write(to: previewDir.appending(path: "3-pinned-close-\(name).png"))
        }
    }
}

// MARK: - Multiple displays

/// macOS animates each window that opens or closes on a shared thread. Many tests at once take all 64 of them, and then
/// the timers of other tests wait for seconds.
private let noWindowAnimations: Void = UserDefaults.standard.register(defaults: ["NSAutomaticWindowAnimationsEnabled": false])

/// An overlay whose windows are above every display, so nothing shows on the user's screen.
@MainActor @Test func whatMoonwalkLooksAtLightsUpForHalfASecond() async throws {
    let o = testOverlay(displays: [mainDisplay, rightDisplay])
    o.show(.look(rightDisplay))
    let light = try #require(o.gaze)
    #expect(light.superlayer === o.displays[1].root && light.frame == rightDisplay && light.animation(forKey: "fade")?.duration == 0.5)
    // It passes clicks on, has no ×, and is in no picture.
    #expect(o.displays[1].window.ignoresMouseEvents && o.pinned.isEmpty && !ownWindowShown(layer: o.displays[1].window.level.rawValue, height: 982))
    o.show(.look(CGRect(x: 100, y: 100, width: 600, height: 400)))
    #expect(light.superlayer == nil && o.gaze?.superlayer === o.displays[0].root)
    for _ in 0..<250 where o.gaze != nil { try await Task.sleep(for: .milliseconds(20)) }
    #expect(o.gaze == nil)
}

@MainActor func testOverlay(displays: [CGRect] = [CGRect(x: 0, y: 0, width: 2560, height: 1440)], defaults: UserDefaults = .standard) -> Overlay {
    _ = noWindowAnimations
    return Overlay(displays: displays, defaults: defaults, raised: 10_000)
}

private let mainDisplay = CGRect(x: 0, y: 0, width: 2560, height: 1440)
private let rightDisplay = CGRect(x: 2560, y: 0, width: 1512, height: 982)
private let leftDisplay = CGRect(x: -1512, y: 200, width: 1512, height: 982)

@Test func convertsGlobalTopLeftToAppKitOnEveryDisplay() {
    // AppKit origin is the primary's bottom-left, so y flips against the primary's height on every display.
    #expect(appKitRect(rightDisplay, primaryHeight: 1440) == CGRect(x: 2560, y: 458, width: 1512, height: 982))
    #expect(appKitRect(leftDisplay, primaryHeight: 1440) == CGRect(x: -1512, y: 258, width: 1512, height: 982))
    #expect(appKitRect(mainDisplay, primaryHeight: 1440) == mainDisplay)
    for r in [rightDisplay, leftDisplay, CGRect(x: 3000, y: 100, width: 40, height: 20)] {
        #expect(appKitRect(appKitRect(r, primaryHeight: 1440), primaryHeight: 1440) == r)
    }
    #expect(appKitPoint(CGPoint(x: 3000, y: 100), primaryHeight: 1440) == CGPoint(x: 3000, y: 1340))
    #expect(appKitPoint(CGPoint(x: -1000, y: 1100), primaryHeight: 1440) == CGPoint(x: -1000, y: 340))

    let displays = [mainDisplay, rightDisplay, leftDisplay]
    #expect(displayIndex(containing: CGPoint(x: 100, y: 100), in: displays) == 0)
    #expect(displayIndex(containing: CGPoint(x: 3000, y: 500), in: displays) == 1)
    #expect(displayIndex(containing: CGPoint(x: -10, y: 1100), in: displays) == 2)
    #expect(displayIndex(containing: CGPoint(x: 3000, y: 1200), in: displays) == 0)  // below the right display: primary
}

@MainActor @Test func overlayHasAClickThroughPanelPerDisplay() {
    let o = testOverlay(displays: [mainDisplay, rightDisplay, leftDisplay])
    defer { o.clear() }
    #expect(o.displays.count == 3 && o.primaryHeight == 11_440)
    for (d, r) in zip(o.displays, [mainDisplay, rightDisplay, leftDisplay]) {
        #expect(d.bounds == r && d.window.frame == appKitRect(r, primaryHeight: 11_440))
        #expect(d.window.ignoresMouseEvents && !d.window.canBecomeKey && d.window.isVisible)
    }
}

@MainActor @Test func annotationsOnASecondDisplayStayInsideIt() {
    for second in [rightDisplay, leftDisplay] {
        let o = testOverlay(displays: [mainDisplay, second])
        defer { o.clear() }
        let corner = CGPoint(x: second.maxX - 6, y: second.maxY - 6)  // pills open inward from here
        let edge = CGRect(x: second.maxX - 30, y: second.minY + 2, width: 26, height: 20)
        o.show(.annotate([
            OverlayShape(kind: .pill, frame: CGRect(origin: corner, size: .zero), from: corner, text: "Playlist queue"),
            OverlayShape(kind: .ring, frame: edge),
            OverlayShape(kind: .path, points: [CGPoint(x: second.minX + 40, y: second.midY), CGPoint(x: second.minX + 300, y: second.midY + 80)]),
            OverlayShape(kind: .pill, frame: CGRect(x: 100, y: 100, width: 80, height: 30), text: "On the main display"),
        ], ms: 0))
        #expect(o.pinned.map(\.display) == [1, 1, 1, 0])
        let pill = o.occupiedPillRects[0]
        #expect(second.insetBy(dx: 11, dy: 11).contains(pill), "\(pill) not inside \(second)")
        for item in o.pinned.prefix(3) {
            #expect(second.contains(item.closeRect), "\(item.closeRect) not inside \(second)")
            #expect(item.layers.allSatisfy { $0.superlayer === o.displays[1].root })
            #expect(appKitRect(second, primaryHeight: 11_440).contains(item.panel.frame))
        }
        #expect(o.pinned[3].layers.allSatisfy { $0.superlayer === o.displays[0].root } && mainDisplay.contains(o.pinned[3].closeRect))

        // "Clear all" goes top-center on the display with the latest annotation.
        #expect(abs(o.clearAllRect().midX - mainDisplay.midX) <= 1 && mainDisplay.contains(o.clearAllRect()))
        o.show(.annotateAppend([OverlayShape(kind: .label, frame: CGRect(x: second.midX - 100, y: second.midY, width: 200, height: 30), text: "Here")], ms: 0))
        let clearAll = o.clearAllRect()
        #expect(abs(clearAll.midX - second.midX) <= 1 && clearAll.minY > second.minY && clearAll.minY < second.minY + 80)
        #expect(o.clearAllPanel?.frame == o.screenRect(clearAll))

        // The agent cursor moves to the display it acts on.
        o.show(.act(.click(CGPoint(x: second.midX, y: second.midY), .left, count: 1), name: "Next"))
        #expect(o.cursor.superlayer === o.displays[1].root && o.cursor.position == CGPoint(x: second.midX, y: second.midY))
        o.show(.act(.click(CGPoint(x: 50, y: 50), .left, count: 1), name: "Back"))
        #expect(o.cursor.superlayer === o.displays[0].root)
    }
}

@MainActor @Test func clearAndReleaseCoverEveryDisplay() async {
    var panels: [NSPanel] = []
    var screens: [NSPanel] = []
    weak var gone: Overlay?
    do {
        let o = testOverlay(displays: [mainDisplay, rightDisplay, leftDisplay])
        o.show(.annotate([
            OverlayShape(kind: .pill, frame: CGRect(x: 3000, y: 300, width: 80, height: 30), text: "Right"),
            OverlayShape(kind: .pill, frame: CGRect(x: -800, y: 600, width: 80, height: 30), text: "Left"),
            OverlayShape(kind: .ring, frame: CGRect(x: 400, y: 400, width: 40, height: 40)),
        ], ms: 0))
        #expect(Set(o.pinned.map(\.display)) == [0, 1, 2])
        panels = o.pinned.map(\.panel) + [o.clearAllPanel!]
        o.show(.clear)
        #expect(o.pinned.isEmpty && o.clearAllPanel == nil && panels.allSatisfy { !$0.isVisible })
        #expect(o.displays.allSatisfy { d in d.root.sublayers?.allSatisfy { $0 === o.cursor } ?? true })

        o.show(.annotate([OverlayShape(kind: .pill, frame: CGRect(x: 3000, y: 300, width: 80, height: 30), text: "Right"),
                          OverlayShape(kind: .pill, frame: CGRect(x: -800, y: 600, width: 80, height: 30), text: "Left")], ms: 0))
        panels = o.pinned.map(\.panel) + [o.clearAllPanel!]
        screens = o.displays.map(\.window)
        gone = o
    }
    await Task.yield()
    #expect(gone == nil && panels.allSatisfy { !$0.isVisible } && screens.allSatisfy { !$0.isVisible })
}

// MARK: - Title cards

@Test func parsesSubtitlesAndMultilineTextAsCards() {
    let shapes = overlayShapes(["shapes": [
        ["kind": "pill", "frame": [10, 10, 50, 20], "text": "Search bar", "subtitle": "Type a channel name"],
        ["kind": "callout", "frame": [10, 10, 50, 20], "text": "Like and share\nThumbs up the video\nor share it"],
        ["kind": "pill", "frame": [10, 10, 50, 20], "text": "Projects"],
        ["kind": "callout", "frame": [10, 10, 50, 20], "text": "Just one line"],
        ["kind": "ring", "frame": [10, 10, 50, 20], "text": "Ring\nnot a card"],
    ]]) { _ in nil }
    #expect(shapes[0].subtitle == "Type a channel name")
    #expect(shapes[0].cardLines! == ("Search bar", "Type a channel name"))
    #expect(shapes[1].cardLines! == ("Like and share", "Thumbs up the video or share it"))
    #expect(shapes[2].cardLines == nil && shapes[3].cardLines == nil && shapes[4].cardLines == nil)
}

@Test func cardArrowsRunFromTheCardEdgeToAnOpenHeadAtTheTip() {
    let card = CGRect(x: 100, y: 100, width: 200, height: 60), tip = CGPoint(x: 400, y: 260)
    let path = cardArrowPath(from: card, to: tip)!
    var moves: [CGPoint] = [], ends: [CGPoint] = []
    path.applyWithBlock { el in
        if el.pointee.type == .moveToPoint { moves.append(el.pointee.points[0]) }
        if el.pointee.type == .addLineToPoint { ends.append(el.pointee.points[0]) }
    }
    #expect(moves.count == 3 && ends == [tip, tip, tip])  // shaft plus two head strokes, all ending at the tip
    #expect(abs(moves[0].x - card.maxX) <= 1.5 || abs(moves[0].y - card.maxY) <= 1.5)  // starts on the card's edge
    for barb in moves.dropFirst() {
        #expect(abs(hypot(barb.x - tip.x, barb.y - tip.y) - CardMetrics.headLength) < 0.01)
        #expect(barb.x < tip.x && barb.y < tip.y)  // behind the tip
    }
    #expect(cardArrowPath(from: card, to: CGPoint(x: 150, y: 120)) == nil)  // under the card

    let target = CGRect(x: 500, y: 300, width: 100, height: 40)
    let onLeft = arrowTip(toward: target, from: CGPoint(x: 200, y: 320))
    #expect(abs(onLeft.x - 495) < 0.01 && abs(onLeft.y - 320) < 0.01)  // 5 pt outside the left edge
    #expect(arrowTip(toward: CGRect(x: 40, y: 50, width: 0, height: 0), from: .zero) == CGPoint(x: 40, y: 50))
}

private let cardShapes = [
    // The frame is the sidebar being explained, `from` is where the model wants the card.
    OverlayShape(kind: .callout, frame: CGRect(x: 98, y: 232, width: 481, height: 300), from: CGPoint(x: 700, y: 400),
                 text: "Sessions list", subtitle: "Every chat with the agent. Click one to reopen it, or start a new one with +."),
    OverlayShape(kind: .callout, frame: CGRect(x: 760, y: 180, width: 180, height: 50),
                 text: "Like and share\nThumbs up the video, or send it to a friend with Share."),
    OverlayShape(kind: .pill, frame: CGRect(x: 960, y: 600, width: 200, height: 60), from: CGPoint(x: 1060, y: 630),
                 text: "Playlist queue", subtitle: "Up next: 12 videos. Drag to reorder them, or click one to play it now."),
]

@MainActor @Test func cardsSitBesideTheirTargetWithTheCloseButtonInside() {
    let o = pinnedOverlay(cardShapes + [OverlayShape(kind: .pill, frame: CGRect(x: 600, y: 650, width: 80, height: 30), text: "Projects")])
    defer { o.clear(); o.window.orderOut(nil) }
    #expect(o.pinned.count == 4 && o.occupiedPillRects.count == 4)
    for (item, shape) in zip(o.pinned.prefix(3), cardShapes) {
        let card = item.pillRect!
        #expect(!card.intersects(shape.frame.insetBy(dx: -20, dy: -20)), "card \(card) is not clear of its target \(shape.frame)")
        for other in cardShapes { #expect(!card.intersects(other.frame), "card \(card) covers \(other.frame)") }
        #expect(o.root.bounds.insetBy(dx: 11, dy: 11).contains(card))
        #expect(item.closeRect == cardCloseRect(card) && card.contains(item.closeRect))
        #expect(item.closeRect.maxX >= card.maxX - 30 && item.closeRect.minY <= card.minY + 8)
        #expect(!item.panel.hasShadow && item.panel.frame == o.screenRect(item.closeRect))
        #expect(card.height > 60 && card.width <= CardMetrics.maxTextWidth + CardMetrics.padX * 2 + 1)
    }
    #expect(o.pinned[0].panel.contentView?.accessibilityLabel() == "Close Sessions list")
    #expect(o.pinned[1].panel.contentView?.accessibilityLabel() == "Close Like and share")
    // A one-line pill keeps its capsule with the × centred inside.
    #expect(o.pinned[3].closeRect == pillCloseRect(o.pinned[3].pillRect!))
    for i in 0..<o.occupiedPillRects.count {
        for j in (i + 1)..<o.occupiedPillRects.count { #expect(!o.occupiedPillRects[i].intersects(o.occupiedPillRects[j])) }
    }
    // A new card for the same thing replaces the old one.
    o.show(.annotateAppend([OverlayShape(kind: .callout, frame: cardShapes[0].frame, from: cardShapes[0].from, text: "Sessions list",
                                         subtitle: "Updated")], ms: 0))
    #expect(o.pinned.count == 4 && o.pinned.last?.pill?.text == "sessions list")
}

@Test func fromBesideASizedTargetPlacesTheCardThereAndTheArrowAtTheTarget() {
    // A 481x300 sidebar, the model asks for the card at (700, 400).
    let bounds = CGRect(x: 0, y: 0, width: 1512, height: 982), sidebar = CGRect(x: 98, y: 232, width: 481, height: 300)
    let size = CGSize(width: 388, height: 82)
    let (card, tip) = placeLabel(size, target: sidebar, from: CGPoint(x: 700, y: 400), occupied: [], in: bounds)
    #expect(!card.intersects(sidebar.insetBy(dx: -20, dy: -20)), "card \(card) covers the sidebar")
    #expect(card.midX < 900 && hypot(card.midX - 700, card.midY - 400) < 150, "card \(card) is far from (700, 400)")
    #expect(abs(tip.x - 584) < 0.5 && tip.y > sidebar.minY && tip.y < sidebar.maxY, "tip \(tip) is not on the sidebar's right edge")

    // A spot that is already clear is used as given.
    let open = placeLabel(size, target: sidebar, from: CGPoint(x: 900, y: 700), occupied: [], in: bounds)
    #expect(open.rect.midX == 900 && open.rect.midY == 700)

    // quick_ax_annotations sends the element's center: the card goes beside its edge and the arrow lands on the edge.
    let inside = placeLabel(size, target: sidebar, from: CGPoint(x: sidebar.midX, y: sidebar.midY), occupied: [], in: bounds)
    #expect(abs(inside.rect.minX - (sidebar.maxX + 48)) < 0.5 && abs(inside.rect.midY - sidebar.midY) < 0.5)
    #expect(abs(inside.tip.x - (sidebar.maxX + 5)) < 0.5)
    let none = placeLabel(size, target: sidebar, from: nil, occupied: [], in: bounds)
    #expect(none.rect == inside.rect && none.tip == inside.tip)

    // A target at the right edge of the screen gets its card on the left.
    let right = CGRect(x: 1300, y: 400, width: 180, height: 60)
    let left = placeLabel(size, target: right, from: nil, occupied: [], in: bounds)
    #expect(abs(left.rect.maxX - (right.minX - 48)) < 0.5 && abs(left.tip.x - (right.minX - 5)) < 0.5)

    // A point target: `from` is the point.
    let point = placeLabel(size, target: .zero, from: CGPoint(x: 300, y: 300), occupied: [], in: bounds)
    #expect(point.tip == CGPoint(x: 300, y: 300) && abs(point.rect.minX - 348) < 0.5)
}

@MainActor @Test func theCloseButtonShowsOnlyNearItsDrawing() throws {
    let o = testOverlay(displays: [CGRect(x: 0, y: 0, width: 1512, height: 982)])
    var at = CGPoint(x: 1400, y: 900)
    o.mouse = { at }
    #expect(o.monitors.isEmpty)
    o.show(.annotate([OverlayShape(kind: .ring, frame: CGRect(x: 300, y: 300, width: 200, height: 120)),
                      OverlayShape(kind: .label, frame: CGRect(x: 800, y: 300, width: 90, height: 20), text: "604")], ms: 0))
    func shown() -> [Bool] { o.showCloseNearMouse(); return o.pinned.map(\.panel.isVisible) }
    #expect(shown() == [false, false] && !o.monitors.isEmpty)
    let ring = o.pinned[0], text = try #require(o.pinned[1].textRect)
    // It stays all the way from the middle of the ring to its ×.
    for t in stride(from: CGFloat(0), through: 1, by: 0.1) {
        at = CGPoint(x: 400 + (ring.closeRect.midX - 400) * t, y: 360 + (ring.closeRect.midY - 360) * t)
        #expect(shown() == [true, false], "\(at)")
    }
    at = CGPoint(x: 845, y: 310)
    #expect(shown() == [false, false], "over the thing the text is about")
    at = CGPoint(x: text.midX, y: text.midY)
    #expect(shown() == [false, true])
    _ = o.pinned[1].panel.contentView?.accessibilityPerformPress()
    #expect(o.pinned.count == 1 && !o.monitors.isEmpty)
    o.clear()
    #expect(o.monitors.isEmpty)
}

@Test func labelsTallerThanTheRowsOfAListStayOnTheirRows() {
    let bounds = CGRect(x: 0, y: 0, width: 1512, height: 982)
    let rows = (0..<6).map { CGRect(x: 164, y: 242 + CGFloat($0) * 29.6, width: 90, height: 20) }
    var placed: [CGRect] = []
    for row in rows {
        let label = placeLabel(CGSize(width: 104, height: 44), target: row, from: CGPoint(x: 370, y: row.midY),
                               occupied: placed + rows.filter { $0 != row }, in: bounds, gap: 14, clearance: 10).rect
        #expect(abs(label.midY - row.midY) < 0.5 && !placed.contains { $0.intersects(label) }, "\(label) for \(row)")
        placed.append(label)
    }
    // A text that points at nothing, such as a name under a bar, takes the nearest free place instead.
    let bar = CGRect(x: 890, y: 484, width: 96, height: 288)
    let name = placeLabel(CGSize(width: 95, height: 44), target: CGRect(x: 938, y: 984, width: 1, height: 1), from: CGPoint(x: 938, y: 784),
                          occupied: [bar], in: bounds, gap: 14, clearance: 10).rect
    #expect(hypot(name.midX - 938, name.midY - 784) < 40 && !name.intersects(bar), "\(name)")
}

/// A display of 1512 x 982 points with dark text in `text` on a light page, at two pixels a point.
private func page(_ text: [CGRect]) throws -> CVPixelBuffer {
    var made: CVPixelBuffer?
    CVPixelBufferCreate(nil, 3024, 1964, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, nil, &made)
    let b = try #require(made)
    CVPixelBufferLockBaseAddress(b, [])
    defer { CVPixelBufferUnlockBaseAddress(b, []) }
    let luma = try #require(CVPixelBufferGetBaseAddressOfPlane(b, 0)), row = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
    memset(luma, 238, row * 1964)
    for r in text {
        for y in Int(r.minY * 2)..<Int(r.maxY * 2) {
            for x in stride(from: Int(r.minX * 2), to: Int(r.maxX * 2), by: 8) { memset(luma + y * row + x, 20, 4) }
        }
    }
    return b
}

@MainActor @Test func aLabelStandsAtItsOwnRowOrHasALineToIt() throws {
    let display = CGRect(x: 0, y: 0, width: 1512, height: 982)
    // A list of close rows: a name, a date further right, and buttons at the end.
    let names = (0..<4).map { CGRect(x: 216, y: 208 + CGFloat($0) * 43, width: 500, height: 18) }
    let list = names.flatMap { [CGRect(x: 216, y: $0.minY, width: 130, height: 18), CGRect(x: 722, y: $0.minY, width: 110, height: 18), CGRect(x: 1220, y: $0.minY, width: 120, height: 18)] }
    // Seats without a space between them, and a table with a full column beside the marked one.
    let seats = (0..<7).flatMap { y in (0..<8).map { CGRect(x: 200 + CGFloat($0) * 48, y: 300 + CGFloat(y) * 36, width: 24, height: 14) } }
    let table = (0..<5).flatMap { y in (0..<4).map { CGRect(x: 200 + CGFloat($0) * 132, y: 160 + CGFloat(y) * 31, width: 60, height: 14) } }
    let edge = (0..<4).map { CGRect(x: 1300, y: 860 + CGFloat($0) * 30, width: 200, height: 16) }
    for (name, text, marked, label) in [("list", list, [names[0], names[1]], "Missed, due 22 Dec"), ("three rows", list, [names[0], names[1], names[2]], "Missed"),
                                        ("seats", seats, [CGRect(x: 292, y: 510, width: 180, height: 28)], "Four together, back row"),
                                        ("table", table, [CGRect(x: 456, y: 185, width: 120, height: 124)], "Food Aug to Nov: 35,100"),
                                        ("edge", edge, [edge[2], edge[3]], "Last two")] {
        for kind in [OverlayShape.Kind.highlight, .label, .callout] {
            let o = testOverlay(displays: [display])
            o.show(.under(try #require(Detail(page(text), display: display))))
            o.show(.annotate(marked.map { OverlayShape(kind: kind, frame: $0, text: label, subtitle: kind == .callout ? "More about it" : "") }, ms: 0))
            for (p, own) in zip(o.pinned, marked) {
                let r = try #require(p.textRect), why = Comment(rawValue: "\(name), \(kind): \(r) for \(own)")
                #expect(display.contains(r) && !text.contains { $0.intersects(r) }, why)
                #expect((own.minY - 6...own.maxY + 6).contains(r.midY) || (own.minX...own.maxX).contains(r.midX) && !text.contains { $0 != own && $0.intersects(r.union(own)) && !own.contains($0) }
                    || p.layers.contains { has(line: $0) }, why)
            }
            o.clear()
        }
    }
}

/// Whether a line leads from a text to its thing.
@MainActor private func has(line l: CALayer) -> Bool { (l.sublayers ?? []).contains { $0 is CAShapeLayer || has(line: $0) } }

@MainActor @Test func req236CalloutPointsAtTheSidebar() {
    let o = testOverlay(displays: [CGRect(x: 0, y: 0, width: 1512, height: 982)])
    defer { o.clear() }
    let sidebar = CGRect(x: 98, y: 232, width: 481, height: 300)
    o.show(.annotate([OverlayShape(kind: .callout, frame: sidebar, from: CGPoint(x: 700, y: 400), text: "Sessions list",
                                   subtitle: "Every chat with the agent.")], ms: 0))
    let card = o.pinned[0].pillRect!
    #expect(!card.intersects(sidebar) && card.midX < 900 && card.minX < 700 + 60)
    #expect(o.pinned[0].pill?.anchor == CGPoint(x: sidebar.midX, y: sidebar.midY))
    // Display choice and duplicate checks key off the target, not `from`.
    #expect(OverlayShape(kind: .callout, frame: sidebar, from: CGPoint(x: 3000, y: 400), text: "x").anchor == CGPoint(x: sidebar.midX, y: sidebar.midY))
    #expect(OverlayShape(kind: .pill, frame: .zero, from: CGPoint(x: 3000, y: 400), text: "x").anchor == CGPoint(x: 3000, y: 400))
}

@MainActor @Test func cardsOnASecondDisplayStayOnIt() {
    let second = CGRect(x: 2560, y: 0, width: 1512, height: 982)
    let o = testOverlay(displays: [CGRect(x: 0, y: 0, width: 2560, height: 1440), second])
    defer { o.clear() }
    let corner = CGRect(x: second.maxX - 60, y: second.maxY - 40, width: 50, height: 30)
    o.show(.annotate([OverlayShape(kind: .callout, frame: corner, text: "Battery\nCharging, 82% full, about 40 minutes left.")], ms: 0))
    let card = o.pinned[0].pillRect!
    #expect(o.pinned[0].display == 1 && second.contains(card) && !card.intersects(corner) && second.contains(o.pinned[0].closeRect))
}

@MainActor @Test func rendersTitleCardsOnLightAndDark() throws {
    let o = testOverlay()
    defer { o.clear(); o.window.orderOut(nil) }
    let size = CGSize(width: 1280, height: 800)
    o.window.setFrame(CGRect(origin: .zero, size: size), display: false)
    o.window.contentView?.frame = CGRect(origin: .zero, size: size)
    o.root.frame = CGRect(origin: .zero, size: size)
    o.show(.annotate(cardShapes, ms: 0))
    let previewDir = ProcessInfo.processInfo.environment["MOONWALK_OVERLAY_PREVIEW"].map { URL(filePath: $0) }
    if let previewDir { try FileManager.default.createDirectory(at: previewDir, withIntermediateDirectories: true) }

    for (name, bg, ui) in [("light", CGColor(srgbRed: 0.97, green: 0.97, blue: 0.98, alpha: 1), CGColor(gray: 0.82, alpha: 1)),
                           ("dark", CGColor(srgbRed: 0.11, green: 0.12, blue: 0.14, alpha: 1), CGColor(gray: 0.24, alpha: 1))] {
        let ctx = CGContext(data: nil, width: Int(size.width) * 2, height: Int(size.height) * 2, bitsPerComponent: 8,
                            bytesPerRow: Int(size.width) * 8, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(bg)
        ctx.fill(CGRect(x: 0, y: 0, width: size.width * 2, height: size.height * 2))
        ctx.translateBy(x: 0, y: size.height * 2)
        ctx.scaleBy(x: 2, y: -2)
        ctx.setFillColor(ui)  // the controls the cards point at
        for s in cardShapes { ctx.addPath(CGPath(roundedRect: s.frame, cornerWidth: 8, cornerHeight: 8, transform: nil)) }
        ctx.fillPath()
        o.window.contentView!.layer!.render(in: ctx)
        for item in o.pinned {
            ctx.saveGState()
            ctx.translateBy(x: item.closeRect.minX, y: item.closeRect.maxY)
            ctx.scaleBy(x: 1, y: -1)  // panel views are not flipped
            item.panel.contentView!.layer!.render(in: ctx)
            ctx.restoreGState()
        }
        let bytes = ctx.data!.assumingMemoryBound(to: UInt8.self)
        func pixel(_ p: CGPoint) -> (r: Int, g: Int, b: Int) {
            let i = Int(p.y * 2) * Int(size.width) * 8 + Int(p.x * 2) * 4
            return (Int(bytes[i]), Int(bytes[i + 1]), Int(bytes[i + 2]))
        }
        for (item, shape) in zip(o.pinned, cardShapes) {
            let card = item.pillRect!
            let fill = pixel(CGPoint(x: card.minX + 6, y: card.midY))
            #expect(fill.r > 235 && fill.g > 235 && fill.b > 235, "\(name) card fill \(fill)")
            // The subtitle's last line is drawn, not cut.
            let ink = (0..<60).flatMap { (x: Int) -> [Int] in
                let left = card.minX + 16 + CGFloat(x), top = card.maxY - 23
                return (0..<10).map { (y: Int) -> Int in pixel(CGPoint(x: left, y: top + CGFloat(y))).r }
            }
            #expect(ink.filter { $0 < 130 }.count > 30, "\(name) last line of \(shape.text)")
            // On the shaft, 10 pt back from the tip toward the card.
            let tip = arrowTip(toward: shape.frame, from: CGPoint(x: card.midX, y: card.midY))
            let d = hypot(card.midX - tip.x, card.midY - tip.y)
            let onShaft = CGPoint(x: tip.x + (card.midX - tip.x) / d * 10, y: tip.y + (card.midY - tip.y) / d * 10)
            let cyan = pixel(onShaft)
            #expect(cyan.b > 190 && cyan.g > 150 && cyan.r < 140, "\(name) arrow at \(onShaft): \(cyan)")
            let x = pixel(CGPoint(x: item.closeRect.midX, y: item.closeRect.midY))
            #expect(x.r < 120, "\(name) × centre \(x)")  // dark ink on the light card
        }
        if let previewDir {
            let png = NSBitmapImageRep(cgImage: ctx.makeImage()!).representation(using: .png, properties: [:])!
            try png.write(to: previewDir.appending(path: "cards-\(name).png"))
        }
    }
}

private func starPoints(center: CGPoint, outer: CGFloat, inner: CGFloat) -> [CGPoint] {
    (0..<10).map { i in
        let angle = -CGFloat.pi / 2 + CGFloat(i) * .pi / 5
        let r = i % 2 == 0 ? outer : inner
        return CGPoint(x: center.x + cos(angle) * r, y: center.y + sin(angle) * r)
    }
}
