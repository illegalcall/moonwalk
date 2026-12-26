import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import Synchronization
import Testing
@testable import MoonwalkClient

func node(_ role: String, _ name: String, x: CGFloat = 0) -> AXNode {
    AXNode(role: role, name: name, frame: CGRect(x: x, y: 0, width: 10, height: 10), enabled: true)
}

@Test func decodesTargets() throws {
    func target(_ json: String) throws -> Target? { try JSONDecoder().decode(Command.self, from: Data(json.utf8)).target }
    #expect(try target(#"{"id":"c1","action":"click","target":"e12"}"#) == .id("e12"))
    #expect(try target(#"{"id":"c1","action":"click","target":{"role":"AXButton","name":"Send"}}"#) == .match(role: "AXButton", name: "Send"))
    #expect(try target(#"{"id":"c1","action":"click","target":{"name":"Send"}}"#) == .match(role: nil, name: "Send"))
    #expect(try target(#"{"id":"c1","action":"click","x":1,"y":2}"#) == nil)
    #expect(throws: DecodingError.self) { try target(#"{"id":"c1","action":"click","target":{}}"#) }
    #expect(throws: DecodingError.self) { try target(#"{"id":"c1","action":"click","target":5}"#) }
}

@Test func idsStayStableAcrossDiffs() {
    var s = AXState<String>()
    let first = s.update([("a", node("AXButton", "Send")), ("b", node("AXStaticText", "Hi")), ("c", node("AXLink", "Home"))])
    #expect(first.added == ["e1", "e2", "e3"] && first.changed.isEmpty && first.removed.isEmpty)
    // b changes value, c disappears, d is new and gets a fresh id; a keeps e1.
    var changedText = node("AXStaticText", "Hi")
    changedText.value = .string("Bye")
    let d = s.update([("a", node("AXButton", "Send")), ("d", node("AXButton", "New")), ("b", changedText)])
    #expect(d.added == ["e4"] && d.changed == ["e2"] && d.removed == ["e3"])
    #expect(s.order == ["e1", "e4", "e2"] && s.keys["e1"] == "a" && s.ids["d"] == "e4")
    // The same element again has its old id.
    #expect(s.update([("c", node("AXLink", "Home"))]).added == ["e3"])
    let none = s.update([("c", node("AXLink", "Home"))])
    #expect(none.added.isEmpty && none.changed.isEmpty && none.removed.isEmpty)
}

@Test func findsTargetsInTreeOrder() {
    var s = AXState<String>()
    _ = s.update([("a", node("AXButton", "Cancel")), ("b", node("AXButton", "Send", x: 1)), ("c", node("AXLink", "send", x: 2))])
    #expect(s.find(.id("e2")) == .id("e2"))
    #expect(s.find(.id("e9")) == .notFound)
    #expect(s.find(.match(role: "AXButton", name: "Send")) == .id("e2"))
    #expect(s.find(.match(role: "axbutton", name: "SEND")) == .id("e2"))
    #expect(s.find(.match(role: "AXLink", name: nil)) == .id("e3"))
    #expect(s.find(.match(role: "AXButton", name: "Delete")) == .notFound)
    // Same rule as check selectors: a substring of the name matches.
    #expect(s.find(.match(role: "AXButton", name: "canc")) == .id("e1"))
    // Two whole-name matches, or two substring matches, are ambiguous.
    #expect(s.find(.match(role: nil, name: "send")) == .ambiguous)
    #expect(s.find(.match(role: "AXButton", name: nil)) == .ambiguous)
}

@Test func wholeNameMatchWinsOverSubstring() {
    var s = AXState<String>()
    _ = s.update([("a", node("AXButton", "1")), ("b", node("AXButton", "12")), ("c", node("AXButton", "Save As…")),
                  ("d", node("AXButton", "Save")), ("e", node("AXButton", "Saved drafts"))])
    #expect(s.find(.match(role: "AXButton", name: "1")) == .id("e1"))
    #expect(s.find(.match(role: "AXButton", name: "save")) == .id("e4"))
    #expect(s.find(.match(role: "AXButton", name: "sav")) == .ambiguous)
}

@Test func secureTextFieldValueIsNeverRead() {
    var asked: [String] = []
    let fetch: (String) -> String? = { asked.append($0); return "hunter2" }
    #expect(elementName(role: "AXSecureTextField", title: nil, description: nil, fetch: fetch) == "hunter2")
    #expect(asked == [kAXPlaceholderValueAttribute])
    asked = []
    #expect(elementName(role: "AXSecureTextField", title: "Password", description: nil, fetch: fetch) == "Password")
    #expect(asked.isEmpty)
    #expect(elementName(role: "AXStaticText", title: nil, description: "", fetch: { $0 == kAXValueAttribute ? "Hello" : nil }) == "Hello")
    #expect(elementName(role: "AXTextField", title: nil, description: nil, fetch: { $0 == kAXValueAttribute ? "notes.txt" : "Search" }) == "notes.txt")
    #expect(elementName(role: "AXTextField", title: nil, description: nil, fetch: { $0 == kAXValueAttribute ? "" : "Search" }) == "Search")
    #expect(elementName(role: "AXButton", title: "", description: "Close", fetch: { _ in "x" }) == "Close")
}

@Test func elementJSONMatchesProtocol() {
    let n = AXNode(role: "AXButton", name: "Send", frame: CGRect(x: 10.4, y: 20.6, width: 30, height: 40), enabled: false)
    #expect(message("ax.diff", ["added": [n.json("e12")]])
        == #"{"added":[{"enabled":false,"frame":[10,20,31,41],"id":"e12","name":"Send","role":"AXButton"}],"type":"ax.diff"}"#)
}

/// Walks a real window of this machine, if one is available and Accessibility is granted.
@Test(.enabled(if: screenTests && AXIsProcessTrusted())) func walksFinderWithinLimits() throws {
    guard let finder = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first else { return }
    let app = AXUIElementCreateApplication(finder.processIdentifier)
    guard let w = attr(app, kAXFocusedWindowAttribute) else { return }
    let r = walk(w as! AXUIElement, limit: 50)
    #expect(r.elements.count <= 50)
    #expect(r.elements.allSatisfy { $0.1.frame.width > 0 && !$0.1.role.isEmpty })
}

/// Opens a Finder window on a temp folder and expects a snapshot of it, then a diff when a file appears.
/// Opt-in because it opens a window: MOONWALK_AX_LIVE_TEST=1 swift test --filter finderDiff
@Test(.enabled(if: ProcessInfo.processInfo.environment["MOONWALK_AX_LIVE_TEST"] == "1"))
func finderDiff() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("moonwalk-ax-\(getpid())")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let open = Process()
    open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    open.arguments = ["-g", dir.path]
    try open.run()
    open.waitUntilExit()

    let got = Mutex<[String]>([])
    let t = AXTracker(app: { NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.finder").first.map { FocusedApp(pid: $0.processIdentifier, name: "Finder") } }) { m in
        got.withLock { $0.append(m) }
    }
    func wait(_ what: String, _ ok: @escaping (String) -> Bool) async throws {
        for _ in 0..<50 where !got.withLock({ $0.contains(where: ok) }) { try await Task.sleep(for: .milliseconds(100)) }
        #expect(got.withLock { $0.contains(where: ok) }, "no \(what)")
    }
    try await Task.sleep(for: .seconds(1))
    t.start()
    try await wait("snapshot") { $0.contains(#""type":"ax.snapshot""#) && $0.contains(dir.lastPathComponent) }
    FileManager.default.createFile(atPath: dir.appendingPathComponent("moonwalk-new-file.txt").path, contents: Data())
    try await wait("diff") { $0.contains(#""type":"ax.diff""#) && $0.contains("moonwalk-new-file") }
    for m in got.withLock({ $0 }) { print(m.prefix(400)) }
    guard case .found(let r) = t.resolve(.match(role: nil, name: "moonwalk-new-file.txt")) else {
        Issue.record("moonwalk-new-file.txt not resolved")
        return
    }
    print("resolved \(r.id) \(r.node.role) \(r.node.frame)")

    let close = Process()
    close.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    close.arguments = ["-e", "tell application \"Finder\" to close window \"\(dir.lastPathComponent)\""]
    try close.run()
    close.waitUntilExit()
}

@Test func disallowedAppsNeverSendSnapshotsOrDiffs() throws {
    struct FakeState: @unchecked Sendable {
        let fakeWin = AXUIElementCreateApplication(99_001)
        let elem1 = AXUIElementCreateApplication(99_002)
        let elem2 = AXUIElementCreateApplication(99_003)
        var front: FocusedApp? = FocusedApp(pid: 200, name: "Orchestrator")
        var extra = false
        var readApps: [String] = []
    }
    let st = Mutex(FakeState())
    let msgs = Mutex<[String]>([])
    let tracker = AXTracker(
        app: { st.withLock { $0.front } },
        allowedApps: ["Calculator", "TextEdit"],
        reader: { app, _ in
            st.withLock { s in
                s.readApps.append(app.name)
                var els: [(AXUIElement, AXNode)] = app.name == "Calculator"
                    ? [(s.elem1, node("AXButton", "7"))]
                    : [(s.elem1, node("AXStaticText", "Private chat message"))]
                if app.name == "Calculator", s.extra { els.append((s.elem2, node("AXButton", "8"))) }
                return AXWindowSnapshot(window: s.fakeWin, title: "\(app.name) Window", elements: els)
            }
        }
    ) { m in msgs.withLock { $0.append(m) } }

    func parsed() -> [[String: Any]] {
        msgs.withLock { $0 }.map { try! JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
    }

    // Disallowed frontmost app: nothing read, nothing sent.
    tracker.flush()
    #expect(parsed().isEmpty)
    #expect(st.withLock { $0.readApps }.isEmpty)
    #expect(tracker.screen().app == "" && tracker.screen().elements.isEmpty)

    // Unknown (nil) frontmost app under --allow-apps: nothing sent.
    st.withLock { $0.front = nil }
    tracker.flush()
    #expect(parsed().isEmpty)

    // Allowed app comes to front: ax.snapshot is sent.
    st.withLock { $0.front = FocusedApp(pid: 100, name: "Calculator") }
    tracker.flush()
    #expect(parsed().count == 1)
    #expect(parsed()[0]["type"] as? String == "ax.snapshot" && parsed()[0]["app"] as? String == "Calculator")
    #expect(tracker.screen().app == "Calculator" && tracker.screen().elements.count == 1)

    // Tree change in allowed app: ax.diff is sent.
    st.withLock { $0.extra = true }
    tracker.flush()
    #expect(parsed().count == 2 && parsed()[1]["type"] as? String == "ax.diff")

    // Switching to disallowed apps sends nothing, never reads them, and clears cached state.
    st.withLock { $0.front = FocusedApp(pid: 200, name: "Orchestrator") }
    tracker.flush()
    st.withLock { $0.front = FocusedApp(pid: 201, name: "Messages") }
    tracker.flush()
    #expect(parsed().count == 2)
    #expect(st.withLock { $0.readApps }.allSatisfy { $0 == "Calculator" })
    #expect(tracker.screen().app == "" && tracker.screen().elements.isEmpty)
    if case .notFound = tracker.resolve(.match(role: nil, name: "7")) {} else {
        Issue.record("expected cached elements to be cleared when disallowed app is frontmost")
    }

    // Returning to allowed app sends a fresh ax.snapshot.
    st.withLock { $0.front = FocusedApp(pid: 100, name: "Calculator") }
    tracker.flush()
    #expect(parsed().count == 3)
    #expect(parsed()[2]["type"] as? String == "ax.snapshot" && parsed()[2]["app"] as? String == "Calculator")
}

@Test func pausedTrackerSuppressesSnapshotsDiffsAndResumesCleanly() {
    struct FakeState: @unchecked Sendable {
        let fakeWin = AXUIElementCreateApplication(99_010)
        let elem1 = AXUIElementCreateApplication(99_011)
        let elem2 = AXUIElementCreateApplication(99_012)
        var front = FocusedApp(pid: 100, name: "Calculator")
        var step = 0
        var readApps: [String] = []
    }
    let st = Mutex(FakeState())
    let msgs = Mutex<[String]>([])
    let tracker = AXTracker(
        app: { st.withLock { $0.front } },
        allowedApps: nil,
        reader: { app, _ in
            st.withLock { s in
                s.readApps.append(app.name)
                let els: [(AXUIElement, AXNode)] = switch s.step {
                case 0: [(s.elem1, node("AXButton", "7"))]
                case 1: [(s.elem2, node("AXStaticText", "Secret chat"))]
                default: [(s.elem1, node("AXButton", "7")), (s.elem2, node("AXButton", "9"))]
                }
                return AXWindowSnapshot(window: s.fakeWin, title: app.name, elements: els)
            }
        }
    ) { m in msgs.withLock { $0.append(m) } }

    tracker.flush()
    #expect(msgs.withLock { $0.count } == 1)

    // Pause suppresses snapshots and diffs for every app (even without --allow-apps).
    tracker.setPaused(true, sync: true)
    st.withLock {
        $0.front = FocusedApp(pid: 200, name: "Orchestrator")
        $0.step = 1
    }
    tracker.flush()
    #expect(msgs.withLock { $0.count } == 1)
    #expect(!st.withLock { $0.readApps }.contains("Orchestrator"))
    #expect(tracker.screen().app == "" && tracker.screen().elements.isEmpty)

    // Back to Calculator while still paused: still nothing sent.
    st.withLock {
        $0.front = FocusedApp(pid: 100, name: "Calculator")
        $0.step = 2
    }
    tracker.flush()
    #expect(msgs.withLock { $0.count } == 1)

    // Resume: fresh snapshot sent on next update/flush.
    tracker.setPaused(false, sync: true)
    tracker.flush()
    #expect(msgs.withLock { $0.count } == 2)
    #expect(msgs.withLock { $0.last }?.contains(#""type":"ax.snapshot""#) == true)
    #expect(msgs.withLock { $0.last }?.contains(#""app":"Calculator""#) == true)
}

@Test func appAllowedAndFocusReadRespectAllowApps() {
    let allowed: Set = ["Calculator", "TextEdit"]
    #expect(appAllowed("Calculator", allowedApps: allowed))
    #expect(!appAllowed("Orchestrator", allowedApps: allowed))
    #expect(!appAllowed(nil, allowedApps: allowed))
    #expect(!appAllowed("", allowedApps: allowed))
    #expect(appAllowed("Orchestrator", allowedApps: nil))
    #expect(appAllowed(nil, allowedApps: nil))
    #expect(!mayReadFocus(allowedApps: allowed, frontmost: FocusedApp(pid: 200, name: "Orchestrator")))
    #expect(!mayReadFocus(allowedApps: allowed, frontmost: nil))
    #expect(mayReadFocus(allowedApps: allowed, frontmost: FocusedApp(pid: 100, name: "Calculator")))
}

@Test func statefulAttributesExtractValuesAndExcludeSecureFields() {
    // Checkboxes & switches map 0/1/2 cleanly.
    let cbOn = statefulAttributes(role: "AXCheckBox") { $0 == kAXValueAttribute ? NSNumber(value: 1) : nil }
    #expect(cbOn.value == .bool(true) && cbOn.selected == nil)
    let cbOff = statefulAttributes(role: "AXCheckBox") { $0 == kAXValueAttribute ? NSNumber(value: 0) : nil }
    #expect(cbOff.value == .bool(false))
    let cbMix = statefulAttributes(role: "AXCheckBox") { $0 == kAXValueAttribute ? NSNumber(value: 2) : nil }
    #expect(cbMix.value == .string("mixed"))
    let sw = statefulAttributes(role: "AXSwitch") { $0 == kAXValueAttribute ? (true as CFBoolean) : nil }
    #expect(sw.value == .bool(true))

    // Radios & tabs infer selected from numeric AXValue when AXSelected is absent, and respect explicit AXSelected.
    let radio = statefulAttributes(role: "AXRadioButton") { $0 == kAXValueAttribute ? NSNumber(value: 1) : nil }
    #expect(radio.value == .bool(true) && radio.selected == true)
    let tab = statefulAttributes(role: "AXTabButton") {
        if $0 == kAXValueAttribute { return NSNumber(value: 0) }
        if $0 == kAXSelectedAttribute { return (true as CFBoolean) }
        return nil
    }
    #expect(tab.value == .bool(false) && tab.selected == true)

    // Popups, menu buttons, segmented controls, and sliders.
    let longStr = String(repeating: "a", count: 120) as NSString
    let popup = statefulAttributes(role: "AXPopUpButton") { $0 == kAXValueAttribute ? longStr : nil }
    #expect(popup.value == .string(String(repeating: "a", count: 80)))
    let seg = statefulAttributes(role: "AXSegmentedControl") { $0 == kAXValueAttribute ? ("  Dark  " as NSString) : nil }
    #expect(seg.value == .string("Dark"))
    let menu = statefulAttributes(role: "AXMenuButton") { $0 == kAXValueAttribute ? ("Options" as NSString) : nil }
    #expect(menu.value == .string("Options"))
    let slider = statefulAttributes(role: "AXSlider") { $0 == kAXValueAttribute ? NSNumber(value: 0.426) : nil }
    #expect(slider.value == .number(0.43))

    // Secure text fields and non-stateful controls NEVER invoke fetch.
    for role in ["AXSecureTextField", "AXTextField", "AXTextArea", "AXButton", "AXStaticText"] {
        var called = false
        let st = statefulAttributes(role: role) { _ in called = true; return "hunter2" as NSString }
        #expect(!called && st.value == nil && st.selected == nil, "\(role)")
    }

    // JSON serialization includes value/selected when present, omits when nil, and AXState diffs state changes.
    let darkOff = AXNode(role: "AXRadioButton", name: "Dark", frame: CGRect(x: 1, y: 2, width: 20, height: 20),
                         enabled: true, value: .bool(false), selected: false)
    let darkOn = AXNode(role: "AXRadioButton", name: "Dark", frame: CGRect(x: 1, y: 2, width: 20, height: 20),
                        enabled: true, value: .bool(true), selected: true)
    #expect(message("ax.diff", ["changed": [darkOn.json("e5")]])
        == #"{"changed":[{"enabled":true,"frame":[1,2,20,20],"id":"e5","name":"Dark","role":"AXRadioButton","selected":true,"value":true}],"type":"ax.diff"}"#)
    var state = AXState<String>()
    _ = state.update([("dark", darkOff)])
    let diff = state.update([("dark", darkOn)])
    #expect(diff.changed == ["e1"] && diff.added.isEmpty && diff.removed.isEmpty)
}

@Test func sanitizeTabsAndRectArrayNormalizeWindowContext() {
    let raw = ["  Excalidraw  ", "", "   ", "Excalidraw", "GitHub", String(repeating: "x", count: 140)]
        + (1...15).map { "Tab \($0)" }
    let tabs = sanitizeTabs(raw, limit: 12)
    #expect(tabs.count == 12)
    #expect(tabs[0] == "Excalidraw" && tabs[1] == "GitHub" && tabs[2].count == 100 && tabs[3] == "Tab 1")
    #expect(rectArray(CGRect(x: 10.2, y: 20.8, width: 800, height: 600)) == [10, 20, 801, 601])
    #expect(rectArray(CGRect(x: 0, y: 0, width: 0, height: 100)) == nil)
    #expect(rectArray(nil) == nil)
}

@Test func partialPrewarmRefreshesWhenStaleAndRespectsPrivacy() {
    struct FakeState: @unchecked Sendable {
        let win = AXUIElementCreateApplication(99_301)
        let e1 = AXUIElementCreateApplication(99_302)
        let e2 = AXUIElementCreateApplication(99_303)
        var front: FocusedApp? = FocusedApp(pid: 100, name: "Google Chrome")
        var clock: CFTimeInterval = 10.0
        var showSecond = false
        var reads = 0
    }
    let st = Mutex(FakeState())
    let msgs = Mutex<[String]>([])
    let tracker = AXTracker(
        app: { st.withLock { $0.front } },
        allowedApps: ["Google Chrome"],
        reader: { app, _ in
            st.withLock { s in
                s.reads += 1
                var els = [(s.e1, node("AXButton", "Save"))]
                if s.showSecond { els.append((s.e2, node("AXButton", "Share"))) }
                return AXWindowSnapshot(window: s.win, title: app.name, elements: els)
            }
        }
    ) { m in msgs.withLock { $0.append(m) } }
    tracker.now = { st.withLock { $0.clock } }

    // Initial walk at t=10.0.
    tracker.flush()
    #expect(msgs.withLock { $0.count } == 1 && st.withLock { $0.reads } == 1)

    // Within 400 ms (t=10.2): refreshIfStale is a no-op.
    st.withLock { $0.clock = 10.2; $0.showSecond = true }
    tracker.refreshIfStale(maxAge: 0.4, sync: true)
    #expect(msgs.withLock { $0.count } == 1 && st.withLock { $0.reads } == 1)

    // Past 400 ms (t=10.5): proactively refreshes and emits ax.diff.
    st.withLock { $0.clock = 10.5 }
    tracker.refreshIfStale(maxAge: 0.4, sync: true)
    #expect(msgs.withLock { $0.count } == 2 && msgs.withLock { $0.last }?.contains(#""type":"ax.diff""#) == true)

    // Disallowed app: never reads or sends even when stale.
    st.withLock { $0.front = FocusedApp(pid: 200, name: "Orchestrator"); $0.clock = 12.0 }
    let readsBefore = st.withLock { $0.reads }
    tracker.refreshIfStale(maxAge: 0.4, sync: true)
    #expect(st.withLock { $0.reads } == readsBefore && msgs.withLock { $0.count } == 2)

    // Paused tracker on allowed app: never reads or sends even when stale.
    st.withLock { $0.front = FocusedApp(pid: 100, name: "Google Chrome"); $0.clock = 15.0 }
    tracker.setPaused(true, sync: true)
    tracker.refreshIfStale(maxAge: 0.4, sync: true)
    #expect(st.withLock { $0.reads } == readsBefore && msgs.withLock { $0.count } == 2)
}

@Test func readableTextIsCappedAndMarksTruncation() {
    var text = ReadableText()
    text.append(role: "AXTextArea") { String(repeating: "a", count: 20_000) }
    #expect(text.value.count <= readableTextLimit)
    #expect(text.value.hasSuffix("[text truncated]"))
}

@Test func readableTextNeverFetchesSecureFields() {
    var text = ReadableText()
    var fetched = false
    for (role, subrole) in [("AXSecureTextField", ""), ("AXTextField", "AXSecureTextField")] {
        text.append(role: role, subrole: subrole) { fetched = true; return "secret" }
    }
    #expect(!fetched && text.value.isEmpty)
    text.append(role: "AXStaticText") { "Invoice A: $120.50" }
    text.append(role: "AXStaticText") { "Invoice A: $120.50" }
    #expect(text.value == "Invoice A: $120.50")
}

@Test func readableTextIsSentOnlyWhenWindowOrContentChanges() {
    var state = AXReadableState<String>()
    #expect(state.update(window: "A", text: "invoice") == "invoice")
    #expect(state.update(window: "A", text: "invoice") == nil)
    #expect(state.update(window: "A", text: "changed") == "changed")
    #expect(state.update(window: "B", text: "changed") == "changed")
    #expect(state.update(window: "B", text: "") == "")
}

@Test func editableFocusIsReportedWithoutReadingSecureFields() {
    let field = editableAttributes(role: "AXTextField") {
        $0 == kAXFocusedAttribute ? true as NSNumber : "typed text" as NSString
    }
    #expect(field.focused == true && field.value == .string("typed text"))
    let long = editableAttributes(role: "AXComboBox") {
        $0 == kAXFocusedAttribute ? true as NSNumber : String(repeating: "x", count: 300) as NSString
    }
    #expect(long.value == .string(String(repeating: "x", count: 200)))
    let area = editableAttributes(role: "AXTextArea") { key in
        #expect(key == kAXFocusedAttribute)
        return true as NSNumber
    }
    #expect(area.focused == true && area.value == nil)
    let blurred = editableAttributes(role: "AXTextField") { key in
        #expect(key == kAXFocusedAttribute)
        return false as NSNumber
    }
    #expect(blurred.focused == false && blurred.value == nil)
    var fetched = false
    let secure = editableAttributes(role: "AXSecureTextField") { _ in fetched = true; return true as NSNumber }
    #expect(secure.focused == nil && secure.value == nil && !fetched)
    let node = AXNode(role: "AXTextField", name: "entry", frame: .zero, enabled: true, focused: true)
    #expect(node.json("e1")["focused"] as? Bool == true)
}
