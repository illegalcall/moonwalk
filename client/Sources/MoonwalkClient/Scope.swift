import AppKit
import ApplicationServices
import Foundation
import Synchronization

/// Limits what the agent may touch, and what the planner is told, in apps that hold the user's data: Safari and
/// Chrome pages under `DIR/safari-test`, files under `DIR/finder-test`, notes the agent created itself, Mail compose
/// windows (never sending), and System Settings read-only.
struct Scope: Sendable {
    static let apps: Set<String> = ["Safari", "Google Chrome", "Finder", "Notes", "Mail", "System Settings"]
    static let browsers: Set<String> = ["Safari", "Google Chrome"]
    static let addressField = "WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD"
    /// Chrome's toolbar has no identifiers, so its elements go by name.
    static let chromeAddress = "Address and search bar"
    static let chromeButtons: Set<String> = ["Back", "Forward", "Reload", "New Tab"]
    var root: String
    var pages: String
    var files: String
    /// Web hosts whose pages also count as test pages (`--test-hosts`), matched exactly.
    var hosts: Set<String>

    init(dir: String, hosts: Set<String> = []) {
        let d = Scope.plain(dir)
        (root, pages, files, self.hosts) = (d, d + "/safari-test", d + "/finder-test", hosts)
    }

    /// An http or https page on a listed host. A user name or backslash can make a browser go to another host.
    func web(_ url: URL) -> Bool {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.user == nil, url.password == nil,
              !url.absoluteString.contains("\\"), let host = url.host?.lowercased() else { return false }
        return hosts.contains(host)
    }

    /// /tmp is a link to /private/tmp, and macOS reports either.
    static func plain(_ path: String) -> String {
        var p = path.hasPrefix("/private/") ? String(path.dropFirst(8)) : path
        while p.count > 1, p.hasSuffix("/") { p.removeLast() }
        return p
    }

    static func inside(_ path: String, _ root: String) -> Bool {
        let p = plain(path)
        guard p.hasPrefix("/"), !p.split(separator: "/").contains("..") else { return false }
        return p == root || p.hasPrefix(root + "/")
    }

    func page(_ url: URL?) -> Bool {
        guard let url else { return false }
        if web(url) { return true }
        guard url.isFileURL, (url.host ?? "").isEmpty else { return false }
        return Scope.inside(url.path(percentEncoded: false), pages)
    }

    /// Text of the address field as a page in scope: a full file:// address, or one on a listed host, whose scheme
    /// Chrome hides. Never a search or another host name.
    func address(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.contains(where: { $0.isWhitespace || $0 == "\\" }) else { return false }
        if t.hasPrefix("file:///") { return page(URL(string: t)) }
        return URL(string: t.contains("://") ? t : "https://" + t).map(web) ?? false
    }

    func file(_ url: URL?) -> Bool { url.map { $0.isFileURL && Scope.inside($0.path(percentEncoded: false), files) } ?? false }
}

/// The scope-related attributes of an element, or of the focused one.
struct ScopeTags: Equatable, Sendable {
    var ident = ""
    /// AXURL: a link's address, or a Finder item's file.
    var url: URL?
    /// Address of the web page the element is on.
    var page: URL?
    /// Id of the note the element shows.
    var note: String?
    /// A field being edited that the agent may type into, such as a Finder name or the Go to Folder box.
    var editing = false
    /// The element is in a Mail compose window.
    var compose = false
}

struct ScopeFocus: Equatable, Sendable {
    var role = ""
    var subrole = ""
    var name = ""
    var tags = ScopeTags()
    var value = ""
    var inSheet = false
}

/// Id in a Notes accessibility identifier, `...Note[id=UUID]`.
func noteID(_ ident: String) -> String? {
    ident.range(of: "Note[id=").map { String(ident[$0.upperBound...].prefix { $0 != "]" && $0 != "," }) }
}

extension Scope {
    /// Whether the agent may click an element. The planner is only told about elements that pass.
    func mayClick(app: String, role: String, name: String, tags: ScopeTags, owned: Set<String>) -> Bool {
        switch app {
        case "Safari", "Google Chrome":
            if tags.page != nil { return page(tags.page) && (role != "AXLink" || page(tags.url)) }
            if app == "Google Chrome" {
                return role == "AXTextField" && [Scope.chromeAddress, "Find"].contains(name) || role == "AXButton" && Scope.chromeButtons.contains(name)
            }
            return tags.ident.hasPrefix(Scope.addressField)
                || ["NewTabButton", "BackButton", "ForwardButton", "ReloadButton"].contains(tags.ident)
        case "Mail":
            return tags.compose && !(role == "AXButton" && name.lowercased().hasPrefix("send"))
        case "System Settings":
            // Read-only: sidebar panes, search and Back. A follow-up item can start a purchase.
            let pane = tags.ident.hasPrefix("com.apple.settings.") && !tags.ident.contains("followUpItem")
                || tags.ident.hasPrefix("com.apple.systempreferences.")
            return role == "AXButton" && (pane || tags.ident == "chevron.backward") || role == "AXTextField" && name == "Search"
        case "Finder":
            return tags.editing || file(tags.url)
        case "Notes":
            return tags.note.map(owned.contains) ?? (role == "AXButton" && name == "New Note")
        default: return true
        }
    }

    /// Whether a key or text may be sent with `focus` focused. `folder` is the folder of the front Finder window.
    func mayType(app: String, _ action: Action, focus: ScopeFocus, folder: String?, owned: Set<String>) -> Bool {
        var key = "", mods: Set<String> = [], text: String?
        switch action {
        case .key(let code, let flags): (key, mods) = (keyNames[Int(code)] ?? "", Set(cocoaModifiers(Int(flags.rawValue))))
        case .type(let t): text = t
        default: return false
        }
        // A plain character key enters text like `type` does.
        if text == nil, key.count == 1 || key == "space", mods.isEmpty || mods == ["shift"] { text = key }
        func combo(_ m: Set<String>, _ k: String) -> Bool { text == nil && mods == m && key == k }
        func entersAddress(_ ok: (String) -> Bool) -> Bool {
            if let text { return ok(text) }
            return key == "return" ? ok(focus.value) : !combo(["cmd"], "z")
        }
        switch app {
        case "Safari", "Google Chrome":
            if combo(["cmd"], "l") || combo(["cmd"], "t") || combo(["cmd"], "n") || combo([], "escape") { return true }
            if Scope.isAddress(app: app, focus) { return entersAddress(address) }
            return page(focus.tags.page) && (focus.tags.url == nil || page(focus.tags.url))
        case "Mail":
            if combo(["shift", "cmd"], "d") { return false }  // Send
            return combo(["cmd"], "n") || combo([], "escape") || focus.tags.compose
        case "System Settings":
            return combo([], "escape") || combo(["cmd"], "f") || focus.subrole == "AXSearchField"
        case "Finder":
            // cmd+z could undo something the user did.
            if combo(["cmd"], "z") { return false }
            if combo(["cmd"], "n") || combo(["shift", "cmd"], "g") || combo([], "escape") { return true }
            if focus.inSheet { return entersAddress { Scope.inside($0.trimmingCharacters(in: .newlines), files) } }
            return folder.map { Scope.inside($0, files) } ?? false
        case "Notes":
            if combo(["cmd"], "n") || combo([], "escape") { return true }
            return focus.role == "AXTextArea" && focus.tags.note.map(owned.contains) ?? false
        default: return true
        }
    }

    static func isAddress(app: String, _ focus: ScopeFocus) -> Bool {
        app == "Safari" ? focus.tags.ident.hasPrefix(addressField) : focus.role == "AXTextField" && focus.name == chromeAddress
    }

    /// Whether the agent may drag one Finder item onto another inside the test folder, or within a test page in a
    /// browser, where `from` and `to` are the pages under the two ends. `selects`: a Finder drag that starts on empty
    /// space among the files and ends in the same window, which only selects.
    func mayDrag(app: String, from: URL?, to: URL?, folder: String?, selects: Bool = false) -> Bool {
        if Scope.browsers.contains(app) { return page(from) && page(to) }
        return app == "Finder" && folder.map { Scope.inside($0, files) } ?? false && (selects || file(from) && file(to))
    }

    /// Whether the planner may see the focused element's text.
    func mayRead(app: String, focus: ScopeFocus, folder: String?, owned: Set<String>) -> Bool {
        switch app {
        case "Safari", "Google Chrome": Scope.isAddress(app: app, focus) ? address(focus.value) : page(focus.tags.page)
        case "Mail": focus.tags.compose
        case "Finder": focus.inSheet ? Scope.inside(focus.value, files) : folder.map { Scope.inside($0, files) } ?? false
        case "Notes": focus.tags.note.map(owned.contains) ?? false
        default: true
        }
    }
}

/// Applies `Scope` to the running apps and remembers which notes the agent created, also across runs (`DIR/notes-owned`).
public final class ScopeGuard: Sendable {
    private let testScope: Scope
    /// The Chrome process looked at last and whether it runs with a profile in the test folder.
    private let testChrome = Mutex((pid: pid_t(0), yes: false))
    /// The pids of the Chromes that run; a test sets its own.
    nonisolated(unsafe) var runningChromes: @Sendable () -> [pid_t] = {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.google.Chrome").filter { !$0.isTerminated }.map(\.processIdentifier)
    }
    private let ownedFile: String
    private struct Notes { var owned: Set<String>, existing: Set<String> = [], creating = false }
    private let notes: Mutex<Notes>
    /// Whether Mail's focused window was a compose window, and when that was read.
    private let compose = Mutex((pid: pid_t(0), at: 0.0, yes: false))

    /// The host names in a `--test-hosts` value, nil unless every one is a plain name.
    public static func hostList(_ s: String) -> Set<String>? {
        let names = s.split(separator: ",", omittingEmptySubsequences: false).map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        return names.allSatisfy { $0.wholeMatch(of: /[a-z0-9-]+(\.[a-z0-9-]+)*/) != nil } ? Set(names) : nil
    }

    public init(dir: String, hosts: Set<String> = []) {
        testScope = Scope(dir: dir, hosts: hosts)
        ownedFile = dir + "/notes-owned"
        let ids = (try? String(contentsOfFile: dir + "/notes-owned", encoding: .utf8)) ?? ""
        notes = Mutex(Notes(owned: Set(ids.split(separator: "\n").map(String.init))))
    }

    /// The scope in one app. Listed hosts count only in the Chrome with the test profile, never in the user's browser.
    func scope(_ app: String, _ pid: pid_t) -> Scope {
        guard !testScope.hosts.isEmpty else { return testScope }
        var s = testScope
        if app != "Google Chrome" || !isTestChrome(pid) { s.hosts = [] }
        return s
    }

    private func isTestChrome(_ pid: pid_t) -> Bool {
        testChrome.withLock { c in
            if c.pid != pid { c = (pid, chromeProfile(pid).map { Scope.inside($0, testScope.root) } ?? false) }
            return c.yes
        }
    }

    /// A Chrome in front that is not the test's, such as the user's own: nothing in it may be touched or watched.
    func foreignChrome(_ app: FocusedApp) -> Bool { app.name == "Google Chrome" && !isTestChrome(app.pid) }

    /// Whether every Chrome that runs has the test profile, so that no step on "Google Chrome" can reach the user's.
    func onlyTestChromes() -> Bool { runningChromes().allSatisfy(isTestChrome) }

    /// open_app and move_window under the test scope reach every window of the app they name, also the user's own.
    /// So for the apps the scope covers they run only where all of that app's windows are the test's: Chrome when
    /// every running Chrome has the test profile, a Finder window to move only when it is the front one in the test
    /// folder. Other apps are the tester's own, given with --allow-apps.
    func refuseWindows(_ action: Action, front app: FocusedApp) -> String? {
        let name: String
        switch action {
        case .openApp(let n): name = n
        case .moveWindow(let n, _, _, _): name = n ?? app.name
        case .key(let code, let flags):
            let k = keyNames[Int(code)] ?? "", cmd = flags.contains(.maskCommand), opt = flags.contains(.maskAlternate)
            // These reach other apps, their windows or the Spaces, whatever is in front.
            if cmd && ["tab", "`"].contains(k) || cmd && opt && ["h", "escape"].contains(k)
                || flags.contains(.maskControl) && !cmd && !opt && ["left", "right", "up", "down"].contains(k) { return "outside_test_scope" }
            // Quitting, or minimizing all windows, reaches the user's own windows of an app the scope covers.
            if cmd && (k == "q" || opt && k == "m"), Scope.apps.contains(app.name), !(app.name == "Google Chrome" && onlyTestChromes()) {
                return "outside_test_scope"
            }
            return nil
        default: return nil
        }
        let covered = Scope.apps.first { $0.caseInsensitiveCompare(name) == .orderedSame } ?? (name.lowercased() == "chrome" ? "Google Chrome" : nil)
        guard let covered else { return nil }
        if covered == "Google Chrome", onlyTestChromes() { return nil }
        if case .moveWindow(nil, _, _, _) = action, covered == "Finder", app.name == "Finder",
           finderFolder().map({ Scope.inside($0, testScope.files) }) == true { return nil }
        return "outside_test_scope"
    }

    /// open_app under the test scope: Chrome is the test instance, brought to the front by its pid, never the user's;
    /// another app that runs more than once is refused, as which one is the test's is unknown. Nil when it is in front.
    func launch(_ app: InstalledApp) -> String? {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleID).filter { !$0.isTerminated }
        guard app.bundleID == "com.google.Chrome" else {
            return running.count > 1 ? "\(app.fileName) runs \(running.count) times and the test's one is unknown" : MoonwalkClient.launch(app)
        }
        guard let test = running.first(where: { isTestChrome($0.processIdentifier) }) else { return "no Chrome with the test profile is running" }
        guard mayReachOutside else {
            refuseOutside("bring the test Chrome to the front")
            return "not started by a test"
        }
        test.activate()
        for _ in 0..<150 {
            if focusedApp()?.pid == test.processIdentifier { return nil }
            usleep(20_000)
        }
        return "the test Chrome did not come to the front"
    }

    func mayOpen(_ url: URL, in name: String?, front: FocusedApp) -> Bool {
        ["google chrome", "chrome"].contains((name ?? "Google Chrome").lowercased()) && scope(front.name, front.pid).web(url)
    }

    /// Opens a page in the test Chrome. NSWorkspace would pick any running Chrome, such as the user's.
    func open(_ url: URL, front: FocusedApp?) -> String? {
        guard mayReachOutside else {
            refuseOutside("open \(url.absoluteString) in Chrome")
            return "not opened by a test"
        }
        guard let front, mayOpen(url, in: nil, front: front), let profile = chromeProfile(front.pid),
              let chrome = NSRunningApplication(processIdentifier: front.pid)?.executableURL else { return "the test Chrome is not in front" }
        let p = Process()
        p.executableURL = chrome
        p.arguments = ["--user-data-dir=\(profile)", url.absoluteString]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return "could not open \(url.absoluteString): \(error.localizedDescription)" }
        return nil
    }

    var owned: Set<String> {
        let disk = ((try? String(contentsOfFile: ownedFile, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        return notes.withLock { $0.owned.union(disk) }
    }

    /// Call before the agent makes a new note, with every note that exists now.
    func willCreateNote(existing: Set<String>) {
        notes.withLock { $0.existing = existing; $0.creating = true }
    }

    /// Takes the focused note as the agent's when it is the empty one that appeared after willCreateNote.
    func claim(_ focus: ScopeFocus) {
        guard focus.role == "AXTextArea", let id = focus.tags.note,
              focus.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let new = notes.withLock { n in
            guard n.creating, !n.existing.contains(id) else { return false }
            n.creating = false
            return n.owned.insert(id).inserted
        }
        guard new else { return }
        let h = FileHandle(forWritingAtPath: ownedFile) ?? {
            FileManager.default.createFile(atPath: ownedFile, contents: nil)
            return FileHandle(forWritingAtPath: ownedFile)
        }()
        _ = try? h?.seekToEnd()
        try? h?.write(contentsOf: Data((id + "\n").utf8))
        log("scope: note \(id) is the agent's")
    }

    /// Mail's focused window is a compose window. Cached for 0.3 s: the AX walk asks once per element.
    func composing(_ app: FocusedApp, fresh: Bool = false) -> Bool {
        let now = CFAbsoluteTimeGetCurrent()
        let c = compose.withLock { $0 }
        if !fresh, c.pid == app.pid, now - c.at < 0.3 { return c.yes }
        let yes = mailCompose(app)
        compose.withLock { $0 = (app.pid, now, yes) }
        return yes
    }

    /// Page of the focused/main browser window, falling back to the test folder for a Chrome whose profile is in scope
    /// (Chrome hides AXWebArea while its find bar is open).
    private func browserPage(_ app: FocusedApp) -> URL? {
        if let p = focusedPage(app) { return p }
        if app.name == "Google Chrome", chromeProfile(app.pid).map({ Scope.inside($0, testScope.root) }) == true {
            return URL(fileURLWithPath: testScope.pages)
        }
        return nil
    }

    /// The focus with what the rules need beyond the element itself: Mail's window kind, and for Chrome the page of
    /// the focused window when the element is outside the page, such as the find bar.
    func focus(_ app: FocusedApp) -> ScopeFocus {
        var f = currentFocus(app)
        if app.name == "Notes" { claim(f) }
        if app.name == "Mail" { f.tags.compose = composing(app, fresh: true) }
        if app.name == "Google Chrome", f.tags.page == nil, !Scope.isAddress(app: app.name, f) {
            f.tags.page = browserPage(app)
        }
        return f
    }

    /// Nack detail when `action` is outside the scope in `app`, nil when it may run.
    func refuse(_ action: Action, app: FocusedApp, target: AXNode?, drop: AXNode? = nil) -> String? {
        if let why = refuseWindows(action, front: app) { return why }
        if foreignChrome(app) {
            switch action {
            case .wait, .switchScreen, .openApp: break
            default: return "outside_test_scope"
            }
        }
        if case .openURL(let url, let name) = action { return mayOpen(url, in: name, front: app) ? nil : "outside_test_scope" }
        guard Scope.apps.contains(app.name) else { return nil }
        let scope = scope(app.name, app.pid)
        let focus = focus(app)
        let ok: Bool
        switch action {
        case .move, .turn, .wait, .scroll, .openApp, .openURL, .switchScreen, .moveWindow, .moveMic, .live: ok = true
        case .drawPath(let path):
            // A stroke draws on a page canvas, like a click there at x,y.
            ok = Scope.browsers.contains(app.name) && scope.page(pageAt(path[0], app))
        case .clipboardPaste(let text):
            ok = scope.mayType(app: app.name, .type(text), focus: focus, folder: app.name == "Finder" ? finderFolder() : nil, owned: owned)
        case .drag(let from, let to, _) where Scope.browsers.contains(app.name):
            ok = scope.mayDrag(app: app.name, from: pageAt(from, app), to: pageAt(to, app), folder: nil)
        case .drag(let from, let to, _):
            let selects = app.name == "Finder" && target == nil && emptyFileSpace(from, app).map { w in
                finderWindow(at: to, app).map { CFEqual($0, w) } ?? false
            } ?? false
            ok = scope.mayDrag(app: app.name, from: target?.tags.url ?? fileAt(from, app),
                               to: drop?.tags.url ?? fileAt(to, app),
                               folder: app.name == "Finder" ? finderFolder() : nil, selects: selects)
        case .dropFiles(let files, _):
            ok = files.allSatisfy { scope.file($0) } && drop.map { scope.page($0.tags.page) || scope.file($0.tags.url) } ?? false
        case .shortcut(.paste):
            ok = scope.mayType(app: app.name, .key(keyCodes["v"]!, .maskCommand), focus: focus,
                               folder: app.name == "Finder" ? finderFolder() : nil, owned: owned)
        case .screenshot:
            ok = scope.mayRead(app: app.name, focus: focus, folder: app.name == "Finder" ? finderFolder() : nil, owned: owned)
        case .shortcut(let s):
            switch app.name {
            case "Safari", "Google Chrome": ok = s == .newTab || s == .addressBar || scope.page(browserPage(app))
            case "Finder": ok = [.back, .forward, .newTab, .copy].contains(s) && finderFolder().map { Scope.inside($0, scope.files) } ?? false
            case "Mail": ok = [.save, .undo, .redo, .copy, .selectAll].contains(s) && focus.tags.compose
            case "System Settings": ok = false
            default: ok = s == .copy && scope.mayRead(app: app.name, focus: focus, folder: nil, owned: owned)
            }
        case .find, .zoom: ok = Scope.browsers.contains(app.name) && scope.page(browserPage(app))
        case .click(let p, let button, _):
            guard var t = target?.tags else {
                // A page without elements, such as a canvas, needs x,y.
                guard Scope.browsers.contains(app.name), scope.page(pageAt(p, app)) else { return "click a target, not x,y, in this app" }
                ok = button == .left
                break
            }
            t.compose = focus.tags.compose
            ok = button == .left && scope.mayClick(app: app.name, role: target!.role, name: target!.name, tags: t, owned: owned)
        case .hold: ok = false  // its parts are asked for
        case .key, .type:
            ok = scope.mayType(app: app.name, action, focus: focus, folder: app.name == "Finder" ? finderFolder() : nil, owned: owned)
        }
        guard ok else { return "outside_test_scope" }
        if app.name == "Notes" {
            if case .key(let code, let flags) = action, keyNames[Int(code)] == "n", flags.contains(.maskCommand) { willCreateNote(existing: noteIDs(app)) }
            if case .click = action, target?.name == "New Note" { willCreateNote(existing: noteIDs(app)) }
        }
        return nil
    }

    /// Whether the planner is told about an element. System Settings shows everything, so values can be read.
    func mayReport(_ n: AXNode, app: String, pid: pid_t) -> Bool {
        if app == "System Settings" { return true }
        var t = n.tags
        if app == "Mail", let f = focusedApp(), f.name == "Mail" { t.compose = composing(f) }
        return scope(app, pid).mayClick(app: app, role: n.role, name: n.name, tags: t, owned: owned)
    }

    func mayReadFocus(_ app: FocusedApp) -> Bool {
        scope(app.name, app.pid).mayRead(app: app.name, focus: focus(app), folder: app.name == "Finder" ? finderFolder() : nil, owned: owned)
    }

    /// The focused text field as an element, when the agent may type there. Finder edits names and the Go to Folder
    /// path in a window of their own, which has no file address. Its text is reported only if it is in scope: the Go
    /// to Folder box opens with the user's last path.
    func editedField(_ app: FocusedApp) -> (AXUIElement, AXNode)? {
        guard let e = scopeFocusedElement(app), let frame = frameOf(e) else { return nil }
        let f = currentFocus(app)
        if app.name == "Notes" { claim(f) }
        guard app.name == "Finder", f.role == "AXTextField" else { return nil }
        let scope = testScope, folder = finderFolder()
        guard f.inSheet || folder.map({ Scope.inside($0, scope.files) }) ?? false else { return nil }
        let name = scope.mayRead(app: app.name, focus: f, folder: folder, owned: []) ? String(f.value.prefix(200)) : ""
        return (e, AXNode(role: f.role, name: name, frame: frame, enabled: true, tags: ScopeTags(editing: true)))
    }

    /// Window title for the planner: titles name the user's pages, folders and notes.
    func title(_ t: String, app: FocusedApp, page: URL?) -> String {
        switch app.name {
        case "Safari", "Google Chrome": scope(app.name, app.pid).page(page) ? t : ""
        case "Finder": finderFolder().map { Scope.inside($0, testScope.files) } ?? false ? t : ""
        case "Notes": "Notes"
        case "Mail": composing(app) ? t : "Mail"
        default: t
        }
    }
}

/// Set before the session starts, nil without `--test-scope`.
nonisolated(unsafe) public var scopeGuard: ScopeGuard?

private func appElement(_ app: FocusedApp) -> AXUIElement {
    let e = AXUIElementCreateApplication(app.pid)
    AXUIElementSetMessagingTimeout(e, 0.5)
    return e
}

func scopeFocusedElement(_ app: FocusedApp) -> AXUIElement? {
    attr(appElement(app), kAXFocusedUIElementAttribute).flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
}

func currentFocus(_ app: FocusedApp) -> ScopeFocus {
    guard let e = scopeFocusedElement(app) else { return ScopeFocus() }
    var f = ScopeFocus(role: attr(e, kAXRoleAttribute) as? String ?? "", subrole: attr(e, kAXSubroleAttribute) as? String ?? "",
                       name: attr(e, kAXDescriptionAttribute) as? String ?? attr(e, kAXTitleAttribute) as? String ?? "")
    f.value = axValue(e) ?? ""
    f.tags.ident = attr(e, kAXIdentifierAttribute) as? String ?? ""
    f.tags.url = attr(e, kAXURLAttribute) as? URL
    var up: AXUIElement? = e
    for _ in 0..<40 {
        guard let u = up else { break }
        let role = attr(u, kAXRoleAttribute) as? String ?? ""
        if role == "AXWebArea", f.tags.page == nil { f.tags.page = attr(u, kAXURLAttribute) as? URL }
        if role == "AXSheet" { f.inSheet = true }
        if f.tags.note == nil { f.tags.note = noteID(attr(u, kAXIdentifierAttribute) as? String ?? "") }
        if role == "AXWindow" { break }
        up = attr(u, kAXParentAttribute).flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
    }
    return f
}

/// Ids of every note Notes shows, in the list and the editor.
func noteIDs(_ app: FocusedApp) -> Set<String> {
    var ids: Set<String> = []
    var stack = (attr(appElement(app), kAXWindowsAttribute) as? [AXUIElement]) ?? []
    while let e = stack.popLast() {
        if let id = noteID(attr(e, kAXIdentifierAttribute) as? String ?? "") { ids.insert(id); continue }
        stack += (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    }
    return ids
}

/// Folder of the front Finder window, nil when there is none or it has no path (Recents, a search, the desktop).
func finderFolder() -> String? {
    guard mayReachOutside else {
        refuseOutside("ask the Finder for its folder")
        return nil
    }
    let p = Process(), out = Pipe()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    p.arguments = ["-e", "tell application \"Finder\" to return POSIX path of (target of front Finder window as alias)"]
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return nil }
    let s = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .newlines)
    p.waitUntilExit()
    return p.terminationStatus == 0 && s.hasPrefix("/") ? s : nil
}

/// Address of the page in the focused window of `app`, or in its main window when the focused one has none, such
/// as Chrome's find bar.
func focusedPage(_ app: FocusedApp) -> URL? {
    [kAXFocusedWindowAttribute, kAXMainWindowAttribute].lazy.compactMap { a in
        attr(appElement(app), a).flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? pageURL($0 as! AXUIElement) : nil }
    }.first
}
/// Address of the web page that `e` is on.
func pageAround(_ e: AXUIElement) -> URL? {
    var up: AXUIElement? = e
    for _ in 0..<60 {
        guard let u = up else { return nil }
        if attr(u, kAXRoleAttribute) as? String == "AXWebArea" { return attr(u, kAXURLAttribute) as? URL }
        up = attr(u, kAXParentAttribute).flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
    }
    return nil
}

/// Address of the web page under a point of `app`'s window, nil when the point is not on a page.
func pageAt(_ p: CGPoint, _ app: FocusedApp) -> URL? {
    func probe() -> URL? {
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(appElement(app), Float(p.x), Float(p.y), &hit) == .success else { return nil }
        return hit.flatMap(pageAround)
    }
    if let u = probe() { return u }
    // Chromium answers hit-tests from its cache and refreshes in the background, so retry once.
    guard app.name == "Google Chrome" else { return nil }
    usleep(40_000)
    return probe()
}

/// File URL of the Finder element under `p`, nil when there is none.
func fileAt(_ p: CGPoint, _ app: FocusedApp) -> URL? {
    var hit: AXUIElement?
    guard AXUIElementCopyElementAtPosition(appElement(app), Float(p.x), Float(p.y), &hit) == .success else { return nil }
    var up = hit
    for _ in 0..<20 {
        guard let u = up else { return nil }
        if let url = attr(u, kAXURLAttribute) as? URL, url.isFileURL { return url }
        if attr(u, kAXRoleAttribute) as? String == "AXWindow" { return nil }
        up = attr(u, kAXParentAttribute).flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
    }
    return nil
}

/// The Finder window at `p` when `p` is empty space among its files (list, icon or column view): nil on a file, the
/// title bar, toolbar or sidebar.
func emptyFileSpace(_ p: CGPoint, _ app: FocusedApp) -> AXUIElement? {
    var hit: AXUIElement?
    guard AXUIElementCopyElementAtPosition(appElement(app), Float(p.x), Float(p.y), &hit) == .success else { return nil }
    var up = hit, area = false
    for _ in 0..<20 {
        guard let u = up else { return nil }
        let role = attr(u, kAXRoleAttribute) as? String
        if role == "AXWindow" { return area ? u : nil }
        let label = [kAXDescriptionAttribute, kAXIdentifierAttribute].compactMap { attr(u, $0) as? String }.joined(separator: " ").lowercased()
        if (attr(u, kAXURLAttribute) as? URL) != nil || role == "AXToolbar" || label.contains("sidebar") { return nil }
        if ["AXList", "AXOutline", "AXBrowser", "AXScrollArea"].contains(role) { area = true }
        up = attr(u, kAXParentAttribute).flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
    }
    return nil
}

/// The window of `app` at `p`.
func finderWindow(at p: CGPoint, _ app: FocusedApp) -> AXUIElement? {
    var hit: AXUIElement?
    guard AXUIElementCopyElementAtPosition(appElement(app), Float(p.x), Float(p.y), &hit) == .success else { return nil }
    var up = hit
    for _ in 0..<20 {
        guard let u = up else { return nil }
        if attr(u, kAXRoleAttribute) as? String == "AXWindow" { return u }
        up = attr(u, kAXParentAttribute).flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
    }
    return nil
}

/// Mail's focused window is a message being written: it has the Subject field, which has no name, only an identifier.
func mailCompose(_ app: FocusedApp) -> Bool {
    guard let w = attr(appElement(app), kAXFocusedWindowAttribute), CFGetTypeID(w) == AXUIElementGetTypeID() else { return false }
    var stack = [w as! AXUIElement], visited = 0
    while visited < 300, let e = stack.popLast() {
        visited += 1
        if attr(e, kAXIdentifierAttribute) as? String == "Mail.subjectField" { return true }
        stack += ((attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []).reversed()
    }
    return false
}

/// The --user-data-dir a Chrome process was started with, from its arguments.
func chromeProfile(_ pid: pid_t) -> String? {
    var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid], size = 0
    guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return nil }
    var buf = [UInt8](repeating: 0, count: size)
    guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0 else { return nil }
    let argc = Int(buf.withUnsafeBytes { $0.load(as: Int32.self) })
    // argc, the executable path, then the arguments, each ending in NUL.
    let args = buf[4..<size].split(separator: 0).prefix(argc + 1).dropFirst().map { String(decoding: $0, as: UTF8.self) }
    return args.first { $0.hasPrefix("--user-data-dir=") }.map { String($0.dropFirst(16)) }
}
