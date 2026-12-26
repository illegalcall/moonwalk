import AppKit
import SwiftUI
import Testing
@testable import MoonwalkClient

/// The gallery: real parts on a photo, a white page or a dark page, in a window behind all others that is never
/// activated, captured by its window id. Runs only with MW_GALLERY set to the folder for the pictures.
private let galleryDir = ProcessInfo.processInfo.environment["MW_GALLERY"]

@MainActor private func capture<V: View>(_ view: V, background: String, size: CGSize, name: String) async throws {
    let app = NSApplication.shared
    if app.activationPolicy() != .accessory { app.setActivationPolicy(.accessory) }
    // On the Retina laptop display, so the picture has 2 pixels per point.
    let laptop = NSScreen.screens.first { $0.backingScaleFactor == 2 } ?? NSScreen.screens[0]
    // Relative to the screen it is on.
    let frame = CGRect(x: 40, y: 40, width: size.width, height: size.height)
    let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false, screen: laptop)
    window.isReleasedWhenClosed = false
    window.collectionBehavior = [.canJoinAllSpaces, .ignoresCycle]
    window.contentView = NSHostingView(rootView: view.frame(width: size.width, height: size.height)
        .background { backdrop(background).frame(width: size.width, height: size.height).clipped() })
    window.orderBack(nil)
    defer { window.orderOut(nil) }
    for _ in 0..<20 { CATransaction.flush(); try await Task.sleep(for: .milliseconds(25)) }
    // screencapture needs Screen Recording, which this test process does not have: the shell that runs the gallery
    // (bench/gallery.sh) takes the picture for each request.
    let dir = URL(filePath: galleryDir!), out = dir.appending(path: "\(name).png")
    try? FileManager.default.removeItem(at: out)
    try "\(window.windowNumber) \(name)".write(to: dir.appending(path: "\(name).req"), atomically: true, encoding: .utf8)
    for _ in 0..<200 where !FileManager.default.fileExists(atPath: out.path) { try await Task.sleep(for: .milliseconds(25)) }
    try await Task.sleep(for: .milliseconds(50))
    #expect(FileManager.default.fileExists(atPath: out.path), "\(name)")
}

@ViewBuilder private func backdrop(_ name: String) -> some View {
    switch name {
    case "white": Color.white
    case "dark": Color(red: 0.07, green: 0.08, blue: 0.10)
    case "text": TextPage()
    case "code": CodePage()
    case "grid": PhotoGrid()
    default:
        if let image = NSImage(contentsOfFile: name) { Image(nsImage: image).resizable().scaledToFill() } else { Color.gray }
    }
}

/// A page of text, as a document or a mail.
private struct TextPage: View {
    var body: some View {
        Text(String(repeating: "The meeting moved to Thursday at ten. Please bring the plan for the spring trip, the list of people who are coming and what each of them would like to do. We still need a van for nine people, and someone who can drive it. ", count: 4))
            .font(.custom("Georgia", size: 15)).lineSpacing(6).foregroundStyle(Color(white: 0.2))
            .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).background(Color.white)
    }
}

/// A code editor.
private struct CodePage: View {
    var body: some View {
        let lines: [(String, Color)] = [("import json", .pink), ("", .white), ("def load(path):", .orange), ("    with open(path) as f:", .white),
                                        ("        rows = json.load(f)", .white), ("    return [r for r in rows if r[\"kept\"]]", .cyan), ("", .white),
                                        ("def total(rows):", .orange), ("    return sum(r[\"n\"] for r in rows)", .cyan), ("", .white),
                                        ("print(total(load(\"trip.json\")))", .green)]
        VStack(alignment: .leading, spacing: 5) {
            ForEach(Array(lines.enumerated()), id: \.offset) { i, l in
                HStack(spacing: 14) {
                    Text("\(i + 1)").foregroundStyle(Color(white: 0.4)).frame(width: 18, alignment: .trailing)
                    Text(l.0).foregroundStyle(l.1.opacity(0.85))
                }
            }
        }
        .font(.system(size: 13, design: .monospaced)).padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).background(Color(red: 0.05, green: 0.07, blue: 0.09))
    }
}

/// A photo library: a dark window of pictures on the desktop picture.
private struct PhotoGrid: View {
    static let names = ["big-sur-coastline", "big-sur-aerial", "catalina-rock", "big-sur-shore-rocks", "catalina-sunset", "big-sur-mountains",
                        "catalina-clouds", "big-sur-waters-edge", "catalina-coast", "big-sur-horizon", "catalina-evening", "big-sur-road",
                        "catalina-silhouette", "big-sur-graphic", "catalina-shoreline", "dome", "iridescence", "big-sur-night-grasses"]
    var body: some View {
        ZStack(alignment: .top) {
            Image(nsImage: NSImage(contentsOfFile: "/tmp/mw/design/g/big-sur-mountains.jpg") ?? NSImage()).resizable().scaledToFill()
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 6), spacing: 6) {
                ForEach(Self.names, id: \.self) { n in
                    Color.clear.aspectRatio(1.22, contentMode: .fit)
                        .overlay(Image(nsImage: NSImage(contentsOfFile: "/tmp/mw/design/g/\(n).jpg") ?? NSImage()).resizable().scaledToFill())
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                }
            }
            .padding(12).background(RoundedRectangle(cornerRadius: 12).fill(Color(red: 0.08, green: 0.09, blue: 0.12).opacity(0.92)))
            .padding(.horizontal, 30).padding(.top, 40)
        }
        .clipped()
    }
}

/// Luminance of the background under the glass, as the app reads it from the screen.
@MainActor private func luminance(_ name: String, size: CGSize, under rect: CGRect) -> Double {
    let r = ImageRenderer(content: backdrop(name).frame(width: size.width, height: size.height).clipped())
    r.scale = 1
    guard let image = r.cgImage, let part = image.cropping(to: rect) else { return 0 }
    return meanLuminance(part)
}

private let photo = "/tmp/mw/design/g/big-sur-coastline.jpg"
private let backgrounds = [("photo", photo), ("white", "white"), ("dark", "dark"), ("text", "text"), ("code", "code"), ("grid", "grid")]

/// A model in each state, as the session would leave it.
@MainActor private func model(_ state: String) -> IslandModel {
    let m = IslandModel()
    m.micBlocked = false
    var s = LauncherState()
    s.status = .connected
    let steps = [AgentStep(id: 1, label: "Find the trip photos", status: .done), AgentStep(id: 2, label: "Pick the 15 best", status: .running),
                 AgentStep(id: 3, label: "Make the album", status: .pending)]
    switch state {
    case "listening":
        s.mic = true
        m.state = s
        m.levels = micLevels([0.08, 0.15, 0.3, 0.18, 0.42, 0.62, 0.35, 0.5, 0.74, 0.44, 0.6, 0.3, 0.48, 0.7, 0.38, 0.55, 0.26, 0.4, 0.2, 0.3, 0.12])
        return m
    case "other-voice":
        let m = model("listening")
        m.state.otherVoice = true
        return m
    case "voice-first", "voice-second", "voice-again", "voice-end", "voice-blocked", "voice-loading":
        let m = model("listening")
        m.state.voiceSetup = switch state {
        case "voice-first": VoiceSetup(sentence: "Play something quiet while I finish this page.", lit: 3)
        case "voice-second": VoiceSetup(step: 1, sentence: "Open my notes from Monday and read me the second one.", lit: 5)
        case "voice-again": VoiceSetup(step: 1, sentence: "Open my notes from Monday and read me the second one.", say: "A little louder, please. Read it again.")
        case "voice-end": VoiceSetup(step: 2, done: true)
        case "voice-loading": VoiceSetup(loading: 0.4)
        default: VoiceSetup(failed: "moonwalk needs the microphone to hear you.")
        }
        m.micBlocked = state == "voice-blocked"
        return m
    case "heard":
        (s.status, s.phase, s.goal) = (.thinking, .planning, "Make an album of the 15 best trip photos")
    case "live-starting", "live-on", "live-on-mic", "live-camera", "live-lost", "live-ended":
        s.mic = state == "live-on-mic"
        m.state = s
        m.state.live = LiveState(on: true, ready: state.hasPrefix("live-on") || state == "live-camera", plan: LivePlan(title: "Following your hand", how: "Two fingers draw"), lost: state == "live-lost")
        m.state.live.camera = state == "live-camera"
        if state == "live-ended" { (m.state.live.on, m.state.live.why) = (false, "no hand for a minute") }
        return m
    case "working", "steps":
        (s.status, s.phase, s.goal, s.detail) = (.acting, .acting, "Make an album of the 15 best trip photos", "Pick the 15 best")
        (s.steps, s.stepIndex, s.stepCount) = (steps, 2, 3)
    case "done", "media":
        m.state = s
        m.artifact = ArtifactItem(id: "a1", title: "Trip highlights", kind: "html", mime: "text/html", filename: "trip.html", size: 1,
                                  createdAt: 0, instruction: nil, contentUrl: "/artifacts/a1/content", previewText: nil)
        if state == "media" {
            m.artifactImages = ["big-sur-coastline", "catalina-rock", "big-sur-aerial", "big-sur-shore-rocks", "catalina-evening", "dome", "dome"]
                .compactMap { NSImage(contentsOfFile: "/tmp/mw/design/g/\($0).jpg") }
        }
        m.show(reply: "Your album is ready. 15 photos in \u{201C}Trip highlights\u{201D}; I left out the blurry ones and the two of the parking lot.",
               error: false, streaming: false)
        return m
    case "needs":
        s.confirm = "send the album to Leah"
    case "question":
        m.state = s
        m.show(reply: "Should they go into Trips or into a new album?", error: false, streaming: false)
        return m
    case let name where choiceQuestions[name] != nil:
        let (text, choices) = choiceQuestions[name]!
        m.state = s
        m.state.received("agent.message", ["text": text, "choices": choices])
        return m
    case "list":
        m.state = s
        m.show(reply: "I found five new mails.\n- Leah: the boat trip\n- Kate: the new lamps\n- Scott: who has the keys\n- Priya: the train tickets\n- Tom: lunch on Friday", error: false, streaming: false)
        return m
    case let name where noteReplies[name] != nil:
        m.state = s
        m.state.received("agent.message", noteReplies[name]!)
        return m
    case "typing":
        m.state = s
        (m.composing, m.text) = (true, "Make an album of the best ones")
        return m
    case "problem":
        (s.phase, s.detail) = (.error, "The album could not be saved, because the disk is full.")
    case "notice":
        s.dropped = DroppedTranscript(reason: "unclear")
    default: break
    }
    m.state = s
    if state == "steps" { m.stepsOpen = true }
    return m
}

private let choiceQuestions: [String: (String, [String])] = [
    "choices": ("Where should they go?", ["Trips", "New album"]),
    "choices-two-lines": ("Which address should the invoice have?", ["14 Harbour Street, Harrowby", "The office in the old mill"]),
    "choices-long": ("Two calendars have a meeting at ten. Which one should I move to Friday?",
                     ["Weekly planning with the design team and both contractors", "Dentist"]),
    "choices-one": ("ChatGPT (Codex) is at its limit until 09:00. Go on with Claude Code?", ["Use Claude Code"]),
    "choices-three": ("Which photo is the cover?", ["The rocks at sunset", "The road along the coast", "The first one"]),
    "choices-four": ("Which year?", ["2023", "2024", "2025", "2026"]),
]

@MainActor private let noteReplies: [String: [String: Any]] = [
    "note-kept": ["text": "x", "body": "", "memory": [["kind": "kept", "id": 1, "text": "Private things go in the Home calendar"]]],
    "note-changed": ["text": "x", "body": "", "memory": [["kind": "changed", "id": 1, "old": "You own Harbour Bikes", "text": "Tom owns Harbour Bikes. You look after its website."]]],
    "note-forgot": ["text": "x", "body": "", "memory": [["kind": "forgot", "old": "You own Harbour Bikes"]]],
    "note-used": ["text": "Dentist, Tuesday at 9:00 is in your Home calendar.", "memory": [["kind": "used", "id": 1, "text": "Private things go in the Home calendar"]]],
    "note-long": ["text": (1...60).map { "- Point \($0) of a long answer" }.joined(separator: "\n"), "memory": [["kind": "used", "id": 1, "text": "Private things go in the Home calendar"]]],
    "note-both": ["text": "x", "body": "I moved the dentist to Work.", "memory": [["kind": "changed", "id": 1, "old": "Private things go in Home", "text": "Private things go in the Work calendar"]]],
]

@MainActor @Test(.enabled(if: galleryDir != nil)) func galleryNotes() async throws {
    for state in noteReplies.keys.sorted() {
        let size = CGSize(width: 480, height: state == "note-long" ? 860 : 240)
        for (name, bg) in backgrounds.prefix(3) {
            let m = model(state)
            m.noteBackdrop(luminance(bg, size: size, under: CGRect(x: (size.width - m.glassWidth) / 2, y: 42, width: m.glassWidth, height: 56)))
            try await capture(stage(m), background: bg, size: size, name: "\(state)-\(name)")
        }
    }
}

/// Made-up agents, each with the minutes it has waited.
@MainActor func agentsReply(_ rows: [(String, String, String, Double)], of total: Int, more: Int = 0) -> [String: Any] {
    let n = rows.count + more, title = "\(n) of \(total) agents need\(n == 1 ? "s" : "") you"
    return ["text": title + "\n" + rows.map { "- \($0.0): \($0.1)" }.joined(separator: "\n"), "agents": [
        "title": title, "more": more,
        "rows": rows.map { ["name": $0.0, "text": $0.1, "state": $0.2, "since": Date().timeIntervalSince1970 - 60 * $0.3] as [String: Any] }] as [String: Any]]
}

@MainActor @Test(.enabled(if: galleryDir != nil)) func galleryAgents() async throws {
    let three = agentsReply([("Login with email", "May it run: npm run migrate", "asks", 40), ("Checkout form", "Should the form keep the address?", "asks", 12),
                             ("Photo upload", "PR 41 is ready to merge", "ready", 90)], of: 14)
    let many = agentsReply([("Login with email", "May it run: npm run migrate", "asks", 40),
                            ("Checkout form", "Should the form keep the address when somebody goes back to the basket, or ask for it again? (Keep it, Ask again)", "asks", 12),
                            ("Invoice export", "The usage limit is reached", "failed", 190), ("Photo upload", "PR 41 is ready to merge", "ready", 1500),
                            ("Newsletter", "The newsletter is written and both links work.", "finished", 4000)], of: 14, more: 4)
    for (state, reply) in [("agents", three), ("agents-many", many)] {
        for (name, bg) in backgrounds.prefix(3) {
            let size = CGSize(width: 480, height: state == "agents" ? 300 : 460)
            let m = model("ready")
            m.state.received("agent.message", reply)
            m.noteBackdrop(luminance(bg, size: size, under: CGRect(x: (size.width - m.glassWidth) / 2, y: 42, width: m.glassWidth, height: 56)))
            try await capture(stage(m), background: bg, size: size, name: "\(state)-\(name)")
        }
    }
}

@MainActor @Test(.enabled(if: galleryDir != nil)) func galleryChoices() async throws {
    for state in choiceQuestions.keys.sorted() {
        let size = CGSize(width: 480, height: 320)
        for (name, bg) in backgrounds {
            let m = model(state)
            m.noteBackdrop(luminance(bg, size: size, under: CGRect(x: (size.width - m.glassWidth) / 2, y: 42, width: m.glassWidth, height: 56)))
            try await capture(stage(m), background: bg, size: size, name: "\(state)-\(name)")
            guard state == "choices" else { continue }
            m.state.submittedText("Trips")  // as a click does
            try await capture(stage(m), background: bg, size: size, name: "choices-clicked-\(name)")
        }
    }
}

private let galleryStates = ["ready", "listening", "heard", "working", "steps", "done", "media", "needs", "question", "list", "typing", "problem", "notice"]

@MainActor @Test(.enabled(if: galleryDir != nil)) func galleryLive() async throws {
    for state in ["ready", "listening", "live-starting", "live-on", "live-on-mic", "live-camera", "live-lost", "live-ended"] {
        let size = CGSize(width: 480, height: 120)
        for (name, bg) in backgrounds {
            let m = model(state)
            if state.hasPrefix("live-on") || state == "live-camera" { try await Task.sleep(for: .milliseconds(2300)) }  // the words go first
            m.noteBackdrop(luminance(bg, size: size, under: CGRect(x: (size.width - m.glassWidth) / 2, y: 42, width: m.glassWidth, height: 56)))
            try await capture(stage(m), background: bg, size: size, name: "\(state)-\(name)")
        }
    }
}

@MainActor @Test(.enabled(if: galleryDir != nil)) func galleryVoice() async throws {
    for state in ["listening", "other-voice", "voice-first", "voice-second", "voice-again", "voice-end", "voice-blocked", "voice-loading"] {
        let size = CGSize(width: 480, height: state.hasPrefix("voice") ? 240 : 120)
        for (name, bg) in backgrounds {
            let m = model(state)
            m.noteBackdrop(luminance(bg, size: size, under: CGRect(x: (size.width - m.glassWidth) / 2, y: 42, width: m.glassWidth, height: 56)))
            try await capture(stage(m), background: bg, size: size, name: "\(state)-\(name)")
        }
    }
}

/// The island as it is on screen: its panel's margin around the glass, near the top of a page.
@MainActor private func stage(_ m: IslandModel) -> some View {
    VStack { IslandView(model: m, actions: IslandActions()).padding(.top, 20); Spacer(minLength: 0) }
}

@MainActor @Test(.enabled(if: galleryDir != nil)) func galleryStatesOnEveryBackground() async throws {
    for state in galleryStates {
        let tall = ["list", "steps", "done", "media", "needs", "question", "problem"].contains(state)
        let size = CGSize(width: 480, height: state == "media" ? 420 : tall ? 300 : 150)
        for (name, bg) in backgrounds {
            let m = model(state)
            // As the app does: the brightness of the page under the glass sets the tone.
            m.noteBackdrop(luminance(bg, size: size, under: CGRect(x: (size.width - m.glassWidth) / 2, y: 42, width: m.glassWidth, height: 56)))
            try await capture(stage(m), background: bg, size: size, name: "\(state)-\(name)")
        }
    }
}

/// Three frames from the middle of the change from Working to Steps, slowed down.
@MainActor @Test(.enabled(if: galleryDir != nil)) func galleryShapeChange() async throws {
    Look.slowdown = 12
    defer { Look.slowdown = 1 }
    let m = model("working")
    let app = NSApplication.shared
    if app.activationPolicy() != .accessory { app.setActivationPolicy(.accessory) }
    let laptop = NSScreen.screens.first { $0.backingScaleFactor == 2 } ?? NSScreen.screens[0]
    let size = CGSize(width: 480, height: 300)
    let window = NSWindow(contentRect: CGRect(x: 40, y: 40, width: size.width, height: size.height), styleMask: [.borderless],
                          backing: .buffered, defer: false, screen: laptop)
    window.isReleasedWhenClosed = false
    window.contentView = NSHostingView(rootView: stage(m).frame(width: size.width, height: size.height)
        .background { backdrop(photo).frame(width: size.width, height: size.height).clipped() })
    window.orderBack(nil)
    defer { window.orderOut(nil) }
    try await Task.sleep(for: .milliseconds(400))
    m.stepsOpen = true
    for (i, t) in [700, 1600, 2600].enumerated() {
        try await Task.sleep(until: .now + .milliseconds(i == 0 ? t : t - [700, 1600, 2600][i - 1]))
        try await shoot(window, "change-\(i + 1)")
    }
}

@MainActor private func shoot(_ window: NSWindow, _ name: String) async throws {
    let dir = URL(filePath: galleryDir!), out = dir.appending(path: "\(name).png")
    try? FileManager.default.removeItem(at: out)
    try "\(window.windowNumber) \(name)".write(to: dir.appending(path: "\(name).req"), atomically: true, encoding: .utf8)
    for _ in 0..<200 where !FileManager.default.fileExists(atPath: out.path) { try await Task.sleep(for: .milliseconds(10)) }
    #expect(FileManager.default.fileExists(atPath: out.path), "\(name)")
}

/// How dark the shade under the text must be for 4.5:1 on any page: rows of glass with a shade of 0.40 to 0.65.
@MainActor @Test(.enabled(if: galleryDir != nil)) func galleryShadeProbe() async throws {
    let probe = VStack(spacing: 10) {
        ForEach([0.40, 0.50, 0.58, 0.65], id: \.self) { a in
            HStack {
                Text("Shade \(Int(a * 100))").font(Look.what).foregroundStyle(Color.white)
                Text("detail 82").font(Look.detail).foregroundStyle(Color.white.opacity(0.82))
                Spacer()
            }
            .padding(.horizontal, 16).frame(width: 220, height: 44)
            .background(Capsule().fill(Color(red: 0.07, green: 0.09, blue: 0.16).opacity(a)))
            .glassEffect(.regular, in: Capsule())
        }
    }.padding(20)
    for (name, bg) in backgrounds { try await capture(probe, background: bg, size: CGSize(width: 260, height: 240), name: "shade-\(name)") }
}

/// moonwalk's pointer with its label, as the overlay draws them, on each background.
@MainActor @Test(.enabled(if: galleryDir != nil)) func galleryPointer() async throws {
    final class Pointer: NSView {
        override var isFlipped: Bool { true }
        init(_ text: String, at p: CGPoint, size: CGSize, tone: GlassTone) {
            super.init(frame: CGRect(origin: .zero, size: size))
            wantsLayer = true
            let cursor = CALayer(), bubble = CALayer(), label = CATextLayer()
            Overlay.dressPointer(cursor, bubble: bubble, label: label)
            Overlay.placePointerLabel(text, at: p, in: CGRect(origin: .zero, size: size), bubble: bubble, label: label)
            Overlay.tonePointerLabel(tone, bubble: bubble, label: label)
            cursor.position = p
            layer?.isGeometryFlipped = true
            layer?.addSublayer(cursor)
        }
        required init?(coder: NSCoder) { nil }
    }
    struct Host: NSViewRepresentable {
        let text: String, at: CGPoint, size: CGSize, tone: GlassTone
        func makeNSView(context: Context) -> Pointer { Pointer(text, at: at, size: size, tone: tone) }
        func updateNSView(_ v: Pointer, context: Context) {}
    }
    let size = CGSize(width: 300, height: 120)
    for (name, bg) in backgrounds {
        let tone = Look.tone(luminance: luminance(bg, size: size, under: CGRect(x: 82, y: 52, width: 140, height: 28)), previous: .dark)
        try await capture(Host(text: "This one is sharp", at: CGPoint(x: 60, y: 30), size: size, tone: tone), background: bg, size: size, name: "pointer-\(name)")
    }
}

/// The mockup's scene: its desktop picture, a menu bar and a window of trip photos, 720 by 520 points.
private struct MockupScene: View {
    static let photos = ["big-sur-coastline", "catalina-sunset", "big-sur-aerial", "catalina-rock", "catalina-clouds", "big-sur-shore-rocks",
                         "catalina-evening", "big-sur-waters-edge", "catalina-silhouette", "big-sur-horizon", "big-sur-mountains", "catalina-coast",
                         "big-sur-road", "catalina-shoreline", "big-sur-aerial", "catalina-rock", "big-sur-coastline", "catalina-evening",
                         "catalina-sunset", "big-sur-shore-rocks", "big-sur-horizon", "catalina-coast", "big-sur-waters-edge", "big-sur-mountains"]
    var body: some View {
        ZStack(alignment: .topLeading) {
            Image(nsImage: NSImage(contentsOfFile: "/tmp/mw/design/g/w-big-sur-shore-rocks.jpg") ?? NSImage()).resizable().scaledToFill()
                .frame(width: 720, height: 520).clipped()
            HStack(spacing: 17) {
                Text("Photos").fontWeight(.bold)
                Text("File"); Text("Edit"); Text("View")
                Spacer()
                Text("Wed 2:10")
            }
            .font(.system(size: 13, weight: .medium)).foregroundStyle(.white).padding(.horizontal, 16)
            .frame(width: 720, height: 28).background(Color(red: 0.04, green: 0.06, blue: 0.13).opacity(0.12))
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    ForEach(0..<3) { _ in Circle().fill(Color.white.opacity(0.25)).frame(width: 12, height: 12) }
                    Text("Trip").font(.system(size: 14, weight: .semibold)).foregroundStyle(.white).padding(.leading, 12)
                }
                .frame(height: 44)
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 7), count: 6), spacing: 7) {
                    ForEach(Array(Self.photos.enumerated()), id: \.offset) { _, n in
                        Color.clear.aspectRatio(1.22, contentMode: .fit)
                            .overlay(Image(nsImage: NSImage(contentsOfFile: "/tmp/mw/design/g/t-\(n).jpg") ?? NSImage()).resizable().scaledToFill())
                            .clipShape(RoundedRectangle(cornerRadius: 7))
                    }
                }
            }
            .padding(.horizontal, 12)
            .frame(width: 632, height: 448, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color(red: 0.08, green: 0.09, blue: 0.12).opacity(0.91)))
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .offset(x: 44, y: 86)
        }
        .frame(width: 720, height: 520, alignment: .topLeading)
        .clipped()
    }
}

/// Each of the mockup's states in its own scene, to lay beside its picture.
@MainActor @Test(.enabled(if: galleryDir != nil)) func galleryMockupScenes() async throws {
    let size = CGSize(width: 720, height: 520)
    let scene = ImageRenderer(content: MockupScene())
    scene.scale = 1
    for (state, name) in [("ready", "1-Ready"), ("listening", "2-Listening"), ("working", "3-Working"), ("steps", "4-Steps"), ("media", "5-Done"),
                          ("needs", "6-Needs-you"), ("choices", "6-Choices")] {
        let m = model(state)
        let glass = CGRect(x: (size.width - m.glassWidth) / 2, y: 42, width: m.glassWidth, height: 56)
        if let image = scene.cgImage?.cropping(to: glass) { m.noteBackdrop(meanLuminance(image)) }
        try await capture(VStack { IslandView(model: m, actions: IslandActions()).padding(.top, 20); Spacer(minLength: 0) }
            .frame(width: size.width, height: size.height).background(MockupScene()), background: "dark", size: size, name: "scene-\(name)")
    }
}

@Test func glassToneKeepsItsChoiceBetweenTheThresholds() {
    #expect(Look.tone(luminance: 0.8, previous: .dark) == .light)
    #expect(Look.tone(luminance: 0.2, previous: .light) == .dark)
    #expect(Look.tone(luminance: 0.5, previous: .light) == .light)
    #expect(Look.tone(luminance: 0.5, previous: .dark) == .dark)
    #expect(Look.scrim(luminance: 0.01) == 0)
    #expect(Look.scrim(luminance: 0.9) == 0.6)
}
