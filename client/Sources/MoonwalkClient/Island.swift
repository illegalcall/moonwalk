import AppKit
import Carbon.HIToolbox
import SwiftUI


/// Where the island's panel goes for a wanted origin: its `glass` (in the panel, bottom-left origin; by default the
/// panel without glassMargin on every side) stays on `visible` and may touch each of its edges, the menu bar too;
/// near the screen's centre it snaps there.
func snapOrigin(_ raw: CGPoint, size: CGSize, visible: CGRect, screen: CGRect, reach: CGFloat = 20,
                glass: CGRect? = nil) -> (origin: CGPoint, snapped: Bool) {
    // The glass's edges in the panel; by default glassMargin in from each side.
    let (left, right) = glass.map { ($0.minX, $0.maxX) } ?? (glassMargin, size.width - glassMargin)
    let (bottom, top) = glass.map { ($0.minY, $0.maxY) } ?? (glassMargin, size.height - glassMargin)
    let (minX, maxX) = (visible.minX - left, visible.maxX - right)
    let (minY, maxY) = (visible.minY - bottom, visible.maxY - top)
    let centre = screen.midX - size.width / 2
    let snapped = abs(raw.x - centre) <= reach
    let x = min(max(snapped ? centre : raw.x, minX), max(minX, maxX))
    return (CGPoint(x: x, y: min(max(raw.y, minY), max(minY, maxY))), snapped && x == centre)
}

/// The first place: centred, the glass 6 points below the menu bar or the notch.
func islandInitialFrame(size: CGSize, visible: CGRect, screen: CGRect, safeTop: CGFloat) -> CGRect {
    resizedFrame(CGPoint(x: screen.midX, y: min(visible.maxY, screen.maxY - safeTop) - 6 + glassMargin), to: size,
                 visible: visible, screen: screen)
}

/// The panel at `size` with its top centre at `home`, where the user put it, as far as the glass stays on the screen.
func resizedFrame(_ home: CGPoint, to size: CGSize, visible: CGRect, screen: CGRect, glass: CGRect? = nil) -> CGRect {
    CGRect(origin: snapOrigin(CGPoint(x: home.x - size.width / 2, y: home.y - size.height),
                              size: size, visible: visible, screen: screen, reach: 1, glass: glass).origin, size: size)
}

/// Where move_mic puts the mic. Empty: as it is.
public struct MicMove: Equatable, Sendable {
    /// Edges it goes to, `center` for the middle of the direction without one, or `home` for the first place.
    var position: Set<String> = []
    var display: String?
    /// Points to the right and down.
    var by = CGVector.zero
}

/// The top centre of the panel after `move`, from `top` on a display with the visible area `from` to one with `to`.
/// The mic keeps what the move does not name, on another display in proportion, and 6 points to the edges.
func movedTop(_ top: CGPoint, _ move: MicMove, from: CGRect, to: CGRect, screen: CGRect) -> CGPoint {
    let mic = Look.ready
    // Where the mic's top centre can be in a visible area.
    func room(_ v: CGRect) -> CGRect {
        CGRect(x: v.minX + 6 + mic.width / 2, y: v.minY + 6 + mic.height, width: v.width - 12 - mic.width, height: v.height - 12 - mic.height)
    }
    let (old, new) = (room(from), room(to)), p = move.position
    var x = min(max((top.x - old.minX) / old.width, 0), 1), y = min(max((top.y - glassMargin - old.minY) / old.height, 0), 1)
    if p.contains("center") { (x, y) = (0.5, p.isDisjoint(with: ["top", "bottom"]) ? 0.5 : y) }
    if p.contains("left") { x = 0 } else if p.contains("right") { x = 1 }
    if p.contains("bottom") { y = 0 } else if p.contains("top") { y = 1 }
    // The middle of the screen, as the first place, also with the Dock at a side.
    let middle = p.contains("center") && p.isDisjoint(with: ["left", "right"])
    let wanted = CGPoint(x: (middle ? screen.midX : new.minX + x * new.width) + move.by.dx, y: new.minY + y * new.height + glassMargin - move.by.dy)
    let size = CGSize(width: mic.width + 2 * glassMargin, height: mic.height + 2 * glassMargin)
    let frame = resizedFrame(wanted, to: size, visible: to, screen: screen)
    return CGPoint(x: frame.midX, y: frame.maxY)
}

/// The visible area of `screen` without the part behind the notch, which the menu bar leaves free while it is hidden.
@MainActor func micArea(_ visible: CGRect, screen: CGRect) -> CGRect {
    let notch = NSScreen.screens.first { $0.frame == screen }?.safeAreaInsets.top ?? 0
    return visible.divided(atDistance: max(0, visible.maxY - screen.maxY + notch), from: .maxYEdge).remainder
}

/// The edges the mic is at, in words for the planner.
func micSpot(_ top: CGPoint, visible v: CGRect) -> String {
    let y = top.y - glassMargin, near: CGFloat = 24
    let up = v.maxY - y < near ? "top" : y - Look.ready.height - v.minY < near ? "bottom" : nil
    let side = top.x - Look.ready.width / 2 - v.minX < near ? "left" : v.maxX - top.x - Look.ready.width / 2 < near ? "right" : nil
    return [up, side].compactMap(\.self).joined(separator: " ")
}

/// In a panel of `size`, the glass of a panel of `glassOf`: at the top, centred, as IslandView lays it out.
func topGlass(in size: CGSize, glassOf: CGSize) -> CGRect {
    let g = CGSize(width: glassOf.width - 2 * glassMargin, height: glassOf.height - 2 * glassMargin)
    return CGRect(x: (size.width - g.width) / 2, y: size.height - glassMargin - g.height, width: g.width, height: g.height)
}

/// The screen of a saved top centre: the one under the glass's top, which can touch the screen's upper edge.
func islandScreen(_ top: CGPoint, frames: [CGRect]) -> Int? {
    frames.firstIndex { $0.contains(CGPoint(x: top.x, y: top.y - glassMargin - 1)) }
}

func islandTargetSize(_ size: CGSize, current: CGSize) -> CGSize? {
    guard size.width > 1, size.height > 1,
          abs(size.width - current.width) >= 1 || abs(size.height - current.height) >= 1 else { return nil }
    return CGSize(width: ceil(size.width), height: ceil(size.height))
}

/// A reply on screen as bubbles. `id` changes for each new reply, not while one is being written.
struct ReplyBubble: Equatable {
    var id: Int
    var text: String
    var error = false
    var streaming = false
    /// What each point is about, by the point's index.
    var anchors: [ReplyAnchor] = []
    /// The answers to choose from, when it is a question with choices. It then stays until it is answered or closed.
    var choices: [String] = []
    /// What the request changed in the notes, and which it used.
    var notes: ReplyNotes?
    /// The agents that need the user, when it lists them.
    var agents: ReplyAgents?
    /// The text without the lines about the notes.
    var body: String { notes?.body ?? text }
}

/// The separate points of a reply, one bubble each: its paragraphs, and the items of a list.
func replyPoints(_ text: String) -> [String] {
    var points: [String] = [], paragraph: [String] = []
    func flush() {
        let joined = paragraph.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if !joined.isEmpty { points.append(joined) }
        paragraph = []
    }
    for raw in text.components(separatedBy: .newlines) {
        let line = raw.trimmingCharacters(in: .whitespaces)
        if line.isEmpty { flush(); continue }
        if let m = line.firstMatch(of: /^(?:[-*•]|\d+[.)])\s+(.*)$/) {
            flush()
            paragraph = [String(m.1)]
            flush()
            continue
        }
        paragraph.append(line)
    }
    flush()
    return points
}

/// Width of a point's text in its bubble: one line's width, at most 280 pt. A definite width lets SwiftUI measure the
/// lines the text wraps to.
func bubbleTextWidth(_ point: String) -> CGFloat {
    let lines = point.components(separatedBy: .newlines)
    let font = NSFont.systemFont(ofSize: 15, weight: .semibold)
    let widest = lines.map { drawn($0, font: font, color: .black).size().width }.max() ?? 0
    return min(280, ceil(widest) + 1)
}

@MainActor @Observable final class IslandModel {
    var state = LauncherState() {
        didSet {
            noteReply(from: oldValue)
            if !state.active, oldValue.active { stepsOpen = false }
            if state.active, !oldValue.active { micMoved = nil }
            noteActivity(from: oldValue)
            if state.live != oldValue.live { noteLive(from: oldValue.live) }
        }
    }
    /// The line that says what moonwalk does.
    private var line = CalmLine()
    var activity: Activity? { line.shown }
    /// Words that may not be for moonwalk are with the planner: dots instead of the wave.
    private(set) var waitingDots = false
    private var lineTimer: Task<Void, Never>?

    private func noteActivity(from old: LauncherState) {
        // Without a goal the server does not know yet whether the words were for moonwalk.
        let known = state.goal != nil
        guard state.active, known || state.mic else { return stopLine() }
        if !old.active || state.goal != old.goal || !known && state.partial {
            stopLine()
            if known { line.begin(at: Date()) }
        }
        if known { showLine() }
        else if state.mic, !state.partial, !waitingDots, lineTimer == nil {
            lineTimer = later(0.8) { $0.waitingDots = true }
        }
    }

    private func showLine() {
        var next = line
        next.take(state.activity, at: Date())
        if next != line { line = next }
        guard line.waits else { return }
        lineTimer?.cancel()
        lineTimer = later(line.due.timeIntervalSinceNow) { $0.showLine() }
    }

    private func stopLine() {
        lineTimer?.cancel()
        lineTimer = nil
        if waitingDots { waitingDots = false }
        if line != CalmLine() { line = CalmLine() }
    }

    private func later(_ seconds: Double, _ run: @escaping @MainActor (IslandModel) -> Void) -> Task<Void, Never> {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(max(0, seconds)))
            guard !Task.isCancelled, let self else { return }
            run(self)
        }
    }

    /// The capsule says what the page does: until it runs and a moment after, while something is wrong or it is
    /// being changed, and once when it ends by itself.
    private(set) var liveBar = false
    private var liveTimer: Task<Void, Never>?
    var liveTitle: String { state.live.plan.title.isEmpty ? "Getting ready" : state.live.plan.title }
    var liveDetail: String {
        let live = state.live
        if !live.on { return "Ended: \(live.why ?? "")" }
        return live.changing ? "Changing it" : live.camera ? Self.cameraText : live.lost ? "Your hand is out of view" : live.plan.how
    }

    private func noteLive(from old: LiveState) {
        let live = state.live
        liveTimer?.cancel()
        let ends = old.on && !live.on
        if ends ? live.failed || ["stopped", "ended"].contains(live.why) : !live.on { return liveBar = false }
        if !old.on || ends || live.lost || live.changing { liveBar = true }
        guard liveBar, ends || live.ready && !live.lost && !live.changing else { return }
        liveTimer = later(2.2) { $0.liveBar = false }
    }

    /// The steps are shown below the current one.
    var stepsOpen = false { didSet { if !stepsOpen { keepsSteps = false } } }
    /// The user scrolled the open list before the parts had names: it stays with the steps.
    var keepsSteps = false
    /// How loud the microphone is, from the session, for the waveform.
    var levels = MicLevels()
    /// The glass in the panel, top-left points, as laid out.
    var glassFrame: CGRect?
    var text = ""
    var composing = false
    var micBlocked = !Permission.microphone.granted
    var notice: String?
    var snapped = false
    var focus = 0
    var talkHotkey: String?
    var typeHotkey: String?
    var artifact: ArtifactItem? {
        didSet {
            if let artifact, artifact.id != oldValue?.id, bubble == nil { show(reply: artifact.title, error: false, streaming: false) }
            guard artifact?.id != oldValue?.id else { return }
            artifactImages = []
            if let artifact, let loadArtifactImages {
                Task { @MainActor in
                    let images = await loadArtifactImages(artifact)
                    if self.artifact?.id == artifact.id { self.artifactImages = images }
                }
            }
        }
    }
    /// The pictures the artifact brings (a picture, a video's frame, a page), for the answer card.
    var artifactImages: [NSImage] = []
    /// Reads them; the chat knows how.
    var loadArtifactImages: ((ArtifactItem) async -> [NSImage])?
    /// Light or clear glass, for what is behind the island.
    var tone = GlassTone.dark
    /// The mean luminance behind the glass when it was last read.
    var backdropLuminance: Double?
    var latest: ChatMessage?
    var clock = Date()
    /// The reply on screen. It stays while the mic is on and the next task runs, until its time is up, it is closed,
    /// or the next reply replaces it.
    var bubble: ReplyBubble? { didSet { if bubble == nil { (hovering, placed) = (false, [:]) } } }
    /// The pointer is over the bubbles: they stay and show a close button.
    var hovering = false
    /// When move_mic moved the island. The few words that follow get no bubble: it would cover the new place.
    var micMoved: Date?
    private var bubbles = 0

    func addTurn(_ message: ChatMessage) {
        if message.role == .user { latest = nil }
        else if !message.text.isEmpty {
            latest = message
            show(reply: message.text, error: message.role == .error, streaming: false)
        }
    }

    /// A reply arrived or grew. Text that grows the bubble being written keeps it; other text starts a new one.
    func show(reply text: String, error: Bool, streaming: Bool) {
        if let micMoved, !error, text.count <= 40, micMoved.timeIntervalSinceNow > -5 { return }
        // The capsule has said it, and a card would cover the page.
        if state.live.on, !error, text.count <= 80, !isQuestion(text) { return }
        var text = text
        if error, text.lowercased().hasPrefix("error: ") { text = "Error: " + text.dropFirst(7) }
        if var b = bubble, b.streaming || b.text == text {
            (b.text, b.error, b.streaming) = (text, error, streaming)
            bubble = b
            return
        }
        bubbles += 1
        bubble = ReplyBubble(id: bubbles, text: text, error: error, streaming: streaming)
    }

    private func noteReply(from old: LauncherState) {
        if state.reply != old.reply, !state.reply.isEmpty {
            show(reply: state.reply, error: state.phase == .error, streaming: state.replyStreaming)
        } else if old.replyStreaming, !state.replyStreaming, bubble?.streaming == true {
            bubble?.streaming = false
        } else if state.phase == .error, old.phase != .error, state.reply.isEmpty, let detail = state.detail {
            show(reply: detail, error: true, streaming: false)
        }
        if state.replyAnchors != old.replyAnchors, bubble != nil { bubble?.anchors = state.replyAnchors }
        if state.replyChoices != bubble?.choices, bubble?.text == state.reply { bubble?.choices = state.replyChoices }
        if state.replyNotes != bubble?.notes, bubble?.text == state.reply { bubble?.notes = state.replyNotes }
        if state.replyAgents != bubble?.agents, bubble?.text == state.reply { bubble?.agents = state.replyAgents }
    }

    /// Points shown beside what they are about, by index, in global top-left points; Island lays them out.
    var placed: [Int: CGRect] = [:]
    /// The points that are not placed beside anything, with their index.
    var underMarkPoints: [(index: Int, text: String)] {
        points.enumerated().filter { placed[$0.offset] == nil }.map { ($0.offset, $0.element) }
    }
    /// What a new layout of the anchored bubbles depends on.
    var anchorLayout: String { "\(replyID) \(bubble?.text ?? "") \(bubble?.streaming == true) \(bubble?.anchors ?? [])" }

    var showsAnswer: Bool { bubble != nil }
    var lastReply: String? { bubble?.text }
    /// The reply as it is drawn: while it is being written, with its last signs closed.
    var shownText: String { bubble.map { $0.streaming ? finishingMarks($0.text) : $0.text } ?? "" }
    var shownBody: String { bubble.map { $0.streaming ? finishingMarks($0.body) : $0.body } ?? "" }
    var points: [String] { replyPoints(shownBody) }
    /// The points that can stand beside what they are about.
    var shownPoints: [String] { Array(points.prefix(3)) }
    /// What restarts the bubble's timer: a new reply, the end of its writing, the pointer leaving it.
    var bubbleTimer: String { "\(replyID) \(bubble?.streaming == true) \(bubble?.choices ?? []) \(hovering)" }
    func closeBubble() { bubble = nil; latest = nil; artifact = nil }
    func dismiss() { closeBubble(); state.clearFinished() }

    var handoffText: String? {
        guard let text = state.handoffNotice, let at = state.handoffAt, clock.timeIntervalSince(at) < 4 else { return nil }
        return text
    }
    var droppedHintText: String? {
        guard let dropped = state.dropped else { return nil }
        return dropped.reason == "too_quiet" ? "Too quiet. Speak a bit louder" : "Didn't catch that. Try again"
    }
    var statusText: String {
        if let notice { return notice }
        if let v = state.voiceSetup { return v.done ? "I know your voice now" : v.failed ?? "Learning your voice" }
        if state.micStarting { return "Starting" }
        if let handoffText { return handoffText }
        if let droppedHintText { return droppedHintText }
        if state.phase == .error { return "Error" }
        if state.mic {
            // Words show only once they are taken as an instruction.
            if !state.transcript.isEmpty { return state.transcript }
            return state.active && state.goal == nil ? "Thinking" : state.partial ? "Hearing you" : "Listening"
        }
        if state.phase == .waiting { return "Waiting for you" }
        if state.active { return state.goal ?? state.detail ?? "Working" }
        if state.status == .connecting { return "Connecting" }
        if state.status == .takeover { return "Stopped" }
        if state.screenWaits { return "macOS still asks about your screen. Choose Allow there." }
        return "Ready"
    }
    var idle: Bool {
        notice == nil && handoffText == nil && state.dropped == nil && !microphoneBusy && !state.active
            && !composing && state.phase != .error && state.status == .connected
    }
    var microphoneBusy: Bool { state.mic || state.micStarting }
    var approvalText: String { state.confirm.map { "Allow moonwalk to " + $0 + "?" } ?? "" }
    var composerHeight: CGFloat {
        // The field's width in the typing capsule: its padding (20 and 10), the send button and the gap to it.
        let width = Look.working.width - 20 - 10 - Look.disc - Look.space(2) - 1
        let rect = ((text.isEmpty ? " " : text) as NSString).boundingRect(with: CGSize(width: width, height: 1000),
                       options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: NSFont.systemFont(ofSize: 15)])
        return min(80, max(20, ceil(rect.height)))
    }
    var canSubmit: Bool { !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    var submitButtonTitle: String { state.active ? "Queue" : "Send" }
    var composerPlaceholder: String { state.active ? "Add another task…" : "Tell moonwalk what to do…" }
    var micValue: String {
        if micBlocked { return "Blocked. Microphone permission required" }
        if state.micStarting { return "Starting" }
        return state.mic ? "On" : "Off"
    }
    var replyID: String { bubble.map { "\($0.id)" } ?? "" }
    /// About 14 characters a second, 5 s to 30 s.
    var replyDuration: Double { min(30, max(5, Double((lastReply ?? "").count) / 14)) }
    func expireReply(_ id: String) {
        guard id == replyID, !hovering else { return }
        closeBubble()
    }
    func outsideClick(_ point: CGPoint, size: CGSize) -> Bool {
        guard composing, !contains(point, size: size) else { return false }
        composing = false
        return true
    }

    // Coordinates start at the top left of the panel. Only the glass takes clicks; the rest of the panel passes them on.
    func contains(_ point: CGPoint, size: CGSize) -> Bool {
        let glass = glassFrame ?? CGRect(x: (size.width - glassWidth) / 2, y: glassMargin, width: glassWidth, height: Look.ready.height)
        let r = min(glassRadius, glass.height / 2, glass.width / 2)
        return NSBezierPath(roundedRect: glass, xRadius: r, yRadius: r).contains(point)
    }
}

struct IslandActions {
    var send: (String) -> Void = { _ in }
    var stop: () -> Void = {}
    var mic: () -> Void = {}
    var decide: (Bool, Bool) -> Void = { _, _ in }
    var closeVoiceSetup: () -> Void = {}
    var compose: () -> Void = {}
    var copy: (String) -> Void = {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString($0, forType: .string)
    }
    var link: (URL) -> Void = { openOutside($0) }
    var escape: () -> Void = {}
    var drag: (Bool) -> Void = { _ in }
    var resized: (CGSize) -> Void = { _ in }
    var settings: (() -> Void)?
    var telemetry: (() -> Void)?
    var tasks: (() -> Void)?
    var chat: ((String?) -> Void)?
    /// Opens the Memory page on a note, with true for typing.
    var memory: (Int?, Bool) -> Void = { _, _ in }
    var anchorsChanged: () -> Void = {}
}

struct MicPress {
    private var origin: CGPoint?
    private(set) var dragging = false
    mutating func down(_ point: CGPoint) { origin = point; dragging = false }
    mutating func move(_ point: CGPoint) -> Bool {
        guard let origin else { return false }
        if hypot(point.x - origin.x, point.y - origin.y) >= 3 { dragging = true }
        return dragging
    }
    mutating func up() -> Bool {
        let clicked = origin != nil && !dragging
        origin = nil
        dragging = false
        return clicked
    }
}

final class MicButton: NSControl {
    var clicked: () -> Void = {}
    var dragged: (Bool) -> Void = { _ in }
    var press = MicPress()
    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { press.down(NSEvent.mouseLocation) }
    override func mouseDragged(with event: NSEvent) {
        if press.move(NSEvent.mouseLocation) { dragged(false) }
    }
    override func mouseUp(with event: NSEvent) {
        let dragging = press.dragging
        let click = press.up()
        if dragging { dragged(true) }
        else if click, bounds.contains(convert(event.locationInWindow, from: nil)) { clicked() }
    }
    override func accessibilityPerformPress() -> Bool { clicked(); return true }
}

struct MicControl: NSViewRepresentable {
    let value: String
    let clicked: () -> Void
    let dragged: (Bool) -> Void
    func makeNSView(context: Context) -> MicButton {
        let button = MicButton()
        button.setAccessibilityElement(true)
        button.setAccessibilityRole(.button)
        button.setAccessibilityLabel("Microphone")
        button.toolTip = "Talk (click, or hold Right Option)"
        return button
    }
    func updateNSView(_ button: MicButton, context: Context) {
        button.clicked = clicked
        button.dragged = dragged
        button.setAccessibilityValue(value)
    }
}

struct IslandView: View {
    @Bindable var model: IslandModel
    let actions: IslandActions

    var body: some View {
        GlassPiece(model: model, actions: actions)
            .padding(glassMargin)
            .fixedSize()
            .contextMenu {
                Button("Type…", action: actions.compose)
                if let tasks = actions.tasks { Button("Tasks…", action: tasks) }
                Button("Memory…") { actions.memory(nil, false) }
                if let open = actions.telemetry { Button(agentsAndUsageTitle, action: open) }
                if let chat = actions.chat { Button("Chat…") { chat(nil) } }
                if let settings = actions.settings { Button("Settings…", action: settings) }
            }
            .task(id: model.bubbleTimer) {
                guard model.showsAnswer, model.bubble?.streaming == false, model.bubble?.choices.isEmpty == true, !model.hovering else { return }
                let id = model.replyID
                do { try await Task.sleep(for: .seconds(model.replyDuration)) } catch { return }
                model.expireReply(id)
            }
            .onExitCommand(perform: actions.escape)
            .onGeometryChange(for: CGSize.self) { $0.size } action: { actions.resized($0) }
            .onChange(of: model.anchorLayout) { actions.anchorsChanged() }
            // In a panel that is still larger, while a shape shrinks, the glass stays at the top and does not jump.
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .coordinateSpace(.named(islandSpace))
    }
}

let islandSpace = "island"

/// Takes a click although the panel is not key or the app is not active, as MicButton does: SwiftUI's buttons drop
/// that first click.
final class ClickTarget: NSView {
    var action: () -> Void = {}
    private var pressed: CGPoint?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { pressed = onScreen(event) }
    /// The glass may move the control between the two: a pointer that stayed where it was still clicks.
    override func mouseUp(with event: NSEvent) {
        defer { pressed = nil }
        guard let pressed, let p = onScreen(event) else { return }
        if bounds.contains(convert(event.locationInWindow, from: nil)) || hypot(p.x - pressed.x, p.y - pressed.y) < 4 { action() }
    }
    private func onScreen(_ event: NSEvent) -> CGPoint? { (event.window ?? window)?.convertPoint(toScreen: event.locationInWindow) }
    override func accessibilityPerformPress() -> Bool { action(); return true }
    /// A card's click area lies over its text: the text below it scrolls.
    override func scrollWheel(with event: NSEvent) {
        func scroller(_ v: NSView) -> NSScrollView? {
            if let s = v as? NSScrollView { return s.bounds.contains(s.convert(event.locationInWindow, from: nil)) ? s : nil }
            return v.subviews.lazy.compactMap(scroller).first
        }
        if let s = window?.contentView.flatMap(scroller) { s.scrollWheel(with: event) } else { super.scrollWheel(with: event) }
    }
}

private struct FirstClick: NSViewRepresentable {
    let label: String
    let hint: String?
    let action: () -> Void
    func makeNSView(context: Context) -> ClickTarget {
        let view = ClickTarget()
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.button)
        return view
    }
    func updateNSView(_ view: ClickTarget, context: Context) {
        view.action = action
        view.setAccessibilityLabel(label)
        view.setAccessibilityHelp(hint)
    }
}

extension View {
    /// A control that acts on the first click in the island, with `label` for accessibility.
    func firstClick(_ label: String, hint: String? = nil, action: @escaping () -> Void) -> some View {
        overlay(FirstClick(label: label, hint: hint, action: action))
    }
}

/// Keyboard focus is recorded before AppKit tells anyone else, so no AX query slips in between.
final class LauncherPanel: NSPanel {
    /// Only while the text field is open: else AppKit makes the panel key at launch, and keys meant for the
    /// frontmost app would be refused as going to this one.
    var wantsKey = false
    override var canBecomeKey: Bool { wantsKey }
    override func becomeKey() {
        launcherFocused.store(true, ordering: .sequentiallyConsistent); islandFocused.store(true, ordering: .sequentiallyConsistent)
        super.becomeKey()
    }
    override func resignKey() {
        super.resignKey()
        launcherFocused.store(false, ordering: .sequentiallyConsistent); islandFocused.store(false, ordering: .sequentiallyConsistent)
    }
}

/// Takes the first click although the app is not active.
final class IslandHost: NSHostingView<IslandView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? {
        // `point` is in the superview's coordinates, which start at the bottom.
        let local = convert(point, from: superview)
        let p = CGPoint(x: local.x, y: isFlipped ? local.y : bounds.height - local.y)
        let hit = control(at: local, in: self)
        if rootView.model.choosing { return hit }  // beside the buttons a click goes to what is below
        if rootView.model.contains(p, size: bounds.size) { return hit ?? super.hitTest(point) ?? self }
        // `contains` is about where the glass will be: a button still on its way there is clicked where it is drawn.
        return hit.flatMap { $0.bounds.height < Look.working.height ? $0 : nil }
    }
    /// The smallest visible control at `p`: a button wins over the card it lies on. SwiftUI's own hit test leaves a
    /// control out for the first 0.2 s of its fade.
    private func control(at p: NSPoint, in view: NSView, alpha: CGFloat = 1) -> NSView? {
        let alpha = alpha * view.alphaValue
        guard !view.isHidden, alpha > 0.01 else { return nil }
        if view is ClickTarget || view is MicButton { return view.bounds.contains(view.convert(p, from: self)) ? view : nil }
        return view.subviews.compactMap { control(at: p, in: $0, alpha: alpha) }
            .min { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }
    }
}

/// Floating panel with the agent's status, the text field, the microphone and the confirmation buttons. The session's
/// video leaves it out; the user's screenshots include it.
@MainActor public final class Island {
    let model = IslandModel()
    let panel = LauncherPanel(contentRect: CGRect(x: 0, y: 0, width: 10, height: 10), styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: false)
    public var session: Session? { didSet { attach() } }
    public var onMic: (() -> Void)?
    public var onMicPermission: (() -> Void)?
    public var onSettings: (() -> Void)?
    public var onTelemetry: (() -> Void)?
    public var onTasks: (() -> Void)?
    public var onChat: ((String?) -> Void)?
    public var onMemory: ((Int?, Bool) -> Void)?
    /// Called with the old and the new state.
    public var onChange: ((LauncherState, LauncherState) -> Void)?
    var drag: (mouse: CGPoint, origin: CGPoint)?
    var clearDropped: DispatchWorkItem?
    var lastDroppedSeq = 0
    var placed = false
    /// The delayed shrink is due: applySize takes the smaller size instead of waiting again.
    var shrinkDue = false
    /// The panel's top centre where the user put it; growing near an edge moves the panel, not this.
    var home: CGPoint?
    /// The movement to a new place, and that place while it goes on.
    private var moving: Task<Void, Never>?
    private var movingTo: CGPoint?
    /// Latest content size from SwiftUI, applied on the next run loop turn.
    var pendingSize: CGSize?
    /// The smaller size, applied once the shape has settled.
    var shrinkLater: DispatchWorkItem?
    private var sampling: Task<Void, Never>?
    private var following: Task<Void, Never>?
    /// What the island's buttons do.
    private(set) var actions = IslandActions()
    /// Where the user left it, kept between launches.
    let defaults: UserDefaults?
    private var mouseMonitor: Any?
    private var screens: Any?
    private var localMouseMonitor: Any?

    public init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
        var a = IslandActions()
        a.send = { [weak self] in self?.submit($0) }
        a.stop = { [weak self] in
            guard let self else { return }
            if self.model.state.active || self.model.state.live.on { self.session?.stop() } else if self.model.state.mic { self.toggleMic() }
        }
        a.mic = { [weak self] in
            guard let self else { return }
            if self.model.state.live.on { self.session?.stop() } else { self.toggleMic() }
        }
        a.decide = { [weak self] in self?.session?.decide($0, always: $1); self?.handBack() }
        a.closeVoiceSetup = { [weak self] in self?.session?.closeVoiceSetup() }
        a.compose = { [weak self] in self?.compose() }
        a.escape = { [weak self] in self?.escape() }
        a.drag = { [weak self] in self?.dragged(ended: $0) }
        a.resized = { [weak self] in self?.resize($0) }
        a.settings = { [weak self] in self?.onSettings?() }
        a.telemetry = { [weak self] in self?.onTelemetry?() }
        a.tasks = { [weak self] in self?.onTasks?() }
        a.chat = { [weak self] in self?.onChat?($0) }
        a.memory = { [weak self] in self?.onMemory?($0, $1) }
        a.anchorsChanged = { [weak self] in self?.layoutAnchors() }
        actions = a
        let host = IslandHost(rootView: IslandView(model: model, actions: a))
        host.sizingOptions = []
        panel.contentView = host
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.acceptsMouseMovedEvents = true
        panel.animationBehavior = .none
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        screens = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil,
                                                         queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { if self?.placed == true { self?.place() } }
        }
        mouseMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            MainActor.assumeIsolated { self?.pointerEvent(event) }
        }
        localMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged, .leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self] event in
            self?.pointerEvent(event)
            return event
        }
        // Another app taking focus does not make the panel resign key, so treat its activation as losing focus.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            if app?.processIdentifier != getpid() { launcherFocused.store(false, ordering: .sequentiallyConsistent); islandFocused.store(false, ordering: .sequentiallyConsistent) }
            MainActor.assumeIsolated { self?.sampleBackdrop() }
        }
        let c = NotificationCenter.default
        // A menu of this app opening or closing changes what pictures show, as a window does.
        for n in [NSWindow.didMoveNotification, NSWindow.didResizeNotification, NSWindow.didChangeOcclusionStateNotification,
                  NSMenu.didBeginTrackingNotification, NSMenu.didEndTrackingNotification] {
            c.addObserver(forName: n, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.report() } }
        }
        // Any window of this app with focus (see launcherFocused).
        c.addObserver(forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main) { note in
            launcherFocused.store(true, ordering: .sequentiallyConsistent)
            log("keyboard focus: \(note.object.map { String(describing: type(of: $0)) } ?? "?")")
        }
        c.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { launcherFocused.store(NSApp.keyWindow != nil, ordering: .sequentiallyConsistent) }
        }
    }

    isolated deinit {
        if let mouseMonitor { NSEvent.removeMonitor(mouseMonitor) }
        if let localMouseMonitor { NSEvent.removeMonitor(localMouseMonitor) }
        if let screens { NotificationCenter.default.removeObserver(screens) }
    }

    private func pointerEvent(_ event: NSEvent) {
        if [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(event.type) {
            let point = CGPoint(x: NSEvent.mouseLocation.x - panel.frame.minX, y: panel.frame.maxY - NSEvent.mouseLocation.y)
            if model.outsideClick(point, size: panel.frame.size) { handBack() }
        }
        updatePointer()
    }

    private func updatePointer() {
        let p = panel.convertPoint(fromScreen: NSEvent.mouseLocation)
        let hit = panel.contentView?.hitTest(p) != nil
        if model.choosing {  // SwiftUI hears nothing of the pointer while its events go to what is below
            let over = model.contains(CGPoint(x: p.x, y: panel.frame.height - p.y), size: panel.frame.size)
            if over != model.hovering { model.hovering = over }
        }
        panel.ignoresMouseEvents = clicksPassThrough || !hit && drag == nil
    }

    /// The controls move for a while after the glass gets a new size, also under a pointer that rests.
    private func followPointer() {
        following?.cancel()
        following = Task { @MainActor [weak self] in
            for _ in 0..<50 where !Task.isCancelled {
                self?.updatePointer()
                try? await Task.sleep(for: .milliseconds(15))
            }
        }
    }

    public func setHotkeys(talk: String?, type: String?) {
        model.talkHotkey = talk
        model.typeHotkey = type
    }

    private func attach() {
        let fresh = session
        fresh?.onState = { [weak self] s in
            DispatchQueue.main.async { MainActor.assumeIsolated { if let self, self.session === fresh { self.update(s) } } }
        }
        fresh?.onMoveMic = { [weak self] in self?.move($0, displays: $1) ?? .failed("the mic is not shown") }
        report()
    }

    func update(_ s: LauncherState) {
        let old = model.state, oldGlass = model.glassState
        model.state = s
        if model.glassState != oldGlass { sampleBackdrop() }
        if s.active && !old.active { model.artifact = nil }
        if s.handoffAt != old.handoffAt {
            model.clock = Date()
            DispatchQueue.main.asyncAfter(deadline: .now() + 4.05) { [weak self] in self?.model.clock = Date() }
        }
        if s.confirm != nil || s.voiceSetup != nil, !panel.isVisible { panel.orderFrontRegardless() }

        if let dropped = s.dropped, dropped.seq != lastDroppedSeq {
            lastDroppedSeq = dropped.seq
            clearDropped?.cancel()
            let seq = dropped.seq
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.model.state.dropped?.seq == seq else { return }
                self.model.state.dropped = nil
            }
            clearDropped = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
        } else if s.dropped == nil {
            clearDropped?.cancel()
            clearDropped = nil
        }
        onChange?(old, s)
    }

    private func clearText() {
        model.dismiss()
    }

    private var screenFrame: CGRect {
        (panel.screen ?? NSScreen.screens.first)?.frame ?? .zero
    }

    private var visible: CGRect {
        (panel.screen ?? NSScreen.screens.first)?.visibleFrame ?? .zero
    }

    /// At the saved place when its display is connected, else at the first place on the main display.
    private func place() {
        guard let screen = NSScreen.screens.first else { return }
        var frame = islandInitialFrame(size: panel.frame.size, visible: screen.visibleFrame, screen: screen.frame,
                                       safeTop: screen.safeAreaInsets.top)
        home = CGPoint(x: frame.midX, y: frame.maxY)
        if let saved = defaults?.array(forKey: "islandTopMark") as? [Double], saved.count == 2 {
            let top = CGPoint(x: saved[0], y: saved[1])
            if let i = islandScreen(top, frames: NSScreen.screens.map(\.frame)) {
                let target = NSScreen.screens[i]
                frame = resizedFrame(top, to: frame.size, visible: target.visibleFrame, screen: target.frame)
                home = top
            }
        }
        panel.setFrame(frame, display: false)
    }

    /// Resizing the window inside SwiftUI's layout pass leaves the material and the content at different sizes, so the
    /// size is applied after it, once per run loop turn.
    private func resize(_ size: CGSize) {
        let scheduled = pendingSize != nil
        pendingSize = size
        followPointer()
        if !scheduled { DispatchQueue.main.async { [weak self] in self?.applySize() } }
    }

    func applySize() {
        guard let size = pendingSize else { return }
        pendingSize = nil
        // The newest size decides a shrink that still waits: back at the panel's size, nothing is to shrink any more.
        guard var target = islandTargetSize(size, current: panel.frame.size) else {
            shrinkLater?.cancel()
            return
        }
        // A shrinking shape springs from the old size: keep the room until it has settled.
        var glass: CGRect?
        if placed, !shrinkDue, target.width < panel.frame.width || target.height < panel.frame.height {
            let later = target
            shrinkLater?.cancel()
            let work = DispatchWorkItem { [weak self] in
                guard let self, self.pendingSize == nil else { return }
                (self.shrinkDue, self.pendingSize) = (true, later)
                self.applySize()
            }
            shrinkLater = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
            target = CGSize(width: max(target.width, panel.frame.width), height: max(target.height, panel.frame.height))
            // The smaller glass, at the panel's top, is what stays on the screen meanwhile.
            glass = topGlass(in: target, glassOf: later)
            guard target != panel.frame.size else { return }
        } else if placed {
            shrinkLater?.cancel()
        }
        shrinkDue = false
        let frame = placed ? resizedFrame(home ?? CGPoint(x: panel.frame.midX, y: panel.frame.maxY), to: target, visible: visible,
                                          screen: screenFrame, glass: glass) : CGRect(origin: .zero, size: target)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0
            ctx.allowsImplicitAnimation = false
            panel.setFrame(frame, display: true)
            panel.contentView?.frame = NSRect(origin: .zero, size: frame.size)
        }
        panel.invalidateShadow()
        if !placed { place() }
        updatePointer()
        placed = true
        report()
        sampleBackdrop(resized: true)
    }

    /// Puts the mic where `move` says, as if the user had dragged it there.
    func move(_ move: MicMove, displays: [DisplayInfo]) -> Ended {
        guard panel.isVisible, let top = movingTo ?? home else { return .failed("the mic is not shown") }
        guard drag == nil else { return .failed("the user is dragging the mic") }
        let h = NSScreen.screens.first?.frame.height ?? 0
        let frames = displays.map { topLeft($0.bounds, primaryHeight: h) }
        guard let now = islandScreen(top, frames: frames) else { return .failed("the mic is on no display") }
        var target: DisplayInfo? = displays[now]
        if let which = move.display { target = resolveDisplay(which, displays: displays, current: displays[now].id) }
        else if move.position.contains("home") { target = displays.first { $0.main } }
        guard let target else {
            return .failed("no display matches \"\(move.display ?? "")\"; connected: \(displays.map(\.name).joined(separator: ", "))")
        }
        func area(_ d: DisplayInfo) -> CGRect { micArea(topLeft(d.visible ?? d.bounds, primaryHeight: h), screen: topLeft(d.bounds, primaryHeight: h)) }
        let visible = area(target), screen = topLeft(target.bounds, primaryHeight: h)
        var move = move
        if move.position.contains("home") { move.position = ["top", "center"] }
        let end = movedTop(top, move, from: area(displays[now]), to: visible, screen: screen)
        guard hypot(end.x - top.x, end.y - top.y) > 8 else { return .failed("the mic is there already, nothing moved") }
        defaults?.set([end.x, end.y], forKey: "islandTopMark")
        if model.bubble?.choices.isEmpty == true { model.closeBubble() }
        model.micMoved = Date()
        glide(to: end, visible: visible, screen: screen, jump: target.id != displays[now].id)
        let spot = micSpot(end, visible: visible)
        return .ok("your mic is now on \(target.name)" + (spot.isEmpty ? "" : ", " + spot))
    }

    /// Moves `home` there in 0.25 s, so that a change of size on the way fits in.
    private func glide(to end: CGPoint, visible: CGRect, screen: CGRect, jump: Bool) {
        moving?.cancel()
        movingTo = end
        let start = home ?? end, began = CACurrentMediaTime()
        let time = jump || NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 0.25
        moving = Task { @MainActor [weak self] in
            while !Task.isCancelled, let self {
                let t = time == 0 ? 1 : min(1, (CACurrentMediaTime() - began) / time), s = t * t * (3 - 2 * t)
                self.home = CGPoint(x: start.x + (end.x - start.x) * s, y: start.y + (end.y - start.y) * s)
                self.panel.setFrameOrigin(resizedFrame(self.home!, to: self.panel.frame.size, visible: visible, screen: screen).origin)
                if t == 1 { self.movingTo = nil; self.report(); return self.sampleBackdrop() }
                try? await Task.sleep(for: .milliseconds(8))
            }
        }
    }

    /// The gesture only says that the mouse moved; positions come from the screen, as the window moves under the gesture.
    private func dragged(ended: Bool) {
        let mouse = NSEvent.mouseLocation
        moving?.cancel()
        movingTo = nil
        let d = drag ?? (mouse, panel.frame.origin)
        drag = ended ? nil : d
        let target = NSScreen.screens.first { $0.frame.contains(mouse) }
        let v = target?.visibleFrame ?? visible
        let raw = CGPoint(x: d.origin.x + mouse.x - d.mouse.x, y: d.origin.y + mouse.y - d.mouse.y)
        let glass = model.glassFrame.map { CGRect(x: $0.minX, y: panel.frame.height - $0.maxY, width: $0.width, height: $0.height) }
        let (origin, snapped) = snapOrigin(raw, size: panel.frame.size, visible: v, screen: target?.frame ?? screenFrame, glass: glass)
        if snapped && !model.snapped { NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now) }
        model.snapped = snapped && !ended
        panel.setFrameOrigin(origin)
        home = CGPoint(x: panel.frame.midX, y: panel.frame.maxY)
        if ended {
            defaults?.set([panel.frame.midX, panel.frame.maxY], forKey: "islandTopMark")
            sampleBackdrop()
        }
    }

    private func toggleMic() {
        if model.composing { model.composing = false; handBack() }
        if model.micBlocked {
            if let onMicPermission { onMicPermission() }
            else { openOutside(Permission.microphone.settingsURL) }
            return
        }
        if let onMic { onMic() } else { session?.toggleMic() }
        if islandFocused.load(ordering: .sequentiallyConsistent) { handBack() }
    }

    /// Reads how bright the page under the glass is, once the panel has its size, and sets the glass's tone for it.
    /// Only on a change of state, place or front app: never on a timer.
    /// `resized`: at once, for the area the new glass will cover, so a card that appears gets its own page's tone
    /// before the shape has grown, not the small bar's.
    func sampleBackdrop(resized: Bool = false) {
        sampling?.cancel()
        sampling = Task { @MainActor [weak self] in
            if !resized { try? await Task.sleep(for: .milliseconds(150)) }
            guard let self, !Task.isCancelled, self.panel.isVisible else { return }
            let size = self.panel.frame.size
            guard let g = resized ? CGRect(origin: .zero, size: size).insetBy(dx: glassMargin, dy: glassMargin) : self.model.glassFrame,
                  g.width > 0, g.height > 0 else { return }
            let h = NSScreen.screens.first?.frame.height ?? 0
            let rect = CGRect(x: self.panel.frame.minX + g.minX, y: h - self.panel.frame.maxY + g.minY, width: g.width, height: g.height)
            if let l = await backdropLuminance(rect), !Task.isCancelled { self.model.noteBackdrop(l) }
        }
    }

    /// Shows the island without taking keyboard focus.
    public func show() {
        sampleBackdrop()
        panel.orderFrontRegardless()
        updatePointer()
        report()
    }

    /// Opens the text field and gives it keyboard focus.
    public func compose() {
        model.composing = true
        model.focus += 1
        panel.wantsKey = true
        panel.ignoresMouseEvents = false
        panel.makeKeyAndOrderFront(nil)
        // becomeKey is not called again when AppKit still counts the panel as key.
        launcherFocused.store(true, ordering: .sequentiallyConsistent); islandFocused.store(true, ordering: .sequentiallyConsistent)
        report()
    }

    public func hide() {
        model.composing = false
        panel.wantsKey = false
        panel.orderOut(nil)
        launcherFocused.store(false, ordering: .sequentiallyConsistent); islandFocused.store(false, ordering: .sequentiallyConsistent)
        report()
    }

    /// Hides the panel when it is on screen and has keyboard focus, else shows it. AppKit keeps reporting the panel
    /// as key (and this app as active) after another app activates, so focus comes from islandFocused, which
    /// becomeKey sets and another app's activation clears.
    public func toggle() {
        let focused = islandFocused.load(ordering: .sequentiallyConsistent)
        log("launcher toggle: visible \(panel.isVisible) focused \(focused) -> \(panel.isVisible && focused ? "hide" : "show")")
        if panel.isVisible && focused { return hide() }
        compose()
    }

    private func escape() {
        if model.composing { model.composing = false; handBack(); return }
        if model.state.active {
            session?.stop()
            if model.composing {
                model.composing = false
                handBack()
            }
            return
        }
        clearText()
        model.composing = false
        handBack()
    }

    func submit(_ text: String) {
        guard let session else { return }
        session.sendText(text)
        model.composing = false
        handBack()
    }

    /// Hands keyboard focus back to the frontmost app, so the agent's keys go there and not to the panel.
    func handBack() {
        // With the settings window open this app is active itself; hiding it brings back the app before it.
        if NSApp.isActive {
            NSApp.hide(nil)
            NSApp.unhideWithoutActivation()
        }
        panel.wantsKey = false
        // Ordering out is how a non-activating panel gives up key. Ordered back in the same turn with window
        // animation off (animationBehavior), it does not fade out and in.
        panel.orderOut(nil)
        launcherFocused.store(false, ordering: .sequentiallyConsistent); islandFocused.store(false, ordering: .sequentiallyConsistent)
        panel.orderFrontRegardless()
        report()
    }

    func report() {
        let h = NSScreen.screens.first?.frame.height ?? 0
        var frames = NSApp.windows.filter { $0 !== panel && $0.isVisible && !$0.ignoresMouseEvents && $0.frame.width > 1 }.map(\.frame)
        if panel.isVisible {
            let g = model.glassFrame ?? CGRect(x: (panel.frame.width - Look.ready.width) / 2, y: glassMargin, width: Look.ready.width, height: Look.ready.height)
            frames.append(CGRect(x: panel.frame.minX + g.minX, y: panel.frame.maxY - g.maxY, width: g.width, height: g.height))
        }
        var mic: WindowEntry?
        if panel.isVisible, let home, let i = islandScreen(home, frames: NSScreen.screens.map(\.frame)),
           let id = NSScreen.screens[i].deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
            let spot = micSpot(home, visible: micArea(NSScreen.screens[i].visibleFrame, screen: NSScreen.screens[i].frame))
            mic = WindowEntry(app: "moonwalk", title: "your floating mic" + (spot.isEmpty ? "" : ", " + spot), display: id.uint32Value)
        }
        // Bubbles beside what they describe take no clicks; the file drop tile still keeps off them.
        session?.setOwnFrames(frames.map { topLeft($0, primaryHeight: h) } + model.placed.values, mic: mic)
    }

    /// Floating panels for the points placed beside what they are about, by index.
    private var anchorPanels: [Int: NSPanel] = [:]

    /// Places each shown point that has an anchor beside it, or inside its window, and shows the rest under the mark.
    func layoutAnchors() {
        var placed: [Int: CGRect] = [:]
        let h = NSScreen.screens.first?.frame.height ?? 0
        if let b = model.bubble {
            var taken = [topLeft(panel.frame, primaryHeight: h)]
            for (i, point) in model.shownPoints.enumerated() where i < b.anchors.count {
                let a = b.anchors[i]
                guard let t = a.target, let w = a.window, let d = a.display else { continue }
                let size = anchoredBubbleSize(point, streaming: b.streaming && i == model.shownPoints.count - 1)
                guard let f = anchoredFrame(size: size, target: t, window: w, display: d, front: a.front, behind: a.behind,
                                            obstacles: a.obstacles, targets: b.anchors.compactMap(\.target), taken: taken) else { continue }
                placed[i] = f
                taken.append(f)
            }
        }
        for (i, p) in anchorPanels where placed[i] == nil {
            p.orderOut(nil)
            anchorPanels[i] = nil
        }
        let m = anchoredBubbleMargin
        for (i, f) in placed {
            let view = AnchoredBubble(text: model.shownPoints[i], streaming: model.bubble?.streaming == true && i == model.shownPoints.count - 1,
                                      tone: anchorTones[i] ?? model.tone)
            let frame = CGRect(x: f.minX - m, y: h - f.maxY - m, width: f.width + 2 * m, height: f.height + 2 * m)
            if let p = anchorPanels[i] {
                (p.contentView as? NSHostingView<AnchoredBubble>)?.rootView = view
                p.setFrame(frame, display: true)
            } else {
                let p = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
                (p.isOpaque, p.backgroundColor, p.hasShadow, p.level) = (false, .clear, false, .floating)
                p.ignoresMouseEvents = true
                p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
                p.contentView = NSHostingView(rootView: view)
                p.orderFrontRegardless()
                anchorPanels[i] = p
            }
        }
        model.placed = placed
        report()
        // Each bubble's tone from the page where it sits.
        for (i, f) in placed {
            Task { @MainActor [weak self] in
                guard let l = await backdropLuminance(f), let self, let p = self.anchorPanels[i],
                      let host = p.contentView as? NSHostingView<AnchoredBubble> else { return }
                let tone = Look.tone(luminance: l, previous: self.anchorTones[i] ?? .dark)
                self.anchorTones[i] = tone
                if host.rootView.tone != tone { host.rootView.tone = tone }
            }
        }
    }
    /// The tone of each placed bubble, by index.
    private var anchorTones: [Int: GlassTone] = [:]
}

/// Global hotkeys through Carbon, which needs no permission and keeps the keys from the frontmost app.
@MainActor public final class Hotkeys {
    private var actions: [UInt32: () -> Void] = [:]
    private var refs: [EventHotKeyRef] = []
    private var installed = false

    public init() {}

    /// Registers the first of `candidates` that no other app and no macOS shortcut uses. Returns the keys it got, nil
    /// when every candidate is taken.
    @discardableResult public func register(_ candidates: [String], name: String, _ action: @escaping () -> Void) -> String? {
        install()
        let symbolic = Set(readSymbolicHotkeys().compactMap { $0["keys"] as? [String] })
        for keys in candidates {
            guard let (code, mods) = parseHotkey(keys) else { continue }
            if symbolic.contains(hotkeyKeys(code: Int(code), modifiers: carbonModifiers(Int(mods))) ?? []) {
                log("\(name) hotkey \(keys) is a macOS shortcut, trying the next")
                continue
            }
            let number = UInt32(actions.count + 1)
            var ref: EventHotKeyRef?
            // Exclusive: fails with eventHotKeyExistsErr when another app registered the same keys.
            let err = RegisterEventHotKey(code, mods, EventHotKeyID(signature: OSType(postedMarker), id: number), GetApplicationEventTarget(),
                                          OptionBits(kEventHotKeyExclusive), &ref)
            guard err == noErr, let ref else {
                log("\(name) hotkey \(keys) is taken by another app (error \(err)), trying the next")
                continue
            }
            log("\(name) hotkey \(keys)")
            if let k = hotkeyKeys(code: Int(code), modifiers: carbonModifiers(Int(mods))) { registeredHotkeys.withLock { _ = $0.insert(k) } }
            actions[number] = { log("\(name) hotkey pressed"); action() }
            refs.append(ref)
            return keys
        }
        return nil
    }

    private func install() {
        guard !installed else { return }
        installed = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, ctx in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &id)
            let me = Unmanaged<Hotkeys>.fromOpaque(ctx!).takeUnretainedValue()
            let number = id.id
            MainActor.assumeIsolated { me.actions[number]?() }
            return noErr
        }, 1, &spec, Unmanaged.passRetained(self).toOpaque(), nil)
    }
}

/// "ctrl+option+space" as "Control + Option + Space".
func hotkeyLabel(_ keys: String) -> String {
    let names = ["ctrl": "Control", "control": "Control", "option": "Option", "alt": "Option", "opt": "Option",
                 "shift": "Shift", "cmd": "Command", "command": "Command"]
    return keys.split(separator: "+").map { k in names[String(k)] ?? (k.count == 1 ? k.uppercased() : k.capitalized) }.joined(separator: " + ")
}

/// Key equivalent and modifiers that show `keys` in a menu.
func menuKey(_ keys: String) -> (String, NSEvent.ModifierFlags) {
    var flags: NSEvent.ModifierFlags = []
    var key = ""
    for k in keys.split(separator: "+").map(String.init) {
        switch k {
        case "ctrl", "control": flags.insert(.control)
        case "option", "alt", "opt": flags.insert(.option)
        case "shift": flags.insert(.shift)
        case "cmd", "command": flags.insert(.command)
        case "space": key = " "
        default: key = k
        }
    }
    return (key, flags)
}
