import AppKit
import Foundation
import MoonwalkClient

setvbuf(stdout, nil, _IOLBF, 0)

let args = CommandLine.arguments.dropFirst()
if args == ["--prepare-reader"] { runReaderPreparation() }
let usage = """
    usage: moonwalk [--live] [--allow-apps A,B] [--server URL] [--launcher [--hotkey KEYS]] [--check-permissions]
      --live               post real mouse and keyboard events (default: dry-run, commands are only logged)
      --allow-apps A,B     nack every command (safety, app_not_allowed) unless one of these apps is frontmost
      --test-scope DIR     in Safari and Chrome act only on pages under DIR/safari-test, in Finder on files under
                           DIR/finder-test, in Notes on notes the agent created, in Mail only in compose windows
                           and never send, System Settings read-only; needed to allow any of these apps. open_app and
                           move_window of these apps run only on Chrome when every running Chrome is the test's;
                           keys that switch apps, windows or Spaces, or hide other apps, are refused
      --test-hosts A,B     with --test-scope: also act on http and https pages of exactly these hosts, only in a Chrome
                           whose --user-data-dir is under DIR
      --server URL         signaling URL (default http://127.0.0.1:8765/session); MOONWALK_TOKEN has the server's token
      --mic                send the microphone (default: no audio input is opened)
      --app DIR            the Mac app, with the server from DIR (what moonwalk.app runs without arguments)
      --launcher           floating panel for instructions, toggled by the hotkey; with --mic the mic starts off
      --hotkey KEYS        launcher hotkey (default ctrl+option+space)
      --check-permissions  print missing permissions and exit
      --ax-bench APP       time ax.snapshot and ax.diff on the focused window of the running app APP and exit
    Type an instruction and press return to send it.
    """
/// Runs the Mac app with the server in `source` until it quits.
@MainActor func runApp(_ source: URL) -> Never {
    let controller = AppController(source: source)
    NSApplication.shared.delegate = controller
    for sig in [SIGINT, SIGTERM] { signal(sig, SIG_IGN) }
    let sources = [SIGINT, SIGTERM].map { sig in
        let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
        src.setEventHandler { NSApplication.shared.terminate(nil) }
        src.resume()
        return src
    }
    Thread.detachNewThread {
        while let line = readLine() { DispatchQueue.main.async { if !line.isEmpty { controller.sendText(line) } } }
    }
    withExtendedLifetime((controller, sources)) { NSApplication.shared.run() }
    exit(0)
}

if CommandLine.arguments.count == 1, Bundle.main.bundleIdentifier != nil, let resources = Bundle.main.resourceURL {
    startAppLog()
    runApp(resources.appending(path: "server"))
}

var live = false
var allowedApps: Set<String>?
var server = URL(string: "http://127.0.0.1:8765/session")!
var launcher = false
var micTrack = false
var hotkey = "ctrl+option+space"
var scopeDir: String?
var testHosts: Set<String> = []
var it = args.makeIterator()
while let a = it.next() {
    switch a {
    case "--live": live = true
    case "--allow-apps":
        guard let s = it.next() else { print(usage); exit(2) }
        allowedApps = Set(s.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) })
    case "--server":
        guard let s = it.next(), let u = URL(string: s) else { print(usage); exit(2) }
        server = u
    case "--test-scope":
        guard let d = it.next(), d.hasPrefix("/") else { print(usage); exit(2) }
        scopeDir = d
    case "--test-hosts":
        guard let s = it.next(), let names = ScopeGuard.hostList(s) else { print(usage); exit(2) }
        testHosts = names
    case "--app":
        guard let d = it.next() else { print(usage); exit(2) }
        runApp(URL(filePath: d))
    case "--mic": micTrack = true
    case "--launcher": launcher = true
    case "--hotkey":
        guard let s = it.next(), parseHotkey(s) != nil else { print(usage); exit(2) }
        hotkey = s
    case "--check-permissions":
        let missing = missingPermissions()
        print(missing.isEmpty ? "all permissions granted" : "missing: \(missing.joined(separator: ", "))")
        exit(missing.isEmpty ? 0 : 1)
    case "--ax-bench":
        guard let app = it.next() else { print(usage); exit(2) }
        print(axBench(appName: app))
        exit(0)
    default: print(usage); exit(a == "-h" || a == "--help" ? 0 : 2)
    }
}

if let scopeDir { scopeGuard = ScopeGuard(dir: scopeDir, hosts: testHosts) } else if !testHosts.isEmpty {
    print("[moonwalk] --test-hosts needs --test-scope DIR")
    exit(2)
}
if scopeGuard == nil, allowedApps?.isDisjoint(with: ["Safari", "Google Chrome", "Finder", "Notes", "Mail", "System Settings"]) == false {
    print("[moonwalk] --allow-apps with Safari, Chrome, Finder, Notes, Mail or System Settings needs --test-scope DIR")
    exit(2)
}
let missing = missingPermissions()
if !missing.isEmpty { print("[moonwalk] missing permissions: \(missing.joined(separator: ", "))") }
if live && missing.contains("Accessibility") {
    print("[moonwalk] --live needs Accessibility to post events; grant it and retry")
    exit(1)
}
print("[moonwalk] mode: \(live ? "LIVE, commands move the mouse and type" : "dry-run, commands are logged and nacked")")

if let allowedApps { print("[moonwalk] allowed apps: \(allowedApps.sorted().joined(separator: ", "))") }
trackKeyboardLayout()
let session = Session(url: server, live: live, allowedApps: allowedApps, mic: !launcher, micTrack: micTrack, token: ProcessInfo.processInfo.environment["MOONWALK_TOKEN"])
session.usePages()
let island = launcher ? Island() : nil
let hotkeys = Hotkeys()
NSApplication.shared.setActivationPolicy(.accessory)
if let island {
    island.session = session
    if let registered = hotkeys.register([hotkey], name: "launcher", { island.toggle() }) {
        island.setHotkeys(talk: nil, type: registered)
    } else {
        print("[moonwalk] \(hotkey) is taken by another app; choose another with --hotkey")
    }
    island.compose()
}
Task {
    do { try await session.start() } catch {
        print("[moonwalk] start failed: \(error.localizedDescription)")
        exit(1)
    }
}
let signalSources = [SIGINT, SIGTERM].map { sig in
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler {
        session.close()
        // Give the network thread time to send the close to the server.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { exit(0) }
    }
    src.resume()
    return src
}
Thread.detachNewThread {
    while let line = readLine() {
        if !line.isEmpty { session.sendText(line) }
    }
}
// NSApplication delivers the mouse events a file drag starts from.
NSApplication.shared.run()
