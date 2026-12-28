import AppKit
import QuartzCore
import WebKit

/// What is known of a page before it is written: what goes on, what the user does, and which inputs it uses.
public struct LivePlan: Equatable, Sendable {
    var title = "", how = ""
    var uses: [String] = []
}

/// A page that runs over the whole screen until it is ended.
public struct LiveOrder: Equatable, Sendable {
    var plan = LivePlan()
    /// The steps the page may ask for.
    var steps: [String] = []
    /// What goes into the page's body; empty ends the page that runs.
    var html = ""
    /// The width and height the page counts in.
    var size = CGSize.zero
    /// Where the screen's top left corner lies for the page, whose places are those in the planner's picture.
    var corner = CGPoint.zero
    /// The page corrects the one that runs, whose drawn lines stay.
    var keeps = false
    var display: String?
    var clear = false
}

struct LiveState: Equatable, Sendable {
    /// From the plan to the end.
    var on = false
    /// The page runs, and what it follows has been seen.
    var ready = false
    var plan = LivePlan()
    /// A new version of the page is being written.
    var changing = false
    /// Claude looks through the camera.
    var camera = false
    /// The hand it follows is out of view for more than a second.
    var lost = false
    /// A step the page asked for and may not do.
    var refused: String?
    /// Why it ended, and whether that was a failure.
    var why: String?
    var failed = false
    var generation = ""
    var inkEpoch = 0
}

/// Runs one page over the screen with what it asked for: hands, the screen, the pointer, sound and words. The page
/// loads nothing and sends nothing; each step it asks for goes through `LiveSteps`.
@MainActor final class Live: NSObject, WKScriptMessageHandler, WKNavigationDelegate {
    var onState: ((LiveState) -> Void)?
    var onStep: ((Command) -> Void)?
    /// Lets go of the mouse button that a page holds, or of everything.
    var onRelease: ((_ all: Bool) -> Void)?
    var onTell: ((String) -> Void)?
    /// The last lines of the page's own log.
    var onLog: ((String) -> Void)?
    var onLook: (([String: Any]) -> Void)?
    /// The screen around a click of the page as JPEG, from just before it; at most 4 a second.
    var onClicked: (@Sendable (Data) -> Void)?
    /// Each step that shows: all but moves and scrolls.
    var onStepShown: (() -> Void)?
    /// A camera picture as JPEG, about 10 a second while a look is at the camera.
    var onPicture: (@Sendable (Data) -> Void)?
    var levels: MicLevels?
    /// Test hooks: no panel, no camera and no capture.
    var shows = true, senses = true
    /// Seconds: until a page that does not answer lets go of what it holds, until it is ended, until a page must have
    /// come, and without a hand until the camera goes off.
    var hangs = (letGo: 0.5, end: 4.0), patience = 20.0, idle = 60.0

    private(set) var state = LiveState() { didSet { if state != oldValue { onState?(state) } } }
    private var panel: NSPanel?
    private var clearPanel: NSPanel?
    private let ring: CAShapeLayer = {
        let l = CAShapeLayer()
        l.path = CGPath(ellipseIn: CGRect(x: -17, y: -17, width: 34, height: 34), transform: nil)
        (l.fillColor, l.strokeColor, l.lineWidth, l.lineDashPattern) = (nil, .white, 3, [6, 5])
        (l.shadowOpacity, l.shadowRadius, l.shadowOffset) = (0.8, 2, .zero)
        return l
    }()
    private(set) var view: WKWebView?
    private var steps = LiveSteps([], page: .zero, screen: .zero), order = LiveOrder(), screen = CGRect.zero
    private var done: (@MainActor (Ended) -> Void)?
    private var cameraLooks: Set<String> = []
    private var wants: Set<String> = [], looks: LiveLooks?
    /// The screen sends no picture while it stands still, so a new look gets this one.
    private var last: (picture: CVPixelBuffer, t: Double)?
    /// When the last picture came, if the page was behind and did not get it.
    private var skipped: Double?
    private var camera: Camera?, capture: LiveScreen?, reader: HandReader?
    private var timer: Timer?, pointer: Timer?
    private var loaded = false, started = 0.0, pinged: Double?, answered = 0.0, waiting = 0, run = 0
    private var clears = 0, viewGeneration = ""
    /// The camera is on, or would be without `senses`.
    private(set) var watchesHands = false
    private(set) var refusals = 0
    private var refusedAt = 0.0, firstHand = false, lastHand = 0.0, lastTell = -Double.infinity, told = false
    private var delays: [Double] = [], clickedAt = 0.0
    private nonisolated static let pictures = CIContext(options: [.cacheIntermediates: false])

    // MARK: Start and end

    /// Shows what is coming and opens the camera, while the page is still being written. A page that runs goes on until then.
    func prepare(_ plan: LivePlan, changing: Bool, screen: CGRect) {
        if state.on, loaded {
            state.changing = true
            started = CACurrentMediaTime()
        } else if !changing {
            begin(plan, screen: screen)
        }
    }

    private func begin(_ plan: LivePlan, screen: CGRect) {
        if state.on { close("another page came") }
        run += 1
        (self.screen, started, lastHand) = (screen, CACurrentMediaTime(), CACurrentMediaTime())
        (firstHand, told, reader, delays) = (false, false, nil, [])
        state = LiveState(on: true, plan: plan)
        if plan.uses.contains("hands") { openCamera() }
        let t = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.tick() } }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func show(_ order: LiveOrder, screen: CGRect, done: @escaping @MainActor (Ended) -> Void) {
        if order.clear {
            guard state.on, loaded else { return done(.failed("no drawing page is ready")) }
            return clearPage("Clear.", done)
        }
        guard !order.html.isEmpty else {
            let was = state.on
            end("ended")
            return done(.ok(was ? "it ended" : "nothing was running"))
        }
        let lines = order.keeps && state.on && screen == self.screen
        if !state.on || !lines && loaded || screen != self.screen || !lines && state.plan != order.plan {
            begin(order.plan, screen: screen)
        }
        self.done?(.failed("another page came"))
        (self.order, self.done) = (order, done)
        state.generation = UUID().uuidString
        if order.plan.uses.contains("hands") { openCamera() }
        let run = run, generation = state.generation, clears = clears
        Task {
            let kept = lines ? try? await view?.evaluateJavaScript("page._lines()") as? String : nil
            guard self.run == run, self.state.on, self.state.generation == generation else { return }
            await self.load(self.clears == clears ? kept ?? nil : nil, generation: generation)
        }
    }

    /// Ends the page at once. A button or key it holds goes up first.
    func end(_ why: String, failed: Bool = false) {
        guard state.on else { return }
        close(why)
        done?(failed ? .failed(why) : .ok("the page ended: \(why)"))
        done = nil
        var s = state
        (s.on, s.ready, s.changing, s.lost, s.camera, s.why, s.failed) = (false, false, false, false, false, why, failed)
        state = s
    }

    private func close(_ why: String) {
        onRelease?(true)
        _ = steps.letGo()
        run += 1
        closePage()
        [timer, pointer].forEach { $0?.invalidate() }
        (timer, pointer) = (nil, nil)
        camera?.stop()
        capture?.stop()
        ring.removeFromSuperlayer()
        panel?.orderOut(nil)
        clearPanel?.orderOut(nil)
        clearPanel = nil
        (camera, capture, panel, looks, reader, last, watchesHands) = (nil, nil, nil, nil, nil, nil, false)
        let d = delays.sorted()
        log("live: \"\(state.plan.title)\" ended: \(why)" + (d.isEmpty ? "" : ", \(Int(d[d.count / 2] * 1000)) ms median from \(d.count) inputs to the page"))
    }

    /// The panel's view, nil in a test.
    private func showPanel() -> NSView? {
        guard shows else { return nil }
        if panel == nil {
            panel = clickThroughPanel(appKitRect(screen, primaryHeight: CGDisplayBounds(CGMainDisplayID()).height))
            panel!.contentView = NSView(frame: NSRect(origin: .zero, size: screen.size))
            panel!.contentView!.wantsLayer = true
        }
        panel!.orderFrontRegardless()
        return panel!.contentView
    }

    /// Follows the index fingertip until the page does.
    private func moveRing(to p: CGPoint) {
        guard ring.superlayer != nil || showPanel().map({ $0.layer?.addSublayer(ring) }) != nil else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.position = CGPoint(x: p.x, y: screen.height - p.y)
        CATransaction.commit()
    }

    private func closePage() {
        view?.navigationDelegate = nil
        view?.configuration.userContentController.removeAllScriptMessageHandlers()
        view?.stopLoading()
        view?.removeFromSuperview()
        (view, loaded, pinged, waiting, skipped) = (nil, false, nil, 0, nil)
    }

    // MARK: The page

    private func load(_ lines: String?, generation: String) async {
        let run = run
        let clears = clears
        do {
            guard let rules = try await WKContentRuleListStore.default().compileContentRuleList(
                forIdentifier: "moonwalk-offline", encodedContentRuleList: ArtifactWebView.offlineRules) else { throw CocoaError(.featureUnsupported) }
            guard self.run == run, state.generation == generation else { return }
            closePage()
            let c = WKWebViewConfiguration()
            c.websiteDataStore = .nonPersistent()
            c.mediaTypesRequiringUserActionForPlayback = .all
            c.userContentController.add(rules)
            c.userContentController.addUserScript(WKUserScript(source: Self.closed, injectionTime: .atDocumentStart, forMainFrameOnly: false))
            c.userContentController.addUserScript(WKUserScript(source: "window.corner=[\(order.corner.x),\(order.corner.y)];" + Self.api, injectionTime: .atDocumentStart, forMainFrameOnly: true))
            c.userContentController.add(self, name: "live")
            let v = WKWebView(frame: NSRect(origin: .zero, size: screen.size), configuration: c)
            v.setValue(false, forKey: "drawsBackground")
            v.pageZoom = screen.width / order.size.width
            v.navigationDelegate = self
            view = v
            viewGeneration = generation
        } catch {
            return end("the rules that keep the page offline did not compile: \(error.localizedDescription)", failed: true)
        }
        if steps.letGo() { onRelease?(false) }
        steps = LiveSteps(order.steps, page: order.size, screen: screen)
        refusals = 0
        (wants, looks, reader, cameraLooks, state.camera) = ([], LiveLooks(page: order.size), nil, [], false)
        camera?.setPictures(nil)
        pointer?.invalidate()
        pointer = nil
        if let view { showPanel()?.addSubview(view) }
        let back = (self.clears == clears ? lines : nil).map { "<script>page._draw(\(Self.json($0)))</script>" } ?? ""
        let shift = order.corner == .zero ? "" : "<style>body{transform:translate(\(-order.corner.x)px,\(-order.corner.y)px);overflow:visible}</style>"
        view?.loadHTMLString(Self.head + shift + back + order.html, baseURL: Self.address)
        started = CACurrentMediaTime()
    }

    func webView(_: WKWebView, didFinish _: WKNavigation!) {
        (loaded, answered, reader) = (true, CACurrentMediaTime(), nil)
        ring.removeFromSuperlayer()
        if state.changing { state.changing = false }
        if let last { look(last.picture, at: last.t) }
        // A page that throws does it now.
        let run = run
        Task {
            try? await Task.sleep(for: .milliseconds(100))
            guard self.run == run, self.state.on else { return }
            if !self.order.plan.uses.contains("hands") || self.firstHand { self.state.ready = true }
            self.answer(.ok(self.order.plan.uses.contains("hands") && !self.firstHand
                ? "the page runs; no hand is in view yet" : "the page runs"))
        }
    }

    private func answer(_ e: Ended) {
        done?(e)
        done = nil
    }

    func webView(_: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        action.request.url == Self.address && !loaded ? .allow : .cancel
    }

    func webView(_: WKWebView, didFail _: WKNavigation!, withError error: any Error) { end("the page did not load: \(error.localizedDescription)", failed: true) }

    func webViewWebContentProcessDidTerminate(_: WKWebView) { end("the page crashed", failed: true) }

    func userContentController(_: WKUserContentController, didReceive m: WKScriptMessage) {
        guard m.webView === view, let d = m.body as? [String: Any], let kind = d["k"] as? String else { return }
        receive(kind, d["v"])
    }

    /// A message from the page.
    func receive(_ kind: String, _ value: Any?) {
        let now = CACurrentMediaTime()
        switch kind {
        case "ink": showClear()
        case "canvas": if wants.contains("hands") || wants.contains("pointer") { showClear() }
        case "cleared":
            clears += 1
            state.inkEpoch += 1
        case "on":
            guard let what = value as? String, wants.insert(what).inserted else { return }
            if what == "hands" { openCamera() }
            if what == "pointer" || what == "sound" { poll() }
        case "screen", "moving", "follow", "find", "text":
            guard let v = value as? [String: Any], let id = v["id"] as? Int, let region = v["region"] as? [Double] else { return }
            ask(kind, id, region, v["width"] as? Int ?? 64, v["look"] as? [String: Any])
        case "act":
            guard let step = (try? JSONSerialization.jsonObject(with: Data((value as? String ?? "").utf8))) as? [String: Any],
                  state.on else { return }
            switch steps.check(step, at: now) {
            case .run(let c):
                onStep?(c)
                if c.action != "move", c.action != "scroll" { onStepShown?() }
                if c.action == "click" { showClicked(c, at: now) }
            case .release: onStep?(Command(id: "release", action: "release"))
            case .refused(let why):
                if why.hasSuffix("named in steps") { state.refused = why }
                refused(why)
            }
        case "look":
            guard var v = value as? [String: Any], let id = v["id"] else { return }
            if let r = v["region"] as? [Double], r.count == 4 {
                let k = screen.width / order.size.width
                v["region"] = [screen.minX + r[0] * k, screen.minY + r[1] * k, r[2] * k, r[3] * k]
            }
            if v["from"] as? String == "camera", v["wish"] is String { cameraLooks.insert("\(id)") } else if v["ask"] == nil { cameraLooks.remove("\(id)") }
            state.camera = !cameraLooks.isEmpty
            if state.camera { openCamera() }
            camera?.setPictures(cameraLooks.isEmpty ? nil : onPicture)
            onLook?(v)
        case "tell": tell(value as? String ?? "")
        case "end": end("ended")
        case "log": onLog?(String((value as? String ?? "").suffix(3000)))
        case "shown": if let sent = value as? Double { delays = delays.suffix(5000) + [now - sent] }
        case "error":
            let why = String((value as? String ?? "").prefix(300))
            log("live: the page failed: \(why)")
            if done != nil { answer(.failed("the page runs but threw: \(why)")) } else { tell("The page threw an error: \(why)", once: true) }
        default: break
        }
    }

    private func showClicked(_ c: Command, at now: Double) {
        guard let onClicked, let last, let x = c.x, let y = c.y, now - clickedAt >= 0.25 else { return }
        clickedAt = now
        nonisolated(unsafe) let picture = last.picture
        let k = Double(CVPixelBufferGetWidth(picture)) / screen.width, w = 140 * k, h = 100 * k
        let box = CGRect(x: (x - screen.minX) * k - w / 2, y: Double(CVPixelBufferGetHeight(picture)) - (y - screen.minY) * k - h / 2, width: w, height: h)
        DispatchQueue.global(qos: .utility).async {
            let part = CIImage(cvPixelBuffer: picture).cropped(to: box)
            if let jpeg = Self.pictures.jpegRepresentation(of: part, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!) { onClicked(jpeg) }
        }
    }

    /// The page's log says so, at most once a second.
    func refused(_ why: String) {
        refusals += 1
        let now = CACurrentMediaTime()
        guard now - refusedAt > 1 else { return }
        refusedAt = now
        view?.evaluateJavaScript("page.log(\(Self.json("refused step \(refusals): \(why)")))")
    }

    /// At most one every 2 seconds, and one about errors.
    private func tell(_ text: String, once: Bool = false) {
        let now = CACurrentMediaTime()
        guard !text.isEmpty, now - lastTell > 2, !(once && told) else { return }
        lastTell = now
        if once { told = true }
        onTell?(String(text.prefix(500)))
    }

    // MARK: What the page hears of

    /// Pictures and places that come many times a second are left out while the page is behind.
    @discardableResult private func send(_ calls: String, may drop: Bool = true) -> Bool {
        guard loaded, let view, !drop || waiting < 4 else { return false }
        waiting += 1
        view.evaluateJavaScript(calls + ";0") { [weak self, weak view] _, _ in
            guard let self, view === self.view else { return }
            self.waiting -= 1
        }
        return true
    }

    private static func json(_ v: Any) -> String {
        (try? JSONSerialization.data(withJSONObject: v, options: .fragmentsAllowed)).flatMap { String(data: $0, encoding: .utf8) } ?? "null"
    }

    private func give(_ kind: String, _ value: Any, sent: Double? = nil, may drop: Bool = true) {
        guard wants.contains(kind) else { return }
        send("page._in(\(Self.json(kind)),\(Self.json(value)),\(sent.map { "\($0)" } ?? "0"))", may: drop)
    }

    func hands(_ hands: [Hand], picture: CGSize, at t: Double) {
        guard state.on else { return }
        let now = CACurrentMediaTime()
        if !hands.isEmpty { (firstHand, lastHand, state.lost) = (true, now, false) }
        guard loaded else {
            if reader == nil { reader = HandReader(page: screen.size, picture: picture) }
            if let v = reader!.see(hands, at: t).first?.value { moveRing(to: CGPoint(x: v["x"] as! Double, y: v["y"] as! Double)) }
            return
        }
        if firstHand { state.ready = true }
        if reader == nil { reader = HandReader(page: order.size, picture: picture) }
        let seen = reader!.see(hands, at: t)
        steps.see("hand", seen.map(\.id), at: now)
        give("hands", seen.map(\.value), sent: t)
    }

    /// Words of the user, the whole sentence so far.
    func heard(_ text: String, done: Bool) {
        let words = text.lowercased().split { !$0.isLetter }.joined(separator: " ")
        if done, state.on, loaded, Self.clearWords.contains(words) {
            clearPage(text) { [weak self] result in
                if case .failed(let why) = result { self?.tell(why) }
            }
            return
        }
        give("heard", [text, done], may: false)
    }

    private static let clearWords: Set<String> = ["clear", "clear please", "please clear", "clear marks", "clear the marks",
        "clear the board", "clear board", "clear the drawing", "clear my drawing", "clear the drawing board", "clear the canvas"]

    @objc func clearMarks() {
        clearPage { [weak self] result in
            if case .failed(let why) = result { self?.tell(why) }
        }
    }

    private func clearPage(_ text: String = "Clear.", _ done: @escaping @MainActor (Ended) -> Void) {
        guard state.on, loaded, let view else { return done(.failed("no drawing page is ready")) }
        clears += 1
        state.inkEpoch += 1
        view.evaluateJavaScript("page._clearUser(\(Self.json(text)))") { [weak self, weak view] value, error in
            guard let self, self.state.on, self.view === view else { return done(.failed("the drawing page changed")) }
            guard error == nil, let result = value as? [String: Any], result["failed"] as? Bool != true else {
                return done(.failed("the page's Clear handler failed. Custom marks may remain"))
            }
            let custom = result["custom"] as? Int ?? 0, cleared = result["cleared"] as? Int ?? 0
            if custom == 0 { return done(.ok("the drawing marks were cleared")) }
            if cleared > 0 { return done(.ok("the drawing layer cleared. Cleared page canvases: \(cleared). Check for remaining custom marks.")) }
            if result["tracked"] as? Bool == true { return done(.ok("the tracked drawing marks cleared. Custom canvases may still contain marks.")) }
            if result["empty"] as? Bool == true { return done(.ok("the drawing layer and custom canvases are empty")) }
            done(.failed(result["handled"] as? Bool == true
                ? "the page's Clear handler ran. Custom canvas clearing is unverified"
                : "the drawing layer cleared. The page has no Clear handler for its own canvases"))
        }
    }

    private func showClear() {
        guard shows, state.on, clearPanel == nil else { return }
        let frame = CGRect(x: screen.maxX - 132, y: screen.minY + 90, width: 120, height: 32)
        let control = clearMarksPanel(appKitRect(frame, primaryHeight: CGDisplayBounds(CGMainDisplayID()).height))
        clearPanel = control
        control.orderFrontRegardless()
    }

    func clearMarksPanel(_ frame: NSRect) -> NSPanel {
        let control = clickThroughPanel(frame)
        control.setAccessibilityElement(true)
        control.ignoresMouseEvents = false
        control.contentView = NSButton(title: "Clear marks", target: self, action: #selector(clearMarks))
        return control
    }

    /// Captures only this WebKit view and its ink, without reading another window.
    func snapshot() async -> [String: Any] {
        guard state.on else { return ["status": "closed"] }
        let generation = state.generation, inkEpoch = state.inkEpoch
        guard loaded, viewGeneration == generation, let view else { return ["status": "unavailable", "generation": generation] }
        do {
            for _ in 0..<3 {
                let before = try await view.evaluateJavaScript("page._pauseInk();page._marks()") as? [String: Any] ?? [:]
                let config = WKSnapshotConfiguration()
                config.snapshotWidth = NSNumber(value: min(1280, view.bounds.width))
                let picture = try await view.takeSnapshot(configuration: config)
                let after = try await view.evaluateJavaScript("page._revision()") as? Int
                _ = try? await view.evaluateJavaScript("page._resumeInk()")
                guard state.on, self.view === view, state.generation == generation, state.inkEpoch == inkEpoch else { return ["status": "changed"] }
                guard before["revision"] as? Int == after else { continue }
                guard let jpeg = Self.jpeg(picture) else { break }
                var result: [String: Any] = ["status": "ok", "generation": generation, "jpeg": jpeg,
                    "ink_epoch": inkEpoch, "marks": before["status"] ?? "empty", "size": [order.size.width, order.size.height],
                    "corner": [order.corner.x, order.corner.y], "revision": after ?? 0]
                if let url = before["ink"] as? String, let data = Data(base64Encoded: String(url.split(separator: ",").last ?? "")),
                   let ink = NSImage(data: data), let encoded = Self.jpeg(ink) { result["ink"] = encoded }
                if before["status"] as? String == "visible", result["ink"] == nil { break }
                return result
            }
        } catch { _ = try? await view.evaluateJavaScript("page._resumeInk()") }
        return ["status": "unavailable", "generation": generation]
    }

    private static func jpeg(_ image: NSImage) -> String? {
        let size = image.size, k = min(1, 1280 / max(size.width, size.height))
        let width = max(1, Int(size.width * k)), height = max(1, Int(size.height * k))
        guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(gray: 0.5, alpha: 1)
        context.fill(rect)
        context.draw(source, in: rect)
        guard let result = context.makeImage() else { return nil }
        let bitmap = NSBitmapImageRep(cgImage: result)
        for quality in [0.75, 0.5, 0.25, 0.1] {
            if let data = bitmap.representation(using: .jpeg, properties: [.compressionFactor: quality]), data.count <= 300_000 {
                return data.base64EncodedString()
            }
        }
        return nil
    }

    /// An answer to `page.look`.
    func seen(_ answer: [String: Any]) { give("seen", answer, may: false) }

    /// The user's own mouse or keyboard.
    func userActed() {
        guard state.on, steps.userActed(at: CACurrentMediaTime()) else { return }
        onRelease?(false)
    }

    /// The press did not go through.
    func letGo() { _ = steps.letGo() }

    private func openCamera() {
        watchesHands = true
        guard senses, camera == nil else { return }
        let c = Camera(), run = run
        camera = c
        lastHand = .infinity  // the user may be reading macOS's question
        c.start(onHands: { hands, size, t in
            DispatchQueue.main.async { MainActor.assumeIsolated { [weak self] in
                guard let self, self.run == run else { return }
                if self.lastHand == .infinity { self.lastHand = CACurrentMediaTime() }
                self.hands(hands, picture: size, at: t)
            } }
        }, failed: { why in
            DispatchQueue.main.async { MainActor.assumeIsolated { [weak self] in if self?.run == run { self?.end(why, failed: true) } } }
        })
    }

    private func ask(_ kind: String, _ id: Int, _ region: [Double], _ width: Int, _ thing: [String: Any]?) {
        looks?.ask(kind, id, region: region, width: width, look: thing)
        if let last, loaded { look(last.picture, at: last.t) }
        guard senses, capture == nil, looks?.empty == false else { return }
        let c = LiveScreen(), run = run
        capture = c
        c.start(screen, onPicture: { picture, t in
            nonisolated(unsafe) let picture = picture
            DispatchQueue.main.async { MainActor.assumeIsolated { [weak self] in if self?.run == run { self?.look(picture, at: t) } } }
        }, failed: { why in
            DispatchQueue.main.async { MainActor.assumeIsolated { [weak self] in if self?.run == run { self?.end(why, failed: true) } } }
        })
    }

    /// One picture of the screen.
    func look(_ picture: CVPixelBuffer, at t: Double) {
        last = (picture, t)
        guard loaded else { return }
        skipped = waiting < 4 ? nil : CACurrentMediaTime()
        guard skipped == nil else { return }
        find(picture, at: t)
        read(picture, at: t)
        guard let (values, followed) = looks?.look(picture, at: t), !values.isEmpty else { return }
        steps.see("thing", followed, at: CACurrentMediaTime())
        send(values.map { "page._seen(\($0.key),\(Self.json($0.value)))" }.joined(separator: ";") + ";page._shown(\(t))")
    }

    /// A finder that is busy gets the newest picture when it is done.
    private func find(_ picture: CVPixelBuffer, at t: Double) {
        for (id, f) in looks?.finders ?? [:] where !f.busy && f.at < t {
            (f.busy, f.at) = (true, t)
            f.find(picture, at: t) { found, all in
                DispatchQueue.main.async { MainActor.assumeIsolated { [weak self] in
                    guard let self, self.looks?.finders[id] === f else { return }
                    if all { f.busy = false }
                    let area = f.area.insetBy(dx: 1, dy: 1)
                    let things: [[String: Any]]? = found?.map {
                        ["x": Double($0.box.midX), "y": Double($0.box.midY), "w": Double($0.box.width), "h": Double($0.box.height),
                         "score": $0.score, "cut": !area.contains($0.box), "look": $0.look]
                    }
                    if !self.send("page._seen(\(id),\(Self.json(["t": (t * 1000).rounded(), "things": things ?? NSNull()] as [String: Any])));page._shown(\(t))") { f.at = -.infinity }
                    if all, let last = self.last, last.t > t { self.find(last.picture, at: last.t) }
                } }
            }
        }
    }

    /// A reader that is busy gets the newest picture when it is done.
    private func read(_ picture: CVPixelBuffer, at t: Double) {
        for (id, r) in looks?.readers ?? [:] where !r.busy && r.at < t {
            (r.busy, r.at) = (true, t)
            r.read(picture) { lines in
                DispatchQueue.main.async { MainActor.assumeIsolated { [weak self] in
                    guard let self, self.looks?.readers[id] === r else { return }
                    r.busy = false
                    let lines = lines.map { LiveLooks.box($0.box).merging(["text": $0.text]) { $1 } }
                    if !self.send("page._seen(\(id),\(Self.json(lines)));page._shown(\(t))") { r.at = -.infinity }
                    if let last = self.last, last.t > t { self.read(last.picture, at: last.t) }
                } }
            }
        }
    }

    private func poll() {
        guard pointer == nil else { return }
        let t = Timer(timeInterval: 1 / 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                if self.wants.contains("pointer"), let p = CGEvent(source: nil)?.location {
                    let k = self.order.size.width / self.screen.width
                    self.give("pointer", ["x": (p.x - self.screen.minX) * k, "y": (p.y - self.screen.minY) * k,
                                          "down": CGEventSource.buttonState(.combinedSessionState, button: .left)] as [String: Any])
                }
                if let levels = self.levels { self.give("sound", levels.level(Int(CACurrentMediaTime() / MicLevels.slot) - 1)) }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        pointer = t
    }

    // MARK: Watching over it

    /// Ten times a second while a page is on.
    func tick() {
        let now = CACurrentMediaTime()
        if steps.lostGrip(at: now) { onRelease?(false) }
        // A still screen sends no new picture, so what the page missed of the last one comes now.
        if let last, loaded, waiting < 4 {
            if let skipped, now - skipped > 0.05 { look(last.picture, at: last.t) }
            find(last.picture, at: last.t)
            read(last.picture, at: last.t)
        }
        if firstHand, now - lastHand > 1, wants.contains("hands") { state.lost = true }
        if !cameraLooks.isEmpty { lastHand = now }
        if order.plan.uses.contains("hands") || camera != nil, now - lastHand > idle { return end("no hand for a minute") }
        guard loaded else {
            if now - started > patience, lastHand != .infinity || view != nil { end("the page did not come", failed: true) }
            return
        }
        if state.changing, now - started > patience { state.changing = false }
        if let pinged {
            if now - pinged > hangs.letGo, steps.letGo() { onRelease?(false) }
            if now - pinged > hangs.end { end("the page did not answer any more", failed: true) }
        } else if now - answered > 0.25 {
            pinged = now
            view?.evaluateJavaScript("1") { [weak self, weak view] _, _ in
                guard let self, view === self.view else { return }
                (self.pinged, self.answered) = (nil, CACurrentMediaTime())
            }
        }
    }

    /// Without an address WebKit does not say what a page's error was. This one leads nowhere.
    private static let address = URL(string: "https://live.invalid/")!

    private static let head = """
        <!doctype html><meta charset=utf-8><meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'unsafe-inline' 'unsafe-eval'; \
        style-src 'unsafe-inline'; img-src data: blob:; media-src data: blob:; font-src data:">\
        <style>html,body{margin:0;width:100%;height:100%;background:transparent;overflow:hidden}</style><body>
        """

    /// The rules and the policy do not cover connections between browsers.
    private static let closed = "for (const k of ['RTCPeerConnection','webkitRTCPeerConnection','WebTransport']) { try { delete window[k] } catch {} }"

    static let api = #"""
    (() => {
      let n = 0, c, g, logs = [], logging, revision = 0, epoch = 0, cleared = false, restoring = false, frozen = false, held = [], quietClear = false;
      const [X, Y] = window.corner; delete window.corner;
      const moved = (o, k) => { for (const [x, y] of [['x', 'y'], ['to_x', 'to_y']]) { if (typeof o[x] === 'number') o[x] += k * X; if (typeof o[y] === 'number') o[y] += k * Y; } return o; };
      const on = {}, lines = {}, watch = {}, still = {}, post = (k, v) => webkit.messageHandlers.live.postMessage({k, v});
      const area = r => { if (!r) return [0, 0, innerWidth, innerHeight]; const [x, y, w, h] = (Array.isArray(r) ? r : [r.x, r.y, r.w, r.h]).map(Number); return [x - X, y - Y, w, h]; };
      const ink = () => {
        if (c) return g;
        c = document.createElement('canvas'); c.style.cssText = 'position:fixed;inset:0;width:100vw;height:100vh;pointer-events:none;z-index:2147483000';
        const r = devicePixelRatio; c.width = innerWidth * r; c.height = innerHeight * r;
        document.documentElement.append(c); post('ink'); g = c.getContext('2d'); g.scale(r, r); g.lineCap = g.lineJoin = 'round'; return g;
      };
      const run = (f, ...a) => { try { f(...a); } catch (e) { post('error', String(e)); } };
      const shown = t => requestAnimationFrame(() => requestAnimationFrame(() => post('shown', t)));
      const clearInk = (host = false) => {
        frozen = false; held = []; epoch++; revision++; cleared = true; restoring = false;
        for (const k in lines) delete lines[k]; if (c) g.clearRect(0, 0, c.width, c.height);
        if (!host && !quietClear) post('cleared');
      };
      const hasPixels = canvas => {
        try { const pixels = canvas.getContext('2d').getImageData(0, 0, canvas.width, canvas.height).data;
          for (let i = 3; i < pixels.length; i += 4) if (pixels[i]) return true; return false;
        } catch { return null; }
      };
      window.page = {
        on(k, f, o) {
          if (k === 'seen') { const g = f; f = a => { const now = performance.now(); g(a.error ? {id: a.id, error: a.error} : {id: a.id, answer: a.answer, now, at: now - a.age_ms}); }; }
          if (k !== 'screen' && k !== 'moving' && k !== 'find' && k !== 'text') { (on[k] ||= []).push(f); return void post('on', k); }
          const id = ++n; watch[id] = f;
          post(k, {id, region: area(o && o.region), width: Math.round((o && o.width) || 64), look: o && o.look});
        },
        follow(r, f) { const id = ++n; watch[id] = f; post('follow', {id, region: area(r)}); },
        look(o) { o = JSON.parse(JSON.stringify(o)); if (o.region) o.region = area(o.region); post('look', o); },
        draw(key, x, y, o = {}) {
          if (frozen || restoring) return void held.push(['draw', key, x, y, {...o}]);
          x -= X; y -= Y;
          const g = ink(), p = lines[key], q = {x, y, color: o.color || '#38bdf8', width: o.width || 6, erase: !!o.erase};
          revision++; cleared = false; g.globalCompositeOperation = q.erase ? 'destination-out' : 'source-over';
          if (p && p.erase === q.erase) {
            const m = {x: (p.x + x) / 2, y: (p.y + y) / 2}, a = p.m || p;
            g.strokeStyle = q.color; g.lineWidth = q.width; g.beginPath(); g.moveTo(a.x, a.y); g.quadraticCurveTo(p.x, p.y, m.x, m.y); g.stroke(); q.m = m;
          }
          if (!p || p.erase !== q.erase) { g.fillStyle = q.color; g.beginPath(); g.arc(x, y, q.width / 2, 0, Math.PI * 2); g.fill(); }
          g.globalCompositeOperation = 'source-over'; lines[key] = q;
        },
        lift(key) { if (frozen || restoring) return void held.push(['lift', key]); const p = lines[key]; if (p && p.m) { revision++; g.globalCompositeOperation = p.erase ? 'destination-out' : 'source-over'; g.strokeStyle = p.color; g.lineWidth = p.width; g.beginPath(); g.moveTo(p.m.x, p.m.y); g.lineTo(p.x, p.y); g.stroke(); g.globalCompositeOperation = 'source-over'; } delete lines[key]; },
        clear: clearInk,
        _clearUser(text) {
          const canvases = [...document.querySelectorAll('canvas')].filter(canvas => canvas !== c);
          const before = canvases.map(hasPixels), tracked = c ? hasPixels(c) === true : false;
          let handled = false, failed = false;
          const invoke = f => { handled = true; try { f(); } catch { failed = true; } };
          quietClear = true;
          try {
            for (const f of on.heard || []) invoke(() => f(text, true));
            if (on.clear && on.clear.length) for (const f of on.clear) invoke(f);
            else if (page.clear !== clearInk) invoke(() => page.clear());
            else if (typeof clear === 'function') invoke(clear);
          } finally { clearInk(true); quietClear = false; }
          const after = canvases.map(hasPixels);
          return {custom: canvases.length, handled, failed, tracked, empty: after.every(value => value === false),
            cleared: canvases.filter((canvas, i) => before[i] === true && after[i] === false).length};
        },
        tell(t) { post('tell', String(t)); },
        log(...t) {
          logs = [...logs.slice(-19), t.map(v => typeof v === 'string' ? v : JSON.stringify(v)).join(' ').slice(0, 150)];
          logging ||= setTimeout(() => { logging = 0; post('log', logs.join('\n')); }, 300);
        },
        end() { post('end'); },
        act(a) { post('act', JSON.stringify(moved({...a}, -1))); },
        _lines() { return c ? c.toDataURL() : null; },
        _draw(u) { const e = epoch, i = new Image(); restoring = true;
          i.onload = () => { if (epoch !== e) return; const g = ink(); g.globalCompositeOperation = 'destination-over'; g.drawImage(i, 0, 0, innerWidth, innerHeight); g.globalCompositeOperation = 'source-over'; revision++; restoring = false; if (!frozen) page._resumeInk(); };
          i.onerror = () => { if (epoch === e) { restoring = false; if (!frozen) page._resumeInk(); } }; i.src = u; },
        _pauseInk() { frozen = true; },
        _resumeInk() { frozen = false; if (restoring) return; const calls = held; held = []; for (const [method, ...args] of calls) page[method](...args); },
        _revision() { return restoring ? -1 : revision; },
        _marks() {
          const pixels = c && g.getImageData(0, 0, c.width, c.height).data;
          let marked = false; if (pixels) for (let i = 3; i < pixels.length; i += 4) if (pixels[i]) { marked = true; break; }
          let ink;
          if (marked) { const out = document.createElement('canvas'), k = Math.min(1, 1280 / Math.max(c.width, c.height));
            out.width = Math.max(1, Math.round(c.width * k)); out.height = Math.max(1, Math.round(c.height * k));
            out.getContext('2d').drawImage(c, 0, 0, out.width, out.height); ink = out.toDataURL(); }
          return {revision: restoring ? -2 : revision, status: marked ? 'visible' : cleared ? 'cleared' : 'empty', ink};
        },
        _seen(id, v) {
          if (Array.isArray(v) || v && v.things) (v.things || v).forEach(o => moved(o, 1)); else if (v && !v.b) moved(v, 1);
          if (v && v.b) { v.rgb = Uint8Array.from(atob(v.b), c => c.charCodeAt(0)); delete v.b; } if (v && (v.rgb || v.things)) still[id] = {v, at: performance.now()}; if (watch[id]) run(watch[id], v); },
        _shown: shown,
        _in(k, v, t) {
          if (k === 'pointer') moved(v, 1);
          if (k === 'hands') for (const h of v) { moved(h, 1); for (const n in h.joints) for (const p of n === 'wrist' ? [h.joints.wrist] : h.joints[n]) { p[0] += X; p[1] += Y; } }
          for (const f of on[k] || []) k === 'heard' ? run(f, ...v) : run(f, v); if (t) shown(t); },
      };
      // A still screen sends no new picture, and a page that skipped the last one would wait for ever.
      setInterval(() => { const now = performance.now(); for (const id in still) { const {v, at} = still[id]; if (now - at > (v.things ? 100 : 30)) run(watch[id], {...v, t: v.t + now - at, changed: 0}); } }, 16);
      addEventListener('DOMContentLoaded', () => { if (document.querySelector('canvas')) post('canvas'); });
      addEventListener('error', e => post('error', e.message + ' line ' + e.lineno));
      addEventListener('unhandledrejection', e => post('error', String(e.reason)));
    })();
    """#
}
