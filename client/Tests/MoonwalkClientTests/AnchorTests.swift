import AppKit
import CoreGraphics
import SwiftUI
import Foundation
import Testing
@testable import MoonwalkClient

private let monitor = CGRect(x: 0, y: 25, width: 2560, height: 1340)  // visible area under the menu bar, over the Dock
private let size = CGSize(width: 300, height: 70)

@Test func aBubbleGoesBesideItsWindowAtTheRowsHeight() {
    let mail = CGRect(x: 600, y: 200, width: 900, height: 700), row = CGRect(x: 620, y: 300, width: 300, height: 60)
    let f = anchoredFrame(size: size, target: row, window: mail, display: monitor, obstacles: [], taken: [])
    #expect(f == CGRect(x: 1512, y: 295, width: 300, height: 70))
    // The next one stays clear of it; another window on the right sends it to the left.
    let g = anchoredFrame(size: size, target: CGRect(x: 620, y: 320, width: 300, height: 60), window: mail, display: monitor,
                          obstacles: [], taken: [f!])
    #expect(g == CGRect(x: 1512, y: 377, width: 300, height: 70))  // below the first, on the same side
    let notes = CGRect(x: 1520, y: 100, width: 900, height: 900)
    #expect(anchoredFrame(size: size, target: row, window: mail, display: monitor, behind: [notes], obstacles: [], taken: [])?.minX == 288)
}

@Test func aMaximisedWindowGetsTheBubbleInsideNextToTheRowNeverOverIt() {
    let window = monitor, row = CGRect(x: 40, y: 300, width: 500, height: 40)
    let text = CGRect(x: 600, y: 290, width: 200, height: 60)  // another element right of the row
    let f = try! #require(anchoredFrame(size: size, target: row, window: window, display: monitor, obstacles: [], taken: []))
    #expect(f == CGRect(x: 552, y: 285, width: 300, height: 70) && !f.intersects(row))
    let g = anchoredFrame(size: size, target: row, window: window, display: monitor, obstacles: [text], taken: [])
    #expect(g == CGRect(x: 40, y: 352, width: 300, height: 70))  // its right is taken and its left has no room: below it
    // With the right of the row taken, the left of it.
    let row2 = CGRect(x: 1000, y: 300, width: 400, height: 40), right = CGRect(x: 1450, y: 290, width: 200, height: 60)
    #expect(anchoredFrame(size: size, target: row2, window: window, display: monitor, obstacles: [right], taken: [])?.maxX == 988)
}

@Test func aMaximisedWindowBehindLetsTheBubbleBesideTheWindowOverIt() {
    // The live board: a small window over a full-size browser, its text as wide as the window.
    let board = CGRect(x: 1500, y: 300, width: 440, height: 252), text = CGRect(x: 1521, y: 401, width: 398, height: 32)
    let filled = [CGRect(x: 1508, y: 308, width: 424, height: 80), CGRect(x: 1508, y: 440, width: 424, height: 104)]
    let f = anchoredFrame(size: size, target: text, window: board, display: monitor, behind: [monitor], obstacles: filled, taken: [])
    #expect(f == CGRect(x: 1952, y: 382, width: 300, height: 70))
    // With room inside under the text, that is closer than beside the window.
    let g = anchoredFrame(size: size, target: text, window: board, display: monitor, behind: [monitor], obstacles: [], taken: [])
    #expect(g == CGRect(x: 1521, y: 445, width: 300, height: 70))
}

@Test func aWindowInFrontBlocksItsSide() {
    let mail = CGRect(x: 600, y: 200, width: 900, height: 700), row = CGRect(x: 610, y: 300, width: 880, height: 40)
    let filled = [CGRect(x: 610, y: 210, width: 880, height: 80), CGRect(x: 610, y: 350, width: 880, height: 540)]
    let chat = CGRect(x: 1400, y: 100, width: 700, height: 600)
    let f = anchoredFrame(size: size, target: row, window: mail, display: monitor, front: [chat], behind: [monitor],
                          obstacles: filled, taken: [])
    #expect(f == CGRect(x: 288, y: 285, width: 300, height: 70))
}

@Test func aTargetAsWideAsItsMaximisedWindowGetsTheBubbleAboveOrBelowIt() {
    let row = CGRect(x: 8, y: 300, width: 2544, height: 40)
    let f = anchoredFrame(size: size, target: row, window: monitor, display: monitor, obstacles: [], taken: [])
    #expect(f == CGRect(x: 8, y: 352, width: 300, height: 70))
}

@Test func aBubbleKeepsOffTheOtherTargetsOfItsReply() {
    let first = CGRect(x: 40, y: 300, width: 2400, height: 40), second = CGRect(x: 40, y: 350, width: 2400, height: 40)
    let f = try! #require(anchoredFrame(size: size, target: first, window: monitor, display: monitor, obstacles: [],
                                        targets: [first, second], taken: []))
    #expect(f == CGRect(x: 40, y: 218, width: 300, height: 70))  // above, as below lies the second
    let g = try! #require(anchoredFrame(size: size, target: second, window: monitor, display: monitor, obstacles: [],
                                        targets: [first, second], taken: [f]))
    #expect(g == CGRect(x: 40, y: 402, width: 300, height: 70) && !g.intersects(first))
}

@Test func onADensePageTheBubbleCoversTheLeastOfOtherElements() {
    // Every spot next to the row touches an element: right and below fully, above half, left a small one.
    let row = CGRect(x: 1000, y: 500, width: 200, height: 30)
    let right = CGRect(x: 1212, y: 480, width: 300, height: 70), left = CGRect(x: 688, y: 480, width: 100, height: 20)
    let below = CGRect(x: 1000, y: 542, width: 300, height: 60), above = CGRect(x: 1000, y: 418, width: 150, height: 70)
    let elements = [right, left, below, above]
    let f = anchoredFrame(size: size, target: row, window: monitor, display: monitor, obstacles: elements, taken: [])
    #expect(f == CGRect(x: 688, y: 480, width: 300, height: 70))
    // Not over another target of the reply, nor over a window in front: then the next least, below.
    let other = CGRect(x: 700, y: 490, width: 50, height: 20), chat = CGRect(x: 900, y: 300, width: 400, height: 180)
    let g = anchoredFrame(size: size, target: row, window: monitor, display: monitor, front: [chat], obstacles: elements,
                          targets: [row, other], taken: [])
    #expect(g == CGRect(x: 1000, y: 542, width: 300, height: 70))
}

@Test func theLaptopScreenKeepsTheBubbleOnIt() {
    let laptop = CGRect(x: 309, y: 1440, width: 1512, height: 957)
    let window = CGRect(x: 400, y: 1500, width: 1100, height: 800), row = CGRect(x: 420, y: 2250, width: 300, height: 40)
    let f = try! #require(anchoredFrame(size: size, target: row, window: window, display: laptop, obstacles: [], taken: []))
    #expect(laptop.insetBy(dx: 8, dy: 8).contains(f) && f.minX == 1512)
}

@Test func theWindowHoldingATargetIsTheFrontOneOnScreen() {
    func w(_ pid: Int, _ x: Double, _ y: Double, _ width: Double, _ height: Double, layer: Int = 0) -> [String: Any] {
        [kCGWindowOwnerPID as String: pid, kCGWindowLayer as String: layer, kCGWindowAlpha as String: 1.0,
         kCGWindowBounds as String: ["X": x, "Y": y, "Width": width, "Height": height]]
    }
    let list = [w(7, 0, 0, 2560, 30, layer: 25), w(Int(getpid()), 1000, 20, 300, 100), w(10, 600, 200, 900, 700), w(11, 0, 0, 2560, 1440)]
    #expect(windowFrames(list, own: getpid()).first { $0.contains(CGPoint(x: 700, y: 300)) } == CGRect(x: 600, y: 200, width: 900, height: 700))
    #expect(windowFrames(list, own: getpid()).first { $0.contains(CGPoint(x: 1100, y: 50)) } == CGRect(x: 0, y: 0, width: 2560, height: 1440))
    #expect(windowFrames(list, own: getpid()).first { $0.contains(CGPoint(x: 3000, y: 50)) } == nil)  // closed or on another Space
}

@Test func aPointWhoseTargetIsGoneShowsUnderTheMark() {
    let s = planSession(live: false)
    let anchors = s.q.sync {
        s.replyAnchors([["text": "gone", "target": "e999"], ["text": "nowhere", "frame": [9000, 9000, 10, 10]], ["text": "plain"]])
    }
    #expect(anchors.map(\.text) == ["gone", "nowhere", "plain"] && anchors.allSatisfy { $0.target == nil })
}

@MainActor @Test func pointsBesideTheirTargetLeaveTheRestUnderTheMark() {
    let m = IslandModel()
    m.state.status = .connected
    m.state.received("agent.message.partial", ["text": "- Leah: boat"])
    let id = m.replyID
    let anchor = ReplyAnchor(text: "Leah: boat", target: CGRect(x: 620, y: 300, width: 300, height: 60),
                             window: CGRect(x: 600, y: 200, width: 900, height: 700), display: monitor)
    m.state.replyAnchors = [anchor]
    m.state.received("agent.message", ["text": "- Leah: boat\n- Kate: lamps"])
    #expect(m.replyID == id && m.bubble?.anchors == [anchor] && m.shownPoints == ["Leah: boat", "Kate: lamps"])
    m.placed = [0: CGRect(x: 1512, y: 295, width: 300, height: 70)]
    #expect(m.underMarkPoints.map(\.text) == ["Kate: lamps"])
    m.placed = [0: .zero, 1: .zero]
    #expect(m.underMarkPoints.isEmpty && m.showsAnswer)
}

/// A scene for the pictures: windows with rows, and bubbles about some rows, placed as Island places them.
private struct Scene: View {
    let display: CGRect
    let windows: [(title: String, frame: CGRect)]
    let rows: [(text: String, frame: CGRect)]
    let bubbles: [(text: String, frame: CGRect)]
    var body: some View {
        ZStack(alignment: .topLeading) {
            Color(white: 0.86)
            ForEach(Array(windows.enumerated()), id: \.offset) { _, w in
                RoundedRectangle(cornerRadius: 10).fill(.white).shadow(radius: 6)
                    .overlay(alignment: .topLeading) { Text(w.title).font(.system(size: 13, weight: .semibold)).padding(10) }
                    .frame(width: w.frame.width, height: w.frame.height).offset(x: w.frame.minX - display.minX, y: w.frame.minY - display.minY)
            }
            ForEach(Array(rows.enumerated()), id: \.offset) { _, r in
                Text(r.text).font(.system(size: 13)).foregroundStyle(.black).frame(width: r.frame.width, height: r.frame.height, alignment: .leading)
                    .background(Color(white: 0.95)).offset(x: r.frame.minX - display.minX, y: r.frame.minY - display.minY)
            }
            ForEach(Array(bubbles.enumerated()), id: \.offset) { _, b in
                AnchoredBubble(text: b.text, popIn: false).offset(x: b.frame.minX - display.minX - anchoredBubbleMargin, y: b.frame.minY - display.minY - anchoredBubbleMargin)
            }
        }
        .frame(width: display.width, height: display.height, alignment: .topLeading)
        .environment(\.colorScheme, .light)
    }
}

@MainActor @Test func renderAnchoredBubbles() throws {
    guard let dir = ProcessInfo.processInfo.environment["MW_PILL_RENDER_DIR"] else { return }
    let texts = ["Leah: suggests a boat trip to the island this summer; any Sunday would suit her.",
                 "Kate: the lamps for the hall are here, but two of them have the wrong plug, so they go back."]
    func place(_ display: CGRect, _ windows: [(String, CGRect)], rows: [CGRect], obstacles: [CGRect] = []) -> [(String, CGRect)] {
        var taken: [CGRect] = [], out: [(String, CGRect)] = []
        let mail = windows[0].1
        for (i, row) in rows.enumerated() {
            let size = anchoredBubbleSize(texts[i], streaming: false)
            if let f = anchoredFrame(size: size, target: row, window: mail, display: display, behind: windows.dropFirst().map(\.1),
                                     obstacles: obstacles, taken: taken) {
                out.append((texts[i], f))
                taken.append(f)
            }
        }
        return out
    }
    func write(_ name: String, _ scene: Scene) throws {
        let host = NSHostingView(rootView: scene)
        host.frame = CGRect(origin: .zero, size: scene.display.size)
        host.layoutSubtreeIfNeeded()
        let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: rep)
        try rep.representation(using: .png, properties: [:])!.write(to: URL(filePath: dir).appending(path: "anchored-\(name).png"))
    }
    let monitor = CGRect(x: 0, y: 0, width: 2560, height: 1440)
    let rowTexts = ["Leah Example: boat trip to the island, any Sunday?", "Kate Example: lamps for the hall, wrong plug"]
    // Two apps side by side.
    let sideBySide = [("Mail", CGRect(x: 160, y: 160, width: 980, height: 820)), ("Notes", CGRect(x: 1560, y: 200, width: 840, height: 760))]
    let rows1 = [CGRect(x: 190, y: 260, width: 380, height: 56), CGRect(x: 190, y: 330, width: 380, height: 56)]
    try write("side-by-side", Scene(display: monitor, windows: sideBySide, rows: Array(zip(rowTexts, rows1)),
                                    bubbles: place(monitor, sideBySide, rows: rows1)))
    // A maximised window: the bubbles go inside it, beside the rows and off the reading pane.
    let maximised = [("Mail", CGRect(x: 0, y: 25, width: 2560, height: 1415))]
    let rows2 = [CGRect(x: 380, y: 260, width: 380, height: 56), CGRect(x: 380, y: 330, width: 380, height: 56)]
    let pane = CGRect(x: 1400, y: 120, width: 1100, height: 1200)
    try write("maximised", Scene(display: monitor, windows: maximised + [("Reading pane", pane)], rows: Array(zip(rowTexts, rows2)),
                                 bubbles: place(monitor, maximised, rows: rows2, obstacles: [pane])))
    // The laptop screen below the monitor.
    let laptop = CGRect(x: 309, y: 1440, width: 1512, height: 982)
    let small = [("Mail", CGRect(x: 360, y: 1500, width: 900, height: 820))]
    let rows3 = [CGRect(x: 390, y: 1600, width: 380, height: 56), CGRect(x: 390, y: 1670, width: 380, height: 56)]
    try write("laptop", Scene(display: laptop, windows: small, rows: Array(zip(rowTexts, rows3)), bubbles: place(laptop, small, rows: rows3)))
}
