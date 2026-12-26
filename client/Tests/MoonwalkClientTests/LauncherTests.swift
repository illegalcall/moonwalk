import AppKit
import Carbon.HIToolbox
import CoreGraphics
import Foundation
import SwiftUI
import Testing
@testable import MoonwalkClient

@Test func parsesLauncherHotkeys() {
    #expect(parseHotkey("ctrl+option+space")! == (UInt32(kVK_Space), UInt32(controlKey | optionKey)))
    #expect(parseHotkey("Cmd + Shift + K")! == (UInt32(kVK_ANSI_K), UInt32(cmdKey | shiftKey)))
    #expect(parseHotkey("ctrl+option") == nil)
    #expect(parseHotkey("ctrl+a+b") == nil)
    #expect(parseHotkey("hyper+space") == nil)
}

@Test func keysAreRefusedWhileThePanelHasFocusAndClicksAreNot() {
    #expect(panelGuard(.click(CGPoint(x: 600, y: 850), .left, count: 1), key: false) == nil)
    #expect(panelGuard(.drag(from: CGPoint(x: 10, y: 10), to: CGPoint(x: 501, y: 801)), key: true) == nil)
    #expect(panelGuard(.type("hi"), key: true) == "launcher_panel")
    #expect(panelGuard(.key(CGKeyCode(kVK_Return), []), key: true) == "launcher_panel")
    #expect(panelGuard(.type("hi"), key: false) == nil)
    #expect(panelGuard(.wait(ms: 10), key: true) == nil)
}

/// A click under one of our windows goes through it to the app below, and the window takes clicks again afterwards.
@MainActor @Test func ourWindowsUnderAClickLetItThrough() {
    let height = NSScreen.screens.first?.frame.height ?? 0
    func window(_ topLeftFrame: CGRect, ignoring: Bool = false) -> NSWindow {
        let w = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: true)
        w.isReleasedWhenClosed = false
        w.setFrame(topLeft(topLeftFrame, primaryHeight: height), display: false)
        w.ignoresMouseEvents = ignoring
        return w
    }
    let island = window(CGRect(x: 500, y: 800, width: 640, height: 140))
    island.level = .floating
    let chat = window(CGRect(x: 1200, y: 100, width: 400, height: 600))
    let bubble = window(CGRect(x: 560, y: 820, width: 100, height: 40), ignoring: true)
    bubble.level = .floating
    // An ordinary window of this app under the click takes it, like any app's.
    let usage = window(CGRect(x: 550, y: 830, width: 300, height: 300))
    let (waits, restore) = letClicksThrough([CGPoint(x: 600, y: 850)], windows: [island, chat, bubble, usage])
    #expect(waits)
    let second = letClicksThrough([CGPoint(x: 600, y: 850)], windows: [island, chat, bubble, usage])
    #expect(!second.waits)
    second.restore()
    #expect(island.ignoresMouseEvents && !chat.ignoresMouseEvents && bubble.ignoresMouseEvents && !usage.ignoresMouseEvents && clicksPassThrough)
    restore()
    #expect(!island.ignoresMouseEvents && !chat.ignoresMouseEvents && bubble.ignoresMouseEvents && !usage.ignoresMouseEvents && !clicksPassThrough)
    let beside = letClicksThrough([CGPoint(x: 100, y: 300)], windows: [island, chat, bubble, usage])
    #expect(!beside.waits && clicksPassThrough, "none of ours is under it")
    beside.restore()
}

@Test func convertsPanelFrameToTopLeft() {
    #expect(topLeft(CGRect(x: 100, y: 80, width: 640, height: 120), primaryHeight: 982) == CGRect(x: 100, y: 782, width: 640, height: 120))
}

@Test func launcherStatusFollowsServerMessages() {
    var s = LauncherState()
    s.status = .thinking
    s.received("transcript.partial", ["text": "open saf"])
    #expect(s.transcript == "open saf" && s.partial && s.status == .thinking)
    s.received("computer.safety.started", ["id": "c1"])
    #expect(s.status == .held)
    s.received("computer.safety.finished", ["id": "c1", "allowed": true])
    #expect(s.status == .thinking)
    s.received("agent.message", ["text": "done"])
    #expect(s.status == .connected && s.reply == "done")
    s.received("transcript.final", ["text": "open safari"])
    #expect(s.transcript == "open safari" && !s.partial && s.reply == "" && s.status == .thinking)
    s.status = .takeover
    s.received("agent.message", ["text": "stopped: user takeover"])
    #expect(s.status == .takeover && s.reply == "stopped: user takeover")
    s.received("error", ["message": "boom"])
    #expect(s.reply == "error: boom")
}

@Test func parsesFullAgentStatusPayloadAndAllPhases() {
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    var s = LauncherState()
    s.received("agent.status", [
        "phase": "acting",
        "detail": "Running step 2 of 3",
        "goal": "Color this cat",
        "queue": ["Draw the rest of the body and color it", "  ", "Save image"],
        "step_index": 2,
        "step_count": 5,
        "steps": [
            ["label": "Click Color", "status": "done"],
            ["label": "Drag canvas", "status": "running"],
            ["label": "Click Orange", "status": "pending"],
            ["label": "Retry brush", "status": "failed"],
            ["label": "Optional check", "status": "skipped"],
            ["label": "Unknown status step", "status": "mystery"],
            ["label": "   ", "status": "done"],
        ],
    ], now: t0)

    #expect(s.status == .acting && s.phase == .acting && s.active)
    #expect(s.detail == "Running step 2 of 3")
    #expect(s.goal == "Color this cat")
    #expect(s.queue == ["Draw the rest of the body and color it", "Save image"])
    #expect(s.stepIndex == 2 && s.stepCount == 5)
    #expect(s.steps == [
        AgentStep(id: 0, label: "Click Color", status: .done),
        AgentStep(id: 1, label: "Drag canvas", status: .running),
        AgentStep(id: 2, label: "Click Orange", status: .pending),
        AgentStep(id: 3, label: "Retry brush", status: .failed),
        AgentStep(id: 4, label: "Optional check", status: .skipped),
        AgentStep(id: 5, label: "Unknown status step", status: .pending),
    ])

    // Every phase maps cleanly to LauncherState.Status.
    let expected: [(String, LauncherState.Status, AgentPhase)] = [
        ("planning", .thinking, .planning),
        ("waiting", .thinking, .waiting),
        ("acting", .acting, .acting),
        ("held", .held, .held),
        ("done", .connected, .done),
        ("error", .connected, .error),
        ("listening", .connected, .listening),
        ("takeover", .takeover, .takeover),
        ("idle", .connected, .idle),
    ]
    for (raw, status, phase) in expected {
        var check = LauncherState()
        check.received("agent.status", ["phase": raw], now: t0)
        #expect(check.status == status && check.phase == phase, "phase \(raw)")
    }

    // Booleans in integer fields are ignored rather than coerced to 1/0.
    var boolCheck = LauncherState()
    boolCheck.received("agent.status", ["phase": "planning", "step_index": true, "step_count": false], now: t0)
    #expect(boolCheck.stepIndex == nil && boolCheck.stepCount == nil)
}

@Test func agentStatusPartialUpdatesNullClearsAndGoalRollover() {
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    var s = LauncherState()
    s.received("agent.status", [
        "phase": "planning",
        "goal": "Color this cat",
        "detail": "Planning next steps (call 1)…",
        "queue": ["Draw the rest of the body"],
        "steps": [["label": "Open brush", "status": "done"]],
    ], now: t0)

    // Partial update preserves omitted fields.
    s.received("agent.status", [
        "phase": "acting",
        "detail": "Planning next steps (call 2)…",
    ], now: t0.addingTimeInterval(1))
    #expect(s.status == .acting && s.goal == "Color this cat" && s.queue == ["Draw the rest of the body"])
    #expect(s.steps.count == 1)

    // Unknown or missing phase is safely ignored.
    s.received("agent.status", ["phase": "future_phase", "detail": "ignored"], now: t0)
    s.received("agent.status", ["detail": "no phase"], now: t0)
    #expect(s.status == .acting && s.detail == "Planning next steps (call 2)…")

    // Rolling over to a queued goal resets stale steps.
    s.received("agent.status", [
        "phase": "planning",
        "goal": "Draw the rest of the body",
        "queue": [],
        "detail": "Starting queued task…",
    ], now: t0.addingTimeInterval(5))
    #expect(s.goal == "Draw the rest of the body" && s.queue.isEmpty && s.steps.isEmpty)

    s.received("agent.status", [
        "phase": "planning",
        "detail": NSNull(),
    ], now: t0.addingTimeInterval(6))
    #expect(s.detail == nil)

    // Takeover clears queue & confirm and stops active state.
    s.queue = ["Third task"]
    s.confirm = "click Delete"
    s.received("agent.status", ["phase": "takeover"], now: t0.addingTimeInterval(7))
    #expect(s.status == .takeover && s.queue.isEmpty && s.confirm == nil && !s.active)

    // Idle clears transient task state cleanly.
    s.received("agent.status", ["phase": "idle"], now: t0.addingTimeInterval(8))
    #expect(s.status == .connected && s.phase == .idle && s.goal == nil && s.detail == nil && s.steps.isEmpty)
}

@Test func transcriptDroppedParsesIncrementsAndClears() {
    var s = LauncherState()
    s.received("transcript.dropped", ["reason": "too_quiet", "dbfs": -33.6, "threshold_dbfs": -36.0])
    #expect(s.dropped == DroppedTranscript(reason: "too_quiet", dbfs: -33.6, thresholdDbfs: -36.0, seq: 1))

    // Second identical drop advances seq so UI timers reset.
    s.received("transcript.dropped", ["reason": "too_quiet", "dbfs": -33.6, "threshold_dbfs": -36.0])
    #expect(s.dropped?.seq == 2)

    s.received("transcript.partial", ["text": "open"])
    #expect(s.dropped == nil)

    s.received("transcript.dropped", ["reason": "too_quiet", "dbfs": -35, "threshold_dbfs": -36])
    #expect(s.dropped?.dbfs == -35.0 && s.dropped?.thresholdDbfs == -36.0)
    s.received("transcript.final", ["text": "open Calculator"])
    #expect(s.dropped == nil && s.goal == "open Calculator")
}

@Test func submittedTextAndVoiceQueueCleanlyWhileActive() {
    let t0 = Date(timeIntervalSince1970: 1_700_000_000)
    var s = LauncherState()
    s.status = .connected
    s.submittedText("Color this cat")
    #expect(s.status == .thinking && s.phase == .planning && s.goal == "Color this cat" && s.detail == "Starting…" && s.queue.isEmpty)

    s.received("agent.status", [
        "phase": "acting",
        "goal": "Color this cat",
        "steps": [["label": "Click Fill", "status": "running"]],
    ], now: t0.addingTimeInterval(1.2))

    // Submitting a second typed task while active queues optimistically without clobbering Task 1.
    s.submittedText("Draw the rest of the body")
    #expect(s.status == .acting && s.goal == "Color this cat" && s.steps.count == 1)
    #expect(s.queue == ["Draw the rest of the body"])

    // Spoken transcript while active updates transcript without wiping active Task 1 state.
    s.received("transcript.final", ["text": "and save it"], now: t0.addingTimeInterval(2.0))
    #expect(s.status == .acting && s.goal == "Color this cat" && s.transcript == "and save it" && !s.partial)

    s.takenOver()
    #expect(s.status == .takeover && s.phase == .takeover && s.queue.isEmpty)

    s.clearFinished()
    #expect(s.goal == nil && s.steps.isEmpty && s.reply.isEmpty && s.transcript.isEmpty && s.phase == .idle)
}

@Test func composerKeysSubmitAddLinesAndEscape() {
    #expect(composerKey(keyCode: 36, modifiers: []) == .submit)
    #expect(composerKey(keyCode: 76, modifiers: []) == .submit)
    #expect(composerKey(keyCode: 36, modifiers: .command) == .submit)
    #expect(composerKey(keyCode: 36, modifiers: .shift) == .newline)
    #expect(composerKey(keyCode: 36, modifiers: .option) == .newline)
    #expect(composerKey(keyCode: 36, modifiers: [.control]) == nil)
    #expect(composerKey(keyCode: 53, modifiers: []) == .escape)
    #expect(composerKey(keyCode: 0, modifiers: []) == nil)
    // Caps Lock and the function key do not change what Return does.
    #expect(composerKey(keyCode: 36, modifiers: [.capsLock, .function]) == .submit)
}

private func key(_ code: UInt16, _ chars: String, _ mods: NSEvent.ModifierFlags = []) -> NSEvent {
    NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0, windowNumber: 0, context: nil,
                     characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code)!
}

@MainActor @Test func composerTextViewHandlesReturnShiftReturnEscapeAndEditKeys() {
    let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 100), styleMask: [.titled], backing: .buffered, defer: true)
    let tv = ComposerNSTextView(frame: CGRect(x: 0, y: 0, width: 300, height: 72))
    window.contentView = tv
    window.makeFirstResponder(tv)
    var submitted = 0, escaped = 0
    tv.onSubmit = { submitted += 1 }
    tv.string = "first"
    tv.setSelectedRange(NSRange(location: 5, length: 0))

    tv.keyDown(with: key(36, "\r", .shift))
    #expect(tv.string == "first\n" && submitted == 0)
    tv.keyDown(with: key(36, "\r"))
    #expect(submitted == 1 && tv.string == "first\n")
    #expect(tv.performKeyEquivalent(with: key(36, "\r", .command)) && submitted == 2)

    // Escape goes to the island when it handles it, else to the text view.
    tv.keyDown(with: key(53, "\u{1b}"))
    #expect(escaped == 0)
    tv.onEscape = { escaped += 1 }
    tv.keyDown(with: key(53, "\u{1b}"))
    #expect(escaped == 1)

    #expect(tv.performKeyEquivalent(with: key(0, "a", .command)) && tv.selectedRange() == NSRange(location: 0, length: tv.string.count))
}

@Test func fillerFinalLeavesTheIslandAsItWas() {
    var s = LauncherState()
    s.status = .connected
    s.received("agent.status", ["phase": "done"])
    s.received("agent.message", ["text": "Drew the annotations."])
    #expect(!s.active)
    let before = s
    s.received("transcript.final", ["text": "Mm-hmm", "filler": true])
    #expect(s == before && s.status == .connected && !s.active && s.goal == nil && s.reply == "Drew the annotations.")

    // A real instruction starts a turn.
    s.received("transcript.final", ["text": "open a new tab"])
    #expect(s.active && s.phase == .planning && s.goal == "open a new tab" && s.reply.isEmpty)
}

@MainActor @Test func handsFreeWordsShowOnlyOnceTheyAreAnInstruction() {
    let m = IslandModel()
    (m.state.status, m.state.mic) = (.connected, true)
    m.state.received("transcript.partial", ["text": ""])
    #expect(m.statusText == "Hearing you")
    m.state.received("transcript.final", ["text": "", "filler": true])
    #expect(m.statusText == "Listening")
    m.state.received("transcript.partial", ["text": ""])
    m.state.received("transcript.final", ["text": ""])
    m.state.received("agent.status", ["phase": "planning", "detail": "Starting…"])
    #expect(m.statusText == "Thinking")
    var noise = m.state
    noise.received("transcript.dropped", ["reason": "not_directed"])
    noise.received("agent.status", ["phase": "listening"])
    #expect(!noise.active && !noise.partial && noise.transcript.isEmpty)
    m.state.received("transcript.final", ["text": "open Notes", "late": true])
    m.state.received("agent.status", ["phase": "acting", "goal": "open Notes"])
    #expect(m.statusText == "open Notes" && m.state.goal == "open Notes")
}

// MARK: Calm pill

@Test func parallelJobsAreParsedAndClearedWhenWorkEnds() {
    var s = LauncherState()
    s.received("agent.status", ["phase": "acting", "goal": "two things", "jobs": [
        ["id": "main", "goal": "Draw a cat", "phase": "acting", "detail": "Dragging the pen", "app": "Excalidraw"],
        ["id": "j1", "goal": "Reply to Sam", "phase": "planning", "app": "Mail"],
        ["id": "j2", "phase": "acting"],                        // no goal: skipped
        ["goal": "No id", "phase": "acting"],                   // no id: skipped
        ["id": 4, "goal": "Odd phase", "phase": "dancing"],     // a numeric id and an unknown phase still read
    ]])
    #expect(s.jobs == [
        ActiveJob(id: "main", goal: "Draw a cat", phase: .acting, detail: "Dragging the pen", app: "Excalidraw"),
        ActiveJob(id: "j1", goal: "Reply to Sam", phase: .planning, app: "Mail"),
        ActiveJob(id: "4", goal: "Odd phase", phase: .acting),
    ])
    // A status without jobs keeps them; null clears them.
    s.received("agent.status", ["phase": "acting", "detail": "still going"])
    #expect(s.jobs.count == 3)
    s.received("agent.status", ["phase": "acting", "jobs": NSNull()])
    #expect(s.jobs.isEmpty)
    for end in ["done", "idle", "takeover", "error"] {
        s.received("agent.status", ["phase": "acting", "jobs": [["id": 1, "goal": "x", "phase": "acting"]]])
        s.received("agent.status", ["phase": end])
        #expect(s.jobs.isEmpty)
    }
}


@Test func topMarkPlacementAndGrowth() {
    let screen = CGRect(x: 0, y: 0, width: 1512, height: 982)
    let visible = CGRect(x: 0, y: 40, width: 1512, height: 910)
    let first = islandInitialFrame(size: CGSize(width: 28, height: 28), visible: visible, screen: screen, safeTop: 38)
    #expect(first.midX == 756 && first.maxY == 938 + glassMargin)  // the glass 6 points below the notch
    let grown = resizedFrame(CGPoint(x: first.midX, y: first.maxY), to: CGSize(width: 260, height: 68), visible: visible, screen: screen)
    #expect(grown.midX == first.midX && grown.maxY == first.maxY)
    #expect(islandTargetSize(CGSize(width: 28.2, height: 28), current: CGSize(width: 28, height: 28)) == nil)
}

@MainActor @Test func topMarkStatesAndHitRegions() {
    let m = IslandModel()
    m.state.status = .connected
    #expect(m.idle)
    #expect(m.contains(CGPoint(x: 22, y: 22), size: CGSize(width: 44, height: 44)))
    #expect(!m.contains(.zero, size: CGSize(width: 44, height: 44)))
    m.state.mic = true
    #expect(m.statusText == "Listening")
    #expect(m.glassWidth == Look.listening.width)
    m.state.mic = false
    m.state.received("agent.status", ["phase": "acting", "goal": "Annotate the screen", "queue": ["one", "two"]])
    #expect(m.glassWidth == Look.working.width)
    #expect(!m.contains(CGPoint(x: 0, y: 2), size: CGSize(width: m.glassWidth + 2 * glassMargin, height: 100)))
    #expect(m.contains(CGPoint(x: 30, y: 50), size: CGSize(width: m.glassWidth + 2 * glassMargin, height: 100)))
    m.state.received("agent.status", ["phase": "waiting"])
    #expect(m.statusText == "Waiting for you" && m.state.active)
    m.state.received("computer.safety.started", ["what": "send the message"])
    #expect(m.glassState == .needsYou && m.glassWidth == Look.cardWidth)
    m.state = LauncherState()
    m.state.status = .connected
    m.composing = true
    let singleLine = m.composerHeight
    m.text = "one\ntwo\nthree\nfour"
    #expect(m.composerHeight > singleLine && m.composerHeight <= 80)
    m.composing = false
    (m.state.status, m.state.screenWaits) = (.connected, true)
    #expect(m.glassState == .notice && m.noticeText.hasPrefix("macOS still asks"))
    m.addTurn(ChatMessage(role: .agent, text: "Done."))
    #expect(m.showsAnswer && m.lastReply == "Done." && m.glassState == .done)
    m.dismiss()
    m.addTurn(ChatMessage(role: .error, text: "Could not reach the server"))
    #expect(m.bubble?.error == true && m.lastReply == "Could not reach the server")
    m.notice = "Needs Screen Recording permission"
    #expect(!m.idle && m.statusText.contains("permission"))
}

@MainActor @Test func renderTopMarkStatesOffscreen() throws {
    guard let dir = ProcessInfo.processInfo.environment["MW_PILL_RENDER_DIR"] else { return }
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    for file in try FileManager.default.contentsOfDirectory(at: URL(filePath: dir), includingPropertiesForKeys: nil) where file.pathExtension == "png" {
        try FileManager.default.removeItem(at: file)
    }
    func make(_ name: String) -> IslandModel {
        let m = IslandModel()
        m.state.status = .connected
        m.micBlocked = false
        switch name {
        case "blocked": m.micBlocked = true
        case "listening": m.state.mic = true
        case "speech":
            m.state.mic = true
            m.levels = micLevels(Array(repeating: 0.8, count: 21))
            m.state.transcript = "open the report and annotate the screen"
        case "working", "queued", "parallel", "working-listening":
            m.state.received("agent.status", ["phase": "acting", "goal": "Annotate the screen"])
            if name == "working-listening" { m.state.mic = true }
            if name == "queued" { m.state.queue = ["Send the report", "Close the tab"] }
            if name == "parallel" { m.state.jobs = [ActiveJob(id: "1", goal: "Mail", phase: .acting), ActiveJob(id: "2", goal: "Draw", phase: .acting)] }
        case "reply": m.addTurn(ChatMessage(role: .agent, text: "I annotated the chart and saved it to your files. Open Chat to inspect the complete reply and the saved artifact."))
        case "waiting": m.state.received("agent.status", ["phase": "waiting", "goal": "Annotate the screen"])
        case "long-approval": m.state.received("computer.safety.started", ["what": "send the message to alexandra.montgomery@international-research.example.com with subject Quarterly financial review and revised project delivery dates for the customer success and engineering teams, attaching Revenue_forecast_and_customer_retention_analysis_for_Q4_2026_final_review_copy.pdf. Include the revised revenue figures, the customer retention summary, the budget changes, and the project delivery schedule in the message body. Send it after the report is reviewed by Alexandra Montgomery and the regional finance committee"])
        case "approval": m.state.received("computer.safety.started", ["what": "send the message to the team"])
        case "typing": m.composing = true; m.text = "Annotate the chart and explain the change in revenue over the last three months."
        case "error": m.state.received("error", ["message": "Could not reach the server"])
        case "bubble", "bubble-listening", "bubble-working", "bubble-hover":
            if name == "bubble-listening" { m.state.mic = true }
            if name == "bubble-working" { m.state.received("agent.status", ["phase": "acting", "goal": "Annotate the screen"]) }
            m.addTurn(ChatMessage(role: .agent, text: "The laptop shows Safari with a city map. The monitor shows Mail and Calendar."))
            if name == "bubble-working" { m.state.received("agent.status", ["phase": "acting", "goal": "Find a table for four"]) }
            m.hovering = name == "bubble-hover"
        case "bubble-points":
            m.addTurn(ChatMessage(role: .agent, text: "- Leah: Suggests a boat trip to the island and asks if you can join. Any Sunday would suit her.\n- Kate: The lamps for the hall are here, but two of them have the wrong plug and will go back.\n- Scott: Asks who has the keys.\n- Priya: Sent the train tickets."))
        case "bubble-writing":
            m.state.received("agent.message.partial", ["text": "Aunt Bea's brownies need 3/4 cup sifted flour, 1/2 tsp baking powder, 1/4 tsp salt and 3 tbsp cocoa"])
        case "bubble-error":
            m.state.received("error", ["message": "The planner did not answer in 45 s."])
        case "bubble-long":
            m.addTurn(ChatMessage(role: .agent, text: String(repeating: "The report covers revenue, retention and the delivery plan for the next quarter. ", count: 8)))
        case "starting": m.state.micStarting = true
        case "permission": m.notice = "Needs Screen Recording permission"
        case "dropped": m.state.received("transcript.dropped", ["reason": "too_quiet"])
        case "handoff": m.state.received("voice.handoff", ["app": "Zoom"]); m.clock = Date()
        default: break
        }
        return m
    }
    func image(_ m: IslandModel, dark: Bool) throws -> NSBitmapImageRep {
        let host = NSHostingView(rootView: IslandView(model: m, actions: IslandActions()).background(Color(nsColor: dark ? NSColor(calibratedWhite: 0.10, alpha: 1) : NSColor(calibratedWhite: 0.94, alpha: 1))).environment(\.colorScheme, dark ? .dark : .light))
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let size = host.fittingSize
        #expect(size.width <= 380 && size.height < 700)
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(ceil(size.width)), pixelsHigh: Int(ceil(size.height)),
                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.size = size
        host.cacheDisplay(in: host.bounds, to: rep)
        return rep
    }
    for dark in [false, true] {
        let scheme = dark ? "dark" : "light"
        for name in ["idle", "blocked", "listening", "speech", "working", "queued", "parallel", "working-listening", "reply", "approval", "long-approval", "waiting", "typing", "error", "starting", "permission", "dropped", "handoff"] {
            let rep = try image(make(name), dark: dark)
            let backed = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: rep.pixelsWide + 32, pixelsHigh: rep.pixelsHigh + 32,
                                          bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                          colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: backed)
            (dark ? NSColor(calibratedWhite: 0.10, alpha: 1) : NSColor(calibratedWhite: 0.94, alpha: 1)).setFill()
            NSRect(x: 0, y: 0, width: backed.pixelsWide, height: backed.pixelsHigh).fill()
            rep.draw(in: CGRect(origin: CGPoint(x: 16, y: 16), size: rep.size))
            NSGraphicsContext.restoreGraphicsState()
            try backed.representation(using: .png, properties: [:])!.write(to: URL(filePath: dir).appending(path: "\(name)-\(scheme).png"))
        }
        let canvas = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2560, pixelsHigh: 1440, bitsPerSample: 8,
                                     samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: canvas)
        (dark ? NSColor(calibratedWhite: 0.10, alpha: 1) : NSColor(calibratedWhite: 0.94, alpha: 1)).setFill()
        NSRect(x: 0, y: 0, width: 2560, height: 1440).fill()
        (dark ? NSColor.darkGray : NSColor.lightGray).setFill()
        NSRect(x: 0, y: 1416, width: 2560, height: 24).fill()
        for (name, x) in [("idle", CGFloat(640)), ("working", CGFloat(1920))] {
            let rep = try image(make(name), dark: dark)
            rep.draw(in: CGRect(x: x - rep.size.width / 2, y: 1410 - rep.size.height, width: rep.size.width, height: rep.size.height))
        }
        NSGraphicsContext.restoreGraphicsState()
        try canvas.representation(using: .png, properties: [:])!.write(to: URL(filePath: dir).appending(path: "placement-2560x1440-\(scheme).png"))
        let names = ["idle", "blocked", "starting", "listening", "speech", "working", "queued", "parallel", "working-listening", "reply", "approval", "waiting", "typing", "error", "permission", "dropped", "handoff"]
        let sheet = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1120, pixelsHigh: 1320, bitsPerSample: 8,
                                    samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: sheet)
        (dark ? NSColor(calibratedWhite: 0.10, alpha: 1) : NSColor(calibratedWhite: 0.94, alpha: 1)).setFill()
        NSRect(x: 0, y: 0, width: 1120, height: 1320).fill()
        for (i, name) in names.enumerated() {
            let origin = CGPoint(x: 8 + (i % 3) * 372, y: 1320 - (i / 3 + 1) * 220)
            (name as NSString).draw(at: CGPoint(x: origin.x + 16, y: origin.y + 200),
                                   withAttributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: dark ? NSColor.white : NSColor.black])
            let rendered = NSImage(contentsOfFile: URL(filePath: dir).appending(path: "\(name)-\(scheme).png").path)!
            rendered.draw(at: origin, from: .zero, operation: .sourceOver, fraction: 1)
        }
        NSGraphicsContext.restoreGraphicsState()
        try sheet.representation(using: .png, properties: [:])!.write(to: URL(filePath: dir).appending(path: "states-\(scheme).png"))
        for name in ["idle", "working"] {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: canvas)
            (dark ? NSColor(calibratedWhite: 0.10, alpha: 1) : NSColor(calibratedWhite: 0.94, alpha: 1)).setFill()
            NSRect(x: 0, y: 0, width: 2560, height: 1440).fill()
            (dark ? NSColor.darkGray : NSColor.lightGray).setFill()
            NSRect(x: 0, y: 1416, width: 2560, height: 24).fill()
            let rep = try image(make(name), dark: dark)
            rep.draw(in: CGRect(x: 1280 - rep.size.width / 2, y: 1410 - rep.size.height, width: rep.size.width, height: rep.size.height))
            NSGraphicsContext.restoreGraphicsState()
            try canvas.representation(using: .png, properties: [:])!.write(to: URL(filePath: dir).appending(path: "placement-\(name)-\(scheme).png"))
        }
    }
    for name in ["bubble", "bubble-listening", "bubble-working", "bubble-hover", "bubble-points", "bubble-writing", "bubble-error", "bubble-long"] {
        for (page, dark) in [("white", false), ("dark", true)] {
            let view = IslandView(model: make(name), actions: IslandActions())
                .padding(24).background(Color(white: dark ? 0.10 : 1)).environment(\.colorScheme, dark ? .dark : .light)
            let host = NSHostingView(rootView: view)
            host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            // fittingSize leaves out the lines wrapped text adds.
            let size = NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: 2000, height: 4000))
            host.frame = CGRect(origin: .zero, size: size)
            host.layoutSubtreeIfNeeded()
            let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
            host.cacheDisplay(in: host.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])!.write(to: URL(filePath: dir).appending(path: "\(name)-\(page)-page.png"))
        }
    }
    let comparison = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1200, pixelsHigh: 240, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: comparison)
    NSColor(calibratedWhite: 0.10, alpha: 1).setFill()
    NSRect(x: 0, y: 0, width: 1200, height: 240).fill()
    for (i, name) in ["listening", "working"].enumerated() {
        let ours = try image(make(name), dark: true)
        let reference = NSBitmapImageRep(data: try Data(contentsOf: URL(filePath: "/tmp/mw/pill-ref/reference-\(name).png")))!
        reference.size = CGSize(width: reference.pixelsWide, height: reference.pixelsHigh)
        for (column, title, rep) in [(i * 2, "moonwalk \(name)", ours), (i * 2 + 1, "reference \(name)", reference)] {
            (title as NSString).draw(at: CGPoint(x: column * 300 + 16, y: 210), withAttributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.white])
            rep.draw(in: CGRect(x: CGFloat(column * 300) + (300 - rep.size.width) / 2, y: 180 - rep.size.height, width: rep.size.width, height: rep.size.height))
        }
    }
    NSGraphicsContext.restoreGraphicsState()
    try comparison.representation(using: .png, properties: [:])!.write(to: URL(filePath: dir).appending(path: "pill-comparison.png"))
}

@MainActor @Test func micOpeningShowsStartingUntilPCMAndClearsOnCancel() {
    let session = testSession()
    let model = IslandModel()
    session.q.sync { session.state.status = .connected }
    model.addTurn(ChatMessage(role: .agent, text: "Previous reply."))
    let generation = session.q.sync {
        let generation = session.beginMicOpening()
        session.micCapture = MicCapture { _ in }
        return generation
    }
    model.state = session.q.sync { session.state }
    #expect(model.state.micStarting && !model.state.mic && model.statusText == "Starting")
    #expect(model.showsAnswer && model.microphoneBusy)  // the reply stays while the mic opens
    #expect(!sent(session).contains { $0["type"] as? String == "voice.listening" })
    session.q.sync { session.micReady(generation) }
    model.state = session.q.sync { session.state }
    #expect(!model.state.micStarting && model.state.mic && model.statusText == "Listening")
    #expect(sent(session).last?["on"] as? Bool == true)
    session.q.sync { session.closeMic() }
    let cancelled = session.q.sync {
        let generation = session.beginMicOpening()
        session.micCapture = MicCapture { _ in }
        return generation
    }
    session.toggleMic()
    session.q.sync {}
    session.q.sync {}
    session.q.sync { session.micReady(cancelled) }
    model.state = session.q.sync { session.state }
    #expect(!model.state.micStarting && !model.state.mic && model.statusText != "Starting")
    #expect(session.q.sync { session.micCapture == nil })
}

@Test func islandUsesScreenCentreWithLeftAndRightDocks() {
    let screen = CGRect(x: 0, y: 0, width: 2560, height: 1440)
    for visible in [CGRect(x: 72, y: 0, width: 2488, height: 1415),
                    CGRect(x: 0, y: 0, width: 2488, height: 1415)] {
        let size = CGSize(width: 28, height: 28)
        let initial = islandInitialFrame(size: size, visible: visible, screen: screen, safeTop: 0)
        #expect(initial.midX == 1280 && initial.maxY == visible.maxY - 6 + glassMargin)
        let nearby = CGPoint(x: initial.minX + 12, y: initial.minY)
        let snapped = snapOrigin(nearby, size: size, visible: visible, screen: screen)
        #expect(snapped.snapped && snapped.origin.x + size.width / 2 == 1280)
        let dockCentre = CGPoint(x: visible.midX - size.width / 2, y: initial.minY)
        #expect(!snapOrigin(dockCentre, size: size, visible: visible, screen: screen).snapped)
        let grown = resizedFrame(CGPoint(x: initial.midX, y: initial.maxY), to: CGSize(width: 260, height: 68), visible: visible, screen: screen)
        #expect(grown.midX == 1280 && grown.maxY == initial.maxY)
        let left = snapOrigin(CGPoint(x: -100, y: -100), size: size, visible: visible, screen: screen)
        let right = snapOrigin(CGPoint(x: 3000, y: 2000), size: size, visible: visible, screen: screen)
        #expect(visible.insetBy(dx: -glassMargin, dy: -glassMargin).contains(CGRect(origin: left.origin, size: size)))
        #expect(visible.insetBy(dx: -glassMargin, dy: -glassMargin).contains(CGRect(origin: right.origin, size: size)))
    }
}

@Test func microphoneClickAndDragAreSeparate() {
    var press = MicPress()
    press.down(CGPoint(x: 10, y: 10))
    let clicked = press.up()
    #expect(clicked)
    press.down(CGPoint(x: 10, y: 10))
    let dragging = press.move(CGPoint(x: 14, y: 10))
    #expect(dragging)
    let draggedClick = press.up()
    #expect(!draggedClick)
}

@MainActor @Test func microphoneButtonDoesNotComposeOrTakeFocusAndRoutesPermission() {
    let island = Island()
    var calls: [String] = []
    island.onMic = { [weak island] in
        calls.append("mic")
        island?.model.state.mic.toggle()
    }
    island.onMicPermission = { calls.append("Permissions") }
    island.model.micBlocked = false
    island.model.state.received("agent.status", ["phase": "acting", "goal": "Draw a cat"])
    let button = MicButton()
    button.clicked = island.actions.mic
    #expect(button.acceptsFirstMouse(for: nil) && !button.acceptsFirstResponder)
    #expect(button.accessibilityPerformPress())
    #expect(calls == ["mic"] && !island.model.composing && !island.panel.canBecomeKey)
    #expect(island.model.state.active && island.model.state.mic)
    #expect(button.accessibilityPerformPress())
    #expect(!island.model.state.mic && island.model.state.active && !island.model.composing)
    island.model.micBlocked = true
    #expect(button.accessibilityPerformPress())
    #expect(calls == ["mic", "mic", "Permissions"] && island.model.micValue.contains("Blocked"))
}

@Test func microphoneToggleLeavesTaskRunningAndTaskStopLeavesMicOn() {
    let session = testSession()
    session.q.sync {
        session.state.received("agent.status", ["phase": "acting", "goal": "Draw a cat"])
        session.micCapture = MicCapture { _ in }
        session.state.mic = true
    }
    session.toggleMic()
    session.q.sync {}
    session.q.sync {}
    #expect(session.q.sync { !session.state.mic && session.state.active })
    session.q.sync { session.state.mic = true }
    session.stop()
    session.q.sync {}
    #expect(session.q.sync { session.state.mic && !session.state.active })
}

@MainActor @Test func composerOutsideClickKeepsDraftAndRepliesExpireSafely() {
    let model = IslandModel()
    model.micBlocked = false
    model.state.status = .connected
    #expect(model.idle && model.micValue == "Off")
    model.composing = true
    model.text = "Unsent draft"
    #expect(!model.outsideClick(CGPoint(x: 160, y: 22), size: CGSize(width: 320, height: 100)))
    #expect(model.outsideClick(CGPoint(x: 400, y: 22), size: CGSize(width: 320, height: 100)))
    #expect(!model.composing && model.text == "Unsent draft")
    model.addTurn(ChatMessage(role: .agent, text: "Done."))
    let old = model.replyID
    let short = model.replyDuration
    model.addTurn(ChatMessage(role: .agent, text: String(repeating: "Long reply. ", count: 20)))
    #expect(model.replyDuration > short && model.replyDuration <= 30)
    model.expireReply(old)
    #expect(model.showsAnswer)
    model.expireReply(model.replyID)
    #expect(!model.showsAnswer)
    model.state.micStarting = true
    #expect(model.micValue == "Starting")
    model.state.mic = true
    #expect(model.micValue == "On")
}

@MainActor @Test func anAnswerShowsWhileTheMicIsOnThroughAHandsFreeConversation() {
    let m = IslandModel()
    m.micBlocked = false
    var s = LauncherState()
    (s.status, s.mic) = (.connected, true)
    m.state = s
    #expect(m.glassState == .listening)
    (m.state.status, m.state.phase, m.state.goal) = (.thinking, .planning, "Is it raining in Pune?")
    #expect(m.glassState == .heard)
    m.state.received("agent.message.partial", ["text": "Not now; light rain"])
    #expect(m.bubble?.streaming == true && m.glassState == .done, "the answer as it is written")
    m.state.received("agent.message", ["text": "Not now; light rain after six."])
    (m.state.status, m.state.phase, m.state.goal) = (.connected, .done, nil)
    #expect(m.bubble?.streaming == false && m.glassState == .done && m.microphoneBusy, "it stays while the mic is on")
    // Room talk that is ignored neither closes it nor restarts its time.
    let timer = m.bubbleTimer
    m.state.dropped = DroppedTranscript(reason: "not_directed")
    #expect(m.glassState == .done && m.bubbleTimer == timer)
    m.state.dropped = nil
    m.state.partial = true  // the next words, not yet a request
    #expect(m.glassState == .done)
    m.expireReply(m.replyID)
    #expect(m.glassState == .listening, "after its time, the listening bar")
    (m.state.status, m.state.phase, m.state.goal) = (.thinking, .planning, "And tomorrow?")
    #expect(m.glassState == .heard, "the next request as today")
    (m.state.status, m.state.phase, m.state.goal) = (.connected, .done, nil)
    m.show(reply: "Which Pune do you mean, the city or the district?", error: false, streaming: false)
    #expect(m.glassState == .needsYou && m.microphoneBusy, "a question without choices")
    m.closeBubble()
    m.show(reply: "The weather service did not answer.", error: true, streaming: false)
    #expect(m.glassState == .problem && m.microphoneBusy, "an error")
}

@MainActor @Test func theIslandGetsTheMicsSizeBackAfterAnAnswerAtTheSamePlace() async throws {
    let island = Island()
    let mic = CGSize(width: 88, height: 88), answer = CGSize(width: 416, height: 273)
    island.pendingSize = mic
    island.applySize()
    let before = island.panel.frame
    for _ in 0..<10 {
        island.pendingSize = answer
        island.applySize()
        #expect(island.panel.frame.size == answer && island.panel.frame.maxY == before.maxY)
        island.pendingSize = mic
        island.applySize()
        try await Task.sleep(for: .milliseconds(650))  // the shrink waits 0.5 s for the spring
        #expect(island.panel.frame == before)
    }
}

@MainActor @Test func aShrinkThatTheContentTakesBackBeforeItsTimeIsDropped() async throws {
    let island = Island()
    let mic = CGSize(width: 88, height: 88), wide = CGSize(width: 416, height: 88), narrow = CGSize(width: 240, height: 88)
    island.pendingSize = mic
    island.applySize()
    island.pendingSize = wide
    island.applySize()
    #expect(island.panel.frame.size == wide)
    island.pendingSize = narrow  // the shrink waits 0.5 s for the spring
    island.applySize()
    try await Task.sleep(for: .milliseconds(200))
    island.pendingSize = wide  // the wide text again, before that
    island.applySize()
    try await Task.sleep(for: .milliseconds(650))
    #expect(island.panel.frame.size == wide, "the panel keeps the size of what it shows: \(island.panel.frame.size)")
}
