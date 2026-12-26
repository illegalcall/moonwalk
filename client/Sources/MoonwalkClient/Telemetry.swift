import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum TelemetryRange: String, CaseIterable, Identifiable {
    case session, today, week = "7d", all

    var id: String { rawValue }
    var title: String {
        switch self {
        case .session: "Session"
        case .today: "Today"
        case .week: "7 days"
        case .all: "All time"
        }
    }
}

func decodeTelemetry<T: Decodable>(_ data: Data) throws -> T {
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return try decoder.decode(T.self, from: data)
}

/// Token counts that a session, a model and a request share. Input includes the cached tokens.
protocol TokenCounts {
    var inputTokens: Int { get }
    var cachedInputTokens: Int { get }
}

extension TokenCounts {
    var uncachedInputTokens: Int { max(0, inputTokens - cachedInputTokens) }
    var cacheHitRate: Double? { inputTokens > 0 ? Double(cachedInputTokens) / Double(inputTokens) : nil }
}

/// GET /telemetry/summary
struct TelemetrySummary: Decodable {
    struct Totals: Decodable, TokenCounts {
        var requests, completed, failed, interrupted, modelCalls: Int
        var actions, actionsOk, actionsFailed, actionsRefused, actionsHeld, transcripts: Int
        var inputTokens, cachedInputTokens, outputTokens, thinkingTokens, totalTokens: Int
        var ttfcP50Ms, ttftP50Ms, wallP50Ms: Int?
        var fastPathPct: Double?
    }

    struct Session: Decodable, TokenCounts {
        var id: String?
        var startedAt: Double?
        var provider, model, sttModel: String?
        var requests, modelCalls, actions: Int
        var inputTokens, cachedInputTokens, outputTokens, thinkingTokens, totalTokens: Int
    }

    struct Model: Decodable, Identifiable, TokenCounts {
        var provider, model: String
        var requests, calls: Int
        var inputTokens, cachedInputTokens, outputTokens, thinkingTokens, totalTokens: Int
        var avgTtftMs: Int?
        var id: String { "\(provider)::\(model)" }
    }

    /// Calls by what they were for: planner, speech check, shortening.
    struct Purpose: Decodable, Identifiable {
        var purpose: String
        /// `errors` also counts calls that were interrupted.
        var calls, requests, errors, inputTokens, outputTokens: Int
        var ttftMsAvg: Int?
        var id: String { purpose }
    }

    struct App: Decodable, Identifiable {
        var app: String
        var actions, requests: Int
        var id: String { app }
    }

    struct Action: Decodable, Identifiable {
        var action: String
        var count, ok, failed, refused: Int
        var id: String { action }
    }

    struct Day: Decodable, Identifiable {
        var day: String
        var requests, actions, inputTokens, outputTokens: Int
        var id: String { day }
    }

    struct Hour: Decodable {
        var hour, totalTokens: Int
    }

    var range: String
    var totals: Totals
    var currentSession: Session?
    var byModel: [Model]
    var byPurpose: [Purpose]
    var byApp: [App]
    var byAction: [Action]
    var byDay: [Day]
    /// Only for today; an older server leaves it out.
    var byHour: [Hour]?

    /// Why the totals are larger than what `provider` used, nil when it made every call.
    func others(than provider: String) -> String? {
        let n = totals.modelCalls - byModel.filter { $0.provider == provider }.reduce(0) { $0 + $1.calls }
        return n > 0 ? "The totals also include \(formatCount(n)) \(n == 1 ? "call" : "calls") by other agents." : nil
    }
}

struct TelemetryRequest: Decodable, Identifiable, TokenCounts {
    var id: Int
    var startedAt: Double
    var durationMs: Int?
    var source, instruction, status: String
    var transcriptRaw, mode, model, frontmostApp, reply: String?
    var wasQueued: Bool
    var plannerCalls, actionCount, refusedCount, heldCount: Int
    var ttfcMs, ttftMs: Int?
    var inputTokens, cachedInputTokens, outputTokens, thinkingTokens, totalTokens: Int

    var duration: String { status == "running" ? "In progress" : formatOptionalDuration(ms: durationMs) }
}

struct TelemetryModelCall: Decodable, Identifiable, TokenCounts {
    var id: Int
    var provider, model, purpose, replyPreview: String?
    var status: String
    var ttftMs, totalMs: Int?
    var inputTokens, cachedInputTokens, outputTokens, thinkingTokens, totalTokens: Int
}

struct TelemetryAction: Decodable, Identifiable {
    var id: Int
    var at: Double
    var action, summary, outcome: String
    var cmdId, app, target, via, error, instruction: String?
    var durationMs, settleMs: Int?
}

struct TelemetryTranscript: Decodable, Identifiable {
    var id: Int
    var at: Double
    var text, kind: String
    var sttModel: String?
    var dbfs, decodeMs: Double?
    /// How alike the user's voice it was, up to 1.
    var voice: Double?
}

struct TelemetryList<Item: Decodable>: Decodable {
    var total: Int
    var items: [Item]
}

struct TelemetryRequestDetail: Decodable {
    var request: TelemetryRequest
    var modelCalls: [TelemetryModelCall]
    var actions: [TelemetryAction]
    var transcripts: [TelemetryTranscript]

    var copyText: String {
        ([request.instruction, request.reply ?? ""] + actions.map {
            "\($0.summary) (\($0.outcome))" + ($0.error.flatMap { $0.isEmpty ? nil : ": \($0)" } ?? "")
        }).filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
}

/// The agent in use and whether it can be reached, from GET /providers.
struct AgentStatus: Equatable {
    var id: String?
    var title: String
    var model = ""
    var text: String
    /// nil while it is being checked.
    var connected: Bool?
}

extension AppModel {
    var agent: AgentStatus {
        guard case .ready = server else { return AgentStatus(title: "No agent", text: "The server is not running.", connected: false) }
        guard let providers else {
            return AgentStatus(title: "Agent", text: problem ?? "Checking the connection", connected: problem == nil ? nil : false)
        }
        guard let p = providers.inUse else {
            return AgentStatus(title: "No agent", text: "Choose an agent in Settings.", connected: false)
        }
        return AgentStatus(id: p.id, title: p.title, model: providers.current.name ?? formatModelName(providers.current.model ?? p.model ?? ""),
                           text: p.works ? "Connected" : p.available ? p.trouble : p.reason, connected: p.available)
    }
}

/// Compact display name for a planner model id, e.g. `claude-sonnet-5-5` -> `Sonnet 5.5`.
func formatModelName(_ raw: String) -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return "" }
    let base = trimmed.split(separator: "/").last.map(String.init) ?? trimmed
    let parts = base.split(separator: "-").map(String.init)
    guard !parts.isEmpty else { return base }

    if parts[0].lowercased() == "claude", parts.count >= 2 {
        let rest = Array(parts.dropFirst())
        let words = rest.filter { $0.first?.isNumber != true }.map(\.capitalized)
        return (words + [mergeVersionTokens(rest.filter { $0.first?.isNumber == true })]).filter { !$0.isEmpty }.joined(separator: " ")
    }

    let formatted = parts.map { token -> String in
        switch token.lowercased() {
        case "gpt": return "GPT"
        case "vl": return "VL"
        case "cli": return "CLI"
        default:
            if token.first?.isNumber == true { return token }
            return token.capitalized
        }
    }
    return formatted.joined(separator: " ")
}

private func mergeVersionTokens(_ tokens: [String]) -> String {
    // Join consecutive numeric version tokens with dots (`["5", "5"]` -> `"5.5"`), skipping 8-digit date stamps.
    let filtered = tokens.filter { !($0.count == 8 && $0.allSatisfy(\.isNumber)) }
    guard !filtered.isEmpty else { return "" }
    if filtered.allSatisfy({ $0.allSatisfy { $0.isNumber || $0 == "." } }) {
        return filtered.joined(separator: ".")
    }
    return filtered.joined(separator: " ")
}

/// Friendly label for the server's execution mode (`fast_path`, `directed`, `plan`).
func formatModeLabel(_ mode: String) -> String? {
    let m = mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !m.isEmpty else { return nil }
    switch m {
    case "fast_path": return "Fast path"
    case "directed": return "Direct"
    case "plan": return "Plan"
    default: return m.replacingOccurrences(of: "_", with: " ").capitalized
    }
}

/// Compact token formatting: `0`, `657`, `15.7k`, `431k`, `1.2M`.
func formatTokens(_ n: Int) -> String {
    let v = max(0, n)
    if v < 1_000 { return "\(v)" }
    if v < 100_000 {
        let tenths = (v + 50) / 100
        if tenths >= 1000 { return "100k" }
        return "\(tenths / 10).\(tenths % 10)k"
    }
    if v < 999_500 {
        return "\((v + 500) / 1_000)k"
    }
    let tenthsM = (v + 50_000) / 100_000
    return "\(tenthsM / 10).\(tenthsM % 10)M"
}

/// Grouped integer formatting for exact tooltips and breakdown tables: `430,700`.
func formatCount(_ n: Int) -> String {
    let s = String(abs(n))
    var out = ""
    for (idx, ch) in s.reversed().enumerated() {
        if idx > 0, idx % 3 == 0 { out.append(",") }
        out.append(ch)
    }
    return (n < 0 ? "-" : "") + String(out.reversed())
}

/// Ratio `0.0...1.0` as `"60%"`, or `-` when nil.
func formatPercent(_ ratio: Double?) -> String {
    guard let ratio, ratio.isFinite else { return "-" }
    let clamped = min(max(ratio, 0), 1)
    return "\(Int((clamped * 100 + 1e-9).rounded()))%"
}

/// `310 ms`, `1.2 s`, `1 min 4 s`, or `-`.
func formatOptionalDuration(ms: Int?) -> String { plainDuration(ms: ms) ?? "-" }

/// STT decode latency in milliseconds: `0.5 ms`, `142 ms`, or `-`.
func formatDecodeMs(_ ms: Double?) -> String {
    guard let ms, ms.isFinite else { return "-" }
    let clamped = max(0, ms)
    if clamped < 10 { return String(format: "%.1f ms", clamped) }
    return "\(Int(clamped.rounded())) ms"
}

/// Audio level in dBFS: `-28.9 dB`, or `-`.
func formatDbfs(_ dbfs: Double?) -> String {
    guard let dbfs, dbfs.isFinite else { return "-" }
    return String(format: "%.1f dB", dbfs)
}

/// ISO day `"2026-12-19"` -> `"Dec 19"`.
func formatDayLabel(_ iso: String) -> String {
    let parts = iso.split(separator: "-")
    guard parts.count == 3, let month = Int(parts[1]), let day = Int(parts[2]),
          (1...12).contains(month), (1...31).contains(day) else { return iso }
    let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
    return "\(months[month - 1]) \(day)"
}

/// Uptime since Unix epoch `startedAt`: `42 s`, `14 min 5 s`, `2 h 15 min`.
func formatUptime(since startedAt: Double?, now: Date = Date()) -> String {
    guard let startedAt, startedAt > 0 else { return "-" }
    return formatOptionalDuration(ms: max(0, Int((now.timeIntervalSince1970 - startedAt) * 1000)))
}

/// Builds a properly percent-encoded local HTTP query path, omitting empty parameter values.
func telemetryQueryPath(_ base: String, params: [(String, String)]) -> String {
    let nonEmpty = params.filter { !$0.1.isEmpty }
    guard !nonEmpty.isEmpty else { return base }
    var comps = URLComponents()
    comps.path = base
    comps.queryItems = nonEmpty.map { URLQueryItem(name: $0.0, value: $0.1) }
    return comps.string ?? base
}

private let shortTimeFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateStyle = .none
    f.timeStyle = .medium
    return f
}()

private let dateTimeFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateStyle = .medium
    f.timeStyle = .short
    return f
}()

func formatShortTime(_ epoch: Double) -> String {
    guard epoch > 0 else { return "-" }
    return shortTimeFormatter.string(from: Date(timeIntervalSince1970: epoch))
}

func formatDateTime(_ epoch: Double) -> String {
    guard epoch > 0 else { return "-" }
    return dateTimeFormatter.string(from: Date(timeIntervalSince1970: epoch))
}

func outcomeLabel(_ outcome: String) -> String {
    switch outcome.lowercased() {
    case "ok": "Done"
    case "refused": "Not allowed"
    case "held_allowed": "Allowed"
    case "held_denied": "You said no"
    case "failed": "Failed"
    case "takeover": "You took over"
    case "timeout": "Too slow"
    default: outcome.replacingOccurrences(of: "_", with: " ").capitalized
    }
}

func transcriptKindLabel(_ kind: String) -> String {
    switch kind.lowercased() {
    case "final": "Heard"
    case "dropped_quiet": "Too quiet"
    case "command": "Command"
    case "filler": "Filler"
    case "status_check": "Status check"
    case "heard_no": "Not for moonwalk"
    case "other_voice": "Not your voice"
    case "heard_keep": "Task goes on"
    case "heard_more": "More words"
    case "heard_change": "Changes the task"
    case "heard_add": "Adds to the task"
    case "heard_instead": "New task instead"
    case "heard_after": "For after the task"
    case "heard_stop": "Stop"
    default: kind.replacingOccurrences(of: "_", with: " ").capitalized
    }
}

func actionIcon(_ action: String) -> String {
    switch action.lowercased() {
    case "click": "cursorarrow.click"
    case "move": "cursorarrow"
    case "drag": "hand.draw"
    case "scroll": "arrow.up.and.down"
    case "type": "keyboard"
    case "key", "shortcut": "command"
    case "open_app": "app.badge"
    case "drop_files": "doc.on.doc"
    case "find": "magnifyingglass"
    case "zoom": "plus.magnifyingglass"
    case "wait": "clock"
    default: "bolt.fill"
    }
}

/// What a model call was for, from its `purpose`.
func purposeLabel(_ purpose: String) -> String {
    switch purpose {
    case "plan": "Planning"
    case "judge": "Speech checks"
    case "compact": "Shortening"
    case "summary": "Summaries"
    case "prime", "warm": "Warm-up"
    case "spare_prime": "Warm-up of the spare"
    case "correction": "Corrections"
    default: purpose.replacingOccurrences(of: "_", with: " ").capitalized
    }
}

@MainActor @Observable public final class TelemetryModel {
    enum Section: String, CaseIterable, Identifiable {
        case overview = "Overview", requests = "Requests", actions = "Actions", transcripts = "Transcripts", session = "Live session"
        var id: String { rawValue }
    }

    /// The page on show; only its data is loaded.
    var page = Page.usage
    /// The server clears its own log.
    var clearLog = { appLog.withLock { $0 }?.clear() }
    var section: Section = .overview
    var range: TelemetryRange = .today

    var summary: TelemetrySummary?
    var requests: TelemetryList<TelemetryRequest>?
    var selectedRequestId: Int?
    var selectedDetail: TelemetryRequestDetail?
    var actions: TelemetryList<TelemetryAction>?
    var transcripts: TelemetryList<TelemetryTranscript>?

    /// The Tasks page: the newest requests of all time, and the one that is open.
    var tasks: TelemetryList<TelemetryRequest>?
    var openTaskId: Int?
    var taskDetail: TelemetryRequestDetail?
    private var taskCount = 50
    /// Rows asked for beyond the first ones, for each section of Usage.
    private var older: [Section: Int] = [:]

    var requestQuery = ""
    var requestSource = ""
    var requestStatus = ""
    var requestModel = ""
    var actionQuery = ""
    var actionApp = ""
    var actionType = ""
    var actionOutcome = ""
    var transcriptQuery = ""
    var transcriptKind = ""

    var isLoading = false
    var error: String?
    var notice: String?
    /// The history was cleared.
    @ObservationIgnored var cleared: () -> Void = {}
    var lastUpdated: Date?

    public var api: ServerAPI?
    /// Nothing is loaded while the window is closed.
    public var windowVisible = false {
        didSet { if !windowVisible { liveRefresh?.cancel(); liveRefresh = nil } }
    }
    @ObservationIgnored private var liveRefresh: Task<Void, Never>?

    public init() {}

    var availableModels: [String] { choices(summary?.byModel.map(\.model), requestModel) }
    var availableApps: [String] { choices(summary?.byApp.map(\.app), actionApp) }
    var availableActionTypes: [String] { choices(summary?.byAction.map(\.action), actionType) }

    /// With the chosen one, which may not occur in the current range.
    private func choices(_ found: [String]?, _ chosen: String) -> [String] {
        Set((found ?? []) + [chosen]).filter { !$0.isEmpty }.sorted()
    }

    /// `telemetry.updated`: new data is there. Updates within half a second make one refresh.
    public func receivedLiveUpdate() {
        guard windowVisible, liveRefresh == nil else { return }
        liveRefresh = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
            self?.liveRefresh = nil
            await self?.refreshIfVisible()
        }
    }

    public func refreshIfVisible() async {
        guard windowVisible else { return }
        await refresh()
    }

    /// Loads the open page: the tasks, or the totals and the open section of Usage.
    func refresh() async {
        switch page {
        case .memory, .settings: return
        case .tasks: return await loadTasks()
        case .usage: break
        }
        isLoading = true
        defer { isLoading = false }
        if let s: TelemetrySummary = await get({ "/telemetry/summary?range=\(self.range.rawValue)" }) { summary = s } else { return }
        switch section {
        case .overview, .session: break
        case .requests: await loadRequests()
        case .actions: await loadActions()
        case .transcripts: await loadTranscripts()
        }
    }

    /// The answer, or nil after a failure or when `path` changed while it loaded, as after another filter was chosen.
    private func get<T: Decodable>(_ path: () -> String) async -> T? {
        guard let api else { error = "The server is not running."; return nil }
        let asked = path()
        do {
            let value: T = try decodeTelemetry(await api.raw("GET", asked))
            guard asked == path() else { return nil }
            (error, lastUpdated) = (nil, Date())
            return value
        } catch {
            if asked == path() { self.error = error.localizedDescription }
            return nil
        }
    }

    func loadTasks() async {
        if let list: TelemetryList<TelemetryRequest> = await get({ "/telemetry/requests?limit=\(self.taskCount)" }) { tasks = list }
        if let id = openTaskId, let d: TelemetryRequestDetail = await get({ "/telemetry/requests/\(id)" }), openTaskId == id { taskDetail = d }
    }

    func openTask(_ id: Int?) {
        openTaskId = id
        Task { await loadTasks() }
    }

    func showOlderTasks() {
        taskCount = min(500, taskCount + 100)
        Task { await loadTasks() }
    }

    /// The server lists at most 500.
    func hasOlder(_ shown: Int, of total: Int?) -> Bool { shown < min(500, total ?? 0) }

    func showOlder() {
        older[section, default: 0] += 100
        Task { await refresh() }
    }

    private func limit(_ section: Section, _ first: Int) -> String { "\(min(500, first + older[section, default: 0]))" }

    /// Opens one request in Usage, without the filters that could hide it.
    func showRequest(_ id: Int) {
        (selectedRequestId, section, range) = (id, .requests, .all)
        (requestQuery, requestSource, requestStatus, requestModel) = ("", "", "", "")
    }

    func loadRequests() async {
        guard let list: TelemetryList<TelemetryRequest> = await get({
            telemetryQueryPath("/telemetry/requests", params: [
                ("limit", limit(.requests, 50)), ("range", self.range.rawValue), ("q", self.requestQuery.trimmingCharacters(in: .whitespacesAndNewlines)),
                ("source", self.requestSource), ("status", self.requestStatus), ("model", self.requestModel),
            ])
        }) else { return }
        requests = list
        // Without filters, a request that is not in the list is only older.
        let all = range == .all && [requestQuery, requestSource, requestStatus, requestModel].allSatisfy(\.isEmpty)
        if selectedRequestId == nil || !all && !list.items.contains(where: { $0.id == selectedRequestId }) { selectedRequestId = list.items.first?.id }
        await loadDetail()
    }

    /// The trace of the selected request.
    func loadDetail() async {
        guard selectedRequestId != nil else { return selectedDetail = nil }
        if let d: TelemetryRequestDetail = await get({ "/telemetry/requests/\(self.selectedRequestId ?? 0)" }) { selectedDetail = d }
    }

    func loadActions() async {
        if let list: TelemetryList<TelemetryAction> = await get({
            telemetryQueryPath("/telemetry/actions", params: [
                ("limit", limit(.actions, 100)), ("range", self.range.rawValue), ("q", self.actionQuery.trimmingCharacters(in: .whitespacesAndNewlines)),
                ("app", self.actionApp), ("action", self.actionType), ("outcome", self.actionOutcome),
            ])
        }) { actions = list }
    }

    func loadTranscripts() async {
        if let list: TelemetryList<TelemetryTranscript> = await get({
            telemetryQueryPath("/telemetry/transcripts", params: [
                ("limit", limit(.transcripts, 100)), ("range", self.range.rawValue), ("q", self.transcriptQuery.trimmingCharacters(in: .whitespacesAndNewlines)),
                ("kind", self.transcriptKind),
            ])
        }) { transcripts = list }
    }

    func exportData(format: String, table: String = "requests") async throws -> Data {
        guard let api else { throw ServerAPI.Failure.refused("The server is not running.") }
        return try await api.raw("GET", "/telemetry/export?format=\(format)&table=\(table)")
    }

    func exportToDisk(format: String, table: String = "requests") async {
        notice = nil
        do {
            let data = try await exportData(format: format, table: table)
            let panel = NSSavePanel()
            let day = Date().formatted(.iso8601.year().month().day())
            panel.nameFieldStringValue = format == "json" ? "moonwalk-telemetry-\(day).json" : "moonwalk-\(table)-\(day).csv"
            panel.allowedContentTypes = format == "json" ? [.json] : [.commaSeparatedText]
            guard panel.runModal() == .OK, let url = panel.url else { return }
            try data.write(to: url, options: .atomic)
            notice = "Exported \(url.lastPathComponent)"
        } catch {
            self.error = error.localizedDescription
        }
    }

    func clearAll() async {
        guard let api else { return }
        notice = nil
        do {
            let _: Ignored = try await api.call("DELETE", "/telemetry")
            clearLog()
            (summary, requests, selectedRequestId, selectedDetail, actions, transcripts) = (nil, nil, nil, nil, nil, nil)
            (tasks, openTaskId, taskDetail) = (nil, nil, nil)
            cleared()
            notice = "The history is cleared"
            await refresh()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private typealias W = Look.Window

/// "19M" for "19.0M".
private func shortTokens(_ n: Int) -> String { formatTokens(n).replacingOccurrences(of: ".0", with: "") }

struct UsagePage: View {
    @Bindable var model: TelemetryModel
    let app: AppModel
    @State private var confirmClear = false

    var body: some View {
        VStack(spacing: 0) {
            header.padding([.horizontal, .top], W.pagePadding).padding(.bottom, 14)
            if let e = model.error, app.trouble == nil {
                Notice(title: "The numbers could not be loaded", detail: e, bad: true) {
                    Button("Try again") { Task { await model.refresh() } }.buttonStyle(PillStyle())
                }
                .padding(.horizontal, W.pagePadding).padding(.bottom, 14)
            } else if let note = model.notice {
                Notice(title: note) { Button("OK") { model.notice = nil }.buttonStyle(PillStyle()) }
                    .padding(.horizontal, W.pagePadding).padding(.bottom, 14)
            }
            switch model.section {
            case .overview: OverviewPane(model: model, app: app)
            case .requests: RequestsPane(model: model)
            case .actions: ActionsPane(model: model)
            case .transcripts: TranscriptsPane(model: model)
            case .session: LiveSessionPane(model: model, app: app)
            }
        }
        .onChange(of: model.range) { Task { await model.refresh() } }
        .onChange(of: model.section) { Task { await model.refresh() } }
        .alert("Clear the history?", isPresented: $confirmClear) {
            Button("Cancel", role: .cancel) {}
            Button("Clear", role: .destructive) { Task { await model.clearAll() } }
        } message: {
            Text("This deletes every recorded task, model call, action and transcript from this Mac, and the logs. Your agent keeps its own record of the conversation: Claude Code has it in ~/.claude/projects.")
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("Usage").font(W.pageTitle).fixedSize().accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            Segments(name: "Section", options: TelemetryModel.Section.allCases.map { ($0, $0.rawValue) }, choice: $model.section)
            PillMenu(title: model.range.title, name: "Time range") {
                Picker("Time range", selection: $model.range) { ForEach(TelemetryRange.allCases) { Text($0.title).tag($0) } }
                    .pickerStyle(.inline).labelsHidden()
            }
            Menu {
                Section(model.lastUpdated.map { "Updated at \(shortTimeFormatter.string(from: $0))" } ?? "") {
                    Button("Refresh") {
                        Task { await app.provider("GET", "/providers") }
                        Task { await model.refresh() }
                    }
                    .keyboardShortcut("r", modifiers: .command)
                }
                Menu("Export") {
                    Button("Everything as JSON…") { Task { await model.exportToDisk(format: "json") } }
                    Divider()
                    ForEach([("requests", "Requests"), ("actions", "Actions"), ("model_calls", "Model calls"), ("transcripts", "Transcripts")], id: \.0) { table, title in
                        Button("\(title) as CSV…") { Task { await model.exportToDisk(format: "csv", table: table) } }
                    }
                }
                Divider()
                Button("Clear history…", role: .destructive) { confirmClear = true }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(RoundStyle())
            .fixedSize()
            .help("Refresh, export or clear")
            .accessibilityLabel("More")
        }
    }
}

// MARK: Overview

private struct OverviewPane: View {
    let model: TelemetryModel
    let app: AppModel

    var body: some View {
        if let s = model.summary {
            ScrollView {
                VStack(alignment: .leading, spacing: 32) {
                    first(s)
                    if s.totals.modelCalls + s.totals.requests + s.totals.actions > 0 {
                        numbers(s.totals)
                        if !s.byModel.isEmpty { models(s) }
                        if !s.byPurpose.isEmpty { purposes(s.byPurpose) }
                        if !s.byApp.isEmpty || !s.byAction.isEmpty {
                            HStack(alignment: .top, spacing: 32) { apps(s.byApp); actionTypes(s.byAction) }
                        }
                    }
                }
                .padding([.horizontal, .bottom], W.pagePadding)
            }
        } else if model.error == nil {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Spacer()
        }
    }

    /// What was used, by what, and when.
    private func first(_ s: TelemetrySummary) -> some View {
        HStack(alignment: .top, spacing: 32) {
            VStack(alignment: .leading, spacing: 0) {
                Text(shortTokens(s.totals.totalTokens)).font(W.bigNumber).tracking(-1.4).lineLimit(1).minimumScaleFactor(0.7)
                Text(caption(s)).font(W.secondary).foregroundStyle(W.dim).fixedSize(horizontal: false, vertical: true)
                VStack(spacing: 0) {
                    KeyValue("Requests", formatCount(s.totals.requests))
                    ForEach(s.byPurpose.sorted { $0.inputTokens + $0.outputTokens > $1.inputTokens + $1.outputTokens }.prefix(3)) {
                        KeyValue(purposeLabel($0.purpose), shortTokens($0.inputTokens + $0.outputTokens))
                    }
                }
                .padding(.vertical, 14)
                agent
            }
            .frame(width: 208, alignment: .leading)
            let bars = UsageBar.bars(s)
            if bars.count > 1 {
                UsageChart(bars: bars).frame(height: 250)
            } else if s.totals.totalTokens == 0 {
                EmptyNote("chart.bar", "Nothing used \(model.range == .today ? "yet today" : "in this time")", "Ask moonwalk for something and the numbers appear here.") {
                    if model.range != .all { Button("Show all time") { model.range = .all }.buttonStyle(PillStyle()) }
                }
                .frame(height: 250)
            }
        }
    }

    private func caption(_ s: TelemetrySummary) -> String {
        let when = switch model.range {
        case .session: "tokens in this session"
        case .today: "tokens on \(Date().formatted(.dateTime.day().month(.wide)))"
        case .week: "tokens in the last 7 days"
        case .all: s.byDay.first.map { "tokens since \(formatDayLabel($0.day))" } ?? "tokens"
        }
        return s.totals.inputTokens > 0 ? "\(when),\n\(formatPercent(s.totals.cacheHitRate)) from cache" : when
    }

    /// The agent in use, whether it can be reached, and a way to its settings.
    private var agent: some View {
        let agent = app.agent
        return Button { app.openSettings?("Agent") } label: {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Circle().fill(agent.connected == true ? Look.connected : agent.connected == nil ? W.track : Look.failure)
                    .frame(width: 9, height: 9).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(agent.model.isEmpty ? agent.title : "\(agent.title), \(agent.model)").font(W.body).lineLimit(2)
                    Text(agent.text).font(W.secondary).foregroundStyle(W.dim).lineLimit(3)
                }
                Spacer(minLength: 0)
            }
            .padding(8)
        }
        .buttonStyle(RowStyle())
        .padding(.horizontal, -8)
        .help("Change the agent")
    }

    private func numbers(_ t: TelemetrySummary.Totals) -> some View {
        Grid(alignment: .topLeading, horizontalSpacing: 32, verticalSpacing: 24) {
            GridRow {
                column("Tokens", [("Input", formatTokens(t.inputTokens)), ("From cache", formatTokens(t.cachedInputTokens)),
                                  ("Output", formatTokens(t.outputTokens)), ("Thinking", formatTokens(t.thinkingTokens))])
                column("Requests", [("Done", formatCount(t.completed)), ("Stopped", formatCount(t.interrupted)), ("Failed", formatCount(t.failed)),
                                    ("Without \(app.providers?.current.id.map(app.agentTitle) ?? "an agent")", formatPercent(t.fastPathPct))])
            }
            GridRow {
                column("Actions", [("Done", formatCount(t.actionsOk)), ("Asked first", formatCount(t.actionsHeld)),
                                   ("Not allowed", formatCount(t.actionsRefused)), ("Failed", formatCount(t.actionsFailed))])
                column("Usual speed", [("First word", formatOptionalDuration(ms: t.ttftP50Ms)), ("First action", formatOptionalDuration(ms: t.ttfcP50Ms)),
                                       ("Whole request", formatOptionalDuration(ms: t.wallP50Ms)), ("Model calls", formatCount(t.modelCalls))])
            }
        }
    }

    private func column(_ title: String, _ values: [(String, String)]) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            GroupTitle(title)
            ForEach(values, id: \.0) { KeyValue($0.0, $0.1) }
        }
    }

    private func models(_ s: TelemetrySummary) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            GroupTitle("Models")
            DataTable(columns: ["Model", "Requests", "Calls", "Input", "Cached", "Output", "Thinking", "Total", "First word"]) {
                ForEach(s.byModel) { m in
                    DataRow {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(formatModelName(m.model)).font(W.body).lineLimit(1)
                            Text(app.agentTitle(m.provider)).font(W.small).foregroundStyle(W.dim).lineLimit(1)
                        }
                    } values: {
                        [formatCount(m.requests), formatCount(m.calls), formatTokens(m.inputTokens), formatPercent(m.cacheHitRate), formatTokens(m.outputTokens),
                         formatTokens(m.thinkingTokens), formatTokens(m.totalTokens), formatOptionalDuration(ms: m.avgTtftMs)]
                    }
                }
            }
            if let id = app.agent.id, let others = s.others(than: id) {
                Text(others).font(W.small).foregroundStyle(W.dim).padding(.top, 6)
            }
        }
    }

    private func purposes(_ all: [TelemetrySummary.Purpose]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            GroupTitle("What the calls were for")
            DataTable(columns: ["Purpose", "Calls", "Unfinished", "Input", "Output", "First word"]) {
                ForEach(all) { p in
                    DataRow { Text(purposeLabel(p.purpose)).font(W.body).lineLimit(1) } values: {
                        [formatCount(p.calls), formatCount(p.errors), formatTokens(p.inputTokens), formatTokens(p.outputTokens), formatOptionalDuration(ms: p.ttftMsAvg)]
                    }
                }
            }
        }
    }

    private func apps(_ all: [TelemetrySummary.App]) -> some View {
        let most = max(all.map(\.actions).max() ?? 1, 1)
        return shares("Apps", all.prefix(8).map { a in
            Share(id: a.app, title: a.app, app: a.app, value: formatCount(a.actions), note: "\(a.requests) \(a.requests == 1 ? "request" : "requests")",
                  part: Double(a.actions) / Double(most))
        })
    }

    private func actionTypes(_ all: [TelemetrySummary.Action]) -> some View {
        let most = max(all.map(\.count).max() ?? 1, 1)
        return shares("Kinds of action", all.prefix(8).map { a in
            let not = [(a.refused, "not allowed"), (a.failed, "failed")].filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }.joined(separator: ", ")
            return Share(id: a.action, title: a.action.replacingOccurrences(of: "_", with: " ").capitalizedFirst, symbol: actionIcon(a.action),
                         value: formatCount(a.count), note: not, part: Double(a.count) / Double(most))
        })
    }

    private struct Share: Identifiable {
        var id: String, title: String
        var app: String?, symbol: String?
        var value: String, note: String, part: Double
    }

    private func shares(_ title: String, _ all: [Share]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            GroupTitle(title)
            ForEach(all) { s in
                HStack(spacing: 10) {
                    if let symbol = s.symbol {
                        Image(systemName: symbol).font(.system(size: 13)).foregroundStyle(W.dim).frame(width: 22, height: 22).accessibilityHidden(true)
                    } else { TaskIcon(app: s.app, source: "", size: 22) }
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(s.title).font(W.body).lineLimit(1)
                            Text(s.note).font(W.small).foregroundStyle(W.dim).lineLimit(1)
                            Spacer(minLength: 4)
                            Text(s.value).font(W.secondary)
                        }
                        Meter(part: s.part)
                    }
                }
                .frame(minHeight: 34)
            }
            if all.isEmpty { Text("Nothing yet").font(W.secondary).foregroundStyle(W.dim) }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }
}

/// Tokens of one hour or day.
struct UsageBar: Identifiable, Equatable {
    var id: String
    var label: String
    var name: String
    var tokens: Int
    var requests: Int?

    /// Hours for today, from the first one with a call; else days, with the days between that had none. One value makes no chart.
    static func bars(_ s: TelemetrySummary) -> [UsageBar] {
        if s.range == TelemetryRange.today.rawValue {
            let hours = s.byHour ?? []
            guard let first = hours.firstIndex(where: { $0.totalTokens > 0 }) else { return [] }
            return hours[min(first, max(0, hours.count - 6))...].map {
                let hour = String(format: "%02d:00", $0.hour)
                return UsageBar(id: hour, label: hour, name: "\(hour) to \(String(format: "%02d:00", ($0.hour + 1) % 24))", tokens: $0.totalTokens)
            }
        }
        let used = Dictionary(s.byDay.map { ($0.day, $0) }) { a, _ in a }
        guard let first = s.byDay.first.flatMap({ dayParser.date(from: $0.day) }), let last = s.byDay.last.flatMap({ dayParser.date(from: $0.day) }) else { return [] }
        var bars: [UsageBar] = [], day = first
        while day <= last {
            let key = dayParser.string(from: day), d = used[key]
            bars.append(UsageBar(id: key, label: formatDayLabel(key), name: formatDayLabel(key), tokens: d.map { $0.inputTokens + $0.outputTokens } ?? 0,
                                 requests: d?.requests ?? 0))
            day = Calendar.current.date(byAdding: .day, value: 1, to: day) ?? last.addingTimeInterval(1)
        }
        return bars.suffix(31)
    }
}

private let dayParser: DateFormatter = {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd"
    return f
}()

private struct UsageChart: View {
    let bars: [UsageBar]
    @State private var over: String?

    var body: some View {
        let most = max(bars.map(\.tokens).max() ?? 1, 1), best = bars.last { $0.tokens == most }?.id
        let few = bars.count <= 8, every = max(1, Int((Double(bars.count) / 7).rounded(.up)))
        GeometryReader { g in
            let gap: CGFloat = few ? 10 : bars.count <= 16 ? 6 : 3, width = min(56, (g.size.width - gap * CGFloat(bars.count - 1)) / CGFloat(bars.count))
            let full = g.size.height - 44
            HStack(alignment: .bottom, spacing: gap) {
                ForEach(Array(bars.enumerated()), id: \.element.id) { i, bar in
                    let strong = bar.id == (over ?? best)
                    VStack(spacing: 6) {
                        // Values wider than their bar show for the strong bar only.
                        Text(bar.tokens > 0 || few ? shortTokens(bar.tokens) : "").font(W.small).fixedSize()
                            .foregroundStyle(strong ? W.ink : W.dim).opacity(few || strong ? 1 : 0).frame(width: width)
                        let height = bar.tokens == 0 ? 2 : max(6, full * CGFloat(bar.tokens) / CGFloat(most)), radius = min(9, width / 3, height / 2)
                        UnevenRoundedRectangle(topLeadingRadius: radius, bottomLeadingRadius: min(4, radius), bottomTrailingRadius: min(4, radius), topTrailingRadius: radius,
                                               style: .continuous)
                            .fill(strong && bar.tokens > 0 ? W.barStrong : W.bar)
                            .frame(width: width, height: height)
                        Text((bars.count - 1 - i) % every == 0 ? bar.label : "").font(W.small).fixedSize().foregroundStyle(strong ? W.ink : W.dim)
                            .frame(width: width, height: 16)
                    }
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .contentShape(Rectangle())
                    .onHover { over = $0 ? bar.id : over == bar.id ? nil : over }
                    .help("\(bar.name): \(formatCount(bar.tokens)) tokens\(bar.requests.map { ", \($0) \($0 == 1 ? "request" : "requests")" } ?? "")")
                    .accessibilityElement()
                    .accessibilityLabel(bar.name)
                    .accessibilityValue("\(formatTokens(bar.tokens)) tokens")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        }
    }
}

// MARK: Requests

private struct RequestsPane: View {
    @Bindable var model: TelemetryModel
    private var items: [TelemetryRequest] { model.requests?.items ?? [] }

    var body: some View {
        VStack(spacing: 0) {
            Filters(shown: items.count, total: model.requests?.total) {
                SearchField(placeholder: "Search", text: $model.requestQuery) { Task { await model.loadRequests() } }
                FilterMenu(name: "Asked by", all: "Voice and typed", options: [("voice", "Voice"), ("typed", "Typed")], choice: $model.requestSource)
                FilterMenu(name: "Result", all: "Any result", options: [("done", "Done"), ("failed", "Failed"), ("interrupted", "Stopped")], choice: $model.requestStatus)
                FilterMenu(name: "Model", all: "Any model", options: model.availableModels.map { ($0, formatModelName($0)) }, choice: $model.requestModel)
            }
            .onChange(of: [model.requestSource, model.requestStatus, model.requestModel]) { Task { await model.loadRequests() } }
            if items.isEmpty {
                Loading(done: model.requests != nil || model.error != nil) {
                    EmptyNote("text.magnifyingglass", "No requests found", "Try another word or a longer time.")
                }
            } else {
                HStack(spacing: 0) {
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(items) { r in
                                Button {
                                    model.selectedRequestId = r.id
                                    Task { await model.loadDetail() }
                                } label: { RequestRow(request: r) }
                                    .buttonStyle(RowStyle(selected: model.selectedRequestId == r.id))
                                    .accessibilityAddTraits(model.selectedRequestId == r.id ? .isSelected : [])
                            }
                            if model.hasOlder(items.count, of: model.requests?.total) {
                            Button("Show older", action: model.showOlder).buttonStyle(PillStyle()).frame(maxWidth: .infinity).padding(.vertical, 10)
                        }
                        }
                        .padding(.horizontal, 12).padding(.bottom, 12)
                    }
                    .frame(width: 252)
                    W.line.frame(width: 1)
                    if let d = model.selectedDetail { TraceView(detail: d) } else { Spacer() }
                }
            }
        }
    }
}

private struct RequestRow: View {
    let request: TelemetryRequest

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(request.instruction.isEmpty ? "No words" : oneLine(request.instruction)).font(W.body).lineLimit(2)
            HStack(spacing: 6) {
                if request.failed { Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Look.failure).accessibilityLabel("Failed") }
                Image(systemName: request.source == "voice" ? "mic.fill" : "keyboard").accessibilityLabel(request.source == "voice" ? "Voice" : "Typed")
                Text([requestModeOrModel(request), request.wasQueued ? "waited" : nil].compactMap { $0 }.joined(separator: ", ")).lineLimit(1)
                Spacer(minLength: 4)
                Text("\(formatTokens(request.totalTokens)), \(request.duration)").fixedSize()
            }
            .font(W.small).foregroundStyle(W.dim)
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Everything recorded about one request.
private struct TraceView: View {
    let detail: TelemetryRequestDetail
    private var req: TelemetryRequest { detail.request }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                heading
                VStack(alignment: .leading, spacing: 8) {
                    GroupTitle("Tokens")
                    TokenSplit(cached: req.cachedInputTokens, uncached: req.uncachedInputTokens, output: req.outputTokens)
                    Facts([("Total", formatCount(req.totalTokens)), ("Input", formatCount(req.inputTokens)),
                           ("Cached", "\(formatCount(req.cachedInputTokens)) (\(formatPercent(req.cacheHitRate)))"), ("Output", formatCount(req.outputTokens)),
                           ("Thinking", formatCount(req.thinkingTokens))])
                }
                calls
                actions
                transcripts
            }
            .padding(.leading, 20).padding([.trailing, .bottom], W.pagePadding)
        }
    }

    private var heading: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                Text(req.instruction).font(W.cardTitle).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Copy", systemImage: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(detail.copyText, forType: .string)
                }
                .labelStyle(.iconOnly).buttonStyle(RoundStyle()).help("Copy the request, the reply and the steps")
            }
            Text([formatDateTime(req.startedAt), req.status == "interrupted" ? "Stopped" : req.status.capitalizedFirst, req.mode.flatMap(formatModeLabel),
                  req.model.flatMap { $0.isEmpty ? nil : formatModelName($0) }, req.frontmostApp.flatMap { $0.isEmpty ? nil : $0 }].compactMap { $0 }.joined(separator: ", "))
                .font(W.small).foregroundStyle(W.dim)
            if let raw = req.transcriptRaw, !raw.isEmpty, raw != req.instruction {
                Text("Heard: \(raw)").font(W.secondary).foregroundStyle(W.dim).textSelection(.enabled)
            }
            if let reply = req.reply, !reply.isEmpty { MarkdownText(text: reply, size: 14).card(padding: 12) }
            Facts([("Duration", req.duration), ("First word", formatOptionalDuration(ms: req.ttftMs)), ("First action", formatOptionalDuration(ms: req.ttfcMs)),
                   ("Calls", "\(req.plannerCalls)"), ("Actions", "\(req.actionCount)")]
                + (req.heldCount > 0 ? [("Asked first", "\(req.heldCount)")] : []) + (req.refusedCount > 0 ? [("Not allowed", "\(req.refusedCount)")] : []))
        }
    }

    private var calls: some View {
        VStack(alignment: .leading, spacing: 4) {
            GroupTitle("Model calls (\(detail.modelCalls.count))")
            if detail.modelCalls.isEmpty {
                Text("None. moonwalk did this without the model.").font(W.secondary).foregroundStyle(W.dim).padding(.vertical, 4)
            } else {
                Rows {
                    ForEach(detail.modelCalls) { c in
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 7) {
                                Text(c.purpose.flatMap { $0.isEmpty ? nil : purposeLabel($0) } ?? "Call").font(W.body)
                                Text(formatModelName(c.model ?? c.provider ?? "-")).font(W.secondary).foregroundStyle(W.dim).lineLimit(1)
                                if c.status != "ok" { Tag(c.status.capitalizedFirst, bad: true) }
                                Spacer(minLength: 4)
                                Text("\(formatOptionalDuration(ms: c.ttftMs)) to the first word, \(formatOptionalDuration(ms: c.totalMs)) in all").font(W.small).foregroundStyle(W.dim).lineLimit(1)
                            }
                            Text("\(formatCount(c.totalTokens)) tokens: \(formatCount(c.inputTokens)) in, \(formatCount(c.cachedInputTokens)) cached, \(formatCount(c.outputTokens)) out, \(formatCount(c.thinkingTokens)) thinking")
                                .font(W.small).foregroundStyle(W.dim).fixedSize(horizontal: false, vertical: true)
                            if let p = c.replyPreview, !p.isEmpty {
                                Text(p).font(W.code).foregroundStyle(W.dim).textSelection(.enabled).lineLimit(4).padding(9)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(W.tile, in: RoundedRectangle(cornerRadius: W.tileRadius, style: .continuous))
                            }
                        }
                        .padding(.vertical, 9)
                    }
                }
            }
        }
    }

    private var actions: some View {
        VStack(alignment: .leading, spacing: 4) {
            GroupTitle("Actions (\(detail.actions.count))")
            if detail.actions.isEmpty {
                Text("None").font(W.secondary).foregroundStyle(W.dim).padding(.vertical, 4)
            } else {
                Rows {
                    ForEach(detail.actions) { a in
                        HStack(alignment: .firstTextBaseline, spacing: 11) {
                            Image(systemName: actionIcon(a.action)).font(.system(size: 13)).foregroundStyle(W.dim).frame(width: 18).accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(a.summary.isEmpty ? a.action : a.summary).font(W.text).textSelection(.enabled).lineLimit(2)
                                Text([a.cmdId, a.app, a.target.flatMap { $0.isEmpty ? nil : "target \($0)" }, a.via.flatMap(formatModeLabel), a.settleMs.map { "\($0) ms to settle" }]
                                    .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", "))
                                    .font(W.small).foregroundStyle(W.dim)
                                if let e = a.error, !e.isEmpty { Text(e).font(W.small).foregroundStyle(W.dim).lineLimit(3) }
                            }
                            Spacer(minLength: 4)
                            Tag(outcomeLabel(a.outcome), bad: outcomeFailed(a.outcome), quiet: a.outcome == "ok")
                            Text(formatOptionalDuration(ms: a.durationMs)).font(W.small).foregroundStyle(W.dim).frame(minWidth: 48, alignment: .trailing)
                        }
                        .padding(.vertical, 8)
                    }
                }
            }
        }
    }

    @ViewBuilder private var transcripts: some View {
        if !detail.transcripts.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                GroupTitle("Transcripts (\(detail.transcripts.count))")
                Rows {
                    ForEach(detail.transcripts) { t in
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(t.text).font(W.text).textSelection(.enabled)
                            Spacer(minLength: 4)
                            Text("\(transcriptKindLabel(t.kind)), \(formatDbfs(t.dbfs)), \(formatDecodeMs(t.decodeMs))").font(W.small).foregroundStyle(W.dim).lineLimit(1)
                        }
                        .padding(.vertical, 8)
                    }
                }
            }
        }
    }
}

// MARK: Actions, transcripts, live session

private struct ActionsPane: View {
    @Bindable var model: TelemetryModel
    private var items: [TelemetryAction] { model.actions?.items ?? [] }

    var body: some View {
        VStack(spacing: 0) {
            Filters(shown: items.count, total: model.actions?.total) {
                SearchField(placeholder: "Search", text: $model.actionQuery) { Task { await model.loadActions() } }
                FilterMenu(name: "App", all: "Any app", options: model.availableApps.map { ($0, $0) }, choice: $model.actionApp)
                FilterMenu(name: "Kind", all: "Any kind", options: model.availableActionTypes.map { ($0, $0.replacingOccurrences(of: "_", with: " ").capitalizedFirst) }, choice: $model.actionType)
                FilterMenu(name: "Result", all: "Any result", options: ["ok", "refused", "held_allowed", "held_denied", "failed", "takeover"].map { ($0, outcomeLabel($0)) }, choice: $model.actionOutcome)
            }
            .onChange(of: [model.actionApp, model.actionType, model.actionOutcome]) { Task { await model.loadActions() } }
            if items.isEmpty {
                Loading(done: model.actions != nil || model.error != nil) {
                    EmptyNote("cursorarrow.click", "No actions found", "Every click, key and scroll by moonwalk is listed here.")
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(items) { a in
                            HStack(alignment: .top, spacing: 12) {
                                Image(systemName: actionIcon(a.action)).font(.system(size: 14)).frame(width: 32, height: 32)
                                    .background(W.tile, in: RoundedRectangle(cornerRadius: W.tileRadius, style: .continuous))
                                    .accessibilityLabel(a.action.replacingOccurrences(of: "_", with: " "))
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(a.summary.isEmpty ? a.action : a.summary).font(W.body).textSelection(.enabled).lineLimit(2)
                                    Text([a.app, a.via.flatMap(formatModeLabel), a.instruction.map { "for “\(oneLine($0))”" }].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", "))
                                        .font(W.small).foregroundStyle(W.dim).lineLimit(1)
                                    if let e = a.error, !e.isEmpty { Text(e).font(W.small).foregroundStyle(W.dim).lineLimit(2) }
                                }
                                Spacer(minLength: 8)
                                Tag(outcomeLabel(a.outcome), bad: outcomeFailed(a.outcome), quiet: a.outcome == "ok")
                                VStack(alignment: .trailing, spacing: 2) {
                                    Text(formatShortTime(a.at))
                                    Text(formatOptionalDuration(ms: a.durationMs)).foregroundStyle(W.dim)
                                }
                                .font(W.small).frame(width: 78, alignment: .trailing)
                            }
                            .padding(.vertical, 10)
                            W.line.frame(height: 1)
                        }
                        if model.hasOlder(items.count, of: model.actions?.total) {
                        Button("Show older", action: model.showOlder).buttonStyle(PillStyle()).frame(maxWidth: .infinity).padding(.vertical, 10)
                    }
                    }
                    .padding(.horizontal, W.pagePadding)
                }
            }
        }
    }
}

private struct TranscriptsPane: View {
    @Bindable var model: TelemetryModel
    private var items: [TelemetryTranscript] { model.transcripts?.items ?? [] }

    var body: some View {
        VStack(spacing: 0) {
            Filters(shown: items.count, total: model.transcripts?.total) {
                SearchField(placeholder: "Search", text: $model.transcriptQuery) { Task { await model.loadTranscripts() } }
                FilterMenu(name: "Kind", all: "Any kind", options: ["final", "dropped_quiet", "command", "filler", "status_check", "other_voice", "heard_no", "heard_keep", "heard_more",
                                                                    "heard_change", "heard_add", "heard_instead", "heard_after", "heard_stop"].map { ($0, transcriptKindLabel($0)) },
                           choice: $model.transcriptKind)
            }
            .onChange(of: model.transcriptKind) { Task { await model.loadTranscripts() } }
            if items.isEmpty {
                Loading(done: model.transcripts != nil || model.error != nil) {
                    EmptyNote("waveform", "Nothing heard", "What you say to moonwalk is listed here, also when it was too quiet.")
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(items) { t in
                            HStack(alignment: .top, spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(t.text.isEmpty ? "Too quiet to hear" : t.text).font(W.text).foregroundStyle(t.text.isEmpty ? W.dim : W.ink).textSelection(.enabled)
                                    Text([transcriptKindLabel(t.kind), t.voice.map { "voice \($0.formatted(.number.precision(.fractionLength(2))))" } ?? "", t.sttModel ?? ""].filter { !$0.isEmpty }.joined(separator: ", ")).font(W.small).foregroundStyle(W.dim)
                                }
                                Spacer(minLength: 8)
                                VStack(alignment: .trailing, spacing: 2) {
                                    HStack(spacing: 7) {
                                        if let db = t.dbfs { Meter(part: min(max((db + 60) / 50, 0.05), 1)).frame(width: 40) }
                                        Text(formatDbfs(t.dbfs))
                                    }
                                    if t.decodeMs != nil { Text("\(formatDecodeMs(t.decodeMs)) to read").foregroundStyle(W.dim) }
                                }
                                .font(W.small)
                                Text(formatShortTime(t.at)).font(W.small).frame(width: 78, alignment: .trailing)
                            }
                            .padding(.vertical, 10)
                            W.line.frame(height: 1)
                        }
                        if model.hasOlder(items.count, of: model.transcripts?.total) {
                        Button("Show older", action: model.showOlder).buttonStyle(PillStyle()).frame(maxWidth: .infinity).padding(.vertical, 10)
                    }
                    }
                    .padding(.horizontal, W.pagePadding)
                }
            }
        }
    }
}

private struct LiveSessionPane: View {
    let model: TelemetryModel
    let app: AppModel

    var body: some View {
        if let s = model.summary?.currentSession {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(shortTokens(s.totalTokens)).font(W.bigNumber).tracking(-1.4)
                        Text("tokens in this session, \(formatPercent(s.cacheHitRate)) from cache").font(W.secondary).foregroundStyle(W.dim)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        TokenSplit(cached: s.cachedInputTokens, uncached: s.uncachedInputTokens, output: s.outputTokens)
                        Facts([("Input", formatCount(s.inputTokens)), ("Cached", formatCount(s.cachedInputTokens)), ("Output", formatCount(s.outputTokens)),
                               ("Thinking", formatCount(s.thinkingTokens))])
                    }
                    HStack(alignment: .top, spacing: 32) {
                        VStack(spacing: 2) {
                            GroupTitle("Session")
                            KeyValue("Running for", formatUptime(since: s.startedAt))
                            KeyValue("Agent", s.provider.map(app.agentTitle) ?? "-")
                            KeyValue("Model", s.model.map(formatModelName) ?? "-")
                            KeyValue("Speech model", s.sttModel ?? "Off")
                            KeyValue("Name", s.id ?? "-")
                        }
                        VStack(spacing: 2) {
                            GroupTitle("So far")
                            KeyValue("Requests", formatCount(s.requests))
                            KeyValue("Model calls", formatCount(s.modelCalls))
                            KeyValue("Actions", formatCount(s.actions))
                        }
                    }
                }
                .padding([.horizontal, .bottom], W.pagePadding)
            }
        } else {
            Loading(done: model.summary != nil || model.error != nil) {
                EmptyNote("bolt.horizontal", "No session is running", "It starts by itself when moonwalk is connected.")
            }
        }
    }
}

// MARK: Parts

private struct KeyValue: View {
    let name: String, value: String
    init(_ name: String, _ value: String) { (self.name, self.value) = (name, value) }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(name).foregroundStyle(W.dim)
            Spacer(minLength: 0)
            Text(value).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
        }
        .font(W.secondary)
        .frame(minHeight: 28)
        .accessibilityElement(children: .combine)
    }
}

/// Values with their names above, side by side.
private struct Facts: View {
    let all: [(String, String)]
    init(_ all: [(String, String)]) { self.all = all }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 20) { ForEach(all, id: \.0, content: fact) }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: 3), alignment: .leading, spacing: 8) { ForEach(all, id: \.0, content: fact) }
        }
    }

    private func fact(_ f: (String, String)) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(f.0).font(W.small).foregroundStyle(W.dim)
            Text(f.1).font(W.secondary).fixedSize()
        }
        .accessibilityElement(children: .combine)
    }
}

/// A table with a name at the left and numbers at the right.
private struct DataTable<Content: View>: View {
    let columns: [String]
    @ViewBuilder var content: () -> Content

    var body: some View {
        Grid(alignment: .trailing, horizontalSpacing: 14, verticalSpacing: 0) {
            GridRow {
                ForEach(Array(columns.enumerated()), id: \.offset) { i, c in
                    Text(c).lineLimit(1).fixedSize().frame(maxWidth: i == 0 ? .infinity : nil, alignment: .leading)
                }
            }
            .font(W.small).foregroundStyle(W.dim).frame(height: 28)
            content()
        }
    }
}

private struct DataRow<Name: View>: View {
    @ViewBuilder var name: () -> Name
    let values: () -> [String]

    var body: some View {
        W.line.frame(height: 1).gridCellUnsizedAxes(.horizontal)
        GridRow {
            name().frame(maxWidth: .infinity, alignment: .leading)
            ForEach(Array(values().enumerated()), id: \.offset) { Text($0.element).lineLimit(1).fixedSize() }
        }
        .font(W.secondary)
        .frame(minHeight: 40)
    }
}

/// How much of the input came from the cache, how much was new, and the output.
private struct TokenSplit: View {
    let cached: Int, uncached: Int, output: Int

    var body: some View {
        let total = CGFloat(max(cached + uncached + output, 1))
        GeometryReader { g in
            HStack(spacing: 2) {
                ForEach(Array([(cached, W.bar), (uncached, W.dim), (output, W.barStrong)].enumerated()), id: \.offset) { _, part in
                    if part.0 > 0 { part.1.frame(width: max(3, (g.size.width - 4) * CGFloat(part.0) / total)) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .clipShape(Capsule())
        }
        .frame(height: 6)
        .help("From cache, new input, output")
        .accessibilityHidden(true)
    }
}

private struct Meter: View {
    let part: Double

    var body: some View {
        GeometryReader { g in
            Capsule().fill(W.track).overlay(alignment: .leading) { Capsule().fill(W.bar).frame(width: max(4, g.size.width * min(max(part, 0), 1))) }
        }
        .frame(height: 4)
        .accessibilityHidden(true)
    }
}

private struct Tag: View {
    let text: String
    let bad: Bool
    /// Plain text for the usual result, so the others stand out.
    let quiet: Bool
    init(_ text: String, bad: Bool = false, quiet: Bool = false) { (self.text, self.bad, self.quiet) = (text, bad, quiet) }

    var body: some View {
        HStack(spacing: 5) {
            if bad { Circle().fill(Look.failure).frame(width: 6, height: 6).accessibilityHidden(true) }
            Text(text)
        }
        .font(W.small).lineLimit(1).fixedSize()
        .foregroundStyle(quiet ? W.dim : W.ink)
        .padding(.horizontal, quiet ? 0 : 9).frame(height: 22)
        .background(quiet ? .clear : W.tile, in: Capsule())
    }
}

/// A search field and filters above a list, with how many of all entries are shown.
private struct Filters<Content: View>: View {
    let shown: Int
    let total: Int?
    @ViewBuilder var content: () -> Content

    var body: some View {
        HStack(spacing: 8) {
            content()
            if let total { Text("\(formatCount(shown)) of \(formatCount(total))").font(W.small).foregroundStyle(W.dim).fixedSize() }
        }
        .padding(.horizontal, W.pagePadding).padding(.bottom, 14)
    }
}

private struct FilterMenu: View {
    let name: String, all: String
    let options: [(String, String)]
    @Binding var choice: String

    var body: some View {
        PillMenu(title: options.first { $0.0 == choice }?.1 ?? all, name: name) {
            Picker(name, selection: $choice) {
                Text(all).tag("")
                ForEach(options, id: \.0) { Text($0.1).tag($0.0) }
            }
            .pickerStyle(.inline).labelsHidden()
        }
    }
}

/// A small spinner until `done`, then the content.
private struct Loading<Content: View>: View {
    let done: Bool
    @ViewBuilder var content: () -> Content

    var body: some View {
        Group { if done { content() } else { ProgressView().controlSize(.small) } }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private extension String {
    var capitalizedFirst: String { prefix(1).uppercased() + dropFirst() }
}

private func outcomeFailed(_ outcome: String) -> Bool { ["failed", "timeout", "check_failed"].contains(outcome.lowercased()) }

private func requestModeOrModel(_ req: TelemetryRequest) -> String? {
    if req.mode == "fast_path" { return "Fast path" }
    if let m = req.model, !m.isEmpty { return formatModelName(m) }
    return req.mode.flatMap(formatModeLabel)
}
