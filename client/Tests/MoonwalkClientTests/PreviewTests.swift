import AppKit
import AVKit
import SwiftUI
import Testing
import WebKit
@testable import MoonwalkClient

/// Answers `/artifacts/{id}/content` on port 1 from memory, so no server process runs.
final class ArtifactFiles: URLProtocol {
    nonisolated(unsafe) static var files: [String: Data] = [:]
    static let lock = NSLock()

    static func add(_ id: String, _ data: Data?) { lock.withLock { files[id] = data } }
    override static func canInit(with r: URLRequest) -> Bool { r.url?.host() == "127.0.0.1" && r.url?.port == 1 }
    override static func canonicalRequest(for r: URLRequest) -> URLRequest { r }
    override func startLoading() {
        let id = request.url!.pathComponents.dropFirst(2).first ?? ""
        let data = request.url!.pathComponents.count == 2 ? Self.lock.withLock { Self.files["list"] } : Self.lock.withLock { Self.files[id] }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: data == nil ? 404 : 200, httpVersion: nil,
                                                              headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data ?? Data())
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// The store and its preview pane in a window that is never put on screen.
@MainActor private final class Pane {
    let store = ChatStore()
    let window: NSWindow

    init(dark: Bool = false) {
        URLProtocol.registerClass(ArtifactFiles.self)
        store.api = ServerAPI(port: 1, token: "t")
        window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 440), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let host = NSHostingView(rootView: ArtifactPane(store: store))
        // As in the app's window: without it the content makes the window taller.
        host.sizingOptions = []
        window.contentView = host
    }

    /// Sends `artifact.created` as the server does, opens the artifact, and waits until its preview is loaded.
    func open(_ kind: String, _ file: String, _ data: Data, id: String = UUID().uuidString) async throws -> ArtifactPreview {
        ArtifactFiles.add(id, data)
        store.received("artifact.created", Data(#"{"artifact":{"id":"\#(id)","title":"Sample","kind":"\#(kind)","filename":"\#(file)"},"auto_open":true}"#.utf8))
        store.select(id)
        #expect(await until { self.store.preview != nil })
        window.contentView?.layoutSubtreeIfNeeded()
        return try #require(store.preview)
    }

    func find<V: NSView>(_ type: V.Type) -> V? {
        func search(_ v: NSView) -> V? { v as? V ?? v.subviews.lazy.compactMap(search).first }
        return window.contentView.flatMap(search)
    }

    /// The page as the web view draws it, once something is in it.
    func page() async throws -> NSBitmapImageRep {
        #expect(await until { self.find(WKWebView.self) != nil })
        let web = try #require(find(WKWebView.self))
        for _ in 0..<50 {
            if let shot = try? await web.takeSnapshot(configuration: nil), let rep = bitmap(shot), hasContent(rep) {
                try keep(rep, "\(store.selected?.kind ?? "")\(window.appearance?.name == .darkAqua ? "-dark" : "")")
                return rep
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        return try #require(try await bitmap(web.takeSnapshot(configuration: nil)))
    }

    /// Sends `artifact.writing` as the server does; without `text` it does not come.
    func write(_ id: String, _ kind: String, _ text: String?) throws {
        var message: [String: Any] = ["artifact": ["id": id, "kind": kind, "title": "Sample"]]
        message["content"] = text
        store.received("artifact.writing", try JSONSerialization.data(withJSONObject: message))
        window.contentView?.layoutSubtreeIfNeeded()
    }

    /// The finished artifact with `id`.
    func finish(_ id: String, _ kind: String, _ text: String) {
        ArtifactFiles.add(id, Data(text.utf8))
        store.received("artifact.created", Data(#"{"artifact":{"id":"\#(id)","title":"Sample","kind":"\#(kind)"},"auto_open":true}"#.utf8))
    }

    /// Whether the script gives this text within 10 s.
    func shows(_ s: String, _ text: String) async -> Bool {
        for _ in 0..<100 {
            window.contentView?.layoutSubtreeIfNeeded()
            if (try? await js(s)) == text { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    func js(_ s: String) async throws -> String? {
        try await #require(find(WKWebView.self)).evaluateJavaScript(s) as? String
    }
}

/// Notes each link and file chooser that a page asks the app for, with its time and whether a click still allowed it.
private final class Asks: NSObject, WKNavigationDelegate, WKUIDelegate {
    private let app: NSObject
    private unowned let web: ArtifactWebView.Page
    private(set) var all: [String] = []

    init(of web: ArtifactWebView.Page) {
        (app, self.web) = (web.uiDelegate as! NSObject, web)
        super.init()
        (web.navigationDelegate, web.uiDelegate) = (self, self)
    }

    override func responds(to s: ObjectiveC.Selector!) -> Bool { super.responds(to: s) || app.responds(to: s) }
    override func forwardingTarget(for s: ObjectiveC.Selector!) -> Any? {
        let name = "\(s!)"
        for what in ["decidePolicyForNavigationAction", "runOpenPanel"] where name.contains(what) {
            all.append(String(format: "%@ at %.3f %@", what, CACurrentMediaTime(), web.inUse ? "allowed" : "refused"))
        }
        return app
    }
}

private func bitmap(_ i: NSImage) -> NSBitmapImageRep? { i.tiffRepresentation.flatMap(NSBitmapImageRep.init) }

/// Whether the picture has more than one colour.
private func hasContent(_ rep: NSBitmapImageRep) -> Bool {
    let p = rep.cgImage.map { pixels($0, every: 7) } ?? []
    return p.contains { ($0 ^ p[0]) & 0xE0E0E0 != 0 }
}

/// Writes the picture to MW_RENDER_DIR when that is set.
private func keep(_ rep: NSBitmapImageRep, _ name: String) throws {
    guard let out = ProcessInfo.processInfo.environment["MW_RENDER_DIR"] else { return }
    try rep.representation(using: .png, properties: [:])?.write(to: URL(filePath: out).appending(path: "preview-\(name).png"))
}

private let circle = ##"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 400 200"><circle cx="100" cy="100" r="60" fill="#38bdf8"/></svg>"##

private let remotePage = ##"""
<!doctype html><body><h1>Local</h1><a id="link" href="#end">end</a>
<script>
const seen = {}, out = (k, v) => { seen[k] = v; if (Object.keys(seen).length == 2) document.title = JSON.stringify(seen) }
const i = new Image(); i.onerror = () => out('img', 'blocked'); i.onload = () => out('img', 'loaded'); i.src = 'http://127.0.0.1:PORT/x.png'
fetch('http://127.0.0.1:PORT/x').then(() => out('fetch', 'loaded'), () => out('fetch', 'blocked'))
</script><p id="end" style="margin-top:3000px">End</p></body>
"""##

/// One at a time: each web view starts processes of its own.
@MainActor @Suite(.serialized) struct PreviewTests {
    @Test func offlineRulesCompile() async throws {
        let store = try #require(WKContentRuleListStore.default())
        let rules = try await store.compileContentRuleList(forIdentifier: "moonwalk-test", encodedContentRuleList: ArtifactWebView.offlineRules)
        #expect(rules != nil)
    }

    @Test func theAnswerCardGetsThePictureOfAnImageOnly() async throws {
        let pane = Pane()
        ArtifactFiles.add("answer-card", MenuBarMark.ready.image.tiffRepresentation)
        #expect(await pane.store.images(ArtifactItem(id: "answer-card", title: "x", kind: "image", filename: "x.png")).map(\.size) == [NSSize(width: 18, height: 18)])
        #expect(await pane.store.images(ArtifactItem(id: "answer-card", title: "x", kind: "html", filename: "x.html")).isEmpty)
        #expect(await pane.store.images(ArtifactItem(id: "not-there", title: "x", kind: "image", filename: "x.png")).isEmpty)
    }

    @Test func svgPagesAndSlidesAreDrawn() async throws {
        let pane = Pane()
        _ = try await pane.open("svg", "a.svg", Data(circle.utf8))
        #expect(hasContent(try await pane.page()))

        _ = try await pane.open("html", "a.html", Data(##"<body style="background:#fde047"><h1>Hello</h1></body>"##.utf8))
        #expect(hasContent(try await pane.page()))

        // The deck as the server makes it.
        let server = URL(filePath: #filePath).appending(path: "../../../../server").standardized
        let p = Process(), out = Pipe()
        p.executableURL = URL(filePath: "/usr/bin/python3")
        p.arguments = ["-B", "-c", "import artifacts; print(artifacts.render_slides_html('Deck', '# One\\n- a\\n---\\n# Two')[0])"]
        (p.currentDirectoryURL, p.standardOutput) = (server, out)
        try p.run()
        let deck = out.fileHandleForReading.readDataToEndOfFile()
        #expect(deck.count > 1000)
        _ = try await pane.open("slides", "a.html", deck)
        #expect(hasContent(try await pane.page()))
        // Its small picture in the conversation is the first slide, white to the edges.
        let small = try #require(await pane.store.thumbnail(pane.store.selected!)), rep = try #require(bitmap(small))
        try keep(rep, "slides-small")
        #expect(hasContent(rep) && [(1, 1), (rep.pixelsWide - 2, rep.pixelsHigh - 2)].allSatisfy { rep.colorAt(x: $0.0, y: $0.1)!.greenComponent > 0.99 })
    }

    /// The page tries to load from a server that is really there, and that server sees no request.
    @Test func aPreviewLoadsNothingFromTheNetwork() async throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var at = sockaddr_in(), len = socklen_t(MemoryLayout<sockaddr_in>.size)
        (at.sin_family, at.sin_addr.s_addr) = (sa_family_t(AF_INET), inet_addr("127.0.0.1"))
        let bound = withUnsafeMutablePointer(to: &at) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, len) == 0 && listen(fd, 5) == 0 && getsockname(fd, $0, &len) == 0 }
        }
        #expect(bound && fcntl(fd, F_SETFL, O_NONBLOCK) == 0)

        let pane = Pane()
        _ = try await pane.open("html", "a.html", Data(remotePage.replacing("PORT", with: "\(UInt16(bigEndian: at.sin_port))").utf8))
        #expect(hasContent(try await pane.page()))
        var title: String?
        for _ in 0..<50 where title?.isEmpty != false {
            title = try await pane.js("document.title")
            try await Task.sleep(for: .milliseconds(100))
        }
        #expect(title == #"{"img":"blocked","fetch":"blocked"}"# || title == #"{"fetch":"blocked","img":"blocked"}"#)
        #expect(accept(fd, nil, nil) == -1 && errno == EWOULDBLOCK)

        // A link inside the page moves to its place.
        _ = try await pane.js("document.getElementById('link').click(); ''")
        try await Task.sleep(for: .milliseconds(300))
        #expect(try await pane.js("location.hash + (window.scrollY > 100)") == "#endtrue")
        #expect(!pane.store.preview!.failed)
    }

    @Test(arguments: ["png", "jpg", "gif", "webp"]) func imagesAreDrawn(_ ext: String) async throws {
        let pane = Pane(), data = try #require(Data(base64Encoded: previewMedia[ext]!))
        #expect(try await pane.open("image", "a.\(ext)", data) == .image(data))
        #expect(await until { pane.window.contentView?.layoutSubtreeIfNeeded(); return pane.find(NSImageView.self)?.image != nil })
        let view = try #require(pane.find(NSImageView.self))
        #expect(view.frame.width > 300 && view.frame.height > 200)
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        try keep(rep, ext)
        #expect(hasContent(rep))
    }

    @Test(arguments: ["mp4", "mov"]) func videosArePlayable(_ ext: String) async throws {
        let pane = Pane(), data = try #require(Data(base64Encoded: previewMedia[ext]!))
        guard case .video(let url) = try await pane.open("video", "clip.\(ext)", data) else { Issue.record("not a video: \(pane.store.preview!)"); return }
        #expect(url.lastPathComponent == "clip.\(ext)")
        #expect(try Data(contentsOf: url) == data)
        #expect(await until { pane.find(AVPlayerView.self)?.player?.currentItem?.status == .readyToPlay })
        let frame = try await AVAssetImageGenerator(asset: AVURLAsset(url: url)).image(at: .zero).image
        #expect(hasContent(NSBitmapImageRep(cgImage: frame)))

        // A second clip with the same name does not replace the first one's file.
        guard case .video(let other) = try await pane.open("video", "clip.\(ext)", data) else { Issue.record("not a video"); return }
        #expect(other != url)
    }

    @Test func markdownAndCodeAreDrawn() async throws {
        let pane = Pane()
        func drawn() throws -> Bool {
            let view = try #require(pane.window.contentView)
            view.layoutSubtreeIfNeeded()
            let below = CGRect(x: 0, y: 0, width: view.bounds.width, height: view.bounds.height)
            let rep = try #require(view.bitmapImageRepForCachingDisplay(in: below))
            view.cacheDisplay(in: below, to: rep)
            // Only the part under the toolbar.
            let image = try #require(rep.cgImage?.cropping(to: CGRect(x: 0, y: rep.pixelsHigh / 7, width: rep.pixelsWide, height: rep.pixelsHigh * 6 / 7)))
            try keep(NSBitmapImageRep(cgImage: image), pane.store.selected!.kind)
            return hasContent(NSBitmapImageRep(cgImage: image))
        }
        #expect(try await pane.open("markdown", "a.md", Data("# Title\n\n- one\n- two".utf8)) == .text("# Title\n\n- one\n- two"))
        #expect(await until { (try? drawn()) == true })

        let code = (0..<5000).map { "let line\($0) = \($0)  // " + String(repeating: "x", count: 100) }.joined(separator: "\n")
        _ = try await pane.open("code", "a.swift", Data(code.utf8))
        #expect(await until { pane.window.contentView?.layoutSubtreeIfNeeded(); return pane.find(NSTextView.self)?.string == code })
        let text = try #require(pane.find(NSTextView.self))
        #expect(!text.isEditable && text.frame.width > 700)  // long lines scroll and do not wrap
        let rep = try #require(text.bitmapImageRepForCachingDisplay(in: text.visibleRect))
        text.cacheDisplay(in: text.visibleRect, to: rep)
        try keep(rep, "code")
        #expect(hasContent(rep))
    }

    /// The kinds of mistakes a model makes in an SVG, and a drawing with no background in dark mode.
    @Test(arguments: [
        ##"<svg viewBox="0 0 400 200"><circle cx="100" cy="100" r="60" fill="#38bdf8"/><text x="10" y="20">A & B</text></svg>"##,
        ##"<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" "http://www.w3.org/x.dtd"><svg xmlns="http://www.w3.org/2000/svg" width="4000" height="2000" viewBox="0 0 400 200"><rect x="340" y="140" width="50" height="50"/></svg>"##,
    ]) func unusualSVGsAreDrawn(_ svg: String) async throws {
        let pane = Pane(dark: true)
        _ = try await pane.open("svg", "a.svg", Data(svg.utf8))
        #expect(hasContent(try await pane.page()))
        #expect(try await pane.js("document.body.innerText.includes('xml') || document.documentElement.scrollWidth > innerWidth ? 'bad' : 'ok'") == "ok")
    }

    /// Nobody sees the small picture's page, so nobody answered its question.
    @Test func aHiddenPageOpensNothing() async throws {
        let before = refusedOutside
        nonisolated(unsafe) var opened: [String] = []
        refusedOutside = { opened.append($0) }
        defer { refusedOutside = before }
        _ = await ArtifactWebView.picture("<body style='background:#fde047'><h1>Hi</h1><script>setTimeout(() => { alert('Welcome'); window.open('https://example.org/') }, 0)</script></body>", kind: "html")
        try await Task.sleep(for: .milliseconds(500))
        #expect(opened.isEmpty)
    }

    /// What a page may do: keep values, ask, start again, and, right after the user's own click, open links and files.
    @Test func aPageCanStoreAskAndHandOver() async throws {
        let pane = Pane(), store = pane.store
        let saved = FileManager.default.temporaryDirectory.appending(path: "mw-download-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: saved) }
        var opened: [String] = [], names: [String] = [], chosen = 0, asked: [String] = [], more: [Bool] = []
        store.openFile = { opened.append($0.absoluteString); return true }
        store.askWhere = { names.append($0); return saved }
        store.chooseFiles = { _ in chosen += 1; return nil }
        store.ask = { alert, _ in
            asked.append(alert.messageText)
            more.append(alert.showsSuppressionButton)
            (alert.accessoryView as? NSTextField)?.stringValue = "Ada"
            return .alertFirstButtonReturn
        }
        _ = try await pane.open("html", "a.html", Data(##"""
        <body style="background:#fde047"><h1>Hi</h1><input type=file id=file><a id=blob download=b.txt>b</a>
        <a id=data download=a.txt href="data:text/plain,hi">a</a><a id=mail href="mailto:a@example.com">m</a>
        <a id=tab target=_blank href="https://example.com/">t</a><a id=nowhere href="/about">n</a></body>
        <script>document.getElementById('blob').href = URL.createObjectURL(new Blob(['ho']))</script>
        """##.utf8))
        _ = try await pane.page()
        let web = try #require(pane.find(WKWebView.self) as? ArtifactWebView.Page)
        #expect(try await pane.js("localStorage.setItem('a', '1'); sessionStorage.length + localStorage.getItem('a')") == "01")
        #expect(try await pane.js("alert('Done'); confirm('Sure?') + prompt('Name?', 'x')") == "trueAda")
        #expect(asked == ["Done", "Sure?", "Name?"] && more == [false, true, true])

        let asks = Asks(of: web)
        /// Runs the script and waits until the app has judged the `n` things that the page asks for with it.
        func run(_ script: String, asks n: Int = 1) async throws {
            let before = asks.all.count
            _ = try await pane.js(script + "; ''")
            #expect(await until { asks.all.count >= before + n }, "\(script): \(asks.all)")
            try await Task.sleep(for: .milliseconds(20))
        }
        func click(_ id: String) async throws { try await run("document.getElementById('\(id)').click()") }
        // Without a click of the user nothing leaves the page.
        web.used = -.infinity
        for id in ["file", "data", "mail", "tab"] { try await click(id) }
        try await run("window.open('https://example.org/')")
        #expect(opened.isEmpty && names.isEmpty && chosen == 0, "\(asks.all)")

        #expect(pane.window.contentView?.hitTest(CGPoint(x: 300, y: 100)) === web)  // clicks reach it itself
        web.used = CACurrentMediaTime() + 60
        for id in ["file", "nowhere"] { try await click(id) }
        try await click("mail")
        web.used = CACurrentMediaTime() + 60
        try await click("tab")
        // One click, one link. An answered question counts as a click.
        web.used = CACurrentMediaTime()
        try await run("for (let i = 0; i < 5; i++) window.open('https://example.org/')", asks: 5)
        #expect(!web.inUse)
        _ = try await pane.js("alert('Ready'); ''")
        #expect(web.inUse)
        #expect(opened == ["mailto:a@example.com", "https://example.com/", "https://example.org/"] && chosen == 1, "\(opened) \(chosen) \(asks.all)")
        for (id, text) in [("data", "hi"), ("blob", "ho")] {
            try await click(id)
            #expect(await until { (try? String(contentsOf: saved, encoding: .utf8)) == text })
        }
        #expect(names == ["a.txt", "b.txt"] && store.notice == nil)

        _ = try await pane.js("document.title = 'old'; location.reload(); ''")
        #expect(await until { web.title == "" })
        #expect(try await pane.js("localStorage.getItem('a')") == "1")
        #expect(store.preview?.failed == false)
    }

    /// Whether a page has its own colours is not looked for in its photos.
    @Test func aPageWithAPhotoIsReadQuickly() {
        let photo = String(repeating: "QUJDcolor:red+/", count: 550_000)
        func plain(_ page: String) -> Bool { ArtifactWebView.plain(page, kind: "html") }
        let start = CACurrentMediaTime()
        #expect(plain("<img src=\"data:image/png;base64,\(photo)\"><p>end</p><img src='data:image/png;base64,\(photo)'>"))
        #expect(CACurrentMediaTime() - start < 1)
        #expect(!plain("<img src=\"data:image/png;base64,QUJD\"><p style='color:red'>end</p>") && !plain("<p>;base64,</p><p style=color:red>"))
    }

    @Test func aPreviewThatCannotBeShownSaysWhy() async throws {
        let pane = Pane()
        func why(_ p: ArtifactPreview?) -> String? { if case .failed(let w)? = p { w } else { nil } }
        #expect(why(try await pane.open("image", "a.png", Data("not a picture".utf8))) == "This Mac cannot read the image.")
        #expect(why(try await pane.open("video", "a.webm", Data(base64Encoded: previewMedia["webm"]!)!)) == "This Mac cannot play the video.")
        #expect(why(try await pane.open("svg", "a.svg", Data())) == "The file is empty.")

        // A page that needs the internet stays white: after a while the pane says so. "Try Again" loads the file again.
        let id = UUID().uuidString
        pane.store.pageLimit = 2
        _ = try await pane.open("html", "a.html", Data("<script src='https://cdn.example/x.js'></script>".utf8), id: id)
        #expect(await until(15) { why(pane.store.preview)?.hasPrefix("The page is blank.") == true })
        let view = try #require(pane.window.contentView)
        view.layoutSubtreeIfNeeded()
        let rep = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        try keep(rep, "failed")
        pane.store.pageLimit = 8
        ArtifactFiles.add(id, Data("<h1>Now it is here</h1>".utf8))
        pane.store.load()
        #expect(await until { pane.store.preview == .text("<h1>Now it is here</h1>") })
        #expect(hasContent(try await pane.page()))

        ArtifactFiles.add(id, nil)
        pane.store.load()
        #expect(await until { why(pane.store.preview) == "The saved file is gone." })
        pane.store.api = nil
        pane.store.load()
        #expect(await until { why(pane.store.preview) == "The server is not running." })
    }

    @Test func copySaveAndOpenGiveTheArtifactsOwnContent() async throws {
        let pane = Pane(), store = pane.store
        let pb = NSPasteboard(name: .init("mw-\(UUID().uuidString)"))
        defer { pb.releaseGlobally() }
        let file = FileManager.default.temporaryDirectory.appending(path: "mw-save-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        var opened: [URL] = []
        store.openFile = { opened.append($0); return true }
        let png = Data(base64Encoded: previewMedia["png"]!)!, mp4 = Data(base64Encoded: previewMedia["mp4"]!)!

        for (kind, name, data) in [("svg", "a.svg", Data(circle.utf8)), ("markdown", "a.md", Data("# T".utf8)), ("image", "a.png", png), ("video", "a.mp4", mp4)] {
            _ = try await pane.open(kind, name, data)
            let a = try #require(store.selected)
            await store.save(a, to: file)
            #expect(try Data(contentsOf: file) == data)
            await store.openExternally(a)
            #expect(opened.last?.lastPathComponent == name)
            #expect(try Data(contentsOf: #require(opened.last)) == data)
            await store.copy(a, to: pb)
            switch kind {
            case "image": #expect(NSImage(pasteboard: pb)?.isValid == true)
            case "video": #expect((pb.readObjects(forClasses: [NSURL.self]) as? [URL])?.first?.lastPathComponent == name)
            default: #expect(pb.string(forType: .string) == String(decoding: data, as: UTF8.self))
            }
            #expect(store.notice == nil)
        }

        // A failed copy leaves the clipboard alone, and a file no app opens is reported.
        pb.clearContents()
        pb.setString("mine", forType: .string)
        await store.copy(ArtifactItem(id: "gone", title: "x", kind: "code"), to: pb)
        #expect(pb.string(forType: .string) == "mine" && store.notice?.hasPrefix("The file could not be copied") == true)
        store.openFile = { _ in false }
        await store.openExternally(try #require(store.selected))
        #expect(store.notice == "No app can open a.mp4.")
    }

    /// After a restart the thread is empty: a saved artifact opens from the list, also when it was chosen before the
    /// server answered.
    @Test func aSavedArtifactOpensAfterARestart() async throws {
        let pane = Pane(), id = "restart1", store = pane.store
        ArtifactFiles.add(id, Data(circle.utf8))
        ArtifactFiles.add("list", Data(#"{"items":[{"id":"restart1","title":"Old drawing","kind":"svg","filename":"old.svg"}]}"#.utf8))
        store.api = nil
        store.windowVisible = true
        store.select(id)
        #expect(store.preview == nil && store.selected == nil)
        store.api = ServerAPI(port: 1, token: "t")
        #expect(await until { store.preview == .text(circle) })
        #expect(hasContent(try await pane.page()))
    }

    /// Pictures, pages and slides show themselves small in the conversation; a text stays a link. Files after each other are one entry.
    @Test func filesInTheConversationShowSmallPictures() async throws {
        let store = Pane().store
        func file(_ kind: String, _ data: Data) -> ArtifactItem {
            let id = UUID().uuidString
            ArtifactFiles.add(id, data)
            return ArtifactItem(id: id, title: "Sample", kind: kind, filename: "a")
        }
        let picture = file("image", Data(base64Encoded: previewMedia["png"]!)!), page = file("html", Data("<h1>Flour, January</h1>".utf8))
        let slides = file("slides", Data(#"<style>.slide{background:#123;aspect-ratio:16/9}.deck{position:fixed;inset:50px}</style><main class=deck><section class=slide></section></main>"#.utf8))
        let text = file("markdown", Data("# T".utf8))
        for f in [picture, file("svg", Data(circle.utf8)), page, slides] {
            let small = try #require(await store.thumbnail(f), "\(f.kind)")
            let rep = try #require(bitmap(small))
            #expect(hasContent(rep) || f.kind == "slides")
            #expect(await store.thumbnail(f) === small)
        }
        // The slide fills the picture, without the deck's edge.
        let first = try #require(await store.thumbnail(slides)), slide = try #require(bitmap(first))
        #expect(abs(slide.pixelsWide * 9 - slide.pixelsHigh * 16) < 20 && slide.colorAt(x: 3, y: 3)!.blueComponent < 0.4)
        #expect(await store.thumbnail(text) == nil)
        // A file the server did not give is asked for again.
        let late = ArtifactItem(id: UUID().uuidString, title: "Late", kind: "image")
        #expect(await store.thumbnail(late) == nil)
        ArtifactFiles.add(late.id, Data(base64Encoded: previewMedia["png"]!)!)
        #expect(await store.thumbnail(late) != nil)

        store.messages = [ChatMessage(role: .user, text: "Make them")] + [picture, page, slides].map { ChatMessage(role: .agent, text: "", artifact: $0) }
        #expect(store.thread.count == 2 && store.thread[1].more == [page, slides])
        var ready = false
        let host = NSHostingView(rootView: ChatEntry(message: store.thread[1], thumbnail: { a in
            while !ready { try? await Task.sleep(for: .milliseconds(10)) }
            return await store.thumbnail(a)
        }) { _ in }.frame(width: 700))
        // The pictures have their place from the start, so nothing moves when they come.
        let before = host.fittingSize.height
        func colour() -> NSColor {
            host.frame.size = host.fittingSize
            host.layoutSubtreeIfNeeded()
            let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
            host.cacheDisplay(in: host.bounds, to: rep)
            return rep.colorAt(x: rep.pixelsWide * 10 / 700, y: rep.pixelsWide * 195 / 700)!
        }
        let empty = colour()
        ready = true
        #expect(await until { colour() != empty })
        #expect(before > 350 && host.fittingSize.height == before)
    }

    /// After a restart the last conversation is back, with its files, and nothing of it goes to the floating bar.
    @Test func theLastConversationComesBack() async throws {
        let store = Pane().store, now = Date().timeIntervalSince1970
        store.api = nil
        var said: [String] = []
        store.added = { said.append($0.text) }
        func request(_ id: Int, _ at: Double, _ text: String, _ reply: String, _ status: String = "done", source: String = "typed", ms: String = "10000") -> String {
            #"{"id":\#(id),"started_at":\#(now + at),"duration_ms":\#(ms),"source":"\#(source)","instruction":"\#(text)","status":"\#(status)","reply":"\#(reply)","was_queued":false,"# +
            #""planner_calls":1,"action_count":0,"refused_count":0,"held_count":0,"input_tokens":0,"cached_input_tokens":0,"output_tokens":0,"thinking_tokens":0,"total_tokens":0}"#
        }
        let items = [
            request(5, 60, "Said after the start", ""), request(9, -100, "Words to someone else", "", source: "voice"),
            request(8, -6700, "Make two pages", "", "interrupted", ms: "null"),
            request(7, -6800, "Tell me when it is there", "It is there.", source: "watch"), request(6, -6900, "Tell me when it is there", "", "waiting"),
            request(4, -7000, "Stop it", "", "interrupted"), request(3, -7100, "Send it", "No connection", "failed"),
            request(2, -9000, "Make a page", "It is ready."), request(1, -20000, "Another day", "Yes")]
        ArtifactFiles.add("requests", Data(#"{"total":5,"items":[\#(items.joined(separator: ","))]}"#.utf8))
        ArtifactFiles.add("list", Data(#"{"items":[{"id":"p1","title":"Flour","kind":"html","filename":"a.html","created_at":\#(now - 8991)},{"id":"p0","title":"Old","kind":"html","filename":"b.html","created_at":\#(now - 15000)},{"id":"p2","title":"Two","kind":"html","filename":"c.html","created_at":\#(now - 6680)}]}"#.utf8))
        store.messages = [ChatMessage(role: .user, text: "Said while it started")]
        store.api = ServerAPI(port: 1, token: "t")
        try #require(await until { store.messages.count > 1 })
        #expect(store.messages.map(\.text) == ["Make a page", "", "It is ready.", "Send it", "No connection", "Stop it", "Stopped.",
                                                   "Tell me when it is there", "It is there.", "Make two pages", "", "Stopped.", "Said while it started"])
        #expect(store.messages[1].artifact?.id == "p1" && store.messages[4].role == .error && store.messages[10].artifact?.id == "p2" && said == ["Said while it started"])
        // A server that starts again brings nothing twice.
        await store.loadLast()
        #expect(store.messages.count == 13)
        ArtifactFiles.add("requests", nil)
        ArtifactFiles.add("list", nil)
    }

    /// The server hears of each change once: shown only when the page is drawn and the window can be seen.
    @Test func theServerHearsWhetherThePreviewCanBeSeen() async throws {
        let pane = Pane(), store = pane.store
        var told: [[String: String]] = []
        store.report = { told.append($0) }
        store.pageLimit = 2
        _ = try await pane.open("svg", "a.svg", Data(circle.utf8), id: "seen1")
        #expect(told.isEmpty)  // loaded, not drawn yet
        #expect(await until { !told.isEmpty })
        store.onScreen = true
        store.onScreen = true
        store.showPreview = false
        #expect(told == ["hidden", "shown", "hidden"].map { ["id": "seen1", "state": $0] })

        told = []
        _ = try await pane.open("html", "a.html", Data("<script src='https://cdn.example/x.js'></script>".utf8), id: "seen2")
        #expect(await until(8) { !told.isEmpty })
        #expect(told.count == 1 && told[0]["state"] == "failed" && told[0]["reason"]?.hasPrefix("The page is blank.") == true)
        _ = try await pane.open("code", "a.py", Data("print(1)".utf8), id: "seen3")
        #expect(told.last == ["id": "seen3", "state": "shown"] && told.count == 2)
    }

    @Test(arguments: [false, true]) func aPageGrowsWhileItIsWritten(_ own: Bool) async throws {
        let pane = Pane(), store = pane.store, id = UUID().uuidString
        var opened = 0, told: [[String: String]] = []
        store.open = { file, _ in opened += 1; store.select(file!) }
        store.report = { told.append($0) }
        store.onScreen = true
        let parts = ["<!doctype html><title>x</title>\(own ? "<style>body{background:#fed;color:#210}</style>" : "")<h1>Plan</h1>",
                     "<p id=a>One</p><script>document.getElementById('a').textContent = 'ran'</script>", "<p>Two</p><p style='margin-top:2000px'>End</p>"]
        try pane.write(id, "html", parts[0])
        #expect(await pane.shows("document.body.innerText", "Plan"))
        #expect(try await hasContent(pane.page()))
        let first = pane.find(WKWebView.self)
        for n in 2...3 {
            try pane.write(id, "html", parts.prefix(n).joined())
            // The heading is there at every moment.
            for _ in 0..<5 { #expect(try await pane.js("document.querySelector('h1').innerText") == "Plan") }
        }
        #expect(await pane.shows("document.getElementById('a').innerText + document.querySelectorAll('p').length", "One3"))
        #expect(pane.find(WKWebView.self) === first && opened == 1 && told.isEmpty)
        _ = try await pane.js("scrollTo(0, 300); ''")

        pane.finish(id, "html", parts.joined())
        #expect(store.growing != nil)
        #expect(await until { store.drawn && store.growing == nil })
        #expect(await pane.shows("document.getElementById('a').innerText + scrollY", "ran300"))
        #expect(opened == 1 && store.messages.count == 1 && store.artifacts.count == 1)
        #expect(told == [["id": id, "state": "shown"]])
    }

    /// The header takes the page's colour at once, not another one before it.
    @Test(arguments: [false, true]) func aGrowingPageTellsOnlyItsOwnColour(_ dark: Bool) async throws {
        var told: [String] = []
        let page = GrowingPage(content: "<style>body{background:#ffeedd}</style><h1>Plan</h1>", kind: "html", store: ChatStore(), paper: {
            let c = $0.usingColorSpace(.sRGB)!
            told.append([c.redComponent, c.greenComponent, c.blueComponent].map { String(Int(($0 * 255).rounded()), radix: 16) }.joined())
        })
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = NSHostingView(rootView: page)
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(await until(10) { !told.isEmpty })
        try await Task.sleep(for: .milliseconds(300))
        #expect(Set(told) == ["ffeedd"])
    }

    @Test func textGrowsInPlace() async throws {
        let pane = Pane(), store = pane.store
        store.open = { file, _ in store.select(file!) }
        try pane.write("m", "markdown", "# Plan\n")
        #expect(store.preview == .text("# Plan\n"))
        pane.finish("m", "markdown", "# Plan\n\nOne")
        #expect(store.preview == .text("# Plan\n"))
        #expect(await until { store.preview == .text("# Plan\n\nOne") })
        try pane.write("v", "svg", ##"<svg viewBox="0 0 9 9"><rect width="9" height="9" fill="#38bdf8"/>"##)
        #expect(await pane.shows("document.querySelector('svg').firstElementChild.tagName", "rect"))
        // Another file chosen meanwhile stays.
        store.select("m")
        pane.finish("v", "svg", ##"<svg viewBox="0 0 9 9"><rect width="9" height="9" fill="#38bdf8"/></svg>"##)
        #expect(store.selectedId == "m" && store.growing == nil && store.artifacts.map(\.id) == ["v", "m"])
    }

    @Test func anArtifactThatDoesNotComeLeavesNothing() async throws {
        let pane = Pane(), store = pane.store
        var closed = 0
        store.open = { file, _ in store.windowVisible = true; store.select(file!) }
        store.close = { closed += 1; store.windowVisible = false }
        try pane.write("a", "html", "<h1>Plan</h1>")
        #expect(store.growing != nil && store.showPreview)
        try pane.write("a", "html", nil)
        #expect(store.growing == nil && store.selectedId == nil && !store.showPreview && store.artifacts.isEmpty && store.messages.isEmpty && closed == 1)
        // With a file open the user gets that one back, and the window stays.
        ArtifactFiles.add("old", Data("Old".utf8))
        store.received("artifact.created", Data(#"{"artifact":{"id":"old","title":"Old","kind":"markdown"},"auto_open":true}"#.utf8))
        try pane.write("b", "markdown", "# New\n")
        store.dropDrafts()
        #expect(await until { store.preview == .text("Old") })
        #expect(store.selectedId == "old" && store.showPreview && store.windowVisible && closed == 1)
        // A file that came while another was written is what the user gets back.
        ArtifactFiles.add("new", Data("New".utf8))
        store.windowVisible = false
        try pane.write("c", "markdown", "# Draft\n")
        store.received("artifact.created", Data(#"{"artifact":{"id":"new","title":"New","kind":"markdown"},"auto_open":true}"#.utf8))
        store.select("c")
        try pane.write("c", "markdown", nil)
        #expect(await until { store.preview == .text("New") })
        #expect(store.selectedId == "new" && store.showPreview && store.windowVisible && closed == 1)
    }

    @Test func theAgentCanOpenASavedArtifactAgain() {
        let store = ChatStore()
        var opened: [(String?, Bool)] = []
        store.open = { opened.append(($0, $1)) }
        store.received("chat.open", Data(#"{"type":"chat.open","artifact":"a1"}"#.utf8))
        store.received("chat.open", Data(#"{"type":"chat.open"}"#.utf8))
        #expect(opened.map(\.0) == ["a1", nil] && opened.map(\.1) == [false, true])

        let s = testSession()
        s.artifactPreview(["id": "a1", "state": "shown"])
        s.q.sync {}
        #expect(sent(s).last?["type"] as? String == "artifact.preview" && sent(s).last?["state"] as? String == "shown")
    }
}
