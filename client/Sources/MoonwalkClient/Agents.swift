import SwiftUI

/// The user's agents that need them: from `agent.message` `agents`.
public struct ReplyAgents: Equatable, Sendable {
    struct Row: Equatable, Sendable {
        var name, text, state: String
        var since: Date?
    }
    var title: String
    var rows: [Row]
    /// How many more there are than `rows`.
    var more: Int

    init?(_ message: [String: Any]) {
        guard let d = message["agents"] as? [String: Any] else { return nil }
        rows = (d["rows"] as? [[String: Any]] ?? []).compactMap { r in
            guard let name = r["name"] as? String, let state = r["state"] as? String else { return nil }
            return Row(name: name, text: r["text"] as? String ?? "", state: state,
                       since: (r["since"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) })
        }
        guard !rows.isEmpty else { return nil }
        title = d["title"] as? String ?? ""
        more = d["more"] as? Int ?? 0
    }
}

/// How long ago, in the largest unit that fits: "now", "12 min", "3 h", "2 days".
func waited(since: Date, now: Date = Date()) -> String {
    let minutes = Int(now.timeIntervalSince(since) / 60)
    switch minutes {
    case ..<1: return "now"
    case ..<60: return "\(minutes) min"
    case ..<(24 * 60): return "\(minutes / 60) h"
    case ..<(48 * 60): return "1 day"
    default: return "\(minutes / (24 * 60)) days"
    }
}

/// One line for each agent: its name, what it asks or what happened, and how long it has waited.
struct AgentsList: View {
    let agents: ReplyAgents
    @Environment(\.glassTone) private var tone

    var body: some View {
        VStack(alignment: .leading, spacing: Look.space(3)) {
            Text(agents.title).font(Look.title).tracking(-0.3).fixedSize(horizontal: false, vertical: true).onGlass()
            ForEach(Array(agents.rows.enumerated()), id: \.offset) { _, r in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Circle().fill(dot(r.state)).frame(width: 8, height: 8).alignmentGuide(.firstTextBaseline) { $0[.bottom] + 1 }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(r.name).font(Look.what).tracking(Look.whatTracking).lineLimit(1).onGlass()
                        if !r.text.isEmpty { Text(r.text).font(Look.detail).lineLimit(2).onGlass(opacity: Look.detailOpacity) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if let since = r.since { Text(waited(since: since)).font(Look.detail).fixedSize().onGlass(opacity: Look.detailOpacity) }
                }
                .accessibilityElement(children: .combine)
            }
            if agents.more > 0 { Text("and \(agents.more) more").font(Look.detail).onGlass(opacity: Look.detailOpacity).padding(.leading, 18) }
        }
        .glassScrim()
    }

    private func dot(_ state: String) -> Color {
        switch state {
        case "ready": Look.connected
        case "finished": tone.ink.opacity(Look.unheardOpacity)
        default: Look.failure
        }
    }
}
