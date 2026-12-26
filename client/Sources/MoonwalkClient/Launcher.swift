import AppKit
import Carbon.HIToolbox
import SwiftUI
import Synchronization

/// True while a window of this app has keyboard focus. The system-wide AX focus query would then wait for this process,
/// so this app's own focused element is read directly, on the main thread (see isOwn).
let launcherFocused = Atomic(false)

/// The name of the usage window in every menu.
public let agentsAndUsageTitle = "Agents & Usage…"

/// True while the island (the launcher panel) has keyboard focus. Keys are refused then, and the front app is the
/// one behind the island. An ordinary window of this app with focus is the front app like any other.
let islandFocused = Atomic(false)

/// One step reported by the server in `agent.status`.
public struct AgentStep: Equatable, Sendable, Identifiable {
    public enum Status: String, Equatable, Sendable {
        case pending, running, done, failed, skipped
    }
    public var id: Int
    public var label: String
    public var status: Status

    public init(id: Int, label: String, status: Status) {
        (self.id, self.label, self.status) = (id, label, status)
    }
}

/// The set-up of Voice ID, from `voice.id.setup`: the user reads three sentences aloud.
public struct VoiceSetup: Equatable, Sendable {
    public static let steps = 3
    /// Sentences already learnt.
    public var step = 0
    public var sentence = ""
    /// Words of the sentence heard so far.
    public var lit = 0
    /// What to do when the sentence has to be read again.
    public var say = ""
    /// The part of the voice model that is downloaded.
    public var loading: Double?
    public var done = false
    /// Why it cannot go on.
    public var failed: String?

    var open: Bool { !done && failed == nil }
}

/// Server phase reported in `agent.status`.
public enum AgentPhase: String, Equatable, Sendable {
    case idle, listening, planning, acting, waiting, held, done, error, takeover
}

/// Quiet-speech drop notification from `transcript.dropped`.
public struct DroppedTranscript: Equatable, Sendable {
    public var reason: String
    public var dbfs: Double?
    public var thresholdDbfs: Double?
    /// Monotonic counter so repeated drops still re-trigger UI hints.
    public var seq: Int

    public init(reason: String, dbfs: Double? = nil, thresholdDbfs: Double? = nil, seq: Int = 1) {
        (self.reason, self.dbfs, self.thresholdDbfs, self.seq) = (reason, dbfs, thresholdDbfs, seq)
    }
}

private func jsonInt(_ value: Any?) -> Int? {
    if value is Bool { return nil }
    if let i = value as? Int { return i }
    if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.intValue }
    return nil
}

private func jsonDouble(_ value: Any?) -> Double? {
    if value is Bool { return nil }
    if let d = value as? Double { return d }
    if let i = value as? Int { return Double(i) }
    if let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.doubleValue }
    return nil
}

private func agentSteps(_ list: [[String: Any]]) -> [AgentStep] {
    list.enumerated().compactMap { idx, item in
        guard let label = trimmedNonEmpty(item["label"]) else { return nil }
        return AgentStep(id: idx, label: label, status: (item["status"] as? String).flatMap(AgentStep.Status.init(rawValue:)) ?? .pending)
    }
}

func trimmedNonEmpty(_ value: Any?) -> String? {
    guard let s = value as? String else { return nil }
    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
    return t.isEmpty ? nil : t
}

/// One of several tasks running at once, from `agent.status` `jobs`.
public struct ActiveJob: Equatable, Sendable, Identifiable {
    /// "main", "j1", or a number in older servers.
    public var id: String
    public var goal: String
    public var phase: AgentPhase
    public var detail: String?
    public var app: String?

    public init(id: String, goal: String, phase: AgentPhase, detail: String? = nil, app: String? = nil) {
        (self.id, self.goal, self.phase, self.detail, self.app) = (id, goal, phase, detail, app)
    }

    init?(_ d: [String: Any]) {
        guard let id = trimmedNonEmpty(d["id"]) ?? (d["id"] as? NSNumber)?.stringValue,
              let goal = trimmedNonEmpty(d["goal"]) else { return nil }
        self.init(id: id, goal: goal, phase: (d["phase"] as? String).flatMap(AgentPhase.init) ?? .acting,
                  detail: trimmedNonEmpty(d["detail"]), app: trimmedNonEmpty(d["app"]))
    }
}

/// What the launcher panel shows. Session keeps it on `q` and passes each change to `onState`.
public struct LauncherState: Equatable, Sendable {
    public enum Status: String, Sendable { case connecting, connected, thinking, acting, held = "held for review", takeover }
    public var status = Status.connecting
    public var transcript = ""
    public var partial = false
    public var reply = ""
    /// `reply` is still being written (agent.message.partial).
    public var replyStreaming = false
    /// What each point of `reply` is about, resolved by the session when it arrived.
    public var replyAnchors: [ReplyAnchor] = []
    /// The answers to choose from when `reply` is a question with choices.
    public var replyChoices: [String] = []
    /// What the request behind `reply` changed in the notes, and which it used.
    public var replyNotes: ReplyNotes?
    /// The agents that need the user, when `reply` lists them.
    public var replyAgents: ReplyAgents?
    public var micStarting = false
    public var mic = false {
        didSet {
            micStarting = false
            if !mic { otherVoice = false }
            if mic { handoffNotice = nil }
        }
    }
    /// The voice speaking now is not the user's, from `voice.other`.
    public var otherVoice = false
    /// The set-up of Voice ID while its card is open.
    public var voiceSetup: VoiceSetup?
    /// "Mic paused for Zoom" from `voice.handoff`, or why a chosen model is not in use, until the microphone opens again.
    public var handoffNotice: String?
    public var handoffAt: Date?
    /// macOS has not let the app read the screen yet, nor refused it.
    public var screenWaits = false
    /// Tasks running at once; empty unless there are several.
    public var jobs: [ActiveJob] = []
    /// What the command held for review would do, while the user can allow or deny it.
    public var confirm: String?

    /// Telemetry and multi-task state from `agent.status` and `transcript.dropped`.
    public var phase: AgentPhase?
    public var detail: String?
    public var goal: String?
    public var queue: [String] = []
    public var stepIndex: Int?
    public var stepCount: Int?
    public var steps: [AgentStep] = []
    /// What the steps are for, as the planner names it; empty for a short request.
    public var parts: [AgentStep] = []
    /// Since when the running part runs, when its first step is known.
    var partSince: Date?
    /// What runs right now.
    public var activity: Activity?
    var live = LiveState()
    /// How many steps of the page were shown.
    var liveSteps = 0
    public var dropped: DroppedTranscript?

    var active: Bool { [.thinking, .acting, .held].contains(status) }

    /// Optimistic update when the user submits typed text from the composer or stdin.
    mutating func submittedText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        dropped = nil
        if active {
            queue.append(trimmed)
            return
        }
        status = .thinking
        phase = .planning
        goal = trimmed
        detail = "Starting…"
        reply = ""
        transcript = ""
        partial = false
        queue = []
        steps = []
        parts = []
        stepIndex = nil
        stepCount = nil
    }

    /// Local emergency stop / user takeover.
    mutating func takenOver() {
        status = .takeover
        phase = .takeover
        confirm = nil
        queue = []
        detail = nil
    }

    /// Collapses finished task output back to an idle state.
    mutating func clearFinished() {
        reply = ""
        transcript = ""
        partial = false
        dropped = nil
        guard !active else { return }
        goal = nil
        detail = nil
        steps = []
        parts = []
        stepIndex = nil
        stepCount = nil
        if [.done, .error, .takeover].contains(phase) { phase = .idle }
    }

    mutating func received(_ type: String, _ obj: [String: Any], now: Date = Date()) {
        let text = obj["text"] as? String ?? ""
        switch type {
        case "transcript.partial":
            (transcript, partial, dropped) = (text, true, nil)
        case "transcript.final":
            // Filler ("mm-hmm") the server drops: no task starts, so what is on screen stays.
            if obj["filler"] as? Bool == true { return partial = false }
            dropped = nil
            transcript = text
            partial = false
            if !active {
                reply = ""
                status = .thinking
                phase = .planning
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                goal = trimmed.isEmpty ? nil : trimmed
                detail = nil
                steps = []
                parts = []
                stepIndex = nil
                stepCount = nil
            }
        case "transcript.dropped" where obj["reason"] as? String == "not_directed":
            // Speech meant for someone else: what it showed goes away, a running task and the last reply stay.
            if goal == transcript, !partial { (goal, status, phase) = (nil, .connected, .idle) }
            (transcript, partial) = ("", false)
        case "transcript.dropped":
            let reason = trimmedNonEmpty(obj["reason"]) ?? "too_quiet"
            dropped = DroppedTranscript(
                reason: reason,
                dbfs: jsonDouble(obj["dbfs"]),
                thresholdDbfs: jsonDouble(obj["threshold_dbfs"]),
                seq: (dropped?.seq ?? 0) + 1
            )
        case "agent.status":
            applyAgentStatus(obj, now: now)
        case "voice.other":
            otherVoice = mic && obj["on"] as? Bool == true
        case "voice.id.setup":
            guard var v = voiceSetup, v.open else { break }
            v.loading = jsonDouble(obj["loading"])
            if let sentence = trimmedNonEmpty(obj["sentence"]) {
                (v.step, v.sentence, v.lit) = (obj["step"] as? Int ?? v.step, sentence, obj["lit"] as? Int ?? 0)
                // A line about the last try stays until the user reads on.
                if let say = trimmedNonEmpty(obj["say"]) { v.say = say } else if v.lit > 0 || v.step != voiceSetup?.step { v.say = "" }
            }
            (v.done, v.failed) = (obj["done"] as? Bool == true, trimmedNonEmpty(obj["failed"]))
            voiceSetup = v
        case "voice.handoff":
            handoffNotice = "Mic paused for \(trimmedNonEmpty(obj["app"]) ?? "another app")"
            handoffAt = now
        case "provider.changed":
            guard let problem = trimmedNonEmpty(obj["problem"]) else { break }
            (handoffNotice, handoffAt) = (problem, now)
        case "computer.safety.started":
            status = .held
            phase = .held
            confirm = obj["what"] as? String ?? "continue"
        case "computer.safety.finished":
            confirm = nil
            if status == .held {
                status = .thinking
                if phase == .held { phase = .planning }
            }
        case "agent.message.partial":
            if !text.isEmpty { (reply, replyStreaming, replyChoices, replyNotes, replyAgents) = (text, true, [], nil, nil) }
        case "agent.message":
            (reply, replyStreaming, replyChoices) = (text, false, (obj["choices"] as? [Any] ?? []).compactMap(trimmedNonEmpty))
            (replyNotes, replyAgents) = (ReplyNotes(obj), ReplyAgents(obj))
            if status != .takeover {
                status = .connected
                if phase != .error { phase = .done }
            }
        case "error":
            (reply, replyStreaming, replyAnchors, replyChoices, replyNotes, replyAgents) = ("error: \(obj["message"] as? String ?? "")", false, [], [], nil, nil)
            phase = .error
        default: break
        }
    }

    private mutating func applyAgentStatus(_ obj: [String: Any], now: Date) {
        guard let rawPhase = obj["phase"] as? String, let nextPhase = AgentPhase(rawValue: rawPhase) else { return }
        let wasActive = active
        let nextIsActive = [.planning, .acting, .waiting, .held].contains(nextPhase)

        var goalChanged = false
        if let rawGoal = obj["goal"] {
            if rawGoal is NSNull {
                goalChanged = goal != nil
                goal = nil
            } else if let g = trimmedNonEmpty(rawGoal) {
                goalChanged = (g != goal)
                goal = g
            } else if rawGoal is String {
                goalChanged = goal != nil
                goal = nil
            }
        }

        if nextIsActive && (!wasActive || goalChanged) {
            reply = ""
            activity = nil
            if obj["steps"] == nil { steps = [] }
            if obj["step_index"] == nil { stepIndex = nil }
            if obj["step_count"] == nil { stepCount = nil }
            if obj["detail"] == nil { detail = nil }
        }

        phase = nextPhase
        switch nextPhase {
        case .idle, .listening, .done, .error: status = .connected
        case .planning, .waiting: status = .thinking
        case .acting: status = .acting
        case .held: status = .held
        case .takeover: status = .takeover
        }

        activity = active ? Activity(obj["activity"]) ?? activity : nil
        if let rawDetail = obj["detail"] {
            detail = rawDetail is NSNull ? nil : trimmedNonEmpty(rawDetail)
        }
        if let rawQueue = obj["queue"] {
            if rawQueue is NSNull {
                queue = []
            } else if let items = rawQueue as? [Any] {
                queue = items.compactMap(trimmedNonEmpty)
            }
        }
        if let rawStepIndex = obj["step_index"] {
            stepIndex = rawStepIndex is NSNull ? nil : jsonInt(rawStepIndex)
        }
        if let rawStepCount = obj["step_count"] {
            stepCount = rawStepCount is NSNull ? nil : jsonInt(rawStepCount)
        }
        if let rawSteps = obj["steps"] {
            if rawSteps is NSNull {
                steps = []
            } else if let list = rawSteps as? [[String: Any]] {
                steps = agentSteps(list)
            }
        }
        let part = parts.first { $0.status == .running }?.label
        let named = obj["parts"] as? [[String: Any]] ?? []
        parts = agentSteps(named)
        let running = parts.first { $0.status == .running }?.label
        if running != part { partSince = named.compactMap { jsonDouble($0["elapsed_ms"]) }.first.map { now.addingTimeInterval(-$0 / 1000) } }
        switch nextPhase {
        case .idle:
            confirm = nil
            if obj["detail"] == nil { detail = nil }
            if obj["goal"] == nil { goal = nil }
            if obj["steps"] == nil { steps = [] }
            if obj["step_index"] == nil { stepIndex = nil }
            if obj["step_count"] == nil { stepCount = nil }
        case .takeover:
            confirm = nil
            if obj["queue"] == nil { queue = [] }
        case .done, .error, .listening:
            confirm = nil
        case .planning, .acting, .waiting:
            confirm = nil
        case .held:
            break
        }

        if [.idle, .takeover, .done, .error].contains(nextPhase) {
            jobs = []
        } else if let raw = obj["jobs"] {
            jobs = (raw as? [[String: Any]])?.compactMap(ActiveJob.init) ?? []
        }
    }
}

let carbonModifierKeys: [String: Int] = [
    "cmd": cmdKey, "command": cmdKey, "shift": shiftKey, "alt": optionKey, "option": optionKey, "opt": optionKey,
    "ctrl": controlKey, "control": controlKey,
]

/// Carbon key code and modifiers for a hotkey written like `ctrl+option+space`, nil if a part is unknown.
public func parseHotkey(_ s: String) -> (code: UInt32, modifiers: UInt32)? {
    var mods = 0
    var code: CGKeyCode?
    for k in s.lowercased().split(separator: "+").map({ $0.trimmingCharacters(in: .whitespaces) }) {
        if let m = carbonModifierKeys[k] { mods |= m; continue }
        guard code == nil, let c = keyCodes[k] else { return nil }
        code = c
    }
    return code.map { (UInt32($0), UInt32(mods)) }
}

/// Nack detail for keys while one of this app's windows has keyboard focus. Pointer actions are not refused: they
/// pass through this app's windows (`letClicksThrough`).
func panelGuard(_ action: Action, key: Bool) -> String? {
    switch action {
    case .type, .key: return key ? "launcher_panel" : nil
    case .hold(let h): return key && h.point == nil ? "launcher_panel" : nil
    default: return nil
    }
}

/// True while a posted pointer action passes through this app's windows; the island keeps ignoring the mouse then.
@MainActor var clicksPassThrough = false
/// The posted actions under way, and the windows that let them through.
@MainActor private var passing: (actions: Int, windows: [NSWindow]) = (0, [])

/// Lets mouse events pass through this app's floating parts that contain any of `points` (top-left points), so a
/// posted click or drag reaches what is below, as in the screenshots, which leave them out, and never presses the mic
/// button or a bubble. Its ordinary windows take the click like any app's. `waits`: a window changed, which macOS
/// needs a moment for. `restore` ends the action; the last one under way undoes it.
@MainActor func letClicksThrough(_ points: [CGPoint], windows: [NSWindow] = NSApp.windows) -> (waits: Bool, restore: @MainActor () -> Void) {
    let height = NSScreen.screens.first?.frame.height ?? 0
    let changed = windows.filter { w in
        !w.ignoresMouseEvents && !ownWindowShown(layer: w.level.rawValue, height: w.frame.height)
            && points.contains { topLeft(w.frame, primaryHeight: height).contains($0) }
    }
    changed.forEach { $0.ignoresMouseEvents = true }
    clicksPassThrough = true
    passing.actions += 1
    passing.windows += changed
    return (!changed.isEmpty, {
        passing.actions -= 1
        guard passing.actions == 0 else { return }
        clicksPassThrough = false
        passing.windows.forEach { $0.ignoresMouseEvents = false }
        passing.windows = []
    })
}

/// AppKit frame (bottom-left origin) in main-display points with a top-left origin.
func topLeft(_ f: CGRect, primaryHeight: CGFloat) -> CGRect {
    CGRect(x: f.minX, y: primaryHeight - f.maxY, width: f.width, height: f.height)
}
