import AppKit
import SwiftUI

/// A point of a reply with what it is about, resolved when it arrived, in global top-left points. Without a target
/// (none sent, its element gone, or its window closed, moved away or on another Space) it shows under the mark.
public struct ReplyAnchor: Equatable, Sendable {
    public var text: String
    var target: CGRect?
    /// The window that holds the target, the other windows on its display in front of it and behind it, and its
    /// display's visible area.
    var window: CGRect?
    var front: [CGRect] = []
    var behind: [CGRect] = []
    var display: CGRect?
    /// Frames of the window's elements, which a bubble inside the window keeps off.
    var obstacles: [CGRect] = []
}

/// The ordinary windows in `list` (a CGWindowList, front to back), not this process's.
func windowFrames(_ list: [[String: Any]], own: pid_t) -> [CGRect] {
    list.compactMap { w in
        guard w[kCGWindowLayer as String] as? Int == 0, (w[kCGWindowAlpha as String] as? Double ?? 1) > 0,
              w[kCGWindowOwnerPID as String] as? Int != Int(own), let b = w[kCGWindowBounds as String] as? [String: Any],
              let r = CGRect(dictionaryRepresentation: b as CFDictionary), r.width >= 40, r.height >= 40 else { return nil }
        return r
    }
}

/// Where a bubble of `size` about `target` goes, never over a target of the reply or another bubble:
/// 1. beside `window` at the target's height, in space on `display` no other window takes;
/// 2. inside the window left or right of the target, over space no element takes;
/// 3. beside the window over windows behind it, or 4. inside it above or below the target, whichever is closer;
/// 5. right of, left of, below or above the target over elements, where it covers the least element area;
/// else nil, and it shows under the mark. Windows in front of `window` are never covered.
func anchoredFrame(size: CGSize, target: CGRect, window: CGRect, display: CGRect, front: [CGRect] = [], behind: [CGRect] = [],
                   obstacles: [CGRect], targets: [CGRect] = [], taken: [CGRect]) -> CGRect? {
    let gap: CGFloat = 12, margin: CGFloat = 8
    let area = display.insetBy(dx: margin, dy: margin)
    let y = min(max(target.midY - size.height / 2, area.minY), area.maxY - size.height)
    let marks = ([target] + targets).map { $0.insetBy(dx: -4, dy: -4) }
    func free(_ r: CGRect, _ blocked: [CGRect]) -> Bool {
        area.contains(r) && !(blocked + marks).contains { $0.intersects(r) }
            && !taken.contains { $0.insetBy(dx: -margin, dy: -margin).intersects(r) }
    }
    // At the target's height, or just below a bubble already there, so the bubbles of a list stack on one side.
    func spots(_ x: CGFloat) -> [CGRect] {
        let below: [CGFloat] = taken.map { $0.maxY + gap }.filter { $0 > y && $0 - y < size.height * 3 }
        let ys: [CGFloat] = [y] + below.sorted()
        return ys.map { CGRect(x: x, y: $0, width: size.width, height: size.height) }
    }
    let beside = [window.maxX + gap, window.minX - gap - size.width].flatMap(spots)
    if let r = beside.first(where: { free($0, front + behind) }) { return r }
    let inside = window.insetBy(dx: margin, dy: margin)
    let keepOff = front + obstacles.map { $0.insetBy(dx: -2, dy: -2) }
    func within(_ r: CGRect) -> Bool { inside.contains(r) && free(r, keepOff) }
    if let r = [target.maxX + gap, target.minX - gap - size.width].flatMap(spots).first(where: within) { return r }
    let x = min(max(target.minX, inside.minX), inside.maxX - size.width)
    let candidates = [beside.first { free($0, front) },
                      [target.maxY + gap, target.minY - gap - size.height].map { CGRect(x: x, y: $0, width: size.width, height: size.height) }
                          .first(where: within)].compactMap { $0 }
    func distance(_ r: CGRect) -> CGFloat { hypot(r.midX - target.midX, r.midY - target.midY) }
    if let r = candidates.min(by: { distance($0) < distance($1) }) { return r }
    let ax = min(max(target.minX, area.minX), area.maxX - size.width)
    let near = [CGPoint(x: target.maxX + gap, y: y), CGPoint(x: target.minX - gap - size.width, y: y),
                CGPoint(x: ax, y: target.maxY + gap), CGPoint(x: ax, y: target.minY - gap - size.height)]
        .map { CGRect(origin: $0, size: size) }.filter { free($0, front) }
    func covered(_ r: CGRect) -> CGFloat {
        obstacles.reduce(0) { sum, o in let i = o.intersection(r); return sum + (i.isNull ? 0 : i.width * i.height) }
    }
    return near.min { covered($0) < covered($1) }
}

/// A bubble beside what it is about. It pops in from a smaller size, and takes no clicks.
struct AnchoredBubble: View {
    let text: String
    var streaming = false
    /// Read from the page where the bubble sits.
    var tone = GlassTone.dark
    @State private var shown: Bool

    /// `popIn`: it starts small and see-through and grows in when it appears.
    init(text: String, streaming: Bool = false, tone: GlassTone = .dark, popIn: Bool = true) {
        (self.text, self.streaming, self.tone) = (text, streaming, tone)
        _shown = State(initialValue: !popIn)
    }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        glassText(styled(text + (streaming ? " \u{25CF}" : "")))
            .font(Look.what).tracking(Look.whatTracking).lineSpacing(2)
            .onGlass()
            .lineLimit(8).multilineTextAlignment(.leading)
            .frame(width: bubbleTextWidth(text + (streaming ? " \u{25CF}" : "")), alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 14).padding(.vertical, 10)
            .lookGlass(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .environment(\.glassTone, tone)
            .padding(anchoredBubbleMargin)
            .scaleEffect(shown || reduceMotion ? 1 : 0.9)
            .opacity(shown ? 1 : 0)
            .onAppear { withAnimation(.easeOut(duration: 0.2)) { shown = true } }
    }
}

/// Room around an anchored bubble for its shadow.
let anchoredBubbleMargin: CGFloat = 18

/// Size of an anchored bubble without its margin.
@MainActor func anchoredBubbleSize(_ text: String, streaming: Bool) -> CGSize {
    let size = NSHostingController(rootView: AnchoredBubble(text: text, streaming: streaming)).sizeThatFits(in: CGSize(width: 600, height: 2000))
    return CGSize(width: size.width - anchoredBubbleMargin * 2, height: size.height - anchoredBubbleMargin * 2)
}
