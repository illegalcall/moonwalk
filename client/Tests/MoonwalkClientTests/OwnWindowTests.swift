import AppKit
import ApplicationServices
import Carbon.HIToolbox
import Testing
@testable import MoonwalkClient

@Test func picturesShowThisAppsWindowsButNotItsFloatingParts() {
    #expect(ownWindowShown(layer: 0, height: 600) && ownWindowShown(layer: 8, height: 200) && ownWindowShown(layer: 101, height: 300))
    #expect(ownWindowShown(layer: 25, height: 24))  // the menu bar item
    #expect(!ownWindowShown(layer: 3, height: 44) && !ownWindowShown(layer: 25, height: 1440) && !ownWindowShown(layer: 26, height: 24)
            && !ownWindowShown(layer: 1000, height: 64))  // mic button and bubbles, drawings, their close buttons, the drop tile
    func w(_ pid: Int32, _ n: Int, layer: Int, height: Double) -> [String: Any] {
        [kCGWindowOwnerPID as String: Int(pid), kCGWindowNumber as String: n, kCGWindowLayer as String: layer,
         kCGWindowBounds as String: ["X": 0, "Y": 0, "Width": 400, "Height": height]]
    }
    let me = getpid()
    let list = [w(me, 1, layer: 0, height: 600), w(me, 2, layer: 3, height: 44), w(me, 3, layer: 101, height: 300), w(me + 1, 4, layer: 0, height: 600)]
    #expect(ownShownWindows(list) == [1, 3])
}

@Test func onMainRunsThereAndGivesUpWhenTheMainThreadIsBusy() async {
    // It runs on the main thread or not at all; other tests may keep the main thread busy meanwhile.
    let there = await withCheckedContinuation { c in DispatchQueue.global().async { c.resume(returning: onMain(timeout: 1) { Thread.isMainThread }) } }
    #expect(there != false)
    #expect(onMain { 7 } == 7 || !Thread.isMainThread)
    DispatchQueue.main.async { usleep(250_000) }
    let busy: Int? = await withCheckedContinuation { c in DispatchQueue.global().async { c.resume(returning: onMain(timeout: 0.05) { 1 }) } }
    #expect(busy == nil)
    #expect(isOwn(AXUIElementCreateApplication(getpid())) && !isOwn(AXUIElementCreateApplication(1)))
}

@Test func questionsAboutThisAppsWindowsAreAnsweredOnTheMainThread() async {
    @Sendable func ask(own: Bool) async -> (AXError, Bool?) {
        await withCheckedContinuation { c in
            DispatchQueue.global().async {
                var main: Bool?
                let result = answer(own: own, &main) { $0.pointee = Thread.isMainThread; return .success }
                c.resume(returning: (result, main))
            }
        }
    }
    let own = await ask(own: true)
    #expect(own == (.success, true) || own == (.cannotComplete, nil))  // other tests may keep the main thread busy
    DispatchQueue.main.async { usleep(600_000) }
    #expect(await ask(own: true) == (.cannotComplete, nil), "a busy main thread is not waited for")
    // Another app's answer comes on the calling thread, while the main thread is still busy.
    #expect(await ask(own: false) == (.success, false))
    let there = await MainActor.run { () -> AXError in
        var v: Int?
        return answer(own: true, &v) { $0.pointee = 1; return .success }
    }
    #expect(there == .success, "from the main thread it does not wait for itself")
}

@Test func onlyAPointOnThisAppsWindowAsksTheMainThread() {
    let display = CGRect(x: 0, y: 0, width: 2560, height: 1440)
    func w(_ pid: Int32, _ layer: Int, _ r: CGRect) -> [String: Any] {
        [kCGWindowOwnerPID as String: Int(pid), kCGWindowLayer as String: layer, kCGWindowBounds as String: r.dictionaryRepresentation]
    }
    let me = getpid(), page = CGRect(x: 100, y: 100, width: 800, height: 600)
    let others = [w(me, 25, display), w(me + 1, 0, page), w(me, 0, CGRect(x: 1500, y: 100, width: 300, height: 300))]
    #expect(!ownWindowListed(others, at: CGPoint(x: 200, y: 200), displays: [display]))
    #expect(ownWindowListed(others, at: CGPoint(x: 1600, y: 200), displays: [display]))
    #expect(ownWindowListed([w(me, 0, display)], at: CGPoint(x: 200, y: 200), displays: [display]), "its window in full screen")
}

/// macOS answers an accessibility question about this app's own window on the thread that asks (see `answer`).
@Test func everyAccessibilityCallGoesThroughTheWrappers() throws {
    let dir = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../Sources").standardized
    let files = try #require(FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)).compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
    let wrappers = try String(contentsOf: #require(files.first { $0.lastPathComponent == "Outside.swift" }), encoding: .utf8)
    // These ask no window anything.
    let harmless: Set = ["AXUIElementCreateApplication", "AXUIElementCreateSystemWide", "AXUIElementGetPid", "AXUIElementGetTypeID", "AXUIElementSetMessagingTimeout"]
    var calls = 0
    for f in files where f.lastPathComponent != "Outside.swift" {
        let text = try String(contentsOf: f, encoding: .utf8)
        #expect(!text.contains("ApplicationServices.AX") && !text.contains("HIServices.AX"), "\(f.lastPathComponent)")
        for m in text.matches(of: /\b(AXUIElement\w+)\(/) where !harmless.contains(String(m.1)) {
            calls += 1
            #expect(wrappers.contains("func \(m.1)("), "\(m.1) in \(f.lastPathComponent) needs a wrapper in Outside.swift")
        }
    }
    #expect(calls > 10)
}

@Test func keysInTheMenusAreAllowedButNotTheOnesThatEndTheSession() {
    let cmdShift: CGEventFlags = [.maskCommand, .maskShift]
    #expect(!keyAllowed(code: CGKeyCode(kVK_ANSI_A), flags: cmdShift, symbolic: []))
    #expect(keyAllowed(code: CGKeyCode(kVK_ANSI_A), flags: cmdShift, symbolic: [], menus: [["shift", "cmd", "a"]]))
    // Log out and lock stay refused although a menu lists them; a macOS shortcut stays refused too.
    #expect(!keyAllowed(code: CGKeyCode(kVK_ANSI_Q), flags: cmdShift, symbolic: [], menus: [["shift", "cmd", "q"]]))
    #expect(!keyAllowed(code: CGKeyCode(kVK_ANSI_Q), flags: [.maskCommand, .maskControl], symbolic: [], menus: [["ctrl", "cmd", "q"]]))
    #expect(!keyAllowed(code: CGKeyCode(kVK_ANSI_3), flags: cmdShift, symbolic: [["shift", "cmd", "3"]], menus: [["shift", "cmd", "3"]]))
    #expect(menuItemKeys(char: "A", virtualKey: nil, modifiers: 1) == ["shift", "cmd", "a"])
    #expect(menuItemKeys(char: ",", virtualKey: nil, modifiers: 0) == ["cmd", ","])
    #expect(menuItemKeys(char: nil, virtualKey: kVK_Delete, modifiers: 6) == ["ctrl", "alt", "cmd", "delete"])
    #expect(menuItemKeys(char: "x", virtualKey: nil, modifiers: 8) == ["x"] && menuItemKeys(char: nil, virtualKey: nil, modifiers: 0) == nil)
}

@MainActor @Test func thisAppsMenuItemsAreFoundByTheirKeys() {
    let menu = NSMenu(), app = NSMenu(), item = NSMenuItem()
    let usage = NSMenuItem(title: agentsAndUsageTitle, action: nil, keyEquivalent: "a")
    usage.keyEquivalentModifierMask = [.command, .shift]
    app.addItem(usage)
    app.addItem(NSMenuItem(title: "Settings…", action: nil, keyEquivalent: ","))
    app.addItem(NSMenuItem(title: "Redo", action: nil, keyEquivalent: "Z"))  // shift from the capital letter
    item.submenu = app
    menu.addItem(item)
    let items = ownMenuItems(menu)
    #expect(items[["shift", "cmd", "a"]]?.title == "Agents & Usage…")
    #expect(items[["cmd", ","]]?.title == "Settings…" && items[["shift", "cmd", "z"]]?.title == "Redo")
}

@Test func onlyKeysThatLoseWorkAreRefusedForTheUser() {
    let s = testSession()
    func detail(_ keys: String) -> String? {
        receive(s, #"{"type":"computer.commands","commands":[{"id":"c","action":"key","keys":\#(keys)}]}"#)
        return sent(s).last?["detail"] as? String
    }
    for keys in [#"["cmd","`"]"#, #"["cmd","s"]"#, #"["cmd","option","f"]"#, #"["ctrl","c"]"#, #"["f2"]"#, #"["cmd","space"]"#, #"["cmd","tab"]"#,
                 #"["ctrl","up"]"#, #"["f11"]"#, #"["cmd","shift","3"]"#, #"["ctrl","cmd","q"]"#, #"["cmd","option","escape"]"#] {
        #expect(detail(keys) != "key_not_allowed", "\(keys)")
    }
    for keys in [#"["cmd","shift","q"]"#, #"["cmd","option","shift","q"]"#, #"["cmd","option","shift","escape"]"#,
                 #"["cmd","option","shift","delete"]"#, #"["fn","cmd","shift","q"]"#] {
        #expect(detail(keys) == "key_not_allowed", "\(keys)")
    }
}

@Test func macOSShortcutsAreReadOnlyForKeysThatCanBeOne() {
    let s = testSession(), reads = Log<Int>()
    s.strictKeys = true
    s.systemHotkeys = { reads.add(1); return [["space"]] }
    receive(s, #"{"type":"computer.commands","commands":[{"id":"c1","action":"key","keys":["right"]}]}"#)
    #expect(reads.all.isEmpty && sent(s).last?["detail"] as? String != "key_not_allowed")
    receive(s, #"{"type":"computer.commands","commands":[{"id":"c2","action":"key","keys":["space"]}]}"#)
    #expect(!reads.all.isEmpty && sent(s).last?["detail"] as? String == "key_not_allowed")
}

@Test func keysMeantForAnotherAppNeverActOnMoonwalk() {
    let s = testSession(), ran = Log<String>()
    func item(_ title: String, page: Bool = false, quits: Bool = false) -> OwnMenuItem {
        OwnMenuItem(title: title, opensPage: page, quits: quits) { ran.add(title) }
    }
    let mine = [["shift", "cmd", "a"]: item(agentsAndUsageTitle, page: true), ["cmd", ","]: item("Settings…"),
                ["cmd", "w"]: item("Close"), ["cmd", "q"]: item("Quit moonwalk", quits: true)]
    s.ownMenu = { mine }
    // The front app's menus could not be read: the keys go to it and nothing of moonwalk's runs, not even its page.
    s.frontMenus = { _ in MenuShortcuts(keys: [], complete: false) }
    for keys in [#"["cmd","q"]"#, #"["cmd","w"]"#, #"["cmd",","]"#, #"["cmd","shift","a"]"#] {
        receive(s, #"{"type":"computer.commands","commands":[{"id":"k","action":"key","keys":\#(keys)}]}"#)
        #expect(ran.all.isEmpty && sent(s).last?["detail"] as? String != "key_not_allowed", "\(keys)")
    }
    // Read whole and without the keys: only the item that opens a moonwalk page runs.
    s.frontMenus = { _ in MenuShortcuts(keys: [], complete: true) }
    for keys in [#"["cmd","q"]"#, #"["cmd","w"]"#, #"["cmd",","]"#] {
        receive(s, #"{"type":"computer.commands","commands":[{"id":"k","action":"key","keys":\#(keys)}]}"#)
        #expect(ran.all.isEmpty && sent(s).last?["detail"] as? String != "key_not_allowed", "\(keys)")
    }
    receive(s, #"{"type":"computer.commands","commands":[{"id":"page","action":"key","keys":["cmd","shift","a"]}]}"#)
    #expect(ran.all == [agentsAndUsageTitle])
    #expect(sent(s).last?["id"] as? String == "page" && sent(s).last?["ok"] as? Bool == true)
}

@MainActor @Test func thisAppsPageAndQuitItemsAreMarkedWhereTheMenuIsBuilt() {
    let menu = NSMenu(), app = NSMenu(), top = NSMenuItem()
    let usage = NSMenuItem(title: agentsAndUsageTitle, action: nil, keyEquivalent: "a")
    (usage.keyEquivalentModifierMask, usage.identifier) = ([.command, .shift], opensOwnPage)
    app.addItem(usage)
    app.addItem(NSMenuItem(title: "Quit moonwalk", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    app.addItem(NSMenuItem(title: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
    top.submenu = app
    menu.addItem(top)
    let items = ownMenuItems(menu)
    #expect(items[["shift", "cmd", "a"]]?.identifier == opensOwnPage)
    #expect(items[["cmd", "q"]]?.action == #selector(NSApplication.terminate(_:)) && items[["cmd", "w"]]?.identifier != opensOwnPage)
}

/// Reads the menus of the Finder.
@Test(.enabled(if: screenTests)) func aMenuReadingThatRunsOutOfTimeIsIncompleteAndNotKept() throws {
    let finder = try #require(NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == "com.apple.finder" }?.processIdentifier)
    var t = 1000.0
    let slow = menuShortcuts(finder, budget: 0.3, now: { t += 0.2; return t })
    #expect(!slow.complete)
    #expect(!menuShortcuts(-1).complete)  // no such app: no menu bar to read
    let read = menuShortcuts(finder)
    #expect(read.complete && read.keys.contains(["cmd", "c"]))
}
