import AppKit
import SwiftUI

private typealias W = Look.Window

/// "1 min 56 s", nil when unknown.
func plainDuration(ms: Int?) -> String? {
    guard let ms, ms >= 0 else { return nil }
    let s = Int((Double(ms) / 1000).rounded())
    if ms < 1000 { return "\(ms) ms" }
    if ms < 9950 { return String(format: "%.1f s", Double(ms) / 1000) }
    if s < 60 { return "\(s) s" }
    if s < 3600 { return s % 60 == 0 ? "\(s / 60) min" : "\(s / 60) min \(s % 60) s" }
    return s / 60 % 60 == 0 ? "\(s / 3600) h" : "\(s / 3600) h \(s / 60 % 60) min"
}

/// "Today", "Yesterday" or "Sunday 20 December".
func dayTitle(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
    if calendar.isDate(date, inSameDayAs: now) { return "Today" }
    if let y = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: y) { return "Yesterday" }
    let style = Date.FormatStyle.dateTime.weekday(.wide).day().month(.wide)
    return date.formatted(calendar.isDate(date, equalTo: now, toGranularity: .year) ? style : style.year())
}

/// The first lines of a reply without Markdown signs, on one line.
func oneLine(_ markdown: String) -> String {
    markdownBlocks(String(markdown.prefix(600))).map { block in
        switch block {
        case .code(_, let s): s
        case .numbered(let n, let s): "\(n). " + String(inline(s).characters)
        case .heading, .bullet, .paragraph, .picture, .table: String(inline(block.text).characters)
        }
    }
    .joined(separator: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
}

extension TelemetryRequest {
    var date: Date { Date(timeIntervalSince1970: startedAt) }
    var failed: Bool { status == "failed" }

    /// What came out, in one line.
    var outcome: String {
        let said = oneLine(reply ?? "")
        return switch status {
        case "failed": said.isEmpty ? "It did not work" : said
        case "interrupted": said.isEmpty ? "Stopped" : "Stopped. \(said)"
        default: said.isEmpty ? (actionCount == 1 ? "Done in 1 step" : actionCount > 1 ? "Done in \(actionCount) steps" : "Done") : said
        }
    }
}

extension TelemetryAction {
    var done: Bool { ["ok", "held_allowed"].contains(outcome) }
    /// Why a step did not run, in plain words.
    var trouble: String? {
        switch outcome {
        case "ok", "held_allowed": nil
        case "refused": "moonwalk is not allowed to do this"
        case "held_denied": "You said no"
        case "takeover": "You took over"
        case "timeout": "It took too long"
        default: error.flatMap { $0.isEmpty ? nil : $0 } ?? "It did not work"
        }
    }
}

extension LauncherState {
    /// The step that runs now, or the next one, counted from 1.
    var currentStep: (number: Int, label: String)? {
        guard let i = steps.firstIndex(where: { $0.status == .running }) ?? steps.firstIndex(where: { $0.status == .pending }) else { return nil }
        return (i + 1, steps[i].label)
    }
    /// How much of the known steps is done; nil without steps.
    var progress: Double? {
        steps.isEmpty ? nil : Double(steps.filter { $0.status != .pending && $0.status != .running }.count) / Double(steps.count)
    }
}

/// The icon of an app by its name, kept once found.
@MainActor enum AppIcon {
    private static var found: [String: NSImage?] = [:]

    static func named(_ name: String?) -> NSImage? {
        guard let name, !name.isEmpty else { return nil }
        if let known = found[name] { return known }
        var image: NSImage?
        if let running = NSWorkspace.shared.runningApplications.first(where: { $0.localizedName == name }) { image = running.icon }
        else if case .found(let app) = AppIndex.shared.resolve(name) { image = NSWorkspace.shared.icon(forFile: app.url.path) }
        found[name] = image
        return image
    }
}

/// The app a task worked in, or how it was asked for.
struct TaskIcon: View {
    let app: String?
    let source: String
    var size: CGFloat = 32

    var body: some View {
        if let image = AppIcon.named(app) {
            // App icons have a margin of about a tenth on each side.
            Image(nsImage: image).resizable().interpolation(.high).frame(width: size * 1.2, height: size * 1.2).frame(width: size, height: size)
                .accessibilityLabel(app ?? "")
        } else {
            Image(systemName: source == "voice" ? "mic.fill" : "text.cursor")
                .font(.system(size: size * 0.44, weight: .medium))
                .frame(width: size, height: size)
                .background(W.tile, in: RoundedRectangle(cornerRadius: size * 0.31, style: .continuous))
                .accessibilityHidden(true)
        }
    }
}

struct TasksPage: View {
    let model: AppModel
    private var store: TelemetryModel { model.telemetry }
    private var state: LauncherState { model.chat.state }

    var body: some View {
        if let id = store.openTaskId {
            TaskDetail(model: model, id: id)
        } else {
            list
        }
    }

    private var earlier: [TelemetryRequest] { (store.tasks?.items ?? []).filter { $0.status != "running" } }

    private var days: [(title: String, tasks: [TelemetryRequest])] {
        var days: [(title: String, tasks: [TelemetryRequest])] = []
        for t in earlier {
            let title = dayTitle(t.date)
            if days.last?.title == title { days[days.count - 1].tasks.append(t) } else { days.append((title, [t])) }
        }
        return days
    }

    @ViewBuilder private var list: some View {
        if !state.active, store.tasks != nil, earlier.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                title.padding([.horizontal, .top], W.pagePadding)
                EmptyNote("checklist", "No tasks yet", hint)
            }
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    title.padding(.bottom, state.active ? 14 : 20)
                    if state.active { running.padding(.bottom, 20) }
                    if store.tasks == nil {
                        if store.error == nil { waiting }
                    } else {
                        ForEach(days, id: \.title) { day in
                            GroupTitle(day.title).padding(.bottom, 4)
                            Rows { ForEach(day.tasks) { TaskRow(task: $0) { store.openTask($0) } } }.padding(.bottom, 20)
                        }
                        if let all = store.tasks, store.hasOlder(all.items.count, of: all.total) {
                            Button("Show older tasks") { store.showOlderTasks() }.buttonStyle(PillStyle()).frame(maxWidth: .infinity)
                        }
                    }
                }
                .padding(W.pagePadding)
            }
        }
    }

    private var title: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Tasks").font(W.pageTitle).accessibilityAddTraits(.isHeader)
            if let e = store.error, model.trouble == nil {
                Notice(title: "Your tasks could not be loaded", detail: e, bad: true) {
                    Button("Try again") { Task { await store.refresh() } }.buttonStyle(PillStyle())
                }
            }
        }
    }

    private var hint: String {
        let key = (model.hotkeys["talk"] ?? nil).map(hotkeyLabel)
        return model.voice && key != nil ? "Hold Right Option or press \(key!), and say what you need. The result appears here."
            : "Tell moonwalk what you need. The result appears here."
    }

    private var running: some View {
        VStack(alignment: .leading, spacing: 12) {
            let now = store.tasks?.items.first { $0.status == "running" }
            RunningTask(state: state, app: state.jobs.first?.app ?? now?.frontmostApp, source: now?.source ?? "voice", stop: model.chat.stop)
            let others = state.jobs.dropFirst().map { ($0.goal, $0.detail ?? "Working") } + state.queue.map { ($0, "Next") }
            if !others.isEmpty {
                Rows {
                    ForEach(Array(others.enumerated()), id: \.offset) { _, other in
                        HStack(spacing: 13) {
                            Text(other.0).font(W.text).lineLimit(1)
                            Spacer(minLength: 12)
                            Text(other.1).font(W.secondary).foregroundStyle(W.dim).lineLimit(1)
                        }
                        .frame(height: 38)
                    }
                }
                .padding(.horizontal, 4)
            }
        }
    }

    /// The shape of the list while it loads.
    private var waiting: some View {
        Rows {
            ForEach(0..<6, id: \.self) { i in
                HStack(spacing: 13) {
                    RoundedRectangle(cornerRadius: W.tileRadius, style: .continuous).fill(W.tile).frame(width: 32, height: 32)
                    VStack(alignment: .leading, spacing: 7) {
                        Capsule().fill(W.tile).frame(width: [210, 160, 240][i % 3], height: 10)
                        Capsule().fill(W.tile).frame(width: [300, 340, 260][i % 3], height: 8)
                    }
                    Spacer()
                }
                .frame(height: 56)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Loading your tasks")
    }
}

struct RunningTask: View {
    let state: LauncherState
    let app: String?
    /// How it was asked for; shown when the app is not known.
    var source: String?
    let stop: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 15) {
            if app != nil || source != nil { TaskIcon(app: app, source: source ?? "", size: 48) }
            VStack(alignment: .leading, spacing: 3) {
                Text(state.goal ?? "Working").font(W.cardTitle).lineLimit(2)
                HStack(spacing: 0) {
                    Text(state.currentStep?.label ?? state.detail ?? "Working").lineLimit(1)
                    if let step = state.currentStep { Text(", step \(step.number) of \(state.steps.count)").fixedSize() }
                }
                .font(W.secondary).foregroundStyle(W.dim)
                if let progress = state.progress {
                    GeometryReader { g in
                        Capsule().fill(W.track)
                            .overlay(alignment: .leading) { Capsule().fill(W.barStrong).frame(width: max(5, g.size.width * progress)) }
                    }
                    .frame(height: 5)
                    .padding(.top, 6)
                    .animation(reduceMotion ? nil : Look.shape, value: progress)
                    .accessibilityElement()
                    .accessibilityLabel("Progress")
                    .accessibilityValue(progress.formatted(.percent.precision(.fractionLength(0))))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Button(action: stop) { RoundedRectangle(cornerRadius: 3, style: .continuous).frame(width: 11, height: 11) }
                .buttonStyle(RoundStyle(size: Look.disc))
                .help("Stop")
                .accessibilityLabel("Stop")
        }
        .card(padding: 14)
    }
}

private struct TaskRow: View {
    let task: TelemetryRequest
    let open: (Int) -> Void

    var body: some View {
        Button { open(task.id) } label: {
            HStack(spacing: 13) {
                TaskIcon(app: task.frontmostApp, source: task.source)
                VStack(alignment: .leading, spacing: 2) {
                    Text(task.instruction.isEmpty ? "No words" : oneLine(task.instruction)).font(W.body).lineLimit(1)
                    HStack(spacing: 5) {
                        if task.failed { Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Look.failure).accessibilityLabel("Failed") }
                        Text(task.outcome).lineLimit(1).foregroundStyle(W.dim)
                    }
                    .font(W.secondary)
                }
                Spacer(minLength: 12)
                if let d = plainDuration(ms: task.durationMs) { Text(d).font(W.secondary).foregroundStyle(W.dim).fixedSize() }
            }
            .padding(.horizontal, 8)
            .frame(height: 56)
        }
        .buttonStyle(RowStyle())
        .padding(.horizontal, -8)
        .help(task.date.formatted(date: .omitted, time: .shortened))
    }
}

/// One task: what was asked, what came out, and the steps in between.
private struct TaskDetail: View {
    let model: AppModel
    let id: Int
    @State private var wholeText = false
    private var store: TelemetryModel { model.telemetry }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Button { store.openTask(nil) } label: {
                    HStack(spacing: 6) { Image(systemName: "chevron.left"); Text("Tasks") }
                }
                .buttonStyle(PillStyle())
                .keyboardShortcut(.cancelAction)
                if let d = store.taskDetail, d.request.id == id {
                    heading(d.request)
                    result(d.request)
                    steps(d)
                    Button("Tokens and model calls") {
                        store.showRequest(id)
                        model.page = .usage
                    }
                    .buttonStyle(PillStyle())
                } else if let e = store.error {
                    Notice(title: "This task could not be loaded", detail: e, bad: true) {
                        Button("Try again") { Task { await store.refresh() } }.buttonStyle(PillStyle())
                    }
                }
            }
            .padding(W.pagePadding)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func heading(_ r: TelemetryRequest) -> some View {
        let long = r.instruction.count > 90
        return HStack(alignment: .top, spacing: 15) {
            TaskIcon(app: r.frontmostApp, source: r.source, size: 48)
            VStack(alignment: .leading, spacing: 5) {
                Text(r.instruction).font(long ? W.cardTitle : W.pageTitle).lineLimit(wholeText ? nil : 5).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                if r.instruction.count > 420 {
                    Button(wholeText ? "Show less" : "Show all") { wholeText.toggle() }.buttonStyle(.plain).font(W.button).underline()
                }
                Text(["\(dayTitle(r.date)) at \(r.date.formatted(date: .omitted, time: .shortened))", plainDuration(ms: r.durationMs), r.frontmostApp.flatMap { $0.isEmpty ? nil : $0 }]
                    .compactMap { $0 }.joined(separator: ", "))
                    .font(W.secondary).foregroundStyle(W.dim)
            }
        }
    }

    @ViewBuilder private func result(_ r: TelemetryRequest) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            GroupTitle("Result")
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    if r.failed { Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Look.failure).accessibilityLabel("Failed") }
                    if let reply = r.reply, !reply.isEmpty { MarkdownText(text: reply, size: 14) } else { Text(r.outcome).font(W.text) }
                }
                if let reply = r.reply, !reply.isEmpty {
                    Button("Copy") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(reply, forType: .string)
                    }
                    .buttonStyle(PillStyle())
                }
            }
            .card()
            ForEach(model.chat.artifacts.filter { $0.instruction == r.instruction }) { a in
                ArtifactCard(artifact: a) { model.chat.open(a.id, true) }
            }
        }
    }

    private func steps(_ d: TelemetryRequestDetail) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            GroupTitle(d.actions.isEmpty ? "Steps" : d.actions.count == 1 ? "1 step" : "\(d.actions.count) steps")
            if d.actions.isEmpty {
                Text("It needed no steps on the Mac.").font(W.secondary).foregroundStyle(W.dim).padding(.vertical, 6)
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(d.actions) { a in
                        HStack(alignment: .firstTextBaseline, spacing: 13) {
                            Image(systemName: a.done ? "checkmark.circle.fill" : a.outcome == "takeover" ? "hand.raised.circle.fill" : "xmark.circle.fill")
                                .font(.system(size: 16))
                                .foregroundStyle(["failed", "timeout"].contains(a.outcome) ? Look.failure : a.done ? W.ink : W.dim)
                                .accessibilityLabel(a.done ? "Done" : "Not done")
                            VStack(alignment: .leading, spacing: 2) {
                                Text(a.summary.isEmpty ? a.action : a.summary).font(W.text).lineLimit(3)
                                if let t = a.trouble { Text(t).font(W.secondary).foregroundStyle(W.dim).lineLimit(3) }
                            }
                            Spacer(minLength: 12)
                            if let ms = a.durationMs, ms >= 1000 { Text(plainDuration(ms: ms)!).font(W.secondary).foregroundStyle(W.dim) }
                        }
                        .padding(.vertical, 6)
                        .frame(minHeight: Look.stepRow)
                    }
                }
            }
        }
    }
}
