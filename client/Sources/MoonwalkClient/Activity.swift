import SwiftUI

/// What kind of thing moonwalk does now, from `agent.status`. An unknown one is work.
enum ActivityKind: String, Sendable, CaseIterable {
    case think, look, search, open, read, click, type, scroll, wait, draw, write, work

    var symbol: String {
        switch self {
        case .think: "ellipsis"
        case .look: "viewfinder"
        case .search: "magnifyingglass"
        case .open: "globe"
        case .read: "text.alignleft"
        case .click: "cursorarrow"
        case .type: "keyboard"
        case .scroll: "arrow.up.and.down"
        case .wait: "hourglass"
        case .draw: "scribble"
        case .write: "pencil.line"
        case .work: "gearshape"
        }
    }
}

public struct Activity: Equatable, Sendable {
    var kind: ActivityKind
    var text: String

    init(kind: ActivityKind, text: String) { (self.kind, self.text) = (kind, text) }

    init?(_ obj: Any?) {
        guard let o = obj as? [String: Any], let text = trimmedNonEmpty(o["text"]) else { return nil }
        self.init(kind: (o["kind"] as? String).flatMap(ActivityKind.init) ?? .work, text: text)
    }
}

/// Decides when what runs is shown: not in a task's first moment, each line at least a second, and a short step not at all.
struct CalmLine: Equatable {
    /// How long the words of the request stay before the first line.
    static let first = 1.2
    static let each = 1.0
    /// How long a step runs before it changes the line.
    static let settled = 0.7
    private(set) var shown: Activity?
    private var next: Activity?
    private var since = Date.distantPast
    private var free = Date.distantPast
    /// When the line may change.
    var due: Date { max(free, since + Self.settled) }

    /// Another change is waiting for its time.
    var waits: Bool { next != nil && next != shown }

    mutating func begin(at now: Date) { (shown, next, free) = (nil, nil, now + Self.first) }

    mutating func take(_ activity: Activity?, at now: Date) {
        if let activity, activity != next { (next, since) = (activity, now) }
        guard waits, now >= due else { return }
        (shown, free) = (next, now + Self.each)
    }
}

extension AnyTransition {
    /// The old one goes before the new one comes.
    static var handover: AnyTransition {
        .asymmetric(insertion: .opacity.animation(Look.fade.delay(0.16 * Look.slowdown)),
                    removal: .opacity.animation(.easeOut(duration: 0.14 * Look.slowdown)))
    }
}

/// The icon of an activity with a slow, small movement.
struct ActivityIcon: View {
    let kind: ActivityKind
    let color: Color
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        ZStack {
            icon.id(kind).transition(.handover)
        }
        .animation(Look.fade, value: kind)
        .accessibilityHidden(true)
    }
    @ViewBuilder private var icon: some View {
        if kind == .think { BreathingDots(color: color, size: 4) } else {
            Image(systemName: kind.symbol).font(.system(size: 16, weight: .semibold)).foregroundStyle(color)
                .symbolEffect(.breathe.plain, options: .repeating.speed(0.6), isActive: !reduceMotion)
        }
    }
}

/// Three dots that brighten slowly one after the other.
struct BreathingDots: View {
    let color: Color
    let size: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 20, paused: reduceMotion)) { time in
            let t = time.date.timeIntervalSinceReferenceDate
            HStack(spacing: size) {
                ForEach(0..<3, id: \.self) { i in
                    Circle().fill(color).frame(width: size, height: size)
                        .opacity(reduceMotion ? 0.8 : 0.35 + 0.65 * max(0, sin(t * 2.6 - Double(i) * 0.9)))
                }
            }
        }
        .accessibilityHidden(true)
    }
}
