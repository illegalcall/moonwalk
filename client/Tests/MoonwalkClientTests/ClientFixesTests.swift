import Carbon.HIToolbox
import Foundation
import Testing
@testable import MoonwalkClient

func action(_ fields: [String: Any]) throws -> Action {
    let data = try JSONSerialization.data(withJSONObject: fields.merging(["id": "c1"]) { a, _ in a })
    return try JSONDecoder().decode(Command.self, from: data).parse(screen: CGSize(width: 1440, height: 900))
}

@Test func typingInBrowsersAndElectronAppsAlwaysUsesRealKeys() throws {
    let field = BackgroundTarget(role: "AXTextField", textSettable: true)
    var chrome = field
    chrome.browserOrElectron = true
    #expect(canDeliverInBackground(.type("moonwalk"), target: field, enabled: true))
    #expect(!canDeliverInBackground(.type("moonwalk"), target: chrome, enabled: true))
    // Clicks in a browser can still go through AXPress.
    #expect(canDeliverInBackground(.click(.zero, .left, count: 1),
                                   target: BackgroundTarget(role: "AXButton", actions: [kAXPressAction], browserOrElectron: true), enabled: true))

    let app = FileManager.default.temporaryDirectory.appending(path: "mw-\(UUID()).app")
    defer { try? FileManager.default.removeItem(at: app) }
    try FileManager.default.createDirectory(at: app.appending(path: "Contents/Frameworks/Electron Framework.framework"),
                                            withIntermediateDirectories: true)
    #expect(chromiumBased(app))
    #expect(!chromiumBased(URL(filePath: "/System/Applications/TextEdit.app")))
    if FileManager.default.fileExists(atPath: "/Applications/Google Chrome.app") {
        #expect(chromiumBased(URL(filePath: "/Applications/Google Chrome.app")))
    }
}

@Test func openURLAcceptsOnlyWebAddressesAndDocuments() throws {
    let u = URL(string: "https://example.com/a?b=1")!
    #expect(try action(["action": "open_url", "url": "https://example.com/a?b=1"]) == .openURL(u, app: nil))
    #expect(try action(["action": "open_url", "url": "http://localhost:8080", "app": "Safari"])
        == .openURL(URL(string: "http://localhost:8080")!, app: "Safari"))
    #expect(try action(["action": "open_url", "url": "https://example.com/a?b=1", "app": ""]) == .openURL(u, app: nil))
    for bad in ["file:///etc/passwd", "javascript:alert(1)", "data:text/html,hi", "https://", "https://exa mple.com", " https://x.com",
                "example.com", "ftp://x.com", ""] {
        #expect(throws: CommandError.self, "\(bad)") { try action(["action": "open_url", "url": bad]) }
    }
    #expect(throws: CommandError.self) { try action(["action": "open_url"]) }
    #expect(throws: CommandError.invalid("open_url app must be an app name")) {
        try action(["action": "open_url", "url": "https://x.com", "app": "-psn"])
    }

    let open = Action.openURL(u, app: nil)
    #expect(open.points.isEmpty && isStill(open) && isOpenApp(open))
    #expect(urlAppAllowed(app: "Safari", handler: nil, allowed: ["Safari"]))
    #expect(urlAppAllowed(app: nil, handler: "Google Chrome", allowed: ["Google Chrome"]))
    #expect(!urlAppAllowed(app: nil, handler: "Google Chrome", allowed: ["Safari"]))
    #expect(!urlAppAllowed(app: nil, handler: nil, allowed: ["Safari"]))

    // --test-scope refuses it in every app.
    let dir = FileManager.default.temporaryDirectory.appending(path: "mw-scope-\(UUID())")
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let g = ScopeGuard(dir: dir.path)
    #expect(g.refuse(open, app: FocusedApp(pid: 1, name: "TextEdit"), target: nil) == "outside_test_scope")
}

@Test func openURLOpensDocumentsAndFoldersButNothingThatRuns() throws {
    let files = FileManager.default, dir = files.temporaryDirectory.appending(path: "mw-open-\(UUID())")
    defer { try? files.removeItem(at: dir) }
    try files.createDirectory(at: dir.appending(path: "A folder"), withIntermediateDirectories: true)
    for package in ["x.app", "x.workflow", "x.scptd", "x.prefPane", "x.bundle"] {
        try files.createDirectory(at: dir.appending(path: package + "/Contents"), withIntermediateDirectories: true)
        try Data("<?xml version=\"1.0\"?><plist version=\"1.0\"><dict/></plist>".utf8).write(to: dir.appending(path: package + "/Contents/Info.plist"))
    }
    let fine = ["a b.pdf", "a.txt", "a.md", "a.html", "a.csv", "a.json", "a.xml", "a.svg", "a.png", "a.docx", "a.xlsx", "a.pptx", "a.mp3", "a.mov"]
    let runs = ["a.command", "a.tool", "a.sh", "a.zsh", "a.py", "a.js", "a.scpt", "a.applescript", "a.pkg", "a.mpkg", "a.dmg", "a.iso", "a.terminal",
                "a.jar", "a.jnlp", "a.mobileconfig", "a.shortcut", "a.webloc", "a.inetloc", "a.fileloc", "a.url", "a.crx", "a.xip", "a", "a.unknownkind", "run.txt"]
    for name in fine + runs { files.createFile(atPath: dir.appending(path: name).path, contents: Data("x".utf8)) }
    try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.appending(path: "run.txt").path)
    try files.createSymbolicLink(at: dir.appending(path: "link.pdf"), withDestinationURL: dir.appending(path: "a.command"))
    func opened(_ name: String) -> Bool { localDocument(dir.appending(path: name).absoluteString) != nil }
    for name in fine + ["A folder"] { #expect(opened(name), "\(name)") }
    for name in runs + ["link.pdf", "missing.pdf", "x.app", "x.workflow", "x.scptd", "x.prefPane", "x.bundle"] { #expect(!opened(name), "\(name)") }
    #expect(localDocument("file://server/share/a.pdf") == nil)
    let url = dir.appending(path: "a b.pdf")
    #expect(try action(["action": "open_url", "url": "file://" + url.path]) == .openURL(url, app: nil), "with a space as it is")
}

@Test func openURLUnderAllowAppsNeedsAnAllowedApp() async throws {
    let s = Session(url: URL(string: "http://127.0.0.1:1/session")!, live: false, allowedApps: ["TextEdit"])
    deliver(s, #"{"type":"computer.commands","commands":[{"id":"c1","action":"open_url","url":"https://example.com","app":"Safari"}]}"#)
    let m = try await waitSent(s) { $0.contains { $0["type"] as? String == "computer.input.nack" } }
    #expect(m.last?["detail"] as? String == "app_not_allowed")
}

@Test func browsersAllowCmdNumberTabKeys() {
    let one = CGKeyCode(kVK_ANSI_1), nine = CGKeyCode(kVK_ANSI_9)
    for app in ["Google Chrome", "Safari", "Arc", "Brave Browser", "Microsoft Edge", "Firefox"] {
        #expect(keyAllowed(code: one, flags: .maskCommand, symbolic: [], app: app), "\(app)")
        #expect(keyAllowed(code: nine, flags: .maskCommand, symbolic: [], app: app), "\(app)")
    }
    #expect(keyAllowed(code: one, flags: .maskCommand, symbolic: [], app: "TextEdit"))  // tab or workspace 1 in any app
    #expect(!keyAllowed(code: one, flags: .maskCommand, symbolic: [["cmd", "1"]], app: "Google Chrome"))
    #expect(!keyAllowed(code: CGKeyCode(kVK_ANSI_0), flags: .maskCommand, symbolic: [], app: "Google Chrome"))
}

@Test func frontmostAppCheckAcceptsCommonAliases() {
    func screen(_ app: String) -> Screen { Screen(app: app, window: "", elements: [], value: { _ in nil }, focused: { nil }) }
    for (front, asked) in [("Google Chrome", "Chrome"), ("Google Chrome", "google chrome"), ("Visual Studio Code", "VS Code"),
                           ("Code", "Visual Studio Code"), ("System Settings", "Settings"), ("Agent Orchestrator", "Orchestrator"),
                           ("Microsoft Edge", "Edge"), ("Brave Browser", "brave")] {
        #expect(Check.frontmostApp(asked).passes(screen(front)), "\(front) / \(asked)")
    }
    #expect(!Check.frontmostApp("Chrome").passes(screen("Safari")))
    #expect(!Check.frontmostApp("Code").passes(screen("Xcode")))
}

@Test func alwaysAllowIsSentWithTheDecision() {
    for always in [true, false] {
        let s = testSession()
        receive(s, #"{"type":"computer.safety.started","id":"c7","what":"click"}"#)
        s.decide(true, always: always)
        let d = sent(s).last
        #expect(d?["type"] as? String == "computer.safety.decision" && d?["allowed"] as? Bool == true)
        #expect((d?["always"] as? Bool) == (always ? true : nil))
    }
}
