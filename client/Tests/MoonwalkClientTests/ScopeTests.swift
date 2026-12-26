import CoreGraphics
import Foundation
import Testing
@testable import MoonwalkClient

private let scope = Scope(dir: "/tmp/mw")
private let testPage = URL(string: "file:///private/tmp/mw/safari-test/index.html")!
private let mine = "AAAA-1", users = "BBBB-2"

private func keys(_ k: String...) -> Action {
    let json = String(decoding: try! JSONSerialization.data(withJSONObject: ["id": "c1", "action": "key", "keys": k]), as: UTF8.self)
    return try! parse(json)
}

@Test func scopePathsStayInside() {
    for p in ["/tmp/mw/finder-test", "/private/tmp/mw/finder-test/", "/tmp/mw/finder-test/a b"] { #expect(Scope.inside(p, scope.files), "\(p)") }
    for p in ["/tmp/mw", "/tmp/mw/finder-test2", "/tmp/mw/finder-test/../x", "/Users/me/Downloads", "~/Documents", "finder-test", ""] {
        #expect(!Scope.inside(p, scope.files), "\(p)")
    }
    for a in ["file:///tmp/mw/safari-test/index.html", "file:///private/tmp/mw/safari-test/third.html\n"] { #expect(scope.address(a), "\(a)") }
    for a in ["https://example.com", "example.com", "file:///tmp/mw/suite/x.log", "file:///etc/passwd", "file:///tmp/mw/safari-test/../suite/x",
              "file://host/tmp/mw/safari-test/index.html", "file:///tmp/mw/safari-test/%2e%2e/suite/x", "moonwalk", "javascript:alert(1)", ""] {
        #expect(!scope.address(a), "\(a)")
    }
}

@Test func safariClicksStayOnTestPages() {
    func click(_ role: String, _ tags: ScopeTags) -> Bool { scope.mayClick(app: "Safari", role: role, name: "x", tags: tags, owned: []) }
    let outside = URL(string: "https://example.com")!
    #expect(click("AXLink", ScopeTags(url: URL(string: "file:///private/tmp/mw/safari-test/second.html"), page: testPage)))
    #expect(click("AXHeading", ScopeTags(page: testPage)))
    #expect(click("AXButton", ScopeTags(ident: "NewTabButton")) && click("AXTextField", ScopeTags(ident: Scope.addressField + "?x")))
    #expect(!click("AXLink", ScopeTags(url: outside, page: testPage)))  // a link out of the test pages
    #expect(!click("AXLink", ScopeTags(page: testPage)))
    #expect(!click("AXLink", ScopeTags(url: testPage, page: outside)))
    #expect(!click("AXButton", ScopeTags(ident: "_NS:60")))  // Make Safari Default
    #expect(!click("AXButton", ScopeTags(ident: "ShareButton")) && !click("AXLink", ScopeTags(url: outside)))
}

@Test func safariTypesOnlyTestAddresses() {
    func may(_ a: Action, _ f: ScopeFocus) -> Bool { scope.mayType(app: "Safari", a, focus: f, folder: nil, owned: []) }
    func bar(_ v: String) -> ScopeFocus { ScopeFocus(role: "AXTextField", tags: ScopeTags(ident: Scope.addressField), value: v) }
    let page = ScopeFocus(role: "AXWebArea", tags: ScopeTags(page: testPage)), elsewhere = ScopeFocus(role: "AXWebArea", tags: ScopeTags(page: URL(string: "https://example.com")))
    #expect(may(keys("cmd", "l"), elsewhere) && may(keys("cmd", "t"), elsewhere))
    #expect(may(.type("file:///tmp/mw/safari-test/index.html"), bar("")) && may(.type("file:///tmp/mw/safari-test/index.html\n"), bar("")))
    #expect(may(keys("return"), bar("file:///tmp/mw/safari-test/index.html")))
    #expect(may(keys("return"), page) && may(keys("delete"), bar("x")))
    #expect(!may(.type("example.com"), bar("")) && !may(.type("weather\n"), bar("")) && !may(keys("a"), bar("")))
    #expect(!may(keys("return"), bar("https://example.com")) && !may(keys("return"), bar("weather")) && !may(keys("return"), bar("")))
    #expect(!may(keys("return"), elsewhere) && !may(.type("hi"), elsewhere) && !may(.type("hi"), ScopeFocus()))
}

@Test func finderActsOnlyInTheTestFolder() {
    let list = ScopeFocus(role: "AXOutline"), sheet = ScopeFocus(role: "AXTextField", value: "/tmp/mw/finder-test/inner", inSheet: true)
    func may(_ a: Action, _ f: ScopeFocus, _ folder: String?) -> Bool { scope.mayType(app: "Finder", a, focus: f, folder: folder, owned: []) }
    for a in [keys("cmd", "shift", "n"), keys("return"), .type("alpha"), keys("cmd", "down"), keys("delete")] {
        #expect(may(a, list, "/private/tmp/mw/finder-test/") && !may(a, list, "/Users/me/Downloads/") && !may(a, list, nil), "\(a)")
    }
    #expect(may(keys("cmd", "shift", "g"), list, "/Users/me/Downloads/") && may(keys("cmd", "n"), list, nil))
    #expect(!may(keys("cmd", "z"), list, "/tmp/mw/finder-test"))  // could undo the user's own file operation
    #expect(may(.type("/tmp/mw/finder-test/inner"), sheet, "/Users/me/Downloads/") && may(keys("return"), sheet, nil))
    #expect(!may(.type("~/Documents"), sheet, "/tmp/mw/finder-test") && !may(.type("/tmp/mw/finder-test/../.."), sheet, "/tmp/mw/finder-test"))
    #expect(!may(keys("return"), ScopeFocus(role: "AXTextField", value: "/Users/me", inSheet: true), "/tmp/mw/finder-test"))
    func click(_ path: String?) -> Bool {
        scope.mayClick(app: "Finder", role: "AXTextField", name: "x", tags: ScopeTags(url: path.map { URL(fileURLWithPath: $0) }), owned: [])
    }
    #expect(scope.mayClick(app: "Finder", role: "AXTextField", name: "", tags: ScopeTags(editing: true), owned: []))
    #expect(click("/private/tmp/mw/finder-test/alpha") && !click("/Users/me/Downloads/a.pdf") && !click(nil))
    let report = URL(fileURLWithPath: "/private/tmp/mw/finder-test/report.txt")
    let archive = URL(fileURLWithPath: "/tmp/mw/finder-test/archive")
    let outside = URL(fileURLWithPath: "/Users/me/Downloads/a.pdf")
    #expect(scope.mayDrag(app: "Finder", from: report, to: archive, folder: "/private/tmp/mw/finder-test/"))
    #expect(!scope.mayDrag(app: "Finder", from: report, to: outside, folder: "/tmp/mw/finder-test"))
    #expect(!scope.mayDrag(app: "Finder", from: outside, to: archive, folder: "/tmp/mw/finder-test"))
    #expect(!scope.mayDrag(app: "Finder", from: report, to: archive, folder: "/Users/me/Downloads"))
    #expect(!scope.mayDrag(app: "Finder", from: report, to: archive, folder: nil))
    #expect(!scope.mayDrag(app: "Finder", from: report, to: nil, folder: "/tmp/mw/finder-test"))
    #expect(!scope.mayDrag(app: "Safari", from: report, to: archive, folder: "/tmp/mw/finder-test"))
    // A selection drag from empty space among the files to a place in the same window, in a test folder only.
    #expect(scope.mayDrag(app: "Finder", from: nil, to: nil, folder: "/tmp/mw/finder-test", selects: true))
    #expect(scope.mayDrag(app: "Finder", from: nil, to: report, folder: "/tmp/mw/finder-test/alpha", selects: true))
    #expect(!scope.mayDrag(app: "Finder", from: nil, to: nil, folder: "/Users/me/Downloads", selects: true))
    #expect(!scope.mayDrag(app: "Finder", from: nil, to: nil, folder: nil, selects: true))
    #expect(!scope.mayDrag(app: "Finder", from: nil, to: nil, folder: "/tmp/mw/finder-test"))  // ends outside that window
    #expect(!scope.mayDrag(app: "Finder", from: report, to: outside, folder: "/tmp/mw/finder-test"))  // from a file, not to a test one
    #expect(!scope.mayDrag(app: "Safari", from: nil, to: nil, folder: "/tmp/mw/finder-test", selects: true))
}

@Test func dragsStayInsideTestPages() {
    let board = URL(string: "file:///tmp/mw/safari-test/board.html")!
    let other = URL(string: "file:///private/tmp/mw/safari-test/dots.html")!
    let web = URL(string: "https://example.com/board.html")!
    #expect(scope.mayDrag(app: "Google Chrome", from: board, to: board, folder: nil))
    #expect(scope.mayDrag(app: "Safari", from: board, to: other, folder: nil))
    #expect(!scope.mayDrag(app: "Google Chrome", from: board, to: nil, folder: nil))
    #expect(!scope.mayDrag(app: "Google Chrome", from: nil, to: board, folder: nil))
    #expect(!scope.mayDrag(app: "Google Chrome", from: board, to: web, folder: nil))
    #expect(!scope.mayDrag(app: "Google Chrome", from: URL(fileURLWithPath: "/tmp/mw/finder-test/report.txt"), to: board, folder: nil))
    #expect(!scope.mayDrag(app: "Notes", from: board, to: board, folder: nil))
}

@Test func notesTouchesOnlyTheAgentsNotes() {
    func focus(_ id: String?, role: String = "AXTextArea", value: String = "text") -> ScopeFocus { ScopeFocus(role: role, tags: ScopeTags(note: id), value: value) }
    func may(_ a: Action, _ f: ScopeFocus) -> Bool { scope.mayType(app: "Notes", a, focus: f, folder: nil, owned: [mine]) }
    for a in [Action.type("moonwalk test"), keys("return"), keys("delete"), keys("cmd", "a"), keys("cmd", "z"), keys("x")] {
        #expect(may(a, focus(mine)) && !may(a, focus(users)) && !may(a, focus(nil, role: "AXTable")) && !may(a, focus(mine, role: "AXTable")), "\(a)")
    }
    #expect(may(keys("cmd", "n"), focus(users)))
    func click(_ role: String, _ name: String, _ note: String?) -> Bool { scope.mayClick(app: "Notes", role: role, name: name, tags: ScopeTags(note: note), owned: [mine]) }
    #expect(click("AXButton", "New Note", nil) && click("AXTextArea", "", mine))
    #expect(!click("AXTextArea", "", users) && !click("AXStaticText", "Groceries", users) && !click("AXButton", "Share", nil) && !click("AXButton", "Delete", nil))
    #expect(scope.mayRead(app: "Notes", focus: focus(mine), folder: nil, owned: [mine]) && !scope.mayRead(app: "Notes", focus: focus(users), folder: nil, owned: [mine]))
    #expect(noteID("ICMNoteListCell, Note[id=9B1B-7195], x") == "9B1B-7195" && noteID("Note Body Scroll View") == nil)
}

@Test func onlyTheNewEmptyNoteIsClaimed() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "moonwalk-scope-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    func note(_ id: String, _ value: String = "") -> ScopeFocus { ScopeFocus(role: "AXTextArea", tags: ScopeTags(note: id), value: value) }
    let g = ScopeGuard(dir: dir.path)
    g.claim(note("empty-user-note"))  // nothing was created yet
    g.willCreateNote(existing: ["old"])
    g.claim(note("old")); g.claim(note("other", "has text"))
    #expect(g.owned.isEmpty)
    g.claim(note("new"))
    g.claim(note("second"))  // one note per creation
    #expect(g.owned == ["new"] && ScopeGuard(dir: dir.path).owned == ["new"])
    // Notes added to notes-owned on disk by a fixture mid-session are picked up too.
    try "new\nfixture-note\n".write(to: dir.appending(path: "notes-owned"), atomically: true, encoding: .utf8)
    #expect(g.owned == ["new", "fixture-note"])
}

@Test func appKeysAreAllowedOnlyInTheirApp() {
    func may(_ app: String?, _ k: String...) -> Bool {
        let json = String(decoding: try! JSONSerialization.data(withJSONObject: ["id": "c1", "action": "key", "keys": k]), as: UTF8.self)
        guard case .key(let code, let flags) = try! parse(json) else { return false }
        return keyAllowed(code: code, flags: flags, symbolic: [], app: app)
    }
    #expect(may("Safari", "cmd", "l") && may("Safari", "cmd", "t") && may("Finder", "cmd", "shift", "n") && may("Finder", "cmd", "shift", "g"))
    for app in ["TextEdit", "Notes", "Finder", nil] { #expect(!may(app, "cmd", "l") && !may(app, "cmd", "t")) }
    #expect(!may("Safari", "cmd", "shift", "n") && !may("Finder", "cmd", "delete") && !may("Finder", "cmd", "shift", "delete") && !may("Safari", "cmd", "w") && !may("Notes", "cmd", "delete"))
}

@Test func chromeActsOnlyOnTestPages() {
    func click(_ role: String, _ name: String, _ tags: ScopeTags = ScopeTags()) -> Bool {
        scope.mayClick(app: "Google Chrome", role: role, name: name, tags: tags, owned: [])
    }
    #expect(click("AXTextField", Scope.chromeAddress) && click("AXTextField", "Find") && click("AXButton", "New Tab") && click("AXButton", "Back"))
    #expect(click("AXLink", "x", ScopeTags(url: URL(string: "file:///tmp/mw/safari-test/second.html"), page: testPage)))
    #expect(!click("AXLink", "x", ScopeTags(url: URL(string: "https://example.com"), page: testPage)))
    #expect(!click("AXButton", "Bookmark this tab") && !click("AXRadioButton", "Inbox (3)") && !click("AXButton", "x", ScopeTags(page: URL(string: "https://mail.example.com"))))
    func may(_ a: Action, _ f: ScopeFocus) -> Bool { scope.mayType(app: "Google Chrome", a, focus: f, folder: nil, owned: []) }
    let bar = { (v: String) in ScopeFocus(role: "AXTextField", name: Scope.chromeAddress, value: v) }
    #expect(may(.type("file:///tmp/mw/safari-test/form.html\n"), bar("")) && may(keys("cmd", "t"), ScopeFocus()))
    #expect(!may(.type("weather\n"), bar("")) && !may(keys("return"), bar("https://example.com")))
    // The find bar is outside the page; the guard gives it the page of its window.
    #expect(may(.type("kiwi"), ScopeFocus(role: "AXTextField", name: "Find", tags: ScopeTags(page: testPage))))
    #expect(!may(.type("kiwi"), ScopeFocus(role: "AXTextField", name: "Find", tags: ScopeTags(page: URL(string: "https://example.com")))))
    #expect(scope.mayRead(app: "Google Chrome", focus: bar("file:///tmp/mw/safari-test/form.html"), folder: nil, owned: []))
    #expect(!scope.mayRead(app: "Google Chrome", focus: bar("https://mail.example.com/inbox"), folder: nil, owned: []))
}

@Test func mailWritesOnlyInComposeAndNeverSends() {
    let compose = ScopeTags(compose: true)
    func click(_ role: String, _ name: String, _ tags: ScopeTags) -> Bool { scope.mayClick(app: "Mail", role: role, name: name, tags: tags, owned: []) }
    #expect(click("AXTextField", "To:", compose) && click("AXTextField", "Subject:", compose))
    #expect(!click("AXButton", "Send", compose) && !click("AXButton", "Send Message", compose))
    #expect(!click("AXRow", "Your bank statement", ScopeTags()) && !click("AXButton", "Reply", ScopeTags()))
    func may(_ a: Action, _ composing: Bool) -> Bool {
        scope.mayType(app: "Mail", a, focus: ScopeFocus(role: "AXTextField", tags: ScopeTags(compose: composing)), folder: nil, owned: [])
    }
    #expect(may(keys("cmd", "n"), false) && may(.type("hello"), true) && may(keys("cmd", "s"), true))
    #expect(!may(keys("cmd", "shift", "d"), true) && !may(.type("hello"), false) && !may(keys("delete"), false))
    #expect(!scope.mayRead(app: "Mail", focus: ScopeFocus(role: "AXTextArea"), folder: nil, owned: []))
}

@Test func systemSettingsIsReadOnly() {
    func click(_ role: String, _ name: String, _ ident: String = "") -> Bool {
        scope.mayClick(app: "System Settings", role: role, name: name, tags: ScopeTags(ident: ident), owned: [])
    }
    #expect(click("AXButton", "Appearance", "com.apple.settings.appearance") && click("AXButton", "", "chevron.backward"))
    #expect(click("AXButton", "Apple Account", "com.apple.systempreferences.AppleIDSettings*AppleIDSettings") && click("AXTextField", "Search"))
    #expect(!click("AXButton", "iCloud", "com.apple.settings.followUpItem.FOLLOWUP_SINGLE_ACTION_x"))
    #expect(!click("AXCheckBox", "") && !click("AXButton", "Remove") && !click("AXRadioButton", "Dark") && !click("AXPopUpButton", "Position on screen"))
    func may(_ a: Action, _ subrole: String) -> Bool {
        scope.mayType(app: "System Settings", a, focus: ScopeFocus(role: "AXTextField", subrole: subrole), folder: nil, owned: [])
    }
    #expect(may(.type("dock"), "AXSearchField") && may(keys("escape"), ""))
    #expect(!may(.type("My Mac"), "") && !may(keys("space"), ""))
}

@Test func readsChromeProfileFromProcessArguments() throws {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/bash")
    p.arguments = ["-c", "sleep 5; :", "sh", "--no-first-run", "--user-data-dir=/tmp/mw/general/chrome"]
    try p.run()
    defer { p.terminate() }
    #expect(chromeProfile(p.processIdentifier) == "/tmp/mw/general/chrome")
    #expect(chromeProfile(getpid()) == nil)
}

private let web = Scope(dir: "/tmp/mw", hosts: ["127.0.0.1", "en.wikipedia.org"])

@Test func testHostsAllowOnlyExactNames() {
    for u in ["http://127.0.0.1:48920/slow", "https://en.wikipedia.org/wiki/Ada_Lovelace", "HTTPS://EN.Wikipedia.org/"] {
        #expect(web.page(URL(string: u)), "\(u)")
        #expect(!scope.page(URL(string: u)), "without the option: \(u)")
    }
    for u in ["https://example.com/", "https://wikipedia.org/", "https://m.en.wikipedia.org/", "https://en.wikipedia.org.evil.com/",
              "https://en-wikipedia.org/", "https://en.wikipediа.org/", "https://en.wikipedia.org./", "https://evil.com/en.wikipedia.org",
              "https://en.wikipedia.org@evil.com/", "https://evil.com\\@en.wikipedia.org/", "https://me@en.wikipedia.org/",
              "ftp://en.wikipedia.org/", "javascript://en.wikipedia.org/", "file://en.wikipedia.org/tmp/mw/safari-test/a.html"] {
        #expect(!web.page(URL(string: u)), "\(u)")
        #expect(!web.address(u), "\(u)")
    }
    #expect(web.page(testPage) && web.address("file:///tmp/mw/safari-test/index.html"))
}

@Test func testHostsInTheAddressField() {
    // Chrome shows a loaded page's address without its scheme.
    for a in ["https://en.wikipedia.org/wiki/Kiwi\n", "en.wikipedia.org/wiki/Kiwi", "127.0.0.1:48920/slow"] {
        #expect(web.address(a), "\(a)")
        #expect(!scope.address(a), "without the option: \(a)")
    }
    for a in ["kiwi", "en.wikipedia.org kiwi", "wikipedia.org", "evil.com\\@en.wikipedia.org", "evil.com/?q=en.wikipedia.org", ""] {
        #expect(!web.address(a), "\(a)")
    }
}

@Test func aRedirectToAnotherHostStopsEverything() {
    let away = URL(string: "https://example.com/landing")!, ours = URL(string: "https://en.wikipedia.org/")!
    let there = ScopeTags(page: away)
    #expect(!web.mayClick(app: "Google Chrome", role: "AXButton", name: "OK", tags: there, owned: []))
    #expect(!web.mayType(app: "Google Chrome", .type("hi"), focus: ScopeFocus(role: "AXTextField", name: "q", tags: there), folder: nil, owned: []))
    #expect(!web.mayRead(app: "Google Chrome", focus: ScopeFocus(role: "AXWebArea", tags: there), folder: nil, owned: []))
    #expect(!web.mayDrag(app: "Google Chrome", from: ours, to: away, folder: nil))
    #expect(!web.mayClick(app: "Google Chrome", role: "AXLink", name: "x", tags: ScopeTags(url: away, page: ours), owned: []))
    #expect(web.mayClick(app: "Google Chrome", role: "AXLink", name: "x", tags: ScopeTags(url: URL(string: "https://en.wikipedia.org/wiki/Kiwi"), page: ours), owned: []))
}

@Test func testHostsCountOnlyInTheTestProfile() throws {
    func chrome(_ profile: String) throws -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", "sleep 5; :", "sh", "--user-data-dir=\(profile)"]
        try p.run()
        return p
    }
    let test = try chrome("/tmp/mw/general/chrome"), users = try chrome("/Users/me/Chrome")
    defer { test.terminate(); users.terminate() }
    let g = ScopeGuard(dir: "/tmp/mw/general", hosts: ["en.wikipedia.org"])
    let link = AXNode(role: "AXButton", name: "x", frame: .zero, enabled: true, tags: ScopeTags(page: URL(string: "https://en.wikipedia.org/")))
    #expect(g.mayReport(link, app: "Google Chrome", pid: test.processIdentifier))
    #expect(!g.mayReport(link, app: "Google Chrome", pid: users.processIdentifier))
    #expect(!g.mayReport(link, app: "Safari", pid: test.processIdentifier))
    let app = FocusedApp(pid: test.processIdentifier, name: "Google Chrome"), other = FocusedApp(pid: users.processIdentifier, name: "Google Chrome")
    let good = URL(string: "https://en.wikipedia.org/")!
    #expect(g.mayOpen(good, in: nil, front: app) && g.mayOpen(good, in: "Google Chrome", front: app))
    #expect(!g.mayOpen(good, in: "Safari", front: app) && !g.mayOpen(good, in: nil, front: other))
    #expect(!g.mayOpen(URL(string: "https://example.com/")!, in: nil, front: app) && !g.mayOpen(testPage, in: nil, front: app))
    #expect(!ScopeGuard(dir: "/tmp/mw/general").mayOpen(good, in: nil, front: app))
}

@Test func testHostListTakesPlainNamesOnly() {
    #expect(ScopeGuard.hostList("127.0.0.1, EN.wikipedia.org") == ["127.0.0.1", "en.wikipedia.org"])
    for s in ["", "*.wikipedia.org", ".wikipedia.org", "https://en.wikipedia.org", "en.wikipedia.org/wiki", "127.0.0.1:80", "a.com,*", "a.com,,"] {
        #expect(ScopeGuard.hostList(s) == nil, "\(s)")
    }
}

@Test func nothingIsDoneOrWatchedInAChromeWithoutTheTestProfile() throws {
    func chrome(_ profile: String) throws -> Process {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", "sleep 5; :", "sh", "--user-data-dir=\(profile)"]
        try p.run()
        return p
    }
    let test = try chrome("/tmp/mw/general/chrome"), users = try chrome("/Users/me/Chrome")
    defer { test.terminate(); users.terminate() }
    usleep(100_000)  // the arguments are readable once bash runs
    let g = ScopeGuard(dir: "/tmp/mw/general")
    let mine = FocusedApp(pid: test.processIdentifier, name: "Google Chrome"), theirs = FocusedApp(pid: users.processIdentifier, name: "Google Chrome")
    let p = CGPoint(x: 10, y: 10)
    let steps: [Action] = [.key(keyCodes["t"]!, .maskCommand), .type("example.com"), .click(p, .left, count: 1), .scroll(p, dx: 0, dy: -3),
                           .drag(from: p, to: p), .zoom(.in, nil), .clipboardPaste("x"), .shortcut(.newTab), .shortcut(.addressBar),
                           .find("x"), .screenshot(scope: .screen, save: false), .move(p), .drawPath([p, p]),
                           .moveWindow(app: nil, title: nil, display: "main", position: nil), .openURL(URL(string: "file:///tmp/mw/general/pages/a.html")!, app: nil)]
    for s in steps { #expect(g.refuse(s, app: theirs, target: nil) == "outside_test_scope", "\(s)") }
    g.runningChromes = { [test.processIdentifier, users.processIdentifier] }
    for s in [Action.wait(ms: 100), .switchScreen("main")] { #expect(g.refuse(s, app: theirs, target: nil) == nil, "\(s)") }
    #expect(g.refuse(.openApp("Google Chrome"), app: theirs, target: nil) == "outside_test_scope", "the user's Chrome would come forward too")
    #expect(g.foreignChrome(theirs) && !g.foreignChrome(mine) && !g.foreignChrome(FocusedApp(pid: users.processIdentifier, name: "Safari")))
    #expect(g.refuse(.scroll(p, dx: 0, dy: -3), app: mine, target: nil) == nil)
}

@Test func windowsAndAppsOutsideTheTestScopeAreNeitherMovedNorOpened() throws {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/bash")
    p.arguments = ["-c", "sleep 5; :", "sh", "--user-data-dir=/tmp/mw/general/chrome"]
    try p.run()
    defer { p.terminate() }
    usleep(100_000)
    let g = ScopeGuard(dir: "/tmp/mw/general")
    let test = p.processIdentifier, users = pid_t(1)  // launchd, whose arguments hold no test profile
    let other = FocusedApp(pid: 1, name: "TextEdit"), front = FocusedApp(pid: test, name: "Google Chrome")
    func chrome(_ a: Action, _ app: FocusedApp) -> String? { g.refuse(a, app: app, target: nil) }
    // Only the test's Chrome runs: its windows may be moved and it may be brought forward.
    g.runningChromes = { [test] }
    #expect(chrome(.moveWindow(app: "Google Chrome", title: nil, display: "main", position: nil), other) == nil)
    #expect(chrome(.moveWindow(app: nil, title: nil, display: "main", position: nil), front) == nil)
    #expect(chrome(.openApp("Google Chrome"), other) == nil)
    // The user's Chrome runs as well: a step on "Google Chrome" can reach its windows, whatever is in front.
    g.runningChromes = { [test, users] }
    for a: Action in [.moveWindow(app: "Google Chrome", title: nil, display: "main", position: nil), .moveWindow(app: "chrome", title: nil, display: "main", position: nil),
                      .openApp("Google Chrome"), .openApp("Chrome")] {
        #expect(chrome(a, other) == "outside_test_scope", "\(a)")
        #expect(chrome(a, front) == "outside_test_scope", "\(a)")
    }
    // The other apps the scope covers hold the user's own windows.
    for a: Action in [.openApp("Finder"), .openApp("Safari"), .openApp("Mail"), .openApp("Notes"), .openApp("System Settings"),
                      .moveWindow(app: "Finder", title: nil, display: "main", position: nil), .moveWindow(app: "Safari", title: "x", display: "main", position: nil)] {
        #expect(chrome(a, other) == "outside_test_scope", "\(a)")
    }
    // Keys that switch apps, windows or Spaces, or hide or quit the user's apps.
    let key = { (k: String, f: CGEventFlags) in Action.key(keyCodes[k]!, f) }
    for a in [key("tab", .maskCommand), key("`", .maskCommand), key("h", [.maskCommand, .maskAlternate]), key("escape", [.maskCommand, .maskAlternate]),
              key("left", .maskControl), key("up", .maskControl)] {
        #expect(chrome(a, front) == "outside_test_scope", "\(a)")
        #expect(chrome(a, other) == "outside_test_scope", "\(a)")
    }
    #expect(chrome(key("q", .maskCommand), front) == "outside_test_scope" && chrome(key("q", .maskCommand), FocusedApp(pid: 1, name: "Finder")) == "outside_test_scope")
    #expect(chrome(key("q", .maskCommand), other) == nil, "the tester's own app")
    #expect(chrome(key("left", []), front) == nil && chrome(key("a", .maskCommand), other) == nil, "ordinary keys stay with the rest of the rules")
    // Apps the tester gave with --allow-apps are their own.
    #expect(chrome(.openApp("ClickBoard"), other) == nil)
    #expect(chrome(.moveWindow(app: "ClickBoard", title: nil, display: "main", position: nil), other) == nil)
}

@Test func openAppUnderTheTestScopeNeverBringsTheUsersChrome() {
    // No Chrome runs with a profile in this folder, however many others do: refused, none is brought to the front.
    let g = ScopeGuard(dir: "/tmp/mw/no-such-test-\(UUID().uuidString)")
    let chrome = InstalledApp(url: URL(fileURLWithPath: "/Applications/Google Chrome.app"), bundleID: "com.google.Chrome")
    #expect(g.launch(chrome) == "no Chrome with the test profile is running")
}


@Test func aWindowIsMovedInTheFrontAppWhenItHasTheAskedName() {
    let running: [(pid: pid_t, name: String)] = [(11, "Google Chrome"), (22, "Google Chrome"), (33, "TextEdit")]
    #expect(appPid("Google Chrome", front: FocusedApp(pid: 22, name: "Google Chrome"), running: running) == 22, "the front one, not the older")
    #expect(appPid("Chrome", front: FocusedApp(pid: 22, name: "Google Chrome"), running: running) == 22)
    #expect(appPid("Google Chrome", front: FocusedApp(pid: 33, name: "TextEdit"), running: running) == 11)
    #expect(appPid("Notes", front: nil, running: running) == nil)
}
