import AppKit
import AVFoundation
import SwiftUI

/// What VoiceOver says when the agent's state changes.
func cues(_ old: LauncherState, _ new: LauncherState) -> String? {
    if let c = new.confirm, old.confirm != c { return "Allow moonwalk to \(c)?" }
    if new.status == .takeover, old.status != .takeover { return "Stopped" }
    if !new.reply.isEmpty, new.reply != old.reply { return ([new.reply] + new.replyChoices).joined(separator: ", ") }
    if new.mic != old.mic { return new.mic ? "Listening" : "Microphone off" }
    if new.status == .thinking, [.connected, .takeover].contains(old.status) { return "Working" }
    return nil
}

/// The app icon's figure for the menu bar. What moonwalk does shows in the free corner beside it.
enum MenuBarMark: CaseIterable {
    case ready, listening, working, asking

    init(_ s: LauncherState) { self = s.mic ? .listening : s.status == .held ? .asking : s.active ? .working : .ready }

    /// 17 of the image's 18 points high.
    static let figure = Figure.flat.applying(CGAffineTransform(translationX: 5.75, y: 0.5).scaledBy(x: 0.21, y: 0.21).translatedBy(x: -23.6, y: -8))

    var sign: Path {
        switch self {
        case .ready: Path()
        case .working: Path(ellipseIn: CGRect(x: 0.25, y: 12.5, width: 5, height: 5))
        case .listening:
            Path { p in
                for (x, height) in [(0.5, 3.0), (2.5, 6.5), (4.5, 3.0)] {
                    p.addRoundedRect(in: CGRect(x: x, y: 13.75 - height / 2, width: 1.25, height: height), cornerSize: CGSize(width: 0.6, height: 0.6))
                }
            }
        case .asking:
            Path { p in
                p.addArc(center: CGPoint(x: 2.75, y: 11.25), radius: 1.6, startAngle: .degrees(190), endAngle: .degrees(60), clockwise: false)
                p.addLine(to: CGPoint(x: 2.75, y: 14))
            }
            .strokedPath(StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round))
            .union(Path(ellipseIn: CGRect(x: 1.9, y: 15.7, width: 1.7, height: 1.7)))
        }
    }

    var image: NSImage {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { _ in
            NSColor.black.set()
            NSBezierPath(cgPath: Self.figure.union(sign).cgPath).fill()
            return true
        }
        image.isTemplate = true
        return image
    }
}

/// A permission the app needs, how to ask for it and where to change it.
enum Permission: String, CaseIterable, Identifiable {
    case accessibility = "Accessibility", screen = "Screen Recording", input = "Input Monitoring", microphone = "Microphone"
    var id: String { rawValue }

    /// Its name in System Settings. macOS 27.0 and 27.3 gave the one for clicking and typing new names.
    func name(on v: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion) -> String {
        guard self == .accessibility, v.majorVersion >= 27 else { return rawValue }
        return v.hasOverride ? "System & App Protection Override" : "Device Control and Data Access"
    }

    var why: String {
        switch self {
        case .accessibility: "Reads the controls on screen and clicks and types for you."
        case .screen: "Shows the agent what is on your screen."
        case .input: "Lets each step wait a moment while you type or click. Escape stops the task."
        case .microphone: "Only for talking. It is open only while moonwalk listens."
        }
    }

    /// Voice is optional; the agent does not run without the others.
    var required: Bool { self != .microphone }

    var granted: Bool {
        switch self {
        case .accessibility: AXIsProcessTrusted()
        case .screen: CGPreflightScreenCaptureAccess()
        case .input: CGPreflightListenEventAccess()
        case .microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        }
    }

    var settingsURL: URL {
        let pane = switch self {
        case .accessibility: "Privacy_Accessibility"
        case .screen: "Privacy_ScreenCapture"
        case .input: "Privacy_ListenEvent"
        case .microphone: "Privacy_Microphone"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!
    }

    /// Shows the macOS prompt, which also adds the app to the list in System Settings.
    func request() {
        switch self {
        case .accessibility: _ = mayControlEveryApp(ask: true)
        case .screen: CGRequestScreenCaptureAccess()
        case .input: CGRequestListenEventAccess()
        case .microphone: AVCaptureDevice.requestAccess(for: .audio) { _ in }
        }
    }

    /// The arguments for tccutil that clear the entries of the app `id`, and only of that app: without an id tccutil clears every app's.
    func clearing(_ id: String?, on v: OperatingSystemVersion) -> [[String]] {
        guard let id, id.wholeMatch(of: /[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+/) != nil else { return [] }
        let services = switch self {
        case .accessibility: v.hasOverride ? ["Accessibility", "AccessibilityPerTarget"] : ["Accessibility"]
        case .screen: ["ScreenCapture"]
        case .input: ["ListenEvent"]
        case .microphone: ["Microphone"]
        }
        return services.map { ["reset", $0, id] }
    }
}

extension OperatingSystemVersion {
    /// From 27.3 on, the user can let an app control chosen apps only.
    var hasOverride: Bool { (majorVersion, minorVersion) >= (27, 3) }
}

/// Whether macOS lets this app control every app. From 27.3 on, AXIsProcessTrusted is also true with chosen apps only.
/// Only good for a hint: nobody whose permission works may be held up by it.
/// `ask` lets macOS put its question to the user and the app on its list.
func mayControlEveryApp(ask: Bool = false) -> Bool {
    func constant(_ name: String) -> String? {  // not in the SDK of 27.0
        dlsym(UnsafeMutableRawPointer(bitPattern: -2), name)?.assumingMemoryBound(to: CFString?.self).pointee as String?
    }
    var options: [String: Any] = ["AXTrustedCheckOptionPrompt": ask]
    if let key = constant("kAXTrustedCheckOptionTargetBundleIdentifier"), let every = constant("kAXTrustedCheckTargetAllApplications") { options[key] = every }
    return AXIsProcessTrustedWithOptions(options as CFDictionary)
}

/// Runs tccutil, which clears entries in the list of permissions.
@Sendable func tccutil(_ arguments: [String]) -> Bool {
    guard mayReachOutside else {
        refuseOutside("tccutil \(arguments.joined(separator: " "))")
        return false
    }
    let p = Process()
    (p.executableURL, p.arguments) = (URL(filePath: "/usr/bin/tccutil"), arguments)
    guard (try? p.run()) != nil else { return false }
    p.waitUntilExit()
    return p.terminationStatus == 0
}

/// Settings kept between launches, and what the settings window shows.
@MainActor @Observable public final class AppModel {
    @ObservationIgnored let defaults: UserDefaults
    var server = ServerSupervisor.State.stopped
    /// The server has not run on this Mac yet, so its packages come from the internet first.
    var firstStart = false
    var granted: Set<Permission> = []
    /// macOS lets moonwalk control the apps the user chose, and no other.
    var chosenAppsOnly = false
    /// Permissions asked for before this start. One that is still missing can have an entry of an older version, which does not count.
    var askedBefore: Set<Permission> = []
    @ObservationIgnored var system = ProcessInfo.processInfo.operatingSystemVersion
    var providers: ProviderList?
    /// The models of each provider that has been in use.
    var models: [String: ModelList] = [:]
    var voices: VoiceModels?
    var voiceID: VoiceID?
    var memory: MemoryState?
    /// The fact the Memory page shows first, and the one open for typing.
    var openNote: Int?
    var editNote: Int?
    let telemetry = TelemetryModel()
    let chat = ChatStore()
    var problem: String?
    /// Keys in use for "talk" and "type", nil when every choice was taken.
    var hotkeys: [String: String?] = [:]
    /// The page of the app window, and the group of settings to show.
    var page = Page.tasks
    var tab = "Agent"

    var hideDockIcon: Bool { didSet { defaults.set(hideDockIcon, forKey: "hideDockIcon"); changed?() } }
    var overlay: Bool { didSet { defaults.set(overlay, forKey: "overlay"); changed?() } }
    var backgroundInput: Bool { didSet { defaults.set(backgroundInput, forKey: "backgroundInput"); changed?() } }
    var updates: Bool { didSet { defaults.set(updates, forKey: "updates"); changed?() } }
    /// This build gets updates, so there is something to switch.
    var hasUpdates = false
    var voice: Bool { didSet { defaults.set(voice, forKey: "voice"); if voice != oldValue { serverSettingChanged?() } } }
    var onboarded: Bool { didSet { defaults.set(onboarded, forKey: "onboarded") } }
    var setupVisible = false
    var setupStep: SetupStep { didSet { defaults.set(setupStep.rawValue, forKey: "setupStep") } }
    /// The agents `findAgent` may put into use without a click, once each: the server's own choices, and those the user began to set up.
    @ObservationIgnored var takes: Set = ["claude-cli", "codex-cli"]
    @ObservationIgnored var changed: (() -> Void)?
    @ObservationIgnored var serverSettingChanged: (() -> Void)?
    @ObservationIgnored var api: ServerAPI?
    /// Starts the server again.
    @ObservationIgnored var restart: (() -> Void)?
    /// Opens the settings page on a group.
    @ObservationIgnored var openSettings: ((String) -> Void)?
    /// Opens the set-up of Voice ID.
    @ObservationIgnored var setUpVoice: () -> Void = {}
    @ObservationIgnored var closeVoiceSetup: () -> Void = {}
    /// Sends a message over the events channel.
    @ObservationIgnored var request: (String, [String: any Sendable]) -> Void = { _, _ in }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        defaults.register(defaults: ["overlay": true, "backgroundInput": true, "updates": true])
        hideDockIcon = defaults.bool(forKey: "hideDockIcon")
        overlay = defaults.bool(forKey: "overlay")
        backgroundInput = defaults.bool(forKey: "backgroundInput")
        updates = defaults.bool(forKey: "updates")
        voice = defaults.bool(forKey: "voice")
        onboarded = defaults.bool(forKey: "onboarded")
        setupStep = SetupStep(rawValue: defaults.integer(forKey: "setupStep")) ?? .permissions
        askedBefore = Set(Permission.allCases.filter { defaults.bool(forKey: "asked \($0.rawValue)") })
        telemetry.cleared = { [chat] in chat.messages = [] }
    }

    var missing: [Permission] { Permission.allCases.filter { $0.required && !granted.contains($0) } }

    func refreshPermissions() {
        let now = Set(Permission.allCases.filter(\.granted)), chosen = now.contains(.accessibility) && !mayControlEveryApp()
        guard now != granted || chosen != chosenAppsOnly else { return }
        (granted, chosenAppsOnly) = (now, chosen)
        if setupStep == .permissions, missing.isEmpty, !chosen { setupStep = .agent }
    }

    /// Calls the server, then reads the provider list again; a failure becomes `problem`.
    func provider(_ method: String, _ path: String, body: [String: String]? = nil) async {
        guard let api else { return problem = "The server is not running yet." }
        problem = nil
        do {
            if method != "GET" { let _: Ignored = try await api.call(method, path, body: body) }
        } catch { problem = error.localizedDescription }
        do { await listed(try await api.call("GET", "/providers"), restarts: path != "/providers/select") } catch { problem = problem ?? error.localizedDescription }
        if let id = providers?.current.id { await loadModels(id) }
    }

    /// Keeps the list. When the agent in use works again, it is started anew: the server then goes on with the request that waited.
    func listed(_ list: ProviderList, restarts: Bool = true) async {
        let before = providers?.inUse
        if list != providers { providers = list }
        if restarts, let before, !before.works, let now = list.inUse, now.id == before.id, now.works { await select(now.id) }
    }

    func loadModels(_ id: String) async {
        guard let api else { return }
        do { models[id] = try await api.call("GET", "/providers/\(id)/models") } catch { problem = problem ?? error.localizedDescription }
    }

    /// Saves the key of a service. True when one of its models has to be chosen now.
    func connect(_ id: String, _ body: [String: String]) async -> Bool {
        await provider("PUT", "/providers/\(id)/key", body: body)
        guard problem == nil, providers?.providers.first(where: { $0.id == id })?.needsModel == true else { return false }
        await loadModels(id)
        return models[id]?.models.isEmpty == false
    }

    /// Uses a provider, with its own choice of model when `m` is nil.
    func select(_ id: String, _ m: String? = nil) async {
        await provider("POST", "/providers/select", body: m.map { ["id": id, "model": $0] } ?? ["id": id])
    }

    /// Asks for a permission. macOS asks for most of them only once; after that, System Settings opens too.
    func allow(_ p: Permission, ask: (Permission) -> Void = { $0.request() }, open: (URL) -> Void = { openOutside($0) }) {
        let key = "asked \(p.rawValue)"
        let again = p == .microphone ? AVCaptureDevice.authorizationStatus(for: .audio) != .notDetermined : defaults.bool(forKey: key)
        defaults.set(true, forKey: key)
        ask(p)
        // Up to 27.2 the question of macOS leads there itself.
        if p == .accessibility ? system.hasOverride : again { open(p.settingsURL) }
    }

    /// The missing permissions that can have an old entry.
    var stale: [Permission] { missing.filter(askedBefore.contains) }

    /// Clears moonwalk's own entries of `stale`, then asks for the first one again and opens its page.
    func clearStale(_ id: String? = Bundle.main.bundleIdentifier, run: @escaping @Sendable ([String]) -> Bool = tccutil,
                    ask: (Permission) -> Void = { $0.request() }, open: (URL) -> Void = { openOutside($0) }) async {
        problem = nil
        for p in stale {
            let calls = p.clearing(id, on: system)
            // The second one only exists for chosen apps.
            guard !calls.isEmpty, await Task.detached(operation: { calls.map(run) }).value[0] else {
                return problem = "macOS did not clear the entry for \(p.name(on: system))." + (calls.isEmpty ? "" : " In Terminal: tccutil \(calls[0].joined(separator: " "))")
            }
        }
        let first = stale.first
        askedBefore = []
        guard let first else { return }
        ask(first)
        open(first.settingsURL)
    }

    /// A message for the settings window from the events channel.
    func received(_ type: String, _ data: Data) {
        do {
            switch type {
            case "voice.id": voiceID = try JSONDecoder().decode(VoiceID.self, from: data)
            case "voice.models": voices = try JSONDecoder().decode(VoiceModels.self, from: data)
            case "memory.state": memory = try JSONDecoder().decode(MemoryState.self, from: data)
            case "provider.changed":
                let refusal = try JSONDecoder().decode(ProviderChange.self, from: data).problem
                Task {
                    await provider("GET", "/providers")
                    if let refusal { problem = refusal }
                }
            case "models.changed": if let id = providers?.current.id { Task { await loadModels(id) } }
            case "telemetry.updated":
                telemetry.receivedLiveUpdate()
            case "input.text.append", "transcript.final", "transcript.dropped", "agent.message", "error", "artifact.writing", "artifact.created",
                 "chat.open":
                chat.received(type, data)
            default: break
            }
        } catch { log("cannot read \(type): \(error)") }
    }
}

/// `provider.changed` message; `problem` says why a model that was chosen is not in use.
private struct ProviderChange: Decodable { var problem: String? }

/// An answer whose content does not matter.
struct Ignored: Decodable { init(from decoder: any Decoder) {} }

/// The Mac app: menu bar item, island, overlay, hotkeys, windows, the server and the session with it.
@MainActor public final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let model: AppModel
    let supervisor: ServerSupervisor
    let island: Island
    let overlay: Overlay
    let follower = Follower()
    let livePage = Live()
    let hotkeys = Hotkeys()
    let holdToTalk = HoldToTalkMonitor()
    let updates = Updates()
    var rest = Rest()
    /// Said once, when the user is at the Mac and nothing else is on screen; `told` then marks it as said.
    var news: (text: String, told: () -> Void)?
    /// The microphone is open because the talk key is held.
    var pttOpen = false
    /// False with MOONWALK_DRY_RUN=1: commands are drawn and logged, not run.
    let live: Bool
    /// MOONWALK_ALLOW_APPS=A,B: commands run only while one of these apps is in front, as with --allow-apps.
    let allowedApps: Set<String>?
    var session: Session?
    var statusItem: NSStatusItem!
    var window: NSWindow?
    var chatWindow: NSWindow?
    var onboarding: NSWindow?
    var connectedPort: Int?

    /// `source` is the directory with server.py. MOONWALK_DEFAULTS names a settings store of its own for a test copy.
    public init(source: URL, defaults: UserDefaults = ProcessInfo.processInfo.environment["MOONWALK_DEFAULTS"].flatMap { UserDefaults(suiteName: $0) } ?? .standard,
                environment: [String: String] = ProcessInfo.processInfo.environment) {
        model = AppModel(defaults: defaults)
        island = Island(defaults: defaults)
        overlay = Overlay(defaults: defaults)
        overlay.follow(with: follower)
        live = environment["MOONWALK_DRY_RUN"] != "1"
        allowedApps = environment["MOONWALK_ALLOW_APPS"].map { Set($0.split(separator: ",").map(String.init)) }
        let support = environment["MOONWALK_SUPPORT_DIR"].map { URL(filePath: $0) }
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "moonwalk")
        supervisor = ServerSupervisor(source: source, support: support)
        super.init()
    }

    public func applicationDidFinishLaunching(_ n: Notification) {
        if Updates.quitAgain(model.defaults) { exit(0) }
        trackKeyboardLayout()
        NSApp.mainMenu = mainMenu()
        readMenusOfFrontApps()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.menu = NSMenu()
        statusItem.menu?.delegate = self
        island.onMic = { [weak self] in self?.talk() }
        island.onMicPermission = { [weak self] in self?.openSettings(tab: "Permissions") }
        island.onSettings = { [weak self] in self?.openSettings() }
        island.onTelemetry = { [weak self] in self?.openTelemetry() }
        island.onTasks = { [weak self] in self?.open(.tasks) }
        island.onMemory = { [weak self] id, edit in
            guard let self else { return }
            (model.openNote, model.editNote) = (id, edit ? id : nil)
            open(.memory)
        }
        island.onChat = { [weak self] in self?.openChat(artifact: $0) }
        model.chat.open = { [weak self] in self?.openChat(artifact: $0, focus: $1) }
        model.chat.close = { [weak self] in if let w = self?.chatWindow, !w.isKeyWindow { w.close() } }
        model.chat.created = { [weak self] in self?.island.model.artifact = $0 }
        island.model.loadArtifactImages = { [weak self] in await self?.model.chat.images($0) ?? [] }
        model.chat.island = island.model
        model.chat.added = { [weak self] in self?.island.model.addTurn($0) }
        model.chat.send = { [weak self] in self?.session?.sendText($0) }
        model.chat.report = { [weak self] in self?.session?.artifactPreview($0) }
        model.chat.stop = { [weak self] in self?.session?.stop() }
        model.chat.talk = { [weak self] in self?.talk() }
        island.onChange = { [weak self] old, new in self?.stateChanged(old, new) }
        model.changed = { [weak self] in self?.applySettings() }
        model.restart = { [weak self] in self?.startServer() }
        model.openSettings = { [weak self] in self?.openSettings(tab: $0) }
        model.request = { [weak self] in self?.session?.request($0, $1) }
        model.setUpVoice = { [weak self] in self?.setUpVoice() }
        model.closeVoiceSetup = { [weak self] in self?.session?.closeVoiceSetup() }
        model.serverSettingChanged = { [weak self] in self?.startServer() }
        supervisor.onState = { [weak self] in self?.serverChanged($0) }
        applySettings()
        showStatusIcon()
        model.hotkeys["talk"] = hotkeys.register(["ctrl+space", "ctrl+option+space", "ctrl+shift+space"], name: "talk") { [weak self] in self?.talk() }
        model.hotkeys["type"] = hotkeys.register(["cmd+shift+j", "ctrl+option+j"], name: "composer") { [weak self] in self?.toggleComposer() }
        island.setHotkeys(talk: model.hotkeys["talk"] ?? nil, type: model.hotkeys["type"] ?? nil)
        holdToTalk.onOutput = { [weak self] in self?.talkKey($0) }
        holdToTalk.start()
        island.show()
        startServer()
        startUpdates()
        poll()
        if !model.onboarded { openOnboarding() }
    }

    /// An update that began to install waits when something started at the same moment.
    public func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        guard updates.installing, inUse else { return .terminateNow }
        updates.installing = false
        return .terminateCancel
    }

    public func applicationWillTerminate(_ n: Notification) {
        updates.willQuit(model.defaults)
        session?.close()
        Clipboard.general.restore()
        supervisor.stopAndWait()
    }

    public func applicationShouldHandleReopen(_ app: NSApplication, hasVisibleWindows: Bool) -> Bool {
        island.show()
        // The floating mic counts as a window, so macOS never says that none is open.
        if ![window, chatWindow, onboarding].contains(where: { $0?.isVisible == true }) { model.onboarded ? model.chat.open(nil, true) : openOnboarding() }
        return true
    }

    public func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool { true }

    /// Typed instruction from outside the island (stdin, for tests).
    public func sendText(_ text: String) { session?.sendText(text) }

    func applySettings() {
        overlay.enabled = model.overlay
        if !model.overlay { overlay.clear() }
        session?.setBackgroundInput(model.backgroundInput)
        updates.set(on: model.updates)
        let policy: NSApplication.ActivationPolicy = model.hideDockIcon ? .accessory : .regular
        if NSApp.activationPolicy() != policy {
            NSApp.setActivationPolicy(policy)
            // Switching to accessory deactivates the app and would leave the window behind others.
            if window?.isVisible == true { NSApp.activate() }
        }
    }

    func startServer() {
        disconnect()
        supervisor.environment = serverEnvironment(voice: model.voice)
        supervisor.restart()
    }

    func serverChanged(_ s: ServerSupervisor.State) {
        model.server = s
        if s == .installing { model.beginsInstalling(in: supervisor.support) }
        if case .ready(let port) = s {
            model.firstStart = false
            let api = ServerAPI(port: port, token: supervisor.token)
            model.api = api
            model.telemetry.api = api
            model.chat.api = api
            Task {
                await model.provider("GET", "/providers")
                await model.telemetry.refreshIfVisible()
            }
        } else {
            model.api = nil
            model.telemetry.api = nil
            model.chat.api = nil
        }
        connectIfPossible()
    }

    /// Opens the session once the server answers and the permissions are there.
    func connectIfPossible() {
        switch model.server {
        case .installing where model.firstStart, .starting where model.firstStart: island.model.notice = "Getting ready. " + AppModel.firstStartText
        case .installing: island.model.notice = "installing"
        case .offline: island.model.notice = "No internet connection. " + AppModel.offlineText
        case .starting: island.model.notice = "starting"
        case .stopped: island.model.notice = "stopped"
        case .failed(let why): island.model.notice = why
        case .ready(let port):
            if live, !model.missing.isEmpty {
                return island.model.notice = "needs \(model.missing.map { $0.name(on: model.system) }.formatted()) permission"
            }
            island.model.notice = nil
            if session == nil || connectedPort != port { connect(port) }
        }
    }

    func disconnect() {
        livePage.end("the connection ended")
        session?.close()
        (session, island.session, connectedPort) = (nil, nil, nil)
        island.update(LauncherState())
    }

    func connect(_ port: Int) {
        disconnect()
        let s = Session(url: URL(string: "http://127.0.0.1:\(port)/session")!, live: live, allowedApps: allowedApps, mic: false, micTrack: true, token: supervisor.token)
        (session, island.session, connectedPort) = (s, s, port)
        island.model.levels = s.levels
        s.setTalkHotkey(model.hotkeys["talk"] ?? nil)
        s.setBackgroundInput(model.backgroundInput)
        let (overlay, model) = (overlay, model)
        overlay.onChange = { s.sendDrawings($0) }
        s.follower = follower
        s.use(livePage)
        if !overlay.drawings.isEmpty { s.sendDrawings(overlay.drawings) }  // from before a reconnect
        s.onMessage = { type, data in DispatchQueue.main.async { MainActor.assumeIsolated { model.received(type, data) } } }
        s.onOverlay = { e in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    overlay.show(e)
                }
            }
        }
        let again: @Sendable () -> Void = { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                MainActor.assumeIsolated {
                    guard let self, self.session === s else { return }
                    self.disconnect()
                    self.connectIfPossible()
                }
            }
        }
        s.onClosed = again
        Task {
            do { try await s.start() } catch {
                log("session start failed: \(error.localizedDescription)")
                s.close()
                again()
            }
        }
    }

    /// Opens or closes the microphone. The first use leads through the voice setup and the macOS prompt.
    func talk() {
        session?.wake()
        guard model.voice else { return openSettings(tab: "General") }
        guard let session, island.model.notice == nil else { return }
        let on = !(island.model.state.mic || island.model.state.micStarting)
        log("talk: toggle microphone")
        guard on else { return session.setMic(false) }
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] ok in
            if ok { session.toggleMic() } else { DispatchQueue.main.async { MainActor.assumeIsolated { self?.openSettings(tab: "Permissions") } } }
        }
    }

    private nonisolated static let needsMic = "moonwalk needs the microphone to hear you."

    func setUpVoice() {
        guard let session, island.model.notice == nil else { return }
        session.wake()
        AVCaptureDevice.requestAccess(for: .audio) { ok in
            if ok { session.startVoiceSetup() } else { session.failVoiceSetup(Self.needsMic) }
        }
    }

    /// Right Option: hold to talk, double tap to toggle hands-free listening.
    func talkKey(_ o: HoldToTalk.Output, authorized: Bool = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized) {
        guard model.voice, let session, island.model.notice == nil else { return }
        switch o {
        case .pttStart:
            session.wake()
            guard !island.model.state.mic, !island.model.state.micStarting, authorized else { return }
            pttOpen = true
            session.setMic(true, ptt: true)
        case .pttEnd:
            guard pttOpen else { return }
            pttOpen = false
            session.endPTT()
        case .handsFreeToggle:
            pttOpen = false
            talk()
        }
    }

    func stateChanged(_ old: LauncherState, _ new: LauncherState) {
        model.chat.state = new
        if new.status == .connecting { model.chat.dropDrafts() }
        // The microphone closed some other way (hand-off, Stop): a later key release must not end a new session.
        if !new.mic && !new.micStarting { pttOpen = false }
        if let say = cues(old, new) { announce(say) }
        if old.status != new.status || old.mic != new.mic { showStatusIcon() }
    }

    func announce(_ text: String) {
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    func showStatusIcon() {
        let s = island.model.state
        let image = MenuBarMark(s).image
        image.accessibilityDescription = "moonwalk, \(island.model.statusText)"
        statusItem.button?.image = image
    }

    private func startUpdates() {
        let info = Bundle.main, version = info.infoDictionary?["CFBundleShortVersionString"] as? String ?? "", d = model.defaults
        updates.start(info, on: model.updates)
        model.hasUpdates = updates.available
        guard updates.available else { return }
        let told = { d.set(version, forKey: "version") }
        let text = info.url(forResource: "whats-new", withExtension: "txt").flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
        if let line = whatsNew(text, version: version, told: d.string(forKey: "version"), usedBefore: model.onboarded) { news = (line, told) } else { told() }
        updates.stuck = { [weak self] new in
            guard d.string(forKey: "stuckVersion") != new else { return }
            self?.news = ("Moonwalk \(new) is out, but this copy cannot replace itself. Download it from github.com/illegalcall/moonwalk/releases.",
                          { d.set(new, forKey: "stuckVersion") })
        }
    }

    /// Whether moonwalk does or shows something that a new start would cut off. The server knows the rest, see `ServerAPI.unused`.
    var inUse: Bool {
        let s = island.model.state
        return s.active || s.mic || s.micStarting || s.live.on || s.voiceSetup?.open == true || !s.queue.isEmpty || !s.jobs.isEmpty
            || island.model.composing || island.model.showsAnswer || [.installing, .starting].contains(model.server)
            || [window, chatWindow, onboarding].contains { $0?.isVisible == true || $0?.isMiniaturized == true }
    }

    /// Installs a fetched version once neither moonwalk nor the Mac has been in use for a while.
    private func updateWhenUnused() {
        guard updates.install != nil, !updates.installing, model.updates,
              rest.over(used: inUse || secondsWithoutInput() < 60 || displayKeptOn()) else { return }
        rest = Rest()  // when the server says no, the next question is a whole rest away
        Task {
            if let api = model.api, await !api.unused() { return }
            if !inUse, secondsWithoutInput() > 60 { updates.installNow() }
        }
    }

    private func tellNews() {
        guard let news, island.model.notice == nil, !inUse, island.panel.isVisible, secondsWithoutInput() < 3 else { return }
        self.news = nil
        island.model.show(reply: news.text, error: false, streaming: false)
        news.told()
    }

    /// Permissions have no change notification, so check them once a second.
    private func poll() {
        session?.setComposerOpen(island.model.composing)
        let before = model.missing
        model.refreshPermissions()
        island.model.micBlocked = !model.granted.contains(.microphone)
        if island.model.micBlocked, island.model.state.voiceSetup?.open == true { session?.failVoiceSetup(Self.needsMic) }
        if before != model.missing { connectIfPossible() }
        updateWhenUnused()
        tellNews()
        // The first picture of the screen makes macOS ask once more: better now than during a request.
        if before.contains(.screen), !model.missing.contains(.screen) { island.sampleBackdrop() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in MainActor.assumeIsolated { self?.poll() } }
    }

    // MARK: menus and windows

    /// `opensPage`: it opens one of this app's own pages, so its shortcut may run it while another app is in front.
    private func item(_ title: String, _ action: ObjectiveC.Selector?, _ key: String = "", _ mods: NSEvent.ModifierFlags = .command,
                      opensPage: Bool = false) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.keyEquivalentModifierMask = mods
        if opensPage { i.identifier = opensOwnPage }
        if let action, responds(to: action) { i.target = self }
        return i
    }

    public func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.addItem(item("moonwalk: \(island.model.statusText)", nil))
        menu.addItem(.separator())
        for (name, title, action) in [("talk", island.model.state.mic || island.model.state.micStarting ? "Stop Listening" : "Talk", #selector(talkItem)),
                                      ("type", "Type…", #selector(composeItem))] {
            let (key, flags) = (model.hotkeys[name] ?? nil).map(menuKey) ?? ("", [])
            menu.addItem(item(title, action, key, flags))
        }
        if island.model.state.active { menu.addItem(item("Stop", #selector(stopItem), "\u{1b}", [])) }
        menu.addItem(.separator())
        if let models = modelItem() { menu.addItem(models) }
        menu.addItem(item(island.panel.isVisible ? "Hide Island" : "Show Island", #selector(islandItem)))
        let dock = item("Show Dock Icon", #selector(dockItem))
        dock.state = model.hideDockIcon ? .off : .on
        menu.addItem(dock)
        menu.addItem(item("Tasks…", #selector(tasksItem), opensPage: true))
        menu.addItem(item("Memory…", #selector(memoryItem), opensPage: true))
        menu.addItem(item(agentsAndUsageTitle, #selector(telemetryItem), "a", [.command, .shift], opensPage: true))
        menu.addItem(item("Chat & Files…", #selector(chatItem), "c", [.command, .shift], opensPage: true))
        menu.addItem(item("Settings…", #selector(settingsItem), ","))
        menu.addItem(.separator())
        menu.addItem(item("Build \(Bundle.main.infoDictionary?["CFBundleVersion"] ?? "?")", nil))
        menu.addItem(item("Quit moonwalk", #selector(NSApplication.terminate), "q"))
    }

    /// The models of the agent in use, nil until they are known.
    private func modelItem() -> NSMenuItem? {
        guard let id = model.providers?.current.id, let list = model.models[id], !list.models.isEmpty else { return nil }
        func choice(_ m: ModelList.Model) -> NSMenuItem {
            let i = item(m.name, #selector(chooseModel(_:)))
            i.subtitle = m.description
            i.representedObject = [id, m.id]
            i.state = m.id == list.current ? .on : .off
            return i
        }
        func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
            let i = item(title, nil), menu = NSMenu(title: title)
            items.forEach(menu.addItem)
            i.submenu = menu
            return i
        }
        if list.long {
            let near = list.models.filter { $0.used == true || $0.id == list.current }.map(choice)
            return submenu("Model", near + (near.isEmpty ? [] : [.separator()]) + [item("All models…", #selector(modelsItem))])
        }
        let more = list.models.filter { $0.more == true }
        return submenu("Model", list.models.filter { $0.more != true }.map(choice)
            + (more.isEmpty ? [] : [.separator(), submenu("More models", more.map(choice))]))
    }

    @objc func chooseModel(_ sender: NSMenuItem) {
        guard let c = sender.representedObject as? [String] else { return }
        Task { await model.select(c[0], c[1]) }
    }

    @objc func talkItem() { talk() }
    func toggleComposer() {
        session?.wake()
        island.toggle()
        session?.setComposerOpen(island.model.composing)
    }

    @objc func composeItem() {
        session?.wake()
        island.compose()
        session?.setComposerOpen(true)
    }
    @objc func stopItem() { session?.stop() }
    @objc func islandItem() { if island.panel.isVisible { island.hide() } else { island.show() } }
    @objc func dockItem() { model.hideDockIcon.toggle() }
    @objc func settingsItem() { openSettings() }
    @objc func modelsItem() { openSettings(tab: "Agent") }
    @objc func tasksItem() { open(.tasks) }
    @objc func memoryItem() { open(.memory) }
    @objc func telemetryItem() { openTelemetry() }
    @objc func chatItem() { openChat() }
    @objc func setupItem() { openOnboarding() }

    /// Without it, copy and paste do not work in the text fields.
    private func mainMenu() -> NSMenu {
        let main = NSMenu()
        func add(_ title: String, _ items: [NSMenuItem]) {
            let m = NSMenu(title: title), i = NSMenuItem()
            items.forEach(m.addItem)
            i.submenu = m
            main.addItem(i)
        }
        add("moonwalk", [item("About moonwalk", #selector(NSApplication.orderFrontStandardAboutPanel(_:))), .separator(),
                         item("Tasks…", #selector(tasksItem), opensPage: true), item("Memory…", #selector(memoryItem), opensPage: true),
                         item(agentsAndUsageTitle, #selector(telemetryItem), "a", [.command, .shift], opensPage: true),
                         item("Chat & Files…", #selector(chatItem), "c", [.command, .shift], opensPage: true),
                         item("Settings…", #selector(settingsItem), ","), item("Set Up Again…", #selector(setupItem)), .separator(),
                         item("Quit moonwalk", #selector(NSApplication.terminate), "q")])
        add("Edit", [item("Undo", ObjectiveC.Selector(("undo:")), "z"), item("Redo", ObjectiveC.Selector(("redo:")), "z", [.command, .shift]), .separator(),
                     item("Cut", #selector(NSText.cut), "x"), item("Copy", #selector(NSText.copy(_:)), "c"),
                     item("Paste", #selector(NSText.paste), "v"), item("Select All", #selector(NSText.selectAll), "a")])
        add("Window", [item("Close", #selector(NSWindow.performClose), "w"), item("Minimize", #selector(NSWindow.performMiniaturize), "m")])
        return main
    }

    func openSettings(tab: String? = nil) {
        if let tab { model.tab = tab }
        open(.settings)
    }

    func openTelemetry() { open(.usage) }

    /// Shows the app window on `page`.
    func open(_ page: Page) {
        let w = window ?? {
            let w = glassNSWindow(MainView(model: model), title: "moonwalk", size: CGSize(width: 980, height: 660), minSize: MainView.minSize)
            w.center()
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.model.telemetry.windowVisible = false
                    // The window is still visible during willClose.
                    DispatchQueue.main.async { self?.island.report() }
                }
            }
            return w
        }()
        window = w
        (model.page, model.telemetry.page, model.telemetry.windowVisible) = (page, page, true)
        NSApp.activate()
        w.makeKeyAndOrderFront(nil)
        island.report()
        Task { await model.provider("GET", "/providers") }
        Task { await model.telemetry.refresh() }
    }

    /// Shows the session's thread, on an artifact when given. `focus` false, as for an artifact the agent made, leaves
    /// keyboard focus with the frontmost app, so the agent's next keys still go there.
    func openChat(artifact: String? = nil, focus: Bool = true) {
        let w = chatWindow ?? {
            let w = glassNSWindow(ChatView(store: model.chat), title: "Chat & Files", size: CGSize(width: 980, height: 680), minSize: CGSize(width: 720, height: 480))
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.model.chat.windowVisible = false
                    self?.model.chat.onScreen = false
                    // The window is still visible during willClose.
                    DispatchQueue.main.async { self?.island.report() }
                }
            }
            NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: w, queue: .main) { [weak self] n in
                MainActor.assumeIsolated { self?.model.chat.onScreen = self?.chatWindow?.occlusionState.contains(.visible) == true }
            }
            return w
        }()
        chatWindow = w
        model.chat.windowVisible = true
        if let artifact { model.chat.select(artifact) }
        openHere(w) {
            if focus {
                NSApp.activate()
                w.makeKeyAndOrderFront(nil)
            } else {
                w.orderFrontRegardless()
            }
        }
        island.report()
        Task { await model.chat.loadLibrary() }
    }

    func openOnboarding() {
        let w = onboarding ?? {
            let w = glassNSWindow(SetupView(model: model) { [weak self] in
                self?.model.onboarded = true
                self?.onboarding?.close()
            }, title: "Set Up moonwalk", size: SetupView.size, minSize: SetupView.size)
            w.styleMask.remove(.resizable)
            NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.model.setupVisible = false }
            }
            w.center()
            return w
        }()
        onboarding = w
        if !w.isVisible { model.resumeSetup() }
        model.setupVisible = true
        NSApp.activate()
        w.makeKeyAndOrderFront(nil)
    }
}

/// Shows `w` on the screen and Space in use, also beside a full-screen app. A window cannot both join another app's
/// full-screen Space and go full screen itself, so it may join only while it opens. One that is full screen stays there.
@MainActor func openHere(_ w: NSWindow, show: () -> Void) {
    guard !w.styleMask.contains(.fullScreen) else { return show() }
    if w.isMiniaturized { w.deminiaturize(nil) }
    if let screen = NSScreen.main {  // the one with the user's active window
        w.setFrame(chatFrame(w.frame, open: w.isVisible, screen: screen.frame, visible: screen.visibleFrame), display: false)
    }
    w.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
    show()
    DispatchQueue.main.async { w.collectionBehavior = [.moveToActiveSpace, .fullScreenPrimary] }
}

/// Where the chat window goes: it stays when it is open on `screen`, else it is centred there, no larger than fits.
func chatFrame(_ frame: CGRect, open: Bool, screen: CGRect, visible: CGRect) -> CGRect {
    if open, screen.contains(CGPoint(x: frame.midX, y: frame.midY)) { return frame }
    let size = CGSize(width: min(frame.width, visible.width), height: min(frame.height, visible.height))
    return CGRect(x: (visible.midX - size.width / 2).rounded(), y: (visible.midY - size.height / 2).rounded(), width: size.width, height: size.height)
}

/// Environment for the server process. MOONWALK_MODEL is passed only when set, so the server picks the saved provider.
func serverEnvironment(voice: Bool, inherited: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
    var env = ["MOONWALK_STT": voice ? "1" : "0"]
    env["MOONWALK_MODEL"] = inherited["MOONWALK_MODEL"]
    return env
}
