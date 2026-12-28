import AppKit
import Foundation
import SwiftUI
import Testing
@testable import MoonwalkClient

@MainActor @Test func islandAlwaysAllowSendsTheDecisionWithAlways() {
    let island = Island()
    let s = testSession()
    island.session = s
    defer { island.panel.orderOut(nil) }
    receive(s, #"{"type":"computer.safety.started","id":"c1","what":"click Send"}"#)
    island.actions.decide(true, true)
    s.q.sync {}
    let last = sent(s).last
    #expect(last?["type"] as? String == "computer.safety.decision" && last?["allowed"] as? Bool == true && last?["always"] as? Bool == true)
    receive(s, #"{"type":"computer.safety.started","id":"c2","what":"click Send"}"#)
    island.actions.decide(true, false)
    s.q.sync {}
    #expect(sent(s).last?["id"] as? String == "c2" && sent(s).last?["always"] == nil)
}

@MainActor @Test func fillerFinalIsNotRecordedAndKeepsTheIslandReply() {
    let store = ChatStore(), island = IslandModel()
    store.added = { island.addTurn($0) }
    store.received("agent.message", Data(#"{"text":"Drew the annotations."}"#.utf8))
    store.received("transcript.final", Data(#"{"text":"Mm-hmm","filler":true}"#.utf8))
    #expect(store.messages.map(\.text) == ["Drew the annotations."] && island.latest?.text == "Drew the annotations.")
    store.received("transcript.final", Data(#"{"text":"open a new tab"}"#.utf8))
    #expect(store.messages.count == 2 && island.latest == nil)
}

@MainActor @Test func speechForSomeoneElseIsTakenBack() {
    let store = ChatStore(), dropped: [String: Any] = ["reason": "not_directed"]
    store.received("agent.message", Data(#"{"text":"Drew the annotations."}"#.utf8))
    store.received("transcript.final", Data(#"{"text":"Maybe."}"#.utf8))
    for _ in 0..<2 { store.received("transcript.dropped", Data(#"{"reason":"not_directed"}"#.utf8)) }
    #expect(store.messages.map(\.text) == ["Drew the annotations."])

    var s = LauncherState()
    s.received("transcript.final", ["text": "Maybe."])
    s.received("transcript.dropped", dropped)
    #expect(s.goal == nil && s.phase == .idle && s.transcript.isEmpty && s.dropped == nil)
    s.received("agent.status", ["phase": "acting", "goal": "Play the game."])
    s.received("transcript.partial", ["text": "Maybe"])
    s.received("transcript.dropped", dropped)
    #expect(s.goal == "Play the game." && s.phase == .acting && s.transcript.isEmpty)
}

@MainActor @Test func speechInPiecesIsOneMessageInTheWindow() {
    let store = ChatStore(), t = Date()
    func say(_ text: String, _ after: Double, _ source: String = "voice") { store.messages.append(ChatMessage(role: .user, text: text, source: source, at: t + after)) }
    say("Compare the flour prices", 0)
    say("for, uh, January.", 25)
    say("in rupees", 50)
    #expect(store.thread.map(\.text) == ["Compare the flour prices for, uh, January. in rupees"] && store.thread[0].at == t && store.messages.count == 3)
    say("Maybe.", 52)
    store.received("transcript.dropped", Data(#"{"reason":"not_directed"}"#.utf8))
    #expect(store.thread.map(\.text) == ["Compare the flour prices for, uh, January. in rupees"])
    say("Send it", 90)
    say("typed", 91, "typed")
    say("to Maya", 92)
    store.received("agent.message", Data(#"{"text":"Sent."}"#.utf8))
    say("Thanks", 93)
    #expect(store.thread.map(\.text).suffix(5) == ["Send it", "typed", "to Maya", "Sent.", "Thanks"])
}

@Test func aShortAnswerOfTwoSentencesHasATitleInTheWindow() {
    let short = "On Thursday. Six bags are left."
    #expect(titleAndRest(short, shortIsTitle: false) == ("On Thursday", "Six bags are left."))
    #expect(titleAndRest(short) == ("On Thursday. Six bags are left", ""))
    let table = "| No. | Item |\n|---|---|\n| 1 | Flour |"
    #expect(titleAndRest(table) == ("", table))
    #expect(titleAndRest("Sent", shortIsTitle: false) == ("Sent", "") && titleAndRest("It is 3.5 km.", shortIsTitle: false) == ("It is 3.5 km", ""))
}

@MainActor @Test func theConversationOpensAtItsEndAndFollowsNewMessages() async throws {
    func opened(_ count: Int) throws -> (ChatStore, NSWindow, NSScrollView) {
        let store = ChatStore()
        store.messages = (0..<count).map { ChatMessage(role: .agent, text: String(repeating: "The mill asks 31 for a kilo. ", count: 1 + $0 % 9)) }
        let window = glassNSWindow(ChatView(store: store), title: "Chat", size: CGSize(width: 700, height: 500), minSize: .zero)
        window.contentView!.layoutSubtreeIfNeeded()
        func find(_ v: NSView) -> [NSScrollView] { (v as? NSScrollView).map { [$0] } ?? v.subviews.flatMap(find) }
        return (store, window, try #require(find(window.contentView!).max { $0.frame.height < $1.frame.height }))
    }
    /// The last message is in view; the space below it is 16, or 17 when rounded.
    func below(_ s: NSScrollView) -> CGFloat { s.documentView!.frame.height - s.documentVisibleRect.maxY }
    func atEnd(_ s: NSScrollView) -> Bool { below(s) < 18 }
    let (store, window, long) = try opened(200)
    let first = below(long)
    var waits = 0
    while !atEnd(long), waits < 500 {
        waits += 1
        try await Task.sleep(for: .milliseconds(20))
        window.contentView!.layoutSubtreeIfNeeded()
    }
    #expect(long.documentView!.frame.height > 2000 && atEnd(long), "\(first) below the view at first, \(below(long)) after 10 s, height \(long.documentView!.frame.height)")
    print("the conversation opened \(first) from its end and was there after \(waits) waits of 20 ms")
    let height = long.documentView!.frame.height
    store.messages.append(ChatMessage(role: .agent, text: "The price holds."))
    // The new message, 23 high, is in view. The list estimates its height: there can be empty space below the last message until the user scrolls.
    for _ in 0..<500 where long.documentVisibleRect.maxY < height + 5 {
        try await Task.sleep(for: .milliseconds(20))
        window.contentView!.layoutSubtreeIfNeeded()
    }
    #expect(long.documentVisibleRect.maxY >= height + 5)
    let (_, _, short) = try opened(1)
    #expect(short.documentVisibleRect.minY <= 0)
}

/// The window lies under the desktop picture: nobody sees it, but it gets clicks as on the screen.
@MainActor @Test func theControlsInTheTopStripTakeClicks() async throws {
    _ = NSApplication.shared
    let store = ChatStore()
    var did: [String] = []
    store.askWhere = { did.append("save \($0)"); return nil }
    store.openFile = { did.append("open \($0.lastPathComponent)"); return true }
    store.messages = [ChatMessage(role: .agent, text: "The mill asks 31 for a kilo.")]
    store.library = [ArtifactItem(id: "a1", title: "Prices", kind: "markdown", filename: "prices.md")]
    (store.selectedId, store.preview, store.showPreview) = ("a1", .text("One line"), true)
    let w = glassNSWindow(ChatView(store: store), title: "Chat", size: CGSize(width: 980, height: 680), minSize: .zero)
    func views(_ v: NSView) -> [NSScrollView] { (v as? NSScrollView).map { [$0] } ?? v.subviews.flatMap(views) }
    w.contentView!.layoutSubtreeIfNeeded()
    // No text reaches into the strip.
    #expect(views(w.contentView!).allSatisfy { $0.convert($0.bounds, to: nil).maxY <= 680 - ChatView.stripHeight })

    w.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 10)
    w.animationBehavior = .none
    w.orderFrontRegardless()
    defer { w.orderOut(nil) }
    /// Clicks `x` in the strip until `done`.
    func click(_ x: CGFloat, until done: () -> Bool) async throws {
        for _ in 0..<5 where !done() {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                NSApp.sendEvent(NSEvent.mouseEvent(with: type, location: CGPoint(x: x, y: 680 - ChatView.stripHeight / 2), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: w.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!)
                try await Task.sleep(for: .milliseconds(30))
            }
            for _ in 0..<20 where !done() { try await Task.sleep(for: .milliseconds(20)) }
        }
        #expect(done(), "x \(x): \(did)")
    }
    try await click(873) { did.contains("save prices.md") }
    try await click(911) { did.contains("open prices.md") }
    // The file menu would open on the screen, so it is not clicked: its click goes where that on the buttons goes.
    func hit(_ x: CGFloat) -> NSView? { w.contentView!.superview!.hitTest(CGPoint(x: x, y: 680 - ChatView.stripHeight / 2)) }
    #expect(hit(520) != nil && hit(520) === hit(873))
    try await click(949) { !store.showPreview }
    try await click(945) { store.showPreview }
}

@MainActor @Test func aTextIsSelectableSoonAfterItAppearsAndLooksTheSame() async throws {
    let text = "The mill is cheapest. It asks **31** for a kilo:\n\n- Mill, in a line that is long enough to wrap in this narrow window\n- Market 35\n\nThe price holds."
    let host = NSHostingView(rootView: ChatEntry(message: ChatMessage(role: .agent, text: text)) { _ in }.frame(width: 400))
    let window = NSWindow(contentRect: CGRect(origin: .zero, size: host.fittingSize), styleMask: .borderless, backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = host
    func views(_ v: NSView) -> [NSView] { [v] + v.subviews.flatMap(views) }
    /// What is selected in each view after Select All.
    func selected() -> [String] {
        views(host).compactMap {
            // The text field that shows it in an app built with the SDK of macOS 26 takes no focus this way.
            if let field = $0 as? NSTextField {
                field.selectText(nil)
            } else {
                guard $0.acceptsFirstResponder, window.makeFirstResponder($0) else { return nil }
                window.firstResponder?.tryToPerform(#selector(NSText.selectAll(_:)), with: nil)
            }
            defer { window.makeFirstResponder(nil) }
            return (window.firstResponder as? NSAccessibilityProtocol)?.accessibilitySelectedText()
                ?? ($0 as? NSTextField).flatMap { $0.isSelectable ? $0.stringValue : nil }
        }
    }
    func selectable() -> Bool { ["It asks 31 for a kilo", "long enough to wrap", "The price holds."].allSatisfy { t in selected().contains { $0.contains(t) } } }
    func picture() throws -> Data? {
        let r = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: r)
        return r.tiffRepresentation
    }
    host.layoutSubtreeIfNeeded()
    let before = try picture(), size = host.fittingSize
    #expect(!selectable())
    for _ in 0..<600 where !selectable() {
        try await Task.sleep(for: .milliseconds(50))
        host.layoutSubtreeIfNeeded()
    }
    #expect(selectable(), "\(selected()) in \(views(host).map { type(of: $0) })")
    #expect(try picture() == before && host.fittingSize == size)
}

@MainActor @Test func onlyAPageWithoutColoursFollowsTheWindow() {
    func plain(_ page: String, _ kind: String = "html") -> Bool { ArtifactWebView.plain(page, kind: kind) }
    for page in ["<style>h1{font-size:21px}</style><h1>Flour, colour and background</h1>", "<style>td{border:1px solid #8886;color: inherit}</style>",
                 "<style>tr.best td{background:#22c55e33}</style>", "<style>p{background-color: rgba(127, 127, 127, .15)}</style>",
                 "<style>p{background:rgb(34 197 94 / 20%)}</style>"] { #expect(plain(page), "\(page)") }
    for page in ["<body bgcolor=white>x", "<style>p{COLOR:red}</style>", "<style>.card{background:#fff}</style>", "<style>p{background: rgba(0,0,0,1)}</style>",
                 "<style>body{background-image:linear-gradient(red,blue)}</style>", "<script>e.style.color = 'red'</script>",
                 "<svg><text>x</text></svg>"] { #expect(!plain(page), "\(page)") }
    #expect(!plain("x", "svg"))
}
