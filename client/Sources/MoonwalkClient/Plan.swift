import CoreGraphics
import Foundation
import UniformTypeIdentifiers

struct PlanError: Error, CustomStringConvertible {
    var description: String
}

/// Selector of a check: role compares case-insensitively, name is a case-insensitive substring. A text also matches
/// by its value, since its name may be a spoken form of it.
public struct Selector: Equatable, Sendable {
    public var role: String?
    public var name: String?

    init(role: String?, name: String?) {
        self.role = role
        self.name = name
    }

    init(json: Any?) throws {
        guard let d = json as? [String: Any] else { throw PlanError(description: "selector must be an object") }
        role = d["role"] as? String
        name = d["name"] as? String
        guard role != nil || name != nil else { throw PlanError(description: "selector needs role or name") }
    }

    func matches(_ n: AXNode) -> Bool { matches(n, by: contains) }

    /// Whether `n` shows that this appeared.
    func shown(by n: AXNode) -> Bool { matches(n, by: holdsName) }

    private func matches(_ n: AXNode, by contains: (String, String) -> Bool) -> Bool {
        guard role.map({ n.role.caseInsensitiveCompare($0) == .orderedSame }) ?? true else { return false }
        guard let name, !contains(n.name, name) else { return true }
        if n.role == "AXStaticText", case .string(let text) = n.value { return contains(text, name) }
        return false
    }
}

func contains(_ s: String, _ sub: String) -> Bool {
    sub.isEmpty || s.range(of: sub, options: .caseInsensitive) != nil
}

/// Whether `s` holds `name`. A name with a file ending has to be the whole file name there: "final.txt.txt" is not "final.txt".
func holdsName(_ s: String, _ name: String) -> Bool {
    guard contains(s, name), hasFileEnding(name) else { return contains(s, name) }
    let whole = "(?<![A-Za-z0-9])(?<![A-Za-z0-9][_-])" + NSRegularExpression.escapedPattern(for: name.precomposedStringWithCanonicalMapping) + "(?![._-]?[A-Za-z0-9])"
    return s.precomposedStringWithCanonicalMapping.range(of: whole, options: [.regularExpression, .caseInsensitive]) != nil
}

/// Whether `name` ends like a file of a kind that macOS knows.
func hasFileEnding(_ name: String) -> Bool { UTType(filenameExtension: (name as NSString).pathExtension)?.isDynamic == false }

/// The focused element as `plan.check_failed` reports it.
struct Focused: Equatable {
    var role = "", name = "", value = ""
}

/// What a check is evaluated against: the latest AX walk, plus AX reads done only when a check asks for them.
struct Screen {
    var app: String
    var window: String
    var elements: [AXNode]
    /// AXValue of `elements[i]`, nil for a secure text field or no value.
    var value: (Int) -> String?
    /// Whether `elements[i]` can be used, read now. Nil: as in the walk.
    var enabled: ((Int) -> Bool)?
    var focused: () -> Focused?
    /// Open windows, read when a check asks for them, the displays, and the one the video shows.
    var windows: () -> [WindowEntry] = { [] }
    var displays: [DisplayInfo] = []
    var shownDisplay: CGDirectDisplayID = 0
    /// Values now of the elements that matched before the step, which may have renamed them.
    var earlierValues: (Selector) -> [String] = { _ in [] }
    /// What came since the step in the part of the window that the walk does not list.
    var unlisted: [Selector] = []

    /// The window title with the page's address, if that is the one the step `asked` for and the page has no title or is an
    /// existing file, whose title can be anything. A web page with another title can be an error page.
    func titled(by page: String, asked: String?) -> Screen {
        func plain(_ s: String) -> URLComponents? {
            let s = s.trimmingCharacters(in: .whitespaces)
            guard let u = s.hasPrefix("/") ? URL(filePath: s) : URL(string: s.contains("://") ? s : "https://" + s),
                  var c = URLComponents(url: u, resolvingAgainstBaseURL: false) else { return nil }
            if c.scheme == "http" { c.scheme = "https" }
            (c.host, c.fragment) = (c.host.flatMap { $0.isEmpty ? nil : $0.lowercased() }, nil)
            if c.path.hasSuffix("/") { c.path.removeLast() }
            return c
        }
        guard let asked = asked.flatMap(plain), let page = plain(page), asked == page,
              page.scheme == "file" ? FileManager.default.fileExists(atPath: page.path)
                  : window.isEmpty || window.hasPrefix("about:blank") else { return self }
        var s = self
        s.window += " " + (page.host ?? "") + page.path
        return s
    }

    /// The elements that match, only those with the whole name if there are any, as for the target of a step.
    func named(_ sel: Selector) -> [Int] {
        let hits = elements.indices.filter { sel.matches(elements[$0]) }
        let whole = hits.filter { i in sel.name.map { elements[i].name.caseInsensitiveCompare($0) == .orderedSame } ?? false }
        return whole.isEmpty ? hits : whole
    }
}

public indirect enum Check: Equatable, Sendable {
    case appears(Selector)
    case disappears(Selector)
    /// An element that can be pressed or filled in, or one that is there but cannot.
    case enabled(Selector, Bool)
    /// nil selector: the focused element.
    case valueOf(Selector?, contains: String)
    case frontmostApp(String)
    case windowTitleContains(String)
    /// A window of `app` (the front app when nil) whose title contains `title` is on the display, not minimized.
    case windowOnDisplay(app: String?, title: String?, display: String)
    case any([Check])
    case all([Check])

    /// nil for JSON null.
    static func parse(_ json: Any?) throws -> Check? {
        if json == nil || json is NSNull { return nil }
        guard let d = json as? [String: Any] else { throw PlanError(description: "check must be an object or null") }
        func list(_ v: Any) throws -> [Check] {
            guard let a = v as? [Any] else { throw PlanError(description: "any and all take a list of checks") }
            return try a.map { try parse($0) ?? .all([]) }
        }
        func text(_ v: Any) throws -> String {
            guard let s = v as? String else { throw PlanError(description: "check value must be a string") }
            return s
        }
        if let s = d["appears"] { return .appears(try Selector(json: s)) }
        if let s = d["disappears"] { return .disappears(try Selector(json: s)) }
        if let s = d["enabled"] { return .enabled(try Selector(json: s), true) }
        if let s = d["disabled"] { return .enabled(try Selector(json: s), false) }
        if let c = d["contains"] {
            let s = d["value_of"]
            return .valueOf(s == nil || s is NSNull ? nil : try Selector(json: s), contains: try text(c))
        }
        if let a = d["frontmost_app"] { return .frontmostApp(try text(a)) }
        if let w = d["window_title_contains"] { return .windowTitleContains(try text(w)) }
        if let w = d["window_on_display"] {
            let o = w as? [String: Any]
            guard let display = o?["display"] as? String ?? (o?["display"] as? Int).map(String.init), !display.isEmpty else {
                throw PlanError(description: "window_on_display needs display")
            }
            return .windowOnDisplay(app: o?["app"] as? String, title: o?["title"] as? String, display: display)
        }
        if let l = d["any"] { return .any(try list(l)) }
        if let l = d["all"] { return .all(try list(l)) }
        throw PlanError(description: "unknown check \(d.keys.sorted())")
    }

    /// What it waits for to appear.
    var appearing: [Selector] {
        switch self {
        case .appears(let s): [s]
        case .any(let l), .all(let l): l.flatMap(\.appearing)
        default: []
        }
    }

    func pendingControlValue(_ s: Screen) -> Bool {
        switch self {
        case .valueOf(let selector, _):
            let control = selector.map { sel in s.elements.contains { sel.matches($0) && statefulRoles.contains($0.role) } }
                ?? s.focused().map { statefulRoles.contains($0.role) } ?? false
            return control && !passes(s)
        case .any(let checks), .all(let checks): return checks.contains { $0.pendingControlValue(s) }
        default: return false
        }
    }

    /// Whether a finished page load leaves no way to pass. Content may still arrive after it, so only the window title
    /// and the front app count.
    func isOverAfterLoad(_ s: Screen) -> Bool {
        switch self {
        case .frontmostApp, .windowTitleContains: !passes(s)
        case .any(let l): l.allSatisfy { $0.isOverAfterLoad(s) }
        case .all(let l): l.contains { $0.isOverAfterLoad(s) }
        default: false
        }
    }

    func passes(_ s: Screen) -> Bool {
        switch self {
        case .appears(let sel): s.elements.contains(where: sel.shown) || s.unlisted.contains(sel)
        case .disappears(let sel): !s.elements.contains(where: sel.matches)
        case .enabled(let sel, let on):
            s.named(sel).contains { s.enabled?($0) ?? s.elements[$0].enabled } == on && s.elements.contains(where: sel.matches)
        case .valueOf(nil, let sub): s.focused().map { contains($0.value, sub) } ?? false
        case .valueOf(let sel?, let sub):
            s.elements.indices.contains { sel.matches(s.elements[$0]) && (s.value($0).map { contains($0, sub) } ?? false) }
                || s.earlierValues(sel).contains { contains($0, sub) }
        case .frontmostApp(let a): sameApp(s.app, a)
        case .windowTitleContains(let t): contains(s.window, t)
        case .windowOnDisplay(let app, let title, let display):
            resolveDisplay(display, displays: s.displays, current: s.shownDisplay).map { d in
                s.windows().contains { w in
                    !w.minimized && w.display == d.id && sameApp(w.app, app ?? s.app) && title.map { contains(w.title, $0) } ?? true
                }
            } ?? false
        case .any(let l): l.contains { $0.passes(s) }
        case .all(let l): l.allSatisfy { $0.passes(s) }
        }
    }
}

/// One entry of `computer.plan` steps.
struct Step {
    var command: Command
    var check: Check?
    /// The check as sent, echoed in `plan.check_failed`.
    var checkJSON: Any
    var timeoutMs: Int
    /// When the step happens, on the clock of the timed steps around it.
    var atMs: Int?
    /// The same in intervals of the changes that the `when` step before it saw repeat.
    var atInterval: Double?
    /// What a `when` step waits for.
    var seen: Seen?

    /// It belongs to a group in which nothing comes between the steps.
    var timed: Bool { atMs != nil || atInterval != nil || seen != nil }

    /// `at_ms` when the changes come this many seconds apart, nil for a step without a time.
    func at(_ interval: Double?) -> Int? {
        atMs ?? atInterval.flatMap { n in interval.map { Int((n * $0 * 1000).rounded()) } }
    }

    /// Nothing is checked after it, so a wait that follows takes the place of its settle.
    var takesWait: Bool { check == nil && timedActions.contains(command.action) && command.action != "watch" }

    init(_ d: [String: Any]) throws {
        guard let json = try? JSONSerialization.data(withJSONObject: d),
              let c = try? JSONDecoder().decode(Command.self, from: json) else { throw PlanError(description: "bad argument types") }
        command = c
        checkJSON = d["check"] ?? NSNull()
        check = try Check.parse(checkJSON)
        let t = d["timeout_ms"] ?? NSNull()
        guard t is NSNull || (t as? Int).map({ (0...60_000).contains($0) }) == true else {
            throw PlanError(description: "timeout_ms must be between 0 and 60000")
        }
        timeoutMs = t as? Int ?? 2000
        if let at = d["at_ms"], !(at is NSNull) {
            guard let at = at as? Int, (0...60_000).contains(at), timedActions.contains(command.action) else {
                throw PlanError(description: "at_ms must be between 0 and 60000, on \(timedActions.sorted().joined(separator: ", "))")
            }
            atMs = at
        }
        if let at = d["at_interval"], !(at is NSNull) {
            guard let at = at as? Double, (0...200).contains(at), timedActions.contains(command.action) else {
                throw PlanError(description: "at_interval must be between 0 and 200")
            }
            atInterval = at
        }
        if command.action == "when" {
            guard (100...60_000).contains(command.ms ?? 10_000), command.region.map({ $0.count == 4 }) ?? true else {
                throw PlanError(description: "when needs ms from 100 to 60000 and a region [x, y, w, h]")
            }
            seen = try Seen(d["seen"], times: d["times"] as? Int, quietMs: d["quiet_ms"] as? Int)
        }
    }
}

let controlChangeSettleSeconds = 0.4

/// Inter-stroke settle duration for batched canvas/drawing drags (seconds).
let fastStrokeSettleSeconds = 0.04

/// Whether step `index` in a plan is a non-file canvas/drawing drag outside Finder eligible for fast stroke timing.
/// Preserves full dwell timing in Finder, for file drops, and for isolated drags without `fast: true`.
func isFastStrokeStep(_ steps: [Step], at index: Int, frontmostApp: String?) -> Bool {
    guard index >= 0, index < steps.count else { return false }
    if frontmostApp?.caseInsensitiveCompare("Finder") == .orderedSame { return false }
    let step = steps[index]
    guard step.command.action == "drag", step.command.files == nil else { return false }
    if step.command.fast == true { return true }
    guard step.check == nil else { return false }
    let prevIsPlainDrag = index > 0 && steps[index - 1].command.action == "drag"
        && steps[index - 1].command.files == nil && steps[index - 1].check == nil
    let nextIsPlainDrag = index + 1 < steps.count && steps[index + 1].command.action == "drag"
        && steps[index + 1].command.files == nil && steps[index + 1].check == nil
    return prevIsPlainDrag || nextIsPlainDrag
}

/// Waits for AX and frame changes plus an AX quiet interval, with a 1500 ms cap. Times are seconds.
/// When only one of the two changed, both must then be quiet for 400 ms, see `pictureQuiet`. Batched canvas strokes use a 40 ms wait.
func settled(elapsed: Double, axChanged: Bool, frameChanged: Bool, sinceAX: Double, sinceFrame: Double = 0, fastStroke: Bool = false,
             minimum: Double = 0.15, quiet: Double = 0.1) -> Bool {
    if fastStroke { return elapsed >= fastStrokeSettleSeconds }
    if elapsed >= 1.5 { return true }
    if elapsed < minimum { return false }
    return axChanged && frameChanged ? sinceAX >= quiet : (axChanged || frameChanged) && min(sinceAX, sinceFrame) >= 0.4
}

/// How long a click waits for a target that is off.
let switchOnSeconds = 1.5
/// Steps that cause no change, so they need no minimum settle.
let stillSteps: Set<String> = ["wait", "watch", "when", "screenshot", "switch_screen", "read_text"]
/// Steps that read their own result back before they end.
let confirmedSteps: Set<String> = ["type", "find", "clipboard_paste"]

/// Follows the load a step started. Times are seconds since the action ended.
struct LoadWatch {
    var before = PageState()
    private(set) var started = false
    /// nil while loading, and when the app gives no signal.
    private(set) var finishedAt: Double?
    /// The address changed, with or without a load.
    private(set) var moved = false

    init(before: PageState = PageState()) { self.before = before }

    var loading: Bool { started && finishedAt == nil }

    mutating func update(_ now: PageState, at t: Double) {
        let blank = ["", "about:blank"].contains(now.url)
        let replaced = now.area != nil && now.area != before.area && !blank
        if replaced || now.area != nil && now.url != before.url && !blank { moved = true }
        if replaced && now.loaded != nil || now.loaded == false && before.loaded == true || now.busy > before.busy { started = true }
        if !started || now.loaded == false || now.busy > before.busy || now.area == nil && before.area != nil {
            finishedAt = nil
        } else if finishedAt == nil {
            finishedAt = t
        }
    }
}

/// How long a step waits for the page it opens to answer.
let pageStartSeconds = 1.5
/// Quiet time after a load before a check that is still false ends, since a page may set its title late.
let loadedQuietSeconds = 1.0

/// Whether `cmd` asks for another page. `link` is the address of the clicked link, `addressField` whether text goes
/// to the address field.
func opensPage(_ cmd: Command, page: PageState, link: URL?, browser: Bool, addressField: Bool) -> Bool {
    func web(_ s: String?) -> Bool { s.map { $0.lowercased().hasPrefix("http") || $0.lowercased().hasPrefix("file:") } ?? false }
    if cmd.action == "open_url" { return web(cmd.url) }
    guard page.area != nil else { return false }
    switch cmd.action {
    case "shortcut": return browser && ["reload", "back", "forward"].contains(cmd.name ?? "")
    case "key": return browser && addressField && ["return", "enter"].contains(cmd.keys?.last?.lowercased() ?? "") && cmd.keys?.count == 1
    case "click":
        func path(_ s: String) -> Substring { s.prefix { $0 != "#" } }
        return link.map { web($0.absoluteString) && path($0.absoluteString) != path(page.url) } ?? false
    default: return false
    }
}

/// The front app's window as the pre-action guard compares it.
struct WindowGuardState: Equatable, Sendable {
    var pid: pid_t = 0
    var windowFrame: CGRect?
    /// Frames of the app's sheets and dialogs.
    var modals: [CGRect] = []
    /// On-screen windows of system alert processes such as SecurityAgent.
    var systemAlerts = 0
    /// Center of the focused element, where keys and text go.
    var focus: CGPoint?

    func with(pid: pid_t) -> WindowGuardState {
        var s = self
        s.pid = pid
        return s
    }
}

struct GuardAbort: Equatable {
    var reason: String
    var detail: String
}

/// Why a plan step must not run yet, nil when it may. `baseline` is the front window when the plan started (or after
/// its last open_app), `now` the front window now. `at` is where the step acts, nil for keys and text, which go to
/// `now.focus`. `raw`: the step acts at given coordinates, not at a resolved element.
func preActionAbort(_ action: Action, at: CGPoint?, raw: Bool, baseline b: WindowGuardState, now n: WindowGuardState,
                    openedApp: Bool) -> GuardAbort? {
    if isStill(action) { return nil }
    if n.systemAlerts > b.systemAlerts { return GuardAbort(reason: "unexpected_modal", detail: "a system alert appeared") }
    if n.modals.count > b.modals.count, !((at ?? n.focus).map { p in n.modals.contains { $0.contains(p) } } ?? false) {
        return GuardAbort(reason: "unexpected_modal", detail: "a sheet or dialog appeared outside the step's target")
    }
    guard raw, !openedApp else { return nil }
    if n.pid != b.pid { return GuardAbort(reason: "window_changed", detail: "another app came to the front") }
    guard let bf = b.windowFrame else { return nil }
    guard let nf = n.windowFrame else { return GuardAbort(reason: "window_changed", detail: "the window closed") }
    let shift = max(abs(nf.minX - bf.minX), abs(nf.minY - bf.minY), abs(nf.width - bf.width), abs(nf.height - bf.height))
    return shift > 80 ? GuardAbort(reason: "window_changed", detail: "the window moved or resized by \(Int(shift)) pt") : nil
}

/// Names a planner uses for the same app; the first is the canonical one.
let appAliases: [[String]] = [
    ["Google Chrome", "Chrome"], ["Visual Studio Code", "VS Code", "Code"], ["System Settings", "Settings"],
    ["Agent Orchestrator", "Orchestrator"], ["Microsoft Edge", "Edge"], ["Brave Browser", "Brave"],
]

/// Whether two app names mean the same app: equal ignoring case, or aliases of each other.
func sameApp(_ a: String, _ b: String) -> Bool {
    func canonical(_ s: String) -> String {
        let l = s.lowercased()
        return appAliases.first { $0.contains { $0.lowercased() == l } }?[0].lowercased() ?? l
    }
    return canonical(a) == canonical(b)
}
