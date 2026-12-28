import Foundation
import SwiftUI
import Testing
@testable import MoonwalkClient

private func task(_ status: String, _ reply: String?, actions: Int = 0) -> TelemetryRequest {
    TelemetryRequest(id: 1, startedAt: 0, durationMs: nil, source: "voice", instruction: "x", status: status, transcriptRaw: nil, mode: nil, model: nil, frontmostApp: nil,
                     reply: reply, wasQueued: false, plannerCalls: 0, actionCount: actions, refusedCount: 0, heldCount: 0, ttfcMs: nil, ttftMs: nil,
                     inputTokens: 0, cachedInputTokens: 0, outputTokens: 0, thinkingTokens: 0, totalTokens: 0)
}

private func usage(_ range: String, days: String = "[]", hours: String? = nil) throws -> [UsageBar] {
    let names = ["requests", "completed", "failed", "interrupted", "model_calls", "actions", "actions_ok", "actions_failed", "actions_refused", "actions_held", "transcripts",
                 "input_tokens", "cached_input_tokens", "output_tokens", "thinking_tokens", "total_tokens"]
    let totals = names.map { #""\#($0)":0"# }.joined(separator: ","), hours = hours.map { #","by_hour":"# + $0 } ?? ""
    return UsageBar.bars(try decodeTelemetry(Data(#"{"range":"\#(range)","totals":{\#(totals)},"by_model":[],"by_purpose":[],"by_app":[],"by_action":[],"by_day":\#(days)\#(hours)}"#.utf8)))
}

@Test func durationsInWords() {
    #expect([nil, -1, 310, 1240, 9949, 9950, 48_000, 116_000, 120_000, 3_600_000, 8_100_000].map(plainDuration) ==
        [nil, nil, "310 ms", "1.2 s", "9.9 s", "10 s", "48 s", "1 min 56 s", "2 min", "1 h", "2 h 15 min"])
}

@Test func languagesToTick() {
    let all = languageChoices(["hi", "sw"]).map(languageName)
    #expect(all.first == "Arabic" && all.contains("Hindi") && all.contains("Swahili") && all.filter { $0 == "Hindi" }.count == 1)
}

@Test func daysOfTheTaskList() {
    let now = Date(timeIntervalSince1970: 1_798_000_000), day = 86_400.0
    #expect(dayTitle(now, now: now) == "Today" && dayTitle(now - day, now: now) == "Yesterday")
    #expect(!["Today", "Yesterday"].contains(dayTitle(now - 2 * day, now: now)))
}

@Test func outcomeOfATaskInOneLine() {
    #expect(task("done", "# Score\n\n- **97** points\n- grade S").outcome == "Score 97 points grade S")
    #expect(task("done", nil, actions: 1).outcome == "Done in 1 step" && task("done", "", actions: 3).outcome == "Done in 3 steps")
    #expect(task("failed", nil).outcome == "It did not work" && task("interrupted", nil).outcome == "Stopped")
    #expect(task("interrupted", "Two of five are in.").outcome == "Stopped. Two of five are in.")
}

@Test func progressComesFromTheStepsOnly() {
    var s = LauncherState()
    #expect(s.progress == nil && s.currentStep == nil)
    s.steps = [AgentStep(id: 0, label: "Open", status: .done), AgentStep(id: 1, label: "Pick", status: .running), AgentStep(id: 2, label: "Save", status: .pending)]
    #expect(s.progress == 1.0 / 3 && s.currentStep?.number == 2 && s.currentStep?.label == "Pick")
    s.steps = [AgentStep(id: 0, label: "Open", status: .done)]
    #expect(s.progress == 1 && s.currentStep == nil)
}

@Test func usageBars() throws {
    let hours = "[" + (0..<9).map { #"{"hour":\#($0),"total_tokens":\#($0 == 2 ? 5 : 0)}"# }.joined(separator: ",") + "]"
    #expect(try usage("today", hours: hours).map(\.label) == (2..<9).map { "0\($0):00" })
    // A server without by_hour, and a day without calls, have no bars.
    #expect(try usage("today", days: #"[{"day":"2026-12-22","requests":1,"actions":0,"input_tokens":3,"output_tokens":1}]"#).isEmpty)
    #expect(try usage("today", hours: #"[{"hour":0,"total_tokens":0}]"#).isEmpty)
    // A day without use between two others is there with 0.
    let days = #"[{"day":"2026-12-20","requests":1,"actions":0,"input_tokens":3,"output_tokens":1},{"day":"2026-12-22","requests":2,"actions":0,"input_tokens":5,"output_tokens":1}]"#
    #expect(try usage("7d", days: days).map(\.tokens) == [4, 0, 6])
}

@MainActor @Test func troubleNamesWhatHelps() {
    let m = AppModel(defaults: TestDefaults())
    (m.server, m.granted) = (.failed("Port in use"), Set(Permission.allCases))
    #expect(m.trouble == Trouble(title: "moonwalk could not start", detail: "Port in use", help: .restart))
    m.server = .starting
    #expect(m.trouble?.help == .wait)
    m.server = .ready(port: 1)
    #expect(m.trouble == nil)
    m.granted = []
    #expect(m.trouble?.help == .settings("Permissions"))
    m.page = .settings
    #expect(m.trouble == nil)
}

@MainActor @Test func theFirstStartSaysWhatHappensAndSetsEnglish() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "mw-\(UUID().uuidString)"), languages = dir.appending(path: "voice-languages")
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let m = AppModel(defaults: TestDefaults())
    m.beginsInstalling(in: dir)
    for s in [ServerSupervisor.State.installing, .starting] {
        m.server = s
        #expect(m.trouble == Trouble(title: "Getting ready", detail: AppModel.firstStartText, help: .wait))
    }
    #expect(try String(contentsOf: languages, encoding: .utf8) == "en\n")
    #expect(try FileManager.default.attributesOfItem(atPath: languages.path)[.posixPermissions] as? Int == 0o600)
    // A second try after an interrupted download keeps the user's choice.
    try "de\n".write(to: languages, atomically: true, encoding: .utf8)
    m.beginsInstalling(in: dir)
    #expect(try m.firstStart && String(contentsOf: languages, encoding: .utf8) == "de\n")
    // A Mac where the server ran before is left as it is.
    try FileManager.default.removeItem(at: languages)
    try Data().write(to: dir.appending(path: "telemetry.db"))
    m.beginsInstalling(in: dir)
    m.server = .installing
    #expect(!m.firstStart && m.trouble == Trouble(title: "Starting", help: .wait) && !FileManager.default.fileExists(atPath: languages.path))
}

@MainActor @Test func aStartCardDoesNotAskForTheMicrophone() {
    let m = IslandModel()
    (m.micBlocked, m.notice) = (true, "Getting ready. " + AppModel.firstStartText)
    #expect(m.glassState == .problem && m.problemButton == "Show details")
}

@MainActor @Test func aLongModelNameIsCutInItsButton() {
    func width(_ title: String) -> CGFloat { NSHostingView(rootView: PillMenu(title: title, name: "Model") { Text("a") }).fittingSize.width }
    let long = width("Lab 27: Model 27 Large Vision Instruct with Extended Thinking (Preview)")
    #expect(long <= 270 && width("Sonnet 5.6") < 130, "\(long)")
}

@MainActor func fields(_ v: NSView) -> [NSTextField] { (v as? NSTextField).map { [$0] } ?? v.subviews.flatMap(fields) }

/// The contrast of the prompt in each empty text field of `view`. The field is being typed in, because without that
/// `cacheDisplay` draws the prompt stronger than the screen shows it.
@MainActor private func promptContrasts(_ view: some View, size: CGSize, on back: Color, dark: Bool) throws -> [Double] {
    let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height).background(back))
    let w = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: true)
    w.isReleasedWhenClosed = false
    w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    w.contentView = host
    host.layoutSubtreeIfNeeded()
    return try fields(host).filter(\.isEditable).map { f in
        try #require(w.makeFirstResponder(f))
        let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let k = CGFloat(rep.pixelsHigh) / size.height, r = f.convert(f.bounds, to: host).insetBy(dx: 6, dy: 1)
        var light: [Double] = []
        for y in Int(r.minY * k)..<Int(r.maxY * k) { for x in Int(r.minX * k)..<Int(r.maxX * k) {
            var p = [0, 0, 0, 0]
            rep.getPixel(&p, atX: x, y: y)
            let c = p.map { v in let s = Double(v) / 255; return s <= 0.03928 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4) }
            light.append(0.2126 * c[0] + 0.7152 * c[1] + 0.0722 * c[2] + 0.05)
        } }
        light.sort()
        let back = light[light.count / 2]
        return max(light.last! / back, back / light[0])
    }
}

@MainActor private func modelWithAnAddressField() -> AppModel {
    let m = AppModel(defaults: TestDefaults())
    m.providers = ProviderList(current: .init(id: "claude-cli"), providers: [
        .init(id: "claude-cli", title: "Claude", kind: "subscription", available: true, reason: ""),
        .init(id: "openai-compatible", title: "Other service", kind: "api", available: false, reason: "Add an API key"),
    ])
    return m
}

/// A coloured prompt wraps, so the address shows only "https://", in a field that takes more than one line.
@MainActor @Test func promptsStayOnOneLine() {
    let m = modelWithAnAddressField()
    let host = NSHostingView(rootView: VStack {
        ProviderRow(model: m, provider: m.providers!.providers[1])
        SearchField(placeholder: "Search", text: .constant("")) {}
    }.frame(width: 700, height: 200))
    host.layoutSubtreeIfNeeded()
    #expect(fields(host).filter(\.isEditable).map(\.usesSingleLineMode) == [true, true, true])
}

@MainActor @Test func promptsAreReadable() throws {
    let m = modelWithAnAddressField()
    let list = ModelList(models: (1...21).map { .init(id: "\($0)", name: "Model \($0)", description: "") })
    let solid = Look.Window.solid, overWindow = Color(red: 70 / 255, green: 80 / 255, blue: 96 / 255)
    for dark in [true, false] {
        let c = try promptContrasts(ProviderRow(model: m, provider: m.providers!.providers[1]).card(), size: CGSize(width: 700, height: 160), on: solid, dark: dark)
        #expect(c.count == 2 && c.allSatisfy { $0 >= 4.5 }, "address and key, dark \(dark): \(c)")
        let s = try promptContrasts(SearchField(placeholder: "Search", text: .constant("")) {}, size: CGSize(width: 260, height: 60), on: solid, dark: dark)
        #expect(s.count == 1 && s.allSatisfy { $0 >= 4.5 }, "search of a page, dark \(dark): \(s)")
    }
    // The list is see-through: `overWindow` is its colour on the screen over a blue window.
    for (back, dark) in [(solid, true), (solid, false), (overWindow, true)] {
        let c = try promptContrasts(ModelPicker(list: list) { _ in }, size: CGSize(width: 380, height: 420), on: back, dark: dark)
        #expect(c.count == 1 && c.allSatisfy { $0 >= 4.5 }, "search, \(back == solid ? "solid" : "over a window"), dark \(dark): \(c)")
    }
}

/// An input method writes into the field before the field's text changes.
@MainActor @Test func aPromptGoesWhileAnInputMethodComposes() async throws {
    let host = NSHostingView(rootView: SearchField(placeholder: "Search all requests", text: .constant("")) {}.frame(width: 300, height: 60).background(Look.Window.solid))
    let w = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 300, height: 60), styleMask: .borderless, backing: .buffered, defer: true)
    w.isReleasedWhenClosed = false
    w.contentView = host
    host.layoutSubtreeIfNeeded()
    let f = try #require(fields(host).first { $0.isEditable })
    try #require(w.makeFirstResponder(f))
    let editor = try #require(f.currentEditor() as? NSTextView)
    /// Whether something is drawn where the prompt ends, to the right of one composed letter.
    func drawn() -> Bool {
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return false }
        host.cacheDisplay(in: host.bounds, to: rep)
        let k = CGFloat(rep.pixelsHigh) / 60, r = f.convert(f.bounds, to: host).insetBy(dx: 0, dy: 1)
        var greens: Set<Int> = []
        for y in Int(r.minY * k)..<Int(r.maxY * k) { for x in Int((r.minX + 40) * k)..<Int((r.minX + 100) * k) {
            var p = [0, 0, 0, 0]
            rep.getPixel(&p, atX: x, y: y)
            greens.insert(p[1])
        } }
        return greens.max()! - greens.min()! > 20
    }
    #expect(await until { drawn() })
    editor.setMarkedText("\u{306B}", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
    #expect(await until { !drawn() }, "the prompt lies under the letters")
    editor.setMarkedText("", selectedRange: NSRange(location: 0, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
    #expect(await until { drawn() }, "the prompt does not come back")
}
