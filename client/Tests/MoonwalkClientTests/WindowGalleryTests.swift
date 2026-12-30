import AppKit
import ScreenCaptureKit
import SwiftUI
import Testing
@testable import MoonwalkClient

/// Pictures of the app's windows with sample data, over a photo or a plain colour. The windows lie under the desktop
/// picture, so nobody sees them, and only they are captured. Runs with MW_WINDOWS set to the folder for the pictures;
/// MW_ONLY is a regular expression for the names, MW_BACK a picture file, "white" or "black", MW_SOLID draws them as with
/// Reduce Transparency.
private let env = ProcessInfo.processInfo.environment
private let folder = env["MW_WINDOWS"]

@MainActor @Test(.enabled(if: folder != nil)) func windowGallery() async throws {
    guard CGPreflightScreenCaptureAccess() else { Issue.record("no permission to record the screen"); return }
    NSApplication.shared.setActivationPolicy(.accessory)
    for (name, size, make) in pages() {
        for dark in [true, false] {
            let full = "\(name)-\(dark ? "dark" : "light")"
            if let only = env["MW_ONLY"], full.range(of: only, options: .regularExpression) == nil { continue }
            let view = env["MW_SOLID"] != nil ? AnyView(make().environment(\._accessibilityReduceTransparency, true)) : make()
            try await capture(view, size: size, dark: dark, name: full)
        }
    }
}

@MainActor private func capture(_ view: AnyView, size: CGSize, dark: Bool, name: String) async throws {
    let screen = NSScreen.screens.first { $0.backingScaleFactor == 2 } ?? NSScreen.screens[0]
    let margin: CGFloat = 40, back = CGRect(x: screen.frame.minX, y: screen.frame.maxY - size.height - margin * 2, width: size.width + margin * 2, height: size.height + margin * 2)
    let level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 10)
    let behind = NSWindow(contentRect: back, styleMask: .borderless, backing: .buffered, defer: false)
    let photo = env["MW_BACK"] ?? "/tmp/mw/design/g/big-sur-aerial.jpg"
    behind.contentView = NSHostingView(rootView: Group {
        if photo == "white" { Color.white } else if photo == "black" { Color.black }
        else if let i = NSImage(contentsOfFile: photo) { Image(nsImage: i).resizable().scaledToFill() }
    }.frame(width: back.width, height: back.height).clipped())
    let w = glassNSWindow(view, title: name, size: size, minSize: .zero)
    w.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    for x in [behind, w] {
        x.isReleasedWhenClosed = false
        x.animationBehavior = .none
        x.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        x.level = level
    }
    behind.orderFrontRegardless()
    w.orderFrontRegardless()
    w.order(.above, relativeTo: behind.windowNumber)
    // macOS moves a titled window onto the main screen when it is ordered in.
    w.setFrame(CGRect(x: back.minX + margin, y: back.minY + margin, width: size.width, height: size.height), display: true)
    defer { w.orderOut(nil); behind.orderOut(nil) }
    // The line of a running task comes after 1.2 s.
    for _ in 0..<(name.contains("talk") || name.contains("files") ? 64 : 24) { CATransaction.flush(); try await Task.sleep(for: .milliseconds(25)) }
    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
    let mine = content.windows.filter { [w.windowNumber, behind.windowNumber].contains(Int($0.windowID)) }
    let display = try #require(content.displays.first { $0.frame.origin == CGPoint(x: screen.frame.minX, y: NSScreen.screens[0].frame.maxY - screen.frame.maxY) })
    let c = SCStreamConfiguration()
    c.sourceRect = CGRect(x: 0, y: 0, width: back.width, height: back.height)
    (c.width, c.height, c.showsCursor) = (Int(back.width * 2), Int(back.height * 2), false)
    let image = try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(display: display, including: mine), configuration: c)
    try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!.write(to: URL(filePath: folder!).appending(path: "\(name).png"))
}

// MARK: Sample data

private let manyModels = ModelList(models: [
    .init(id: "north/aurora-4-large", name: "North: Aurora 4 Large", description: "Reads long documents and pictures", used: true),
    .init(id: "south/comet-2", name: "South: Comet 2", description: "Fast answers at a low price", used: true)]
    + (1...40).map { .init(id: "lab-\($0)/model-\($0)", name: "Lab \($0): Model \($0)\($0 % 3 == 0 ? " Large" : "")", description: $0 % 4 == 0 ? "" : "Takes text and pictures and writes text, with a description too long for one line") },
    current: "south/comet-2")

@MainActor private func pages() -> [(String, CGSize, () -> AnyView)] {
    let size = CGSize(width: 980, height: 660), small = MainView.minSize
    func main(_ page: Page, _ change: @escaping (AppModel) -> Void = { _ in }) -> () -> AnyView {
        {
            let m = sample()
            (m.page, m.telemetry.page) = (page, page)
            change(m)
            return AnyView(MainView(model: m))
        }
    }
    func usage(_ s: TelemetryModel.Section) -> () -> AnyView { main(.usage) { $0.telemetry.section = s } }
    let long = String(repeating: "Read every message from the last two weeks about the move, sort them by what still has to be decided, and write a list for each person. ", count: 4)
    return [
        ("tasks", size, main(.tasks)),
        ("tasks-idle", size, main(.tasks) { $0.chat.state = LauncherState(); $0.chat.state.status = .connected }),
        ("tasks-small", small, main(.tasks)),
        ("tasks-empty", size, main(.tasks) { ($0.telemetry.tasks, $0.chat.state) = (TelemetryList(total: 0, items: []), LauncherState()) }),
        ("tasks-loading", size, main(.tasks) { ($0.telemetry.tasks, $0.chat.state) = (nil, LauncherState()) }),
        ("tasks-lost", size, main(.tasks) { ($0.server, $0.chat.state) = (.stopped, LauncherState()) }),
        ("tasks-unnumbered", size, main(.tasks) { m in
            (m.chat.state.steps, m.chat.state.detail, m.chat.state.goal) = ([], "Reading the page", long)
            m.chat.state.queue = ["Turn on Do Not Disturb until six"]
            m.telemetry.tasks!.items[2].instruction = long
            m.telemetry.tasks!.items[2].reply = long
        }),
        ("task", size, main(.tasks) { ($0.telemetry.openTaskId, $0.telemetry.taskDetail) = (2, detail(2)) }),
        ("task-failed", size, main(.tasks) { ($0.telemetry.openTaskId, $0.telemetry.taskDetail) = (5, detail(5)) }),
        ("task-long", size, main(.tasks) { m in
            var d = detail(2)
            (d.request.instruction, d.request.reply) = (long + long, long)
            (m.telemetry.openTaskId, m.telemetry.taskDetail) = (2, d)
        }),
        ("memory", size, main(.memory)),
        ("memory-small", small, main(.memory)),
        ("memory-end", CGSize(width: 980, height: 940), main(.memory) { $0.memory = sampleMemory(summary: "The user asked for a dentist in Pune and for new opening hours. They like short replies.") }),
        ("memory-pointed", size, main(.memory) { $0.openNote = 4 }),
        ("memory-editing", size, main(.memory) { $0.editNote = 4 }),
        ("memory-refused", size, main(.memory) { ($0.editNote, $0.memory!.refused) = (4, true) }),
        ("memory-old", size, main(.memory) { m in for i in m.memory!.notes.indices { (m.memory!.notes[i].subject, m.memory!.notes[i].origin, m.memory!.notes[i].quote) = (nil, nil, nil) } }),
        ("memory-empty", size, main(.memory) { $0.memory = MemoryState(notes: [], tasks: []) }),
        ("memory-unreadable", size, main(.memory) { $0.memory = MemoryState(notes: [], tasks: [], readable: false) }),
        ("usage", size, usage(.overview)),
        ("usage-week", size, main(.usage) { m in m.telemetry.range = .week; m.telemetry.summary?.range = "7d" }),
        ("usage-more", CGSize(width: 980, height: 1240), usage(.overview)),
        ("usage-small", small, usage(.overview)),
        ("usage-empty", size, main(.usage) { $0.telemetry.summary = emptySummary }),
        ("usage-old-server", size, main(.usage) { $0.telemetry.summary?.byHour = nil }),
        ("usage-requests", size, usage(.requests)),
        ("usage-actions", size, usage(.actions)),
        ("usage-transcripts", size, usage(.transcripts)),
        ("usage-session", size, usage(.session)),
        ("usage-lost", size, main(.usage) { ($0.telemetry.error, $0.server) = ("The connection was lost.", .failed("Port 8765 is in use by another app.")) }),
        ("settings", size, main(.settings)),
        ("settings-voice-new", size, main(.settings) { ($0.tab, $0.voiceID) = ("General", VoiceID(on: false, ready: false, trouble: false)) }),
        ("settings-voice-on", size, main(.settings) { ($0.tab, $0.voiceID) = ("General", VoiceID(on: true, ready: true, trouble: false)) }),
        ("settings-voice-trouble", size, main(.settings) { ($0.tab, $0.voiceID) = ("General", VoiceID(on: false, ready: false, trouble: true)) }),
        ("settings-mac", size, main(.settings) { ($0.tab, $0.hasUpdates) = ("On your Mac", true) }),
        ("settings-more", size, main(.settings) { $0.tab = "Permissions" }),
        ("models", CGSize(width: 380, height: 420), { AnyView(ModelPicker(list: manyModels) { _ in }.background(Look.Window.solid)) }),
        ("models-few", CGSize(width: 380, height: 420), { AnyView(ModelPicker(list: ModelList(models: Array(manyModels.models.dropFirst(2).prefix(3)))) { _ in }.background(Look.Window.solid)) }),
        ("models-found", CGSize(width: 380, height: 420), { AnyView(ModelPicker(list: manyModels, search: "large") { _ in }.background(Look.Window.solid)) }),
        ("chat", CGSize(width: 980, height: 680), { AnyView(ChatView(store: sampleChat())) }),
        ("chat-preview", CGSize(width: 1080, height: 680), {
            let s = sampleChat()
            s.selectedId = "a1"
            s.preview = .text("# Packing list\n\n- Tent and four pegs\n- Two sleeping bags\n- Stove, gas, lighter\n\n## Before you leave\n\n1. Water the plants\n2. Give Maya the key")
            s.showPreview = true
            return AnyView(ChatView(store: s))
        }),
        ("chat-running", CGSize(width: 980, height: 680), {
            let s = sampleChat()
            s.state = sample().chat.state
            s.state.queue = ["Turn on Do Not Disturb until six"]
            return AnyView(ChatView(store: s))
        }),
        ("chat-talk", CGSize(width: 1040, height: 650), { AnyView(ChatView(store: talkingChat())) }),
        ("chat-own", CGSize(width: 1040, height: 650), { AnyView(ChatView(store: talkingChat(page: "body{background:#101010;color:#e8e8e8}"))) }),
        ("chat-files", CGSize(width: 760, height: 860), { AnyView(ChatView(store: filesChat())) }),
        ("chat-table", CGSize(width: 760, height: 560), {
            let s = ChatStore()
            s.state.status = .connected
            s.messages = [
                ChatMessage(role: .user, text: "Compare the mills", source: "voice"),
                ChatMessage(role: .agent, text: "Pellgrain is cheapest.\n\n| Mill | 40 bags | Delivery |\n| --- | --- | --- |\n| Pellgrain | 604 | free |\n| Harrowfen | 628 | 20 |\n| Oatley | 655 | free |"),
                ChatMessage(role: .user, text: "How do I order?", source: "voice"),
                ChatMessage(role: .agent, text: "Fill in the [order form](https://example.com/form) before noon. The [delivery days](https://example.com/days) are on their site."),
            ]
            return AnyView(ChatView(store: s))
        }),
        ("chat-code", CGSize(width: 1040, height: 650), {
            let s = talkingChat()
            s.state = LauncherState()
            s.state.mic = true
            s.draft = "Add the price for 25 kg bags, and for the mill in Pune, and write the date of each price beside it"
            s.messages.append(ChatMessage(role: .agent, text: "The script is ready. It reads the list and adds a price:\n\n```python\nrows = load(\"prices.json\")\nprint(total(rows))\n```\n\n1. Open the file\n2. Run it"))
            return AnyView(ChatView(store: s))
        }),
        ("floating", CGSize(width: 480, height: 330), {
            let card = IslandModel(), bar = IslandModel()
            (card.micBlocked, bar.micBlocked) = (false, false)
            card.state.status = .connected
            card.show(reply: "The mill in Pune is the cheapest. It asks ₹ 31 for a kilo, 4 less than the next one.", error: false, streaming: false)
            bar.state = sample().chat.state
            for m in [card, bar] { m.noteBackdrop(["white": 1.0, "black": 0][env["MW_BACK"] ?? ""] ?? 0.4) }
            return AnyView(VStack { ForEach([bar, card], id: \.self.glassWidth) { IslandView(model: $0, actions: IslandActions()) } }.padding(.top, 20).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top))
        }),
        ("chat-empty", CGSize(width: 980, height: 680), { let s = ChatStore(); s.state.status = .connected; return AnyView(ChatView(store: s)) }),
    ] + setupPages()
}

/// The first start of a new Mac in the states a person can meet.
@MainActor private func setupPages() -> [(String, CGSize, () -> AnyView)] {
    func setup(_ name: String, _ step: SetupStep, _ agents: String = newMac(), _ change: @escaping (AppModel) -> Void = { _ in }) -> (String, CGSize, () -> AnyView) {
        ("setup-\(name)", SetupView.size, {
            let m = sample()
            SampleServer.providers = agents
            (m.providers, m.voices, m.voice) = (try! JSONDecoder().decode(ProviderList.self, from: Data(agents.utf8)), nil, false)
            m.granted = [.accessibility, .screen, .input]
            m.chat.state = LauncherState()
            m.chat.state.status = .connected
            m.setupStep = step
            change(m)
            return AnyView(SetupView(model: m) {})
        })
    }
    func voices(_ fraction: Double?, waiting: Bool? = nil) -> VoiceModels {
        VoiceModels(models: [.init(id: "a", name: "Cohere", note: "14 languages", size: 527_797_280, installed: fraction == nil)],
                    selected: fraction == nil ? "a" : nil, chosen: "a", downloading: fraction.map { .init(id: "a", fraction: $0, waiting: waiting) }, languages: ["en"])
    }
    let claude = newMac(claude: nil, current: "claude-cli")
    return [
        setup("installing", .agent) { ($0.server, $0.providers, $0.firstStart) = (.installing, nil, true) },
        setup("no-internet", .agent) { ($0.server, $0.providers) = (.offline, nil) },
        setup("parts-failed", .agent) { ($0.server, $0.providers) = (.failed("Could not get the parts moonwalk needs. Failed to extract archive: No space left on device (os error 28)"), nil) },
        setup("no-agent", .agent),
        ("setup-others", CGSize(width: 620, height: 940), {
            let m = sample()
            SampleServer.providers = newMac()
            m.providers = try! JSONDecoder().decode(ProviderList.self, from: Data(newMac().utf8))
            return AnyView(ScrollView { AgentPane(model: m, setup: true, open: true).padding(24).padding(.top, 20) }.pageSurface())
        }),
        setup("signed-out", .agent, newMac(claude: "signed_out")),
        setup("other-ready", .agent, newMac(codex: nil, current: "codex-cli")),
        setup("local-ready", .agent, newMac(local: true)),
        setup("limit", .agent, newMac(claude: nil, codex: "limit", current: "codex-cli")),
        setup("agent-ready", .agent, claude),
        setup("permissions", .permissions, claude) { $0.granted = [] },
        setup("permissions-first", .permissions) { ($0.granted, $0.server, $0.providers, $0.firstStart) = ([], .installing, nil, true) },
        setup("permissions-no-internet", .permissions) { ($0.granted, $0.server, $0.providers, $0.firstStart) = ([], .offline, nil, true) },
        setup("override", .permissions, claude) { ($0.granted, $0.system) = ([], .init(majorVersion: 27, minorVersion: 3, patchVersion: 0)) },
        setup("override-chosen", .permissions, claude) { ($0.granted, $0.chosenAppsOnly, $0.system) = ([.accessibility, .screen, .input], true, .init(majorVersion: 27, minorVersion: 3, patchVersion: 0)) },
        setup("permission-stale", .permissions, claude) { ($0.granted, $0.askedBefore) = ([], Set(Permission.allCases)) },
        setup("permission-missing", .permissions, claude) { $0.granted = [.accessibility, .screen] },
        setup("permissions-done", .permissions, claude),
        setup("talk-off", .talking, claude) { $0.voices = voices(0); $0.voices?.downloading = nil },
        setup("talk-loading", .talking, claude) { ($0.voice, $0.voices) = (true, voices(0.42)) },
        setup("talk-no-internet", .talking) { ($0.voice, $0.server) = (true, .offline) },
        setup("talk-waiting", .talking, claude) { ($0.voice, $0.voices) = (true, voices(0.42, waiting: true)) },
        setup("talk-failed", .talking, claude) { ($0.voice, $0.voices) = (true, voices(0)); $0.voices?.downloading = nil; $0.voices?.error = "Cohere: No space left on device" },
        setup("talk-ready", .talking, claude) { ($0.voice, $0.voices, $0.granted) = (true, voices(nil), Set(Permission.allCases)) },
        setup("request", .request, claude),
        setup("request-missing", .request) { $0.granted = [.accessibility] },
    ]
}

/// What the server lists on a Mac where Claude and Codex have the given problems, nil for a ready one.
private func newMac(claude: String? = "missing", codex: String? = "missing", local: Bool = false, current: String? = nil) -> String {
    func agent(_ id: String, _ title: String, _ kind: String, _ problem: String?, _ reason: String, get: String = "", needs: String = "") -> String {
        #"{"id":"\#(id)","title":"\#(title)","kind":"\#(kind)","available":\#(problem == nil || problem == "limit"),"reason":"\#(problem == nil ? "" : reason)","model":\#(problem == nil ? #""sonnet""# : "null"),"# +
        #""problem":\#(problem.map { "\"\($0)\"" } ?? "null"),"get":\#(get.isEmpty || problem == nil || problem == "limit" ? "null" : "\"\(get)\""),"needs":"\#(needs)","fix":\#(problem == "limit" ? "\"\(title) is at its limit until 09:00.\"" : "null")}"#
    }
    let login = "~/.local/bin/claude auth login", out = claude == "signed_out"
    let list = [
        agent("claude-cli", "Claude Code", "subscription", claude, out ? "Open Terminal, type \(login) and press Return. Then come back here and click Use."
              : "Claude Code is not installed. Get it at claude.com/claude-code, then come back here and click Use.",
              get: out ? login : "curl -fsSL https://claude.ai/install.sh | bash && \(login)",
              needs: "Needs a paid Claude plan or a Console account."),
        agent("codex-cli", "ChatGPT (Codex)", "subscription", codex, "Codex is not installed. Get it at openai.com/codex, then come back here and click Use.",
              get: "curl -fsSL https://chatgpt.com/codex/install.sh | sh && ~/.local/bin/codex login", needs: "Needs a ChatGPT Plus, Pro, Business, Edu or Enterprise account."),
        agent("agy", "Antigravity", "subscription", "missing", "agy is not installed", get: "curl -fsSL https://antigravity.google/cli/install.sh | bash && ~/.local/bin/agy login", needs: "Needs a Google account."),
        agent("opencode", "OpenCode", "subscription", "missing", "opencode is not installed", get: "curl -fsSL https://opencode.ai/v2/install | bash && ~/.opencode/bin/opencode auth login"),
    ] + [
        agent("ollama", "Ollama", "local", local ? nil : "missing", "Ollama is not installed. It runs models on this Mac without an account.", get: "https://ollama.com/download"),
        agent("lmstudio", "LM Studio", "local", "missing", "LM Studio is not installed. It runs models on this Mac without an account.", get: "https://lmstudio.ai/download"),
    ] + [
        agent("openrouter", "OpenRouter", "api", "key", "Add an API key"), agent("openai", "OpenAI API", "api", "key", "Add an API key"), agent("anthropic", "Claude API", "api", "key", "Add an API key"),
        agent("gemini", "Gemini API", "api", "key", "Add an API key"), agent("cerebras", "Cerebras", "api", "key", "Add an API key"),
        agent("openai-compatible", "OpenAI-compatible endpoint", "api", "key", "Set the endpoint's base URL"),
    ]
    return #"{"current":{"id":\#(current.map { "\"\($0)\"" } ?? "null"),"model":"sonnet","name":"\#(current == "codex-cli" ? "GPT-6.2 Sol" : "Sonnet 5.6")"},"providers":[\#(list.joined(separator: ","))]}"#
}

private let emptySummary = summary(#"""
{"range":"today","totals":{"requests":0,"completed":0,"failed":0,"interrupted":0,"model_calls":0,"actions":0,"actions_ok":0,"actions_failed":0,"actions_refused":0,"actions_held":0,
"transcripts":0,"input_tokens":0,"cached_input_tokens":0,"output_tokens":0,"thinking_tokens":0,"total_tokens":0},"by_model":[],"by_purpose":[],"by_app":[],"by_action":[],"by_day":[],"by_hour":[]}
"""#)

private func summary(_ json: String) -> TelemetrySummary { try! decodeTelemetry(Data(json.utf8)) }

/// Answers what the settings page asks a server for.
private final class SampleServer: URLProtocol {
    nonisolated(unsafe) static var providers = sampleProviders
    override class func canInit(with request: URLRequest) -> Bool { request.url?.port == 1 }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let body = switch request.url!.path {
        case "/providers": Self.providers
        case "/providers/claude-cli/models": #"{"models":[{"id":"default","name":"Default (Opus 5.6)","description":"For complex work and everyday tasks"},{"id":"opus","name":"Opus 5.6","description":"For complex work and everyday tasks"},{"id":"fable","name":"Fable 5.2","description":"For your toughest challenges"},{"id":"sonnet","name":"Sonnet 5.6","description":"Most efficient for simpler tasks"},{"id":"haiku","name":"Haiku 5.5","description":"Fastest for quick answers"},{"id":"claude-opus-5-5","name":"Opus 5.5","description":"For complex work and everyday tasks","more":true},{"id":"claude-sonnet-5-5","name":"Sonnet 5.5","description":"Most efficient for simpler tasks","more":true},{"id":"claude-fable-5-1","name":"Fable 5.1","description":"For your toughest challenges","more":true},{"id":"claude-haiku-4-5-20251001","name":"Haiku 4.5","description":"Fastest for quick answers","more":true},{"id":"claude-sonnet-5","name":"Sonnet 5","description":"Most efficient for simpler tasks","more":true},{"id":"claude-opus-5","name":"Opus 5","description":"For complex work and everyday tasks","more":true}],"current":"sonnet"}"#
        default: #"{"models":[],"items":[]}"#
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private let sampleProviders = #"""
{"current":{"id":"claude-cli","model":"sonnet","name":"Sonnet 5.6"},"providers":[
{"id":"claude-cli","title":"Claude","kind":"subscription","available":true,"reason":"","model":"sonnet"},
{"id":"codex-cli","title":"ChatGPT","kind":"subscription","available":true,"reason":"","model":null},
{"id":"anthropic","title":"Anthropic","kind":"api","available":false,"reason":"No API key","model":null},
{"id":"cerebras","title":"Cerebras","kind":"api","available":true,"reason":"","model":"gemma"},
{"id":"openai-compatible","title":"Another server","kind":"api","available":false,"reason":"No address","model":null}]}
"""#

@MainActor private func sample() -> AppModel {
    let m = AppModel(defaults: TestDefaults())
    m.server = .ready(port: 1)
    m.voice = true
    m.granted = Set(Permission.allCases)
    m.hotkeys = ["talk": "ctrl+space", "type": "cmd+shift+j"]
    m.restart = {}
    URLProtocol.registerClass(SampleServer.self)
    SampleServer.providers = sampleProviders
    m.api = ServerAPI(port: 1, token: "")
    m.providers = try! JSONDecoder().decode(ProviderList.self, from: Data(sampleProviders.utf8))
    m.voices = try! JSONDecoder().decode(VoiceModels.self, from: Data(#"""
    {"models":[{"id":"a","name":"Parakeet","note":"25 languages","size":530000000,"installed":true},{"id":"b","name":"Whisper Large","note":"99 languages, slower","size":1600000000,"installed":false}],
    "selected":"a","downloading":{"id":"b","fraction":0.42},"languages":["en","hi"]}
    """#.utf8))
    m.memory = sampleMemory()
    let t = m.telemetry
    t.tasks = TelemetryList(total: 128, items: requests)
    t.requests = TelemetryList(total: 311, items: requests.filter { $0.status != "running" })
    (t.selectedRequestId, t.selectedDetail) = (2, detail(2))
    t.lastUpdated = Date()
    t.summary = summary(#"""
    {"range":"today","totals":{"requests":311,"completed":268,"failed":9,"interrupted":34,"model_calls":842,"actions":1204,"actions_ok":1121,"actions_failed":31,"actions_refused":18,"actions_held":34,
    "transcripts":402,"input_tokens":106300000,"cached_input_tokens":96900000,"output_tokens":1200000,"thinking_tokens":310000,"total_tokens":107500000,
    "ttfc_p50_ms":1840,"ttft_p50_ms":1220,"wall_p50_ms":9400,"fast_path_pct":0.21},
    "current_session":{"id":"0e03bf7cd1fa","started_at":\#(Date().timeIntervalSince1970 - 8100),"provider":"claude-cli","model":"claude-sonnet-5-6","stt_model":"Parakeet","requests":42,"model_calls":120,"actions":233,
    "input_tokens":18300000,"cached_input_tokens":16400000,"output_tokens":210000,"thinking_tokens":61000,"total_tokens":18510000},
    "by_model":[{"provider":"claude-cli","model":"claude-sonnet-5-6","requests":296,"calls":801,"input_tokens":104000000,"cached_input_tokens":95500000,"output_tokens":1150000,"thinking_tokens":310000,"total_tokens":105150000,"avg_ttft_ms":1410},
    {"provider":"cerebras","model":"gemma-4-31b","requests":9,"calls":32,"input_tokens":2300000,"cached_input_tokens":1400000,"output_tokens":50000,"thinking_tokens":0,"total_tokens":2350000,"avg_ttft_ms":310}],
    "by_purpose":[{"purpose":"plan","requests":1,"calls":610,"errors":4,"input_tokens":98500000,"output_tokens":1100000,"ttft_ms_avg":1510},{"purpose":"judge","requests":1,"calls":201,"errors":0,"input_tokens":4160000,"output_tokens":40000,"ttft_ms_avg":640},
    {"purpose":"compact","requests":1,"calls":31,"errors":1,"input_tokens":3540000,"output_tokens":60000,"ttft_ms_avg":2100}],
    "by_app":[{"app":"Google Chrome","actions":640,"requests":120},{"app":"Photos","actions":211,"requests":12},{"app":"Notes","actions":140,"requests":33},{"app":"Finder","actions":98,"requests":20},{"app":"Calendar","actions":44,"requests":8}],
    "by_action":[{"action":"click","count":702,"ok":660,"failed":24,"refused":18},{"action":"type","count":240,"ok":240,"failed":0,"refused":0},{"action":"scroll","count":130,"ok":130,"failed":0,"refused":0},
    {"action":"key","count":92,"ok":85,"failed":7,"refused":0},{"action":"open_app","count":40,"ok":40,"failed":0,"refused":0}],
    "by_day":[{"day":"2026-12-17","requests":44,"actions":120,"input_tokens":12000000,"output_tokens":200000},{"day":"2026-12-18","requests":80,"actions":300,"input_tokens":31000000,"output_tokens":400000},
    {"day":"2026-12-19","requests":12,"actions":40,"input_tokens":4000000,"output_tokens":90000},{"day":"2026-12-21","requests":101,"actions":420,"input_tokens":52000000,"output_tokens":800000},
    {"day":"2026-12-22","requests":190,"actions":700,"input_tokens":88000000,"output_tokens":900000},{"day":"2026-12-23","requests":311,"actions":1204,"input_tokens":106300000,"output_tokens":1200000}],
    "by_hour":[{"hour":0,"total_tokens":0},{"hour":1,"total_tokens":0},{"hour":2,"total_tokens":0},{"hour":3,"total_tokens":0},{"hour":4,"total_tokens":0},{"hour":5,"total_tokens":0},{"hour":6,"total_tokens":0},{"hour":7,"total_tokens":0},{"hour":8,"total_tokens":0},{"hour":9,"total_tokens":0},{"hour":10,"total_tokens":0},{"hour":11,"total_tokens":0},{"hour":12,"total_tokens":0},{"hour":13,"total_tokens":0},{"hour":14,"total_tokens":0},{"hour":15,"total_tokens":0},{"hour":16,"total_tokens":0},{"hour":17,"total_tokens":0},
    {"hour":18,"total_tokens":500000},{"hour":19,"total_tokens":2900000},{"hour":20,"total_tokens":3200000},{"hour":21,"total_tokens":19000000},{"hour":22,"total_tokens":20000000},{"hour":23,"total_tokens":61900000}]}
    """#)
    t.actions = TelemetryList(total: 1204, items: detail(2).actions + detail(5).actions)
    t.transcripts = try! decodeTelemetry(Data(#"""
    {"total":402,"items":[{"id":1,"at":\#(Date().timeIntervalSince1970 - 60),"text":"Make an album with the best photos from the trip","kind":"final","stt_model":"Parakeet","dbfs":-28.9,"decode_ms":142},
    {"id":2,"at":\#(Date().timeIntervalSince1970 - 400),"text":"see you at the station then","kind":"heard_no","stt_model":"Parakeet","dbfs":-33.1,"decode_ms":120},
    {"id":3,"at":\#(Date().timeIntervalSince1970 - 900),"text":"","kind":"dropped_quiet","stt_model":"Parakeet","dbfs":-52.4,"decode_ms":null},
    {"id":4,"at":\#(Date().timeIntervalSince1970 - 1900),"text":"Add the school holidays to my calendar","kind":"final","stt_model":"Parakeet","dbfs":-24.0,"decode_ms":151}]}
    """#.utf8))
    var s = LauncherState()
    (s.status, s.goal) = (.acting, "Album from the trip photos")
    s.steps = [AgentStep(id: 0, label: "Open the trip in Photos", status: .done), AgentStep(id: 1, label: "Pick the 15 best", status: .running), AgentStep(id: 2, label: "Make the album", status: .pending)]
    m.chat.state = s
    return m
}

private func request(_ id: Int, _ text: String, _ reply: String, app: String, ago: Double, ms: Int?, status: String = "done", source: String = "voice", actions: Int = 6) -> TelemetryRequest {
    TelemetryRequest(id: id, startedAt: Date().timeIntervalSince1970 - ago, durationMs: ms, source: source, instruction: text, status: status, transcriptRaw: nil, mode: "plan",
                     model: "claude-sonnet-5-6", frontmostApp: app, reply: reply, wasQueued: false, plannerCalls: 4, actionCount: actions, refusedCount: 0, heldCount: 0,
                     ttfcMs: 1840, ttftMs: 1220, inputTokens: 412_000, cachedInputTokens: 371_000, outputTokens: 5200, thinkingTokens: 900, totalTokens: 417_200)
}

private let day = 86_400.0
private let requests = [
    request(1, "Make an album with the best photos from the trip", "", app: "Photos", ago: 70, ms: nil, status: "running"),
    request(2, "Solve today's word puzzle", "Solved in **four tries**. The third was close: only the first letter was wrong, and it is a rare one.", app: "Google Chrome", ago: 1200, ms: 116_000),
    request(3, "Add the school holidays to my calendar", "All six are in, each with a reminder the day before.", app: "Google Chrome", ago: 2400, ms: 74_000),
    request(4, "Set a timer for the pasta", "Nine minutes, on this Mac.", app: "Clock", ago: 3600, ms: 74_000, source: "typed"),
    request(5, "Buy two museum tickets for Friday", "The page asked for a payment, so nothing is bought yet.", app: "Google Chrome", ago: day * 1.1, ms: 48_000, status: "failed"),
    request(6, "What is on my shopping list?", "Three things: tea, two light bulbs and a stamp.", app: "Notes", ago: day * 1.2, ms: 3400, actions: 0),
    request(7, "Clean up my downloads", "", app: "Finder", ago: day * 1.3, ms: 21_000, status: "interrupted", actions: 3),
    request(8, "Find a quiet café near the library", "The Reading Room, four minutes on foot, open until eight.", app: "Safari", ago: day * 3, ms: 92_000),
]

private func detail(_ id: Int) -> TelemetryRequestDetail {
    func a(_ n: Int, _ action: String, _ text: String, _ ms: Int, _ outcome: String = "ok", _ error: String? = nil) -> TelemetryAction {
        TelemetryAction(id: id * 100 + n, at: Date().timeIntervalSince1970 - 1200 + Double(n) * 9, action: action, summary: text, outcome: outcome, cmdId: "c\(n)", app: "Google Chrome",
                        target: nil, via: "plan", error: error, instruction: requests[id - 1].instruction, durationMs: ms, settleMs: 120)
    }
    let ok = [a(1, "open_app", "Open Google Chrome", 640), a(2, "key", "Go to puzzle.example.com", 1900), a(3, "click", "Click “Start”", 210), a(4, "click", "Pick the first letter", 180),
              a(5, "click", "Click “Enter”", 190), a(6, "scroll", "Scroll to the score", 240)]
    let bad = [a(1, "open_app", "Open Google Chrome", 600), a(2, "click", "Click “Friday 25 December”", 220), a(3, "click", "Click “Pay now”", 0, "refused"),
               a(4, "click", "Click “Confirm”", 4000, "failed", "The button was gone")]
    let call = TelemetryModelCall(id: 1, provider: "claude-cli", model: "claude-sonnet-5-6", purpose: "plan", replyPreview: #"{"plan":[{"action":"click","target":"Start"}]}"#, status: "ok",
                                  ttftMs: 1220, totalMs: 1810, inputTokens: 101_000, cachedInputTokens: 93_000, outputTokens: 1300, thinkingTokens: 220, totalTokens: 102_300)
    return TelemetryRequestDetail(request: requests[id - 1], modelCalls: [call], actions: id == 5 ? bad : ok, transcripts: [])
}

@MainActor private func sampleChat() -> ChatStore {
    let s = ChatStore()
    s.state.status = .connected
    s.messages = [
        ChatMessage(role: .user, text: "Write me a packing list for two days in the mountains", source: "voice"),
        ChatMessage(role: .agent, text: "Here it is. I left out the raincoats because the forecast is dry:\n\n- **Tent** and four pegs\n- Two sleeping bags\n- Stove, gas and a lighter"),
        ChatMessage(role: .agent, text: "", artifact: ArtifactItem(id: "a1", title: "Packing list", kind: "markdown", size: 2400, previewText: "Tent and four pegs, two sleeping bags, stove")),
        ChatMessage(role: .user, text: "Send it to Maya", source: "typed"),
        ChatMessage(role: .error, text: "The connection to Claude was lost. Try again in a moment."),
    ]
    return s
}

/// A picture, a page and slides, each with its small picture.
@MainActor private func filesChat() -> ChatStore {
    URLProtocol.registerClass(ArtifactFiles.self)
    let bars = [("Pellgrain", 110, "#5b86dd"), ("Harrowfen", 150, "#9ab6ee"), ("Oatley", 178, "#9ab6ee")].enumerated().map { i, b in
        "<rect x='\(60 + i * 150)' y='\(200 - b.1)' width='90' height='\(b.1)' rx='4' fill='\(b.2)'/><text x='\(105 + i * 150)' y='222' text-anchor='middle' font-size='15' font-family='-apple-system'>\(b.0)</text>"
    }.joined()
    let chart = NSImage(data: Data("<svg xmlns='http://www.w3.org/2000/svg' width='520' height='240'>\(bars)<path d='M40 200H490' stroke='#ccc'/></svg>".utf8))!
    ArtifactFiles.add("g1", chart.tiffRepresentation)
    ArtifactFiles.add("g2", Data("<style>body{margin:0;padding:40px 60px;font:26px/1.5 -apple-system}h1{font-size:52px}</style><h1>Flour, January</h1><p>Pellgrain is cheapest: 604 for 40 bags, delivery free.</p><ul><li>Harrowfen 628<li>Oatley 655</ul>".utf8))
    ArtifactFiles.add("g3", Data("<style>.deck{position:fixed;inset:0 0 56px}.slide{height:100vh;display:grid;place-items:center;background:#1b2745;color:#fff;font:600 70px -apple-system}</style><main class=deck><section class=slide>Flour plan</section></main>".utf8))
    let s = ChatStore()
    s.state.status = .connected
    s.messages = [
        ChatMessage(role: .user, text: "Show the flour prices", source: "voice"),
        ChatMessage(role: .agent, text: "", artifact: ArtifactItem(id: "g1", title: "Prices as a chart", kind: "image")),
        ChatMessage(role: .user, text: "Make a page and slides from it", source: "voice"),
        ChatMessage(role: .agent, text: "", artifact: ArtifactItem(id: "g2", title: "Flour, January", kind: "html")),
        ChatMessage(role: .agent, text: "", artifact: ArtifactItem(id: "g3", title: "Flour plan", kind: "slides", previewText: "5 slides: Flour plan")),
    ]
    s.api = ServerAPI(port: 1, token: "t")
    return s
}

/// Speech in pieces, two answers, an open file and a task that runs. `page` nil gives a page without colours of its own.
@MainActor private func talkingChat(page: String? = nil) -> ChatStore {
    let s = ChatStore(), at = Date()
    s.messages = [
        ChatMessage(role: .user, text: "When does the flour run out?", source: "typed", at: at - 90),
        ChatMessage(role: .agent, text: "On Thursday. Six bags are left, and you use two a day."),
        ChatMessage(role: .user, text: "Compare the prices", source: "voice", at: at),
        ChatMessage(role: .user, text: "for, uh, January.", source: "voice", at: at + 2),
        ChatMessage(role: .agent, text: "Pellgrain is cheapest. 40 bags cost $604, delivery included. That is $24 less than Harrowfen, where you bought last time."),
        ChatMessage(role: .agent, text: "", artifact: ArtifactItem(id: "a2", title: "Flour, January", kind: "html", size: 5200)),
        ChatMessage(role: .user, text: "Also check", source: "voice", at: at + 40),
        ChatMessage(role: .user, text: "February.", source: "voice", at: at + 43),
    ]
    s.state = LauncherState()
    s.state.received("agent.status", ["phase": "planning", "goal": "Also check February.", "detail": "Planning next steps (call 3)…"])
    let bar = IslandModel()
    var doing = s.state
    doing.activity = Activity(kind: .read, text: "Reading Harrowfen\u{2019}s price list")
    bar.state = doing
    s.island = bar
    s.selectedId = "a2"
    let table = "<h1>Pellgrain costs $24 less</h1><table><tr><th>Seller<th>Delivery<th>40 bags</tr><tr class=k><td>Pellgrain<td>free<td>$604</tr><tr><td>Harrowfen<td>60<td>$628</tr><tr><td>Oatlin<td>95<td>$647</tr><tr><td>Marlow<td>40<td>$655</tr></table><p>40 bags of 25 kg, delivered in January. Pellgrain\u{2019}s price is valid until 31 December."
    s.preview = .text("<!doctype html><style>body{margin:0;padding:8px 28px;font:16px/1.45 -apple-system}h1{font-size:30px;line-height:1.12;letter-spacing:-.7px;margin:0 0 16px}table{width:100%;border-collapse:collapse;font-size:18px}td,th{padding:10px 0;text-align:right;font-weight:400}td:first-child,th:first-child{text-align:left}.k td{font-weight:650}\(page ?? "")</style>" + table)
    s.showPreview = true
    return s
}
