import AppKit
import Foundation
import SwiftUI
import Testing
@testable import MoonwalkClient

private let deck = #"{"id":"a1b2c3d4e5f6","title":"Q4 Launch Deck","kind":"slides","mime":"text/html","filename":"q4-launch-deck.html","size":8420,"created_at":1797669000.5,"instruction":"Make me a 5-slide deck about moonwalk","content_url":"/artifacts/a1b2c3d4e5f6/content","preview_text":"5 slides: Title, Architecture, Speed, Privacy, Next Steps"}"#

private func json(_ s: String) -> Data { Data(s.utf8) }

@Test func decodesArtifactsAndKeepsFetchesOnTheServersArtifactPaths() throws {
    let a = try JSONDecoder().decode(ArtifactItem.self, from: json(deck))
    #expect(a == ArtifactItem(id: "a1b2c3d4e5f6", title: "Q4 Launch Deck", kind: "slides", mime: "text/html", filename: "q4-launch-deck.html",
                              size: 8420, createdAt: 1797669000.5, instruction: "Make me a 5-slide deck about moonwalk",
                              previewText: "5 slides: Title, Architecture, Speed, Privacy, Next Steps"))
    #expect(a.isWeb && a.icon == "rectangle.on.rectangle.angled" && a.safeFilename == "q4-launch-deck.html")

    // Missing fields get defaults; a content_url elsewhere is replaced by the artifact's own path.
    for url in ["http://evil.example/x", "/telemetry/export", "/artifacts/../health", ""] {
        let b = try JSONDecoder().decode(ArtifactItem.self, from: json(#"{"id":"b1","kind":"video","size":"12","content_url":"\#(url)"}"#))
        #expect(b.contentUrl == "/artifacts/b1/content" && b.title == "Untitled" && b.size == 0 && !b.isWeb)
    }
    let c = ArtifactItem(id: "c/1", title: "x", kind: "image", filename: "../../.ssh/id_rsa.png")
    #expect(c.safeFilename == "id_rsa.png")
    #expect(ArtifactItem(id: "d-9", title: "x", kind: "code", filename: "").safeFilename == "d9")
}

@Test func markdownBlocksSplitHeadingsListsCodeAndParagraphs() {
    let text = """
    # Plan
    Some **bold** text
    and more.

    - one
    * two
    1. first
    12. twelfth
    ```swift
    let x = 1

    print(x)
    ```
    #hashtag is text
    """
    #expect(markdownBlocks(text) == [
        .heading(1, "Plan"),
        .paragraph("Some **bold** text\nand more."),
        .bullet("one"), .bullet("two"),
        .numbered("1", "first"), .numbered("12", "twelfth"),
        .code(language: "swift", text: "let x = 1\n\nprint(x)"),
        .paragraph("#hashtag is text"),
    ])
    #expect(markdownBlocks("```\nunclosed") == [.code(language: "", text: "unclosed")])
}

@MainActor @Test func chatStoreRecordsTheSessionThreadAndArtifacts() {
    let store = ChatStore()
    var opened: [(String?, Bool)] = [], offered: [String] = []
    store.open = { opened.append(($0, $1)) }
    store.created = { offered.append($0.id) }

    store.received("input.text.append", json(#"{"text":"  make a deck  "}"#))
    store.received("transcript.final", json(#"{"text":"about moonwalk"}"#))
    store.received("transcript.final", json(#"{"text":"  "}"#))
    store.state.received("agent.status", ["phase": "acting"])
    store.received("artifact.created", json(#"{"type":"artifact.created","artifact":\#(deck),"auto_open":true}"#))
    store.received("agent.message", json(#"{"text":"Here is your deck."}"#))
    store.received("error", json(#"{"message":"planner timed out"}"#))
    store.received("chat.open", json(#"{"type":"chat.open"}"#))

    let m = store.messages
    #expect(m.map(\.role) == [.user, .user, .agent, .agent, .error])
    #expect(m[0].text == "make a deck" && m[0].source == "typed" && m[1].source == "voice")
    #expect(m[2].artifact?.id == "a1b2c3d4e5f6" && m[2].text.isEmpty)
    #expect(m[3].text == "Here is your deck.")
    #expect(m[4].text == "planner timed out")
    // The agent's artifact opens the window without taking focus; "open chat" takes it.
    #expect(opened.map(\.0) == ["a1b2c3d4e5f6", nil] && opened.map(\.1) == [false, true])
    #expect(offered == ["a1b2c3d4e5f6"])

    // The library merges with the session's artifacts, newest first, each once.
    store.library = [ArtifactItem(id: "old", title: "Old", kind: "markdown"), ArtifactItem(id: "a1b2c3d4e5f6", title: "Q4 Launch Deck", kind: "slides")]
    #expect(store.artifacts.map(\.id) == ["a1b2c3d4e5f6", "old"])

    store.draft = "  next  "
    var sentText: [String] = []
    store.send = { sentText.append($0) }
    store.submit()
    store.submit()
    #expect(sentText == ["next"] && store.draft.isEmpty)
}

@Test func sessionForwardsChatEventsAndTypedInstructions() {
    let s = testSession(), seen = Log<String>()
    s.onMessage = { type, _ in seen.add(type) }
    s.sendText("open calculator")
    s.q.sync {}
    for line in [#"{"type":"transcript.final","text":"hello"}"#, #"{"type":"agent.message","text":"hi"}"#,
                 #"{"type":"error","message":"boom"}"#, #"{"type":"artifact.created","artifact":\#(deck),"auto_open":true}"#,
                 #"{"type":"chat.open"}"#, #"{"type":"models.changed","id":"claude-cli"}"#] {
        receive(s, line)
    }
    #expect(seen.all == ["input.text.append", "transcript.final", "agent.message", "error", "artifact.created", "chat.open", "models.changed"])
}

@MainActor @Test func islandOffersLongRepliesAndArtifactsInChat() {
    let m = IslandModel()
    #expect(!m.showsAnswer)
    m.state.reply = String(repeating: "word ", count: 50)
    #expect(m.showsAnswer && m.lastReply?.hasPrefix("word ") == true)
    m.state.reply = ""
    m.artifact = ArtifactItem(id: "a1", title: "Q4 Launch Deck", kind: "slides")
    #expect(m.showsAnswer && m.artifact?.id == "a1")

    // A new task clears the offer.
    let island = Island()
    defer { island.panel.orderOut(nil) }
    island.model.artifact = m.artifact
    var busy = LauncherState()
    busy.status = .thinking
    island.update(busy)
    #expect(island.model.artifact == nil)
}

@Test func chatWindowOpensOnTheScreenInUse() {
    let left = CGRect(x: 0, y: 0, width: 1512, height: 982), right = CGRect(x: 1512, y: -200, width: 2560, height: 1440)
    let visible = CGRect(x: 1512, y: -200, width: 2560, height: 1410), window = CGRect(x: 100, y: 100, width: 980, height: 680)
    #expect(chatFrame(window, open: true, screen: left, visible: left) == window)  // where the user put it
    #expect(chatFrame(window, open: true, screen: right, visible: visible) == CGRect(x: 2302, y: 165, width: 980, height: 680))
    #expect(chatFrame(window, open: false, screen: left, visible: left) == CGRect(x: 266, y: 151, width: 980, height: 680))
    let small = CGRect(x: 0, y: 0, width: 800, height: 600)
    #expect(chatFrame(window, open: false, screen: small, visible: small) == small)
}

@MainActor @Test func chatWindowJoinsAFullScreenSpaceOnlyWhileOpening() async {
    let w = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 200), styleMask: [.titled, .resizable], backing: .buffered, defer: true)
    w.isReleasedWhenClosed = false
    for _ in 0..<2 {  // the second time as well
        var opening: NSWindow.CollectionBehavior = []
        openHere(w) { opening = w.collectionBehavior }
        #expect(opening == [.moveToActiveSpace, .fullScreenAuxiliary])
        #expect(await until(2) { w.collectionBehavior == [.moveToActiveSpace, .fullScreenPrimary] })
    }
}

/// The chat window is one of this app's windows: the agent's clicks avoid it, and opening it for an artifact
/// leaves keyboard focus alone.
@MainActor @Test(.enabled(if: screenTests)) func chatWindowJoinsOwnFramesWithoutTakingFocus() async throws {
    _ = NSApplication.shared
    let dir = FileManager.default.temporaryDirectory.appending(path: "mw-chat-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let app = AppController(source: dir, defaults: TestDefaults(), environment: ["MOONWALK_SUPPORT_DIR": dir.path])
    let s = testSession()
    app.island.session = s
    launcherFocused.store(false, ordering: .sequentiallyConsistent)

    app.openChat(artifact: nil, focus: false)
    let w = try #require(app.chatWindow)
    defer { w.close() }
    #expect(w.isVisible && !w.isKeyWindow && w.title == "Chat & Files")
    #expect(w.isOnActiveSpace && w.screen == NSScreen.main)
    // Not `chat.onScreen`: macOS tells that in an event, and tests have no event loop.
    #expect(await until(3) { w.collectionBehavior.contains(.fullScreenPrimary) })
    let focused = launcherFocused.load(ordering: .sequentiallyConsistent)
    #expect(!focused)
    let h = NSScreen.screens.first?.frame.height ?? 0
    #expect(s.q.sync { s.ownFrames.contains(topLeft(w.frame, primaryHeight: h)) })

    w.close()
    #expect(await until(2) { s.q.sync { !s.ownFrames.contains(topLeft(w.frame, primaryHeight: h)) } })
}

// MARK: HTTP

private let fakeArtifactServer = """
import base64, http.server, json, os, sys, threading

ITEMS = [json.loads(r'''\(deck)'''),
         {"id": "md1", "title": "Notes", "kind": "markdown", "mime": "text/markdown", "filename": "notes.md", "content_url": "/artifacts/md1/content"},
         {"id": "v1", "title": "Clip", "kind": "video", "mime": "video/mp4", "filename": "clip.mp4", "content_url": "/artifacts/v1/content"}]
BODIES = {"a1b2c3d4e5f6": b"<h1>Slide 1</h1>", "md1": b"# Notes\\n- one", "v1": base64.b64decode("\(previewMedia["mp4"]!)")}

class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.headers.get("X-Moonwalk-Token") != os.environ["MOONWALK_TOKEN"]:
            self.send_response(403); self.end_headers(); return
        if self.path == "/health":
            return self._send(b'{"ok": true}')
        if self.path.startswith("/artifacts?"):
            return self._send(json.dumps({"items": ITEMS}).encode())
        parts = self.path.split("/")
        if len(parts) == 4 and parts[3] == "content" and parts[2] in BODIES:
            return self._send(BODIES[parts[2]])
        self.send_response(404); self.end_headers()

    def do_DELETE(self):
        global ITEMS
        ITEMS = [i for i in ITEMS if "/artifacts/" + i["id"] != self.path]
        self._send(b'{"ok": true}')

    def _send(self, body):
        self.send_response(200); self.end_headers(); self.wfile.write(body)

    def log_message(self, *a): pass

def bye(): sys.stdin.read(); os._exit(0)
threading.Thread(target=bye, daemon=True).start()
http.server.HTTPServer(("127.0.0.1", int(os.environ["MOONWALK_PORT"])), H).serve_forever()
"""

@MainActor @Test func chatStoreLoadsPreviewsAndDeletesOverHTTP() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "mw-art-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: dir) }
    let sup = ServerSupervisor(source: FileManager.default.temporaryDirectory, support: dir,
                               command: ["/usr/bin/python3", "-c", fakeArtifactServer])
    defer { sup.stopAndWait() }
    var port = 0
    sup.start()
    #expect(await until { if case .ready(let p) = sup.state { port = p; return true }; return false })

    let store = ChatStore()
    store.api = ServerAPI(port: port, token: sup.token)
    await store.loadLibrary()
    #expect(store.library.map(\.id) == ["a1b2c3d4e5f6", "md1", "v1"] && store.notice == nil)

    store.select("a1b2c3d4e5f6")
    #expect(store.showPreview)
    #expect(await until { store.preview == .text("<h1>Slide 1</h1>") })
    store.select("md1")
    #expect(await until { store.preview == .text("# Notes\n- one") })
    store.select("v1")
    #expect(await until { if case .video = store.preview { true } else { false } })
    if case .video(let url) = store.preview {
        #expect(url.lastPathComponent == "clip.mp4" && (try? Data(contentsOf: url))?.count == 3260)
    }

    store.delete(store.library[2])
    #expect(await until { store.library.count == 2 && store.selectedId == nil && store.preview == nil })
    store.select("missing")
    #expect(store.preview == nil && store.selected == nil)

    store.api = nil
    store.delete(store.library[0])
    #expect(await until { store.notice?.hasPrefix("The file could not be deleted") == true } && store.library.count == 2)
}

// MARK: Rendering

@MainActor @Test func chatWindowRendersInLightAndDark() throws {
    let store = ChatStore()
    store.state.received("agent.status", ["phase": "acting"])
    store.received("input.text.append", json(#"{"text":"Summarise the launch plan and make me a deck"}"#))
    store.received("agent.message", json(###"{"text":"## Launch plan\n- **Speed**: local fast lane\n- Privacy first\n```bash\nmoonwalk --help\n```"}"###))
    store.received("artifact.created", json(#"{"artifact":\#(deck),"auto_open":false}"#))
    store.library = [ArtifactItem(id: "md1", title: "Notes", kind: "markdown")]
    store.showPreview = true
    store.selectedId = "md1"
    store.preview = .text("# Notes\n\n- one\n- two\n\n```\ncode\n```")

    for scheme in [ColorScheme.light, .dark] {
        // A window draws this background; the offscreen view does not.
        let host = NSHostingView(rootView: ChatView(store: store).background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, scheme))
        host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        host.frame = CGRect(x: 0, y: 0, width: 980, height: 680)
        host.layoutSubtreeIfNeeded()
        #expect(host.bounds.size == CGSize(width: 980, height: 680))
        if let out = ProcessInfo.processInfo.environment["MW_RENDER_DIR"], let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: URL(filePath: out).appending(path: "chat-\(scheme).png"))
        }
    }

    // The island with the artifact offer and the Chat button.
    let island = IslandModel()
    island.state.status = .connected
    island.state.reply = "Here is your deck."
    island.artifact = ArtifactItem(id: "a1", title: "Q4 Launch Deck", kind: "slides")
    var actions = IslandActions()
    (actions.telemetry, actions.chat) = ({}, { _ in })
    for scheme in [ColorScheme.light, .dark] {
        let host = NSHostingView(rootView: IslandView(model: island, actions: actions).environment(\.colorScheme, scheme))
        host.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        host.frame = CGRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        #expect(host.fittingSize.width <= Look.cardWidth + 2 * glassMargin)  // the answer as a card
        if let out = ProcessInfo.processInfo.environment["MW_RENDER_DIR"], let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
            host.cacheDisplay(in: host.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(to: URL(filePath: out).appending(path: "island-\(scheme).png"))
        }
    }
}
