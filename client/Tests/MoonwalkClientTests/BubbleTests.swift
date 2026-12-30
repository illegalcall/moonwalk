import AppKit
import SwiftUI
import Testing
@testable import MoonwalkClient

@MainActor private func connected() -> IslandModel {
    let m = IslandModel()
    m.state.status = .connected
    m.micBlocked = false
    return m
}

@MainActor @Test func aReplyShowsWithTheMicOnAndWhileTheNextTaskRuns() {
    let m = connected()
    m.state.mic = true
    m.state.received("agent.message", ["text": "It is 18:42."])
    #expect(m.showsAnswer && m.lastReply == "It is 18:42." && m.statusText == "Listening")
    m.state.received("agent.status", ["phase": "acting", "goal": "Open Notes"])
    #expect(m.showsAnswer && m.lastReply == "It is 18:42." && m.state.reply == "")
    // Starting to speak keeps it; the next reply replaces it.
    let first = m.replyID
    m.state.received("transcript.partial", ["text": "and open"])
    #expect(m.replyID == first)
    m.state.received("agent.message", ["text": "Notes is open."])
    #expect(m.replyID != first && m.lastReply == "Notes is open.")
}

@MainActor @Test func aReplyStaysForItsLengthAndWhileThePointerIsOverIt() {
    let m = connected()
    m.addTurn(ChatMessage(role: .agent, text: "Done."))
    #expect(m.replyDuration == 5)
    m.addTurn(ChatMessage(role: .agent, text: String(repeating: "a", count: 280)))
    #expect(m.replyDuration == 20)
    m.addTurn(ChatMessage(role: .agent, text: String(repeating: "b", count: 2000)))
    #expect(m.replyDuration == 30)
    m.hovering = true
    m.expireReply(m.replyID)
    #expect(m.showsAnswer)
    m.hovering = false
    m.expireReply(m.replyID)
    #expect(!m.showsAnswer)
}

@MainActor @Test func aQuestionWithChoicesStaysUntilItIsAnsweredAndTakesClicksOnlyOnThem() async throws {
    let glass = HiddenGlass(), m = glass.model
    m.state.mic = true
    m.state.received("agent.message.partial", ["text": "Where should"])
    m.state.received("agent.message", ["text": "Where should they go?", "choices": ["Trips", "New album"]])
    #expect(m.choosing && m.bubble?.choices == ["Trips", "New album"])
    #expect(cues(LauncherState(), m.state) == "Where should they go?, Trips, New album")
    // The two tiles, and the lit mic disc: moonwalk still listens.
    #expect(await until { drawn(glass.panel).filter { $0.view is ClickTarget }.count == 2 })
    #expect(drawn(glass.panel).contains { $0.view is MicButton })
    try await Task.sleep(for: .milliseconds(700))
    let content = try #require(glass.panel.contentView), card = try #require(m.glassFrame)
    let tiles = drawn(glass.panel).filter { $0.view is ClickTarget }.map(\.frame)
    #expect(tiles.allSatisfy { content.hitTest(center($0)) is ClickTarget })
    // Between the tiles, and on the question above them.
    #expect(content.hitTest(CGPoint(x: (tiles[0].maxX + tiles[1].minX) / 2, y: tiles[0].midY)) == nil)
    #expect(content.hitTest(CGPoint(x: card.midX, y: tiles[0].maxY + 20)) == nil)
    #expect(!glass.panel.canBecomeKey)
    // Talk in the room, until it is known that it was not meant for moonwalk.
    m.state.received("transcript.partial", ["text": ""])
    #expect(m.choosing)
    m.state.received("transcript.final", ["text": ""])
    m.state.received("agent.status", ["phase": "planning"])
    #expect(m.state.active && m.choosing)
    m.state.received("transcript.dropped", ["reason": "not_directed"])
    m.state.received("agent.status", ["phase": "listening"])
    #expect(m.choosing)
    // The answer starts a task, which takes the tiles away; its reply replaces the question.
    m.state.submittedText("Trips")
    #expect(!m.choosing && m.glassState == .heard)
    m.state.received("agent.message", ["text": "Moved 15 photos."])
    #expect(!m.choosing && m.bubble?.choices == [])
}

@MainActor @Test func choicesStandBelowEachOtherWhenALabelIsLong() {
    func columns(_ choices: String...) -> Int {
        let m = connected()
        m.state.received("agent.message", ["text": "Which one?", "choices": choices])
        return m.choiceColumns
    }
    #expect(columns("Trips", "New album") == 2 && columns("2023", "2024", "2025", "2026") == 2 && columns("Red", "Green", "Blue") == 1 && columns("Use Claude Code") == 1)
    #expect(columns("Trips", "The album with all photos of the two weeks at the coast") == 1)
}

@MainActor @Test func aReplyGrowsAsItIsWrittenThenEnds() {
    let m = connected()
    m.state.received("agent.message.partial", ["text": "Aunt Bea's"])
    let id = m.replyID
    #expect(m.bubble?.streaming == true && m.lastReply == "Aunt Bea's")
    m.state.received("agent.message.partial", ["text": "Aunt Bea's brownies need"])
    #expect(m.replyID == id && m.lastReply == "Aunt Bea's brownies need" && m.bubble?.streaming == true)
    m.state.received("agent.message", ["text": "Aunt Bea's brownies need flour."])
    #expect(m.replyID == id && m.bubble == ReplyBubble(id: m.bubble!.id, text: "Aunt Bea's brownies need flour."))
    // Without partials the final text shows at once.
    let n = connected()
    n.state.received("agent.message", ["text": "Hi."])
    #expect(n.bubble?.streaming == false && n.lastReply == "Hi.")
}

@MainActor @Test func theAnswerCardListsEveryPointOnce() {
    func card(_ text: String) -> (String, [String]) {
        let m = connected()
        m.addTurn(ChatMessage(role: .agent, text: text))
        return (m.answerParts.title, m.cardBlocks.map(\.text))
    }
    let mails = "\n- Leah: boat\n- Kate: lamps\n- Scott: keys\n- Priya: tickets\n- Tom: lunch", five = ["Leah: boat", "Kate: lamps", "Scott: keys", "Priya: tickets", "Tom: lunch"]
    #expect(card("I found five new mails." + mails) == ("I found five new mails", five))
    #expect(card("Here are your mails:" + mails) == ("Here are your mails", five))
    #expect(card("I found five mails. Two are urgent." + mails) == ("I found five mails", ["Two are urgent."] + five))
    #expect(card("- Leah wants to go. She asks when.\n- Kate: lamps") == ("", ["Leah wants to go. She asks when.", "Kate: lamps"]))
    #expect(card("Done.") == ("Done", []))
}

@MainActor @Test func theFirstThreePointsCanStandBesideTheirTarget() {
    #expect(replyPoints("One short reply.") == ["One short reply."])
    #expect(replyPoints("First paragraph\nstill first.\n\nSecond.") == ["First paragraph\nstill first.", "Second."])
    #expect(replyPoints("Mail:\n- Leah: boat\n* Kate: lamps\n1. Scott: keys\n2) Priya: tickets") == ["Mail:", "Leah: boat", "Kate: lamps", "Scott: keys", "Priya: tickets"])
    let m = connected()
    m.addTurn(ChatMessage(role: .agent, text: "- a\n- b\n- c"))
    #expect(m.shownPoints == ["a", "b", "c"])
    m.addTurn(ChatMessage(role: .agent, text: "- a\n- b\n- c\n- d"))
    #expect(m.shownPoints == ["a", "b", "c"])
    m.state.received("error", ["message": "boom"])
    #expect(m.bubble?.error == true && m.lastReply == "Error: boom")
}

/// The island in a panel, laid out, with a session that records what is sent.
@MainActor private func shownIsland(_ setUp: (Island, Session) -> Void) async throws -> (Island, Session) {
    _ = NSApplication.shared
    let island = Island(), s = testSession()
    island.session = s
    setUp(island, s)
    island.show()
    try await settle(island)
    return (island, s)
}

/// Waits until the panel has its size and the island its frames.
@MainActor private func settle(_ island: Island) async throws {
    var last = CGSize.zero
    for _ in 0..<60 {
        try await Task.sleep(for: .milliseconds(50))
        let size = island.panel.frame.size
        if island.model.glassFrame != nil, size == last, size.height > 44 { return }
        last = size
    }
}

/// A mouse-down and mouse-up at `p` (top-left points in the panel), sent to the panel while this process is not the
/// active app and the panel is not key.
@MainActor private func click(_ island: Island, at p: CGPoint) async throws {
    let at = CGPoint(x: p.x, y: island.panel.frame.height - p.y)
    for t in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
        island.panel.sendEvent(NSEvent.mouseEvent(with: t, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: island.panel.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!)
    }
    try await Task.sleep(for: .milliseconds(100))
}

private func center(_ r: CGRect) -> CGPoint { CGPoint(x: r.midX, y: r.midY) }

/// A control of the glass, where it is drawn now and how visible it is.
private struct Drawn { let view: NSView; let name: String; let frame: CGRect; let alpha: CGFloat }

@MainActor private func drawn(_ panel: NSPanel) -> [Drawn] {
    func find(_ v: NSView, _ alpha: CGFloat) -> [Drawn] {
        let alpha = alpha * v.alphaValue
        if v is ClickTarget || v is MicButton { return [Drawn(view: v, name: v.accessibilityLabel() ?? "", frame: v.convert(v.bounds, to: nil), alpha: alpha)] }
        return v.subviews.flatMap { find($0, alpha) }
    }
    return find(panel.contentView!, 1).filter { $0.alpha > 0.01 }
}

/// Presses the button at `p` as AppKit does, which delivers no events to a panel that is not shown. Returns the release.
@MainActor private func press(_ panel: NSPanel, _ p: CGPoint) -> (CGPoint) -> Void {
    func event(_ type: NSEvent.EventType, _ p: CGPoint) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
    }
    let view = panel.contentView?.hitTest(p)
    view?.mouseDown(with: event(.leftMouseDown, p))
    return { view?.mouseUp(with: event(.leftMouseUp, $0)) }
}

/// Clicks the control `name` where it is drawn.
@MainActor private func click(_ island: Island, _ name: String) async throws {
    let p = center(try #require(drawn(island.panel).last { $0.name == name }).frame)
    try await click(island, at: CGPoint(x: p.x, y: island.panel.frame.height - p.y))
}

/// The glass in a panel that is never shown, which notes what its controls do.
@MainActor private final class HiddenGlass {
    let model = connected()
    let panel = LauncherPanel(contentRect: CGRect(x: 0, y: 0, width: 88, height: 88), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    var did: [String] = []
    init() {
        _ = NSApplication.shared
        var a = IslandActions()
        a.send = { [weak self] in self?.did.append("send \($0)") }
        a.stop = { [weak self] in self?.did.append("stop") }
        a.mic = { [weak self] in self?.did.append("mic") }
        a.decide = { [weak self] in self?.did.append("decide \($0) \($1)") }
        a.compose = { [weak self] in self?.did.append("compose") }
        a.copy = { [weak self] in self?.did.append("copy \($0)") }
        a.link = { [weak self] in self?.did.append("link \($0)") }
        a.chat = { [weak self] in self?.did.append("chat \($0 ?? "-")") }
        a.resized = { [weak self] size in DispatchQueue.main.async { self?.panel.setContentSize(size) } }
        let host = IslandHost(rootView: IslandView(model: model, actions: a))
        host.sizingOptions = []
        panel.contentView = host
    }
    /// The panel gets the size of what it shows a moment later; until then a click there hits nothing.
    func hits(_ name: String) -> Bool { drawn(panel).last { $0.name == name }.map { panel.contentView?.hitTest(center($0.frame)) != nil } ?? false }
    /// Clicks `name` at a point no smaller control covers.
    func click(_ name: String) {
        let all = drawn(panel)
        guard let c = all.last(where: { $0.name == name }) else { return did.append("no \(name)") }
        let f = c.frame.insetBy(dx: min(12, c.frame.width / 4), dy: min(12, c.frame.height / 4))
        let free = [center(f), CGPoint(x: f.midX, y: f.maxY), CGPoint(x: f.maxX, y: f.midY)].first { p in
            !all.contains { $0.frame.contains(p) && $0.frame.width * $0.frame.height < c.frame.width * c.frame.height }
        }
        guard let free else { return did.append("\(name) is covered") }
        press(panel, free)(free)
    }
}

private typealias SetUp = @MainActor @Sendable (IslandModel) -> Void

private var twoSteps: [String: Any] { ["phase": "acting", "goal": "Annotate", "step_index": 1, "step_count": 2,
                                       "steps": [["label": "Open", "status": "running"], ["label": "Draw", "status": "pending"]]] }

@MainActor @Test func everyControlOfEveryStateDoesItsPart() async throws {
    typealias State = (name: String, setUp: SetUp, does: [String: [String]])
    let states: [State] = [
        ("ready", { _ in }, ["Microphone": ["mic"]]),
        ("listening", { $0.state.mic = true }, ["Microphone": ["mic"]]),
        ("heard", { $0.state.received("agent.status", ["phase": "acting", "goal": "Annotate"]) }, ["Microphone": ["mic"], "Stop task": ["stop"]]),
        ("working", { $0.state.received("agent.status", twoSteps) }, ["Microphone": ["mic"], "Stop task": ["stop"], "Show steps": ["steps true"]]),
        ("steps", { $0.state.received("agent.status", twoSteps); $0.stepsOpen = true },
         ["Microphone": ["mic"], "Stop task": ["stop"], "Hide steps": ["steps false"]]),
        ("several tasks", { $0.state.received("agent.status", twoSteps.merging(["queue": ["Draw the body", "Color it"]]) { a, _ in a }) },
         ["Microphone": ["mic"], "Stop task": ["stop"], "Show steps": ["steps true"]]),
        ("answer", { $0.addTurn(ChatMessage(role: .agent, text: "It is at https://example.com/page now.")); $0.hovering = true
                     $0.artifact = ArtifactItem(id: "a", title: "x", kind: "html", filename: "x.html") },
         ["Answer": ["chat a"], "Open example.com": ["link https://example.com/page"], "Open": ["chat a"], "Copy": ["copy https://example.com/page"], "Close": ["closed"]]),
        ("asks to allow", { $0.state.received("computer.safety.started", ["what": "send the message"]) },
         ["Question": [], "Allow": ["decide true false"], "Deny": ["decide false false"]]),
        ("asks", { $0.addTurn(ChatMessage(role: .agent, text: "Which one?")) }, ["Answer": ["compose"]]),
        ("asks with choices", { $0.state.received("agent.message", ["text": "Where should they go?", "choices": ["Trips", "New album"]]); $0.hovering = true },
         ["Trips": ["send Trips"], "New album": ["send New album"], "Close": ["closed"]]),
        ("typing", { $0.composing = true; $0.text = "Draw" }, ["Send": ["send Draw"]]),
        ("problem", { $0.addTurn(ChatMessage(role: .agent, text: "Error: boom")); $0.state.received("error", ["message": "boom"]) }, ["Show details": ["chat -"]]),
        ("microphone blocked", { $0.micBlocked = true; $0.state.mic = true }, ["Allow microphone": ["mic"]]),
        ("notice", { $0.state.received("transcript.dropped", ["reason": "too_quiet"]) }, ["Microphone": ["mic"]]),
    ]
    var checks: [Task<Void, Error>] = []
    for state in states {
        checks.append(Task {
            for (name, does) in state.does {
                let glass = HiddenGlass()
                state.setUp(glass.model)
                #expect(await until { Set(drawn(glass.panel).map(\.name)) == Set(state.does.keys) }, "\(state.name): \(drawn(glass.panel).map(\.name))")
                try await Task.sleep(for: .milliseconds(700))
                _ = await until(8) { glass.hits(name) }
                let open = glass.model.stepsOpen, answer = glass.model.bubble != nil
                glass.click(name)
                if glass.model.stepsOpen != open { glass.did.append("steps \(glass.model.stepsOpen)") }
                if answer, glass.model.bubble == nil { glass.did.append("closed") }
                #expect(glass.did == does, "\(state.name), \(name)")
                #expect(!glass.panel.isVisible)
            }
        })
    }
    for check in checks { try await check.value }
}

/// Stop is clicked again and again while the glass changes: each time it is drawn, it stops the task.
@MainActor @Test func stopWorksFromTheFirstFrameItShows() async throws {
    let heard: SetUp = { $0.state.received("agent.status", ["phase": "acting", "goal": "Annotate everything on this page, please"]) }
    let working: SetUp = { $0.state.received("agent.status", twoSteps) }
    let ask: SetUp = { heard($0); $0.state.received("computer.safety.started", ["what": "send the message"]) }
    let changes: [(name: String, from: SetUp, to: SetUp)] = [
        ("ready to heard", { _ in }, heard), ("listening to heard", { $0.state.mic = true }, heard),
        ("heard to working", heard, working), ("working to steps", working, { $0.stepsOpen = true }),
        ("steps to working", { working($0); $0.stepsOpen = true }, { $0.stepsOpen = false }),
        ("working to asking", working, ask), ("allowed to working", ask, { $0.state.confirm = nil; working($0) }),
        ("answer to heard", { $0.addTurn(ChatMessage(role: .agent, text: "Done.")) }, { $0.closeBubble(); heard($0) }),
        ("light page", heard, { $0.noteBackdrop(1) }),
    ]
    let checks = changes.map { change in
        Task {
            let glass = HiddenGlass()
            change.from(glass.model)
            try await Task.sleep(for: .milliseconds(600))
            #expect(await until { drawn(glass.panel).contains { $0.alpha > 0.99 } })
            let start = Date()
            change.to(glass.model)
            // The time to click counts from the first Stop that is drawn: all tests share the main thread, so it can come late.
            var clicks = 0, missed: [String] = [], end = start + 30
            while Date() < end {
                for stop in drawn(glass.panel) where stop.name == "Stop task" && glass.panel.contentView!.bounds.contains(center(stop.frame)) {
                    glass.did = []
                    press(glass.panel, center(stop.frame))(center(stop.frame))
                    clicks += 1
                    if clicks == 1 { end = Date() + 0.7 }
                    if glass.did != ["stop"] { missed.append("\(Int(Date().timeIntervalSince(start) * 1000)) ms, \(stop.alpha) visible") }
                }
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(clicks > 0 && missed.isEmpty, "\(change.name): \(clicks) clicks, missed at \(missed)")
            #expect(!glass.panel.isVisible)
        }
    }
    for check in checks { try await check.value }
}

/// The glass may change between pressing Stop and letting go.
@MainActor @Test func stopWorksWhenItMovesUnderThePointer() async throws {
    for later in [{ (m: IslandModel) in m.stepsOpen = true }, { $0.state.received("computer.safety.started", ["what": "send the message"]) }] {
        let glass = HiddenGlass()
        glass.model.state.received("agent.status", twoSteps)
        #expect(await until { drawn(glass.panel).contains { $0.name == "Stop task" && $0.alpha > 0.99 } })
        let stop = try #require(drawn(glass.panel).first { $0.name == "Stop task" })
        let at = glass.panel.convertPoint(toScreen: center(stop.frame))
        let release = press(glass.panel, center(stop.frame))
        later(glass.model)
        try await Task.sleep(for: .milliseconds(120))
        release(glass.panel.convertPoint(fromScreen: at))
        #expect(glass.did == ["stop"])
    }
}

@MainActor private func scroller(_ v: NSView) -> NSScrollView? { v as? NSScrollView ?? v.subviews.lazy.compactMap(scroller).first }

/// Turns the wheel over `scroll`; a negative `by` goes down.
@MainActor private func turnWheel(_ scroll: NSScrollView, by: Int32) throws {
    let wheel = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1, wheel1: by, wheel2: 0, wheel3: 0))
    let at = center(scroll.convert(scroll.bounds, to: nil))
    // An event without a window has its place in screen coordinates.
    wheel.location = CGPoint(x: at.x, y: (NSScreen.screens.first?.frame.height ?? 0) - at.y)
    scroll.window?.contentView?.hitTest(at)?.scrollWheel(with: NSEvent(cgEvent: wheel)!)
}

private func listHeight(_ count: Int) -> CGFloat { CGFloat(count) * Look.stepRow + 8 }

/// A request with a title of two lines, whose step `running` of `count` runs.
private func manySteps(_ count: Int, running: Int) -> [String: Any] {
    ["phase": "acting", "goal": "Read the last ten messages of the group, find the date for the trip and answer with the plan for the day",
     "step_index": running, "step_count": count,
     "steps": (1...count).map { ["label": "Step \($0)", "status": $0 < running ? "done" : $0 == running ? "running" : "pending"] }]
}

/// A capsule row whose width changes with the glass's own movement.
private struct ResizedRow: View {
    @Bindable var model: IslandModel
    let title: String, from: CGFloat, to: CGFloat
    var body: some View {
        let width = model.stepsOpen ? to : from
        CapsuleRow(model: model, actions: IslandActions(), title: title, detail: nil, stop: false, lines: 2)
            .frame(width: width).animation(Look.shape(reduceMotion: false), value: width)
            .frame(width: 400, alignment: .leading).background(.black)
    }
}

@MainActor @Test func aTitleKeepsItsWordsApartWhileTheGlassChangesItsWidth() async throws {
    let titles = ["Ask Leah for a time on Saturday and put it in my calendar", "Such einen Zug, der rechtzeitig da ist, und trag ihn ein",
                  "Vergleiche die Lieferzeiten der Waschmaschinen und schreib der Hausverwaltung das Ergebnis"]
    func picture(_ host: NSView) throws -> Data {
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        return try #require(rep.tiffRepresentation)
    }
    let widths: [(CGFloat, CGFloat)] = [(372, 300), (340, 300), (300, 372)]
    let rows = titles.flatMap { title in
        widths.map { from, to in
            let host = NSHostingView(rootView: ResizedRow(model: connected(), title: title, from: from, to: to))
            host.sizingOptions = []
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 400, height: 80), styleMask: [.borderless], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            return (name: "\(title.prefix(8)) \(from) to \(to)", host: host, window: window)
        }
    }
    try await Task.sleep(for: .milliseconds(500))
    let before = try rows.map { try picture($0.host) }
    for row in rows { row.host.rootView.model.stepsOpen = true }
    var between: [[Data]] = rows.map { _ in [] }
    for _ in 0..<15 {
        for (i, row) in rows.enumerated() { between[i].append(try picture(row.host)) }
        try await Task.sleep(for: .milliseconds(20))
    }
    for (i, row) in rows.enumerated() {
        #expect(await until { (try? picture(row.host)) != before[i] }, "\(row.name): other line breaks")
        let after = try picture(row.host)
        #expect(between[i].allSatisfy { $0 == before[i] || $0 == after }, "\(row.name): \(between[i].filter { $0 != before[i] && $0 != after }.count) of 15 pictures show the words on the way")
    }
}

@MainActor @Test func theOpenStepListStaysOnTheScreen() async throws {
    var sizes: [CGSize] = []
    for count in [1, 2, 6, 7, 24, 60] {
        let glass = HiddenGlass()
        glass.model.state.received("agent.status", manySteps(count, running: count))
        glass.model.stepsOpen = true
        let height = listHeight(min(count, Look.stepRows))
        // The panel gets its size a moment after the list: the title and the margins make up the rest.
        #expect(await until { scroller(glass.panel.contentView!)?.frame.height == height && glass.panel.frame.height > height + 2 * glassMargin
            && drawn(glass.panel).contains { $0.name == "Stop task" && $0.alpha > 0.99 && glass.panel.contentView!.bounds.contains($0.frame) } }, "\(count) steps")
        sizes.append(glass.panel.frame.size)
    }
    #expect(Set(sizes.suffix(4)).count == 1, "the same height from 6 steps on: \(sizes)")
    // A small laptop with the menu bar and a large Dock, and a second display beside and below it.
    let screens = [(CGRect(x: 0, y: 0, width: 1024, height: 665), CGRect(x: 0, y: 96, width: 1024, height: 532)),
                   (CGRect(x: 1024, y: -300, width: 1920, height: 1080), CGRect(x: 1024, y: -300, width: 1920, height: 1055))]
    var outside: [String] = []
    for (screen, visible) in screens {
        for size in Set(sizes.map(\.height)).map({ CGSize(width: sizes[0].width, height: $0) }) {
            for x in stride(from: screen.minX, through: screen.maxX, by: screen.width / 8) {
                for y in stride(from: screen.minY, through: screen.maxY, by: screen.height / 8) {
                    let home = CGPoint(x: x, y: y)
                    let grown = resizedFrame(home, to: size, visible: visible, screen: screen).insetBy(dx: glassMargin, dy: glassMargin)
                    if !visible.insetBy(dx: -0.5, dy: -0.5).contains(grown) { outside.append("\(size) at \(home)") }
                }
            }
        }
    }
    #expect(outside.isEmpty)
}

/// Once the user's scroll is over, the place of the scroll view alone says that the user is not at the running step.
@MainActor @Test func theStepListAsksTheScrollViewWhereTheUserIs() async throws {
    let glass = HiddenGlass()
    func run(_ step: Int) { glass.model.state.received("agent.status", manySteps(40, running: step)) }
    run(24)
    glass.model.stepsOpen = true
    let host = try #require(glass.panel.contentView)
    #expect(await until { scroller(host) != nil })
    let scroll = try #require(scroller(host)), clip = scroll.contentView
    func rests(at step: Int) async -> Bool {
        await until { abs(clip.bounds.minY - ((CGFloat(step) - 0.5) * Look.stepRow + 2 - clip.bounds.height / 2)) < 2 }
    }
    #expect(await rests(at: 24), "\(clip.bounds.minY)")
    run(26)
    #expect(await rests(at: 26), "\(clip.bounds.minY)")
    // AppKit can hold a turn back until the next one.
    #expect(await until { if clip.bounds.minY >= 2 { try? turnWheel(scroll, by: Int32(clip.bounds.minY.rounded())) }; return clip.bounds.minY < 2 }, "\(clip.bounds.minY)")
    // Until the list has heard that the scroll is over: from then on only the place counts.
    try await Task.sleep(for: .milliseconds(700))
    run(27)
    let moves = await until(1) { clip.bounds.minY > 855 }
    #expect(!moves, "goes on to step 27 although the user has scrolled away")
}

@MainActor @Test func theStepListFollowsTheRunningStepUntilTheUserScrolls() async throws {
    let glass = HiddenGlass()
    glass.model.state.received("agent.status", manySteps(24, running: 24))
    glass.model.stepsOpen = true
    let host = try #require(glass.panel.contentView)
    #expect(await until { scroller(host) != nil })
    let scroll = try #require(scroller(host))
    var place: CGFloat { scroll.contentView.bounds.minY }
    func shows(_ step: Int) -> Bool {
        let y = CGFloat(step) * Look.stepRow
        return place <= y - Look.stepRow + 3 && place + scroll.contentView.bounds.height >= y
    }
    #expect(await until { shows(24) && !shows(1) }, "opens at the running step: \(place)")
    glass.model.state.received("agent.status", manySteps(40, running: 26))
    #expect(await until { shows(26) && shows(28) && !shows(40) }, "\(place)")
    func turn(to y: CGFloat) async -> Bool {
        await until { if abs(place - y) >= 2 { try? turnWheel(scroll, by: Int32((place - y).rounded())) }; return abs(place - y) < 2 }
    }
    // The user scrolls at the moment a step comes, and the main thread is busy.
    glass.model.state.received("agent.status", manySteps(41, running: 27))
    usleep(100_000)
    #expect(await turn(to: 0))
    #expect(await until { scroll.documentView?.frame.height == listHeight(41) }, "the list has the new step")
    try await Task.sleep(for: .milliseconds(500))
    #expect(place < 2, "stays where the user scrolled: \(place)")
    // The list hears a little later that the scroll has ended. A step that was faster is tried again.
    var follows = false
    for _ in 0..<5 where !follows {
        glass.model.state.received("agent.status", manySteps(41, running: 27))
        #expect(await turn(to: 0))
        #expect(await turn(to: 24 * Look.stepRow))
        try await Task.sleep(for: .milliseconds(300))
        glass.model.state.received("agent.status", manySteps(41, running: 41))
        follows = await until(2) { shows(41) }
    }
    #expect(follows, "follows again: \(place)")
}

@MainActor @Test func aStepThatLeavesDoesNotMakeTheListSmaller() async throws {
    let glass = HiddenGlass()
    glass.model.state.received("agent.status", manySteps(4, running: 4))
    glass.model.stepsOpen = true
    let host = try #require(glass.panel.contentView)
    #expect(await until { scroller(host)?.frame.height == listHeight(4) })
    for count in [3, 1, 4] {
        glass.model.state.received("agent.status", manySteps(count, running: count))
        try await Task.sleep(for: .milliseconds(300))
        #expect(scroller(host)?.frame.height == listHeight(4))
    }
}

@MainActor @Test func theListShowsThePartsThePlannerNames() async throws {
    func status(_ parts: [(String, String)], for ms: Int? = nil) -> [String: Any] {
        manySteps(5, running: 5).merging(["parts": parts.map { ["label": $0.0, "status": $0.1].merging($0.1 == "running" && ms != nil ? ["elapsed_ms": ms!] : [:]) { $1 } as [String: Any] }]) { _, new in new }
    }
    let glass = HiddenGlass(), m = glass.model, start = Date()
    m.state.received("agent.status", manySteps(5, running: 1), now: start)
    m.stepsOpen = true
    #expect(await until { glass.panel.frame.height > 250 })
    let height = glass.panel.frame.height
    #expect(m.stepDetail == "Step 1 of 5" && m.rimProgress != nil && m.state.partSince == nil)
    m.state.received("agent.status", status([("Ask Leah", "running"), ("Calendar", "pending")], for: 4000), now: start + 1)
    m.state.received("agent.status", status([("Ask Leah", "running"), ("Calendar", "pending")], for: 8000), now: start + 5)
    #expect(m.state.parts.map(\.label) == ["Ask Leah", "Calendar"] && m.state.partSince == start - 3, "the time counts from the part's first step")
    #expect(m.stepDetail == "Part 1 of 2" && m.rimProgress == nil)
    try await Task.sleep(for: .seconds(0.6))
    #expect(glass.panel.frame.height == height, "the open list keeps its height: \(glass.panel.frame.size)")
    m.state.received("agent.status", status([("Ask Leah", "done"), ("Calendar", "running")]), now: start + 9)
    #expect(m.state.partSince == nil, "no time without a known start")
    #expect(m.showsParts, "a status does not bring the steps back")
    m.state.received("agent.status", ["phase": "idle"], now: start + 10)
    #expect(m.state.parts.isEmpty && m.state.partSince == nil)
}

@MainActor @Test func aListTheUserScrolledStaysWithTheSteps() async throws {
    let glass = HiddenGlass(), m = glass.model
    m.state.received("agent.status", manySteps(12, running: 9))
    m.stepsOpen = true
    let host = try #require(glass.panel.contentView)
    #expect(await until { (scroller(host)?.contentView.bounds.minY ?? 0) > 100 })
    let scroll = try #require(scroller(host))
    #expect(!m.keepsSteps, "the list's own way to the running step is not the user's")
    var place: CGFloat { scroll.contentView.bounds.minY }
    // AppKit can hold a turn back until the next one.
    #expect(await until { if place > 0 { try? turnWheel(scroll, by: 1000) }; return place == 0 })
    #expect(m.keepsSteps)
    m.state.received("agent.status", manySteps(12, running: 9).merging(["parts": [["label": "Ask Leah", "status": "running"], ["label": "Calendar", "status": "pending"]]]) { $1 })
    try await Task.sleep(for: .seconds(0.3))
    #expect(!m.showsParts && m.stepDetail == "Step 9 of 12" && place == 0)
    m.stepsOpen = false
    m.stepsOpen = true
    #expect(m.showsParts, "opened again, it shows the parts")
}

@MainActor @Test func aLongAnswerScrolls() async throws {
    let glass = HiddenGlass()
    glass.model.addTurn(ChatMessage(role: .agent, text: "Mails:\n" + (1...60).map { "- Mail \($0)" }.joined(separator: "\n")))
    let host = try #require(glass.panel.contentView)
    #expect(await until { scroller(host) != nil && drawn(glass.panel).contains { $0.alpha > 0.99 } })
    let scroll = try #require(scroller(host)), top = scroll.contentView.bounds.origin.y
    #expect(await until {
        try? turnWheel(scroll, by: -80)
        return scroll.contentView.bounds.origin.y != top
    })
}

@MainActor @Test(.enabled(if: screenTests)) func theFirstClickWorksOnTheAnswerCloseStopAndAllow() async throws {
    var opened: [String?] = []
    let (island, _) = try await shownIsland { island, _ in
        island.onChat = { opened.append($0) }
        island.model.addTurn(ChatMessage(role: .agent, text: "- a\n- b\n- c\n- d"))
    }
    #expect(!NSApp.isActive && !island.panel.isKeyWindow)
    try await click(island, at: center(try #require(island.model.glassFrame)))
    #expect(opened.count == 1)
    island.model.hovering = true
    try await settle(island)
    try await Task.sleep(for: .milliseconds(100))
    try await click(island, "Close")
    #expect(!island.model.showsAnswer)
    // Clicks beside the card go through to the app below.
    island.model.addTurn(ChatMessage(role: .agent, text: "Short."))
    try await settle(island)
    let bubble = try #require(island.model.glassFrame)
    #expect(island.model.contains(center(bubble), size: island.panel.frame.size))
    #expect(!island.model.contains(CGPoint(x: bubble.minX - 4, y: bubble.midY), size: island.panel.frame.size))
    island.panel.orderOut(nil)

    let (working, s) = try await shownIsland { island, s in
        s.q.sync { s.armed = true }
        var st = LauncherState()
        st.status = .connected
        st.received("agent.status", ["phase": "acting", "goal": "Annotate the screen"])
        island.update(st)
    }
    try await click(working, "Stop task")
    #expect(types(s).contains("user.takeover"))
    working.panel.orderOut(nil)

    let (asking, t) = try await shownIsland { island, t in
        receive(t, #"{"type":"computer.safety.started","id":"c7","what":"send the message"}"#)
        island.update(t.q.sync { t.state })
    }
    try await click(asking, "Allow")
    t.q.sync {}
    #expect(sent(t).contains { $0["type"] as? String == "computer.safety.decision" && $0["allowed"] as? Bool == true })
    asking.panel.orderOut(nil)
}

@MainActor @Test func whateverComesAfterAPartialReplacesIt() {
    let m = connected()
    m.state.received("agent.message.partial", ["text": "Opening the"])
    let id = m.replyID
    m.state.received("error", ["message": "The planner did not answer in 45 s."])
    #expect(m.replyID == id && m.bubble == ReplyBubble(id: m.bubble!.id, text: "Error: The planner did not answer in 45 s.", error: true))
    let n = connected()
    n.state.received("agent.message.partial", ["text": "Opening the"])
    n.state.received("agent.message", ["text": "stopped: user takeover"])
    #expect(n.lastReply == "stopped: user takeover" && n.bubble?.streaming == false)
}

/// The pointer on a choice, then between the two: the panel takes the first and leaves the second to the app below.
@MainActor @Test(.enabled(if: screenTests)) func onlyTheChoicesTakeThePointer() async throws {
    let (island, s) = try await shownIsland { island, s in
        receive(s, #"{"type":"agent.message","text":"Where should they go?","choices":["Trips","New album"]}"#)
        island.update(s.q.sync { s.state })
    }
    let was = CGEvent(source: nil)!.location
    defer { CGWarpMouseCursorPosition(was); island.panel.orderOut(nil) }
    try await Task.sleep(for: .milliseconds(700))
    let trips = try #require(drawn(island.panel).first { $0.name == "Trips" }).frame, album = try #require(drawn(island.panel).first { $0.name == "New album" }).frame
    func point(_ p: CGPoint) async throws {
        let on = island.panel.convertPoint(toScreen: p)
        CGWarpMouseCursorPosition(CGPoint(x: on.x, y: NSScreen.screens[0].frame.height - on.y))
        try await Task.sleep(for: .milliseconds(100))
        island.show()
    }
    try await point(center(trips))
    #expect(!island.panel.ignoresMouseEvents && island.model.hovering)
    try await point(CGPoint(x: (trips.maxX + album.minX) / 2, y: trips.midY))
    #expect(island.panel.ignoresMouseEvents && island.model.hovering)
    #expect(!NSApp.isActive && !island.panel.isKeyWindow)
    try await click(island, "Trips")
    s.q.sync {}
    #expect(sent(s).contains { $0["type"] as? String == "input.text.append" && $0["text"] as? String == "Trips" })
    #expect(!NSApp.isActive && !island.panel.isKeyWindow)
}

@MainActor @Test func aMovedMicIsRememberedAndItsFewWordsGetNoBubble() async throws {
    let (island, s) = try await shownIsland { _, _ in }
    defer { island.panel.orderOut(nil) }
    refreshDisplayNames()
    let displays = liveDisplays(), start = try #require(island.home)
    island.model.show(reply: "An earlier answer", error: false, streaming: false)
    guard case .ok(let said?)? = s.onMoveMic?(MicMove(position: ["bottom", "left"]), displays) else { Issue.record("not moved"); return }
    #expect(said.hasSuffix("bottom left") && island.model.bubble == nil)
    try await Task.sleep(for: .milliseconds(600))
    let end = try #require(island.home)
    #expect(end.y < start.y && end.x == NSScreen.screens[0].visibleFrame.minX + 6 + Look.ready.width / 2)
    #expect(s.q.sync { s.micEntry?.title } == "your floating mic, bottom left")
    #expect(island.move(MicMove(position: ["bottom", "left"]), displays: displays) == .failed("the mic is there already, nothing moved"))
    island.model.show(reply: "Moved.", error: false, streaming: false)
    #expect(island.model.bubble == nil)
    island.model.show(reply: "It is in the corner now, and the other thing you asked for is done as well.", error: false, streaming: false)
    #expect(island.model.bubble != nil)
    // Two steps in one plan: the second starts where the first ends, not on the way there.
    guard case .ok = island.move(MicMove(position: ["top", "right"]), displays: displays),
          case .ok = island.move(MicMove(by: CGVector(dx: 0, dy: 150)), displays: displays) else { Issue.record("not moved twice"); return }
    try await Task.sleep(for: .milliseconds(600))
    #expect(island.home == CGPoint(x: NSScreen.screens[0].visibleFrame.maxX - 6 - Look.ready.width / 2, y: start.y - 150))
    guard case .ok = island.move(MicMove(position: ["home"]), displays: displays) else { Issue.record("not back"); return }
    try await Task.sleep(for: .milliseconds(600))
    #expect(abs(island.home!.x - start.x) < 1 && abs(island.home!.y - start.y) < 1)
}
