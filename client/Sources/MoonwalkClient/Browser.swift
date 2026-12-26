import AppKit
import ApplicationServices
import Foundation

/// Shortcuts a command can ask for by name. Their keys are outside the `key` allowlist, so each has its own rule here.
public enum Shortcut: String, CaseIterable, Sendable {
    case newTab = "new_tab", closeTab = "close_tab", reopenTab = "reopen_tab", nextTab = "next_tab", previousTab = "previous_tab"
    case reload, back, forward, addressBar = "address_bar"
    case save, undo, redo, copy, paste, selectAll = "select_all"

    var keys: (key: String, flags: CGEventFlags) {
        switch self {
        case .newTab: ("t", .maskCommand)
        case .closeTab: ("w", .maskCommand)
        case .reopenTab: ("t", [.maskCommand, .maskShift])
        case .nextTab: ("tab", .maskControl)
        case .previousTab: ("tab", [.maskControl, .maskShift])
        case .reload: ("r", .maskCommand)
        case .back: ("[", .maskCommand)
        case .forward: ("]", .maskCommand)
        case .addressBar: ("l", .maskCommand)
        case .save: ("s", .maskCommand)
        case .undo: ("z", .maskCommand)
        case .redo: ("z", [.maskCommand, .maskShift])
        case .copy: ("c", .maskCommand)
        case .paste: ("v", .maskCommand)
        case .selectAll: ("a", .maskCommand)
        }
    }

    /// Whether it means the same in the app `bundleID`: cmd+w ends a shell in a terminal, cmd+r runs in Xcode.
    func works(in bundleID: String) -> Bool {
        switch self {
        case .save, .undo, .redo, .copy, .paste, .selectAll, .newTab, .nextTab, .previousTab, .back, .forward: true
        case .closeTab:
            !terminals.contains(bundleID) && (browsers.contains(bundleID) || bundleID == "com.apple.finder" || electronApp(bundleID))
        case .reopenTab, .reload, .addressBar: browsers.contains(bundleID)
        }
    }
}

/// Terminals, where cmd+w ends a shell. Hyper is an Electron app.
let terminals: Set<String> = [
    "com.apple.Terminal", "com.googlecode.iterm2", "dev.warp.Warp-Stable", "co.zeit.hyper", "net.kovidgoyal.kitty",
    "org.alacritty", "com.github.wez.wezterm", "com.mitchellh.ghostty",
]

/// Whether the installed app `bundleID` embeds Electron or Chromium.
func electronApp(_ bundleID: String) -> Bool {
    NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID).map(chromiumBased) ?? false
}

let browsers: Set<String> = [
    "com.apple.Safari", "com.apple.SafariTechnologyPreview", "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.dev",
    "com.google.Chrome.canary", "org.chromium.Chromium", "org.mozilla.firefox", "com.brave.Browser", "com.microsoft.edgemac",
    "company.thebrowser.Browser", "company.thebrowser.dia", "com.operasoftware.Opera", "com.vivaldi.Vivaldi", "app.zen-browser.zen",
    "net.imput.helium", "at.studio.AsideBrowser",
]

/// How an action with a result of its own ended.
enum Ended: Equatable, Sendable {
    case ok(String?)
    case failed(String)
}

func bundleID(_ pid: pid_t) -> String? { NSRunningApplication(processIdentifier: pid)?.bundleIdentifier }

private func poll(_ seconds: Double, every us: useconds_t = 15_000, _ done: () -> Bool) -> Bool {
    let end = CACurrentMediaTime() + seconds
    repeat { if done() { return true }; usleep(us) } while CACurrentMediaTime() < end
    return done()
}

func press(_ s: Shortcut) -> Ended {
    let copies = NSPasteboard.general.changeCount
    let (k, flags) = s.keys
    key(keyCodes[k]!, flags)
    guard s == .copy else { return .ok(nil) }
    return poll(0.5) { NSPasteboard.general.changeCount != copies } ? .ok(nil) : .failed("nothing was copied; select something first")
}

/// Opens the app's find field, enters `text` and reads how many matches the app reports.
func find(_ text: String, in app: FocusedApp) -> Ended {
    func field() -> AXUIElement? {
        guard let e = scopeFocusedElement(app), ["AXTextField", "AXSearchField", "AXComboBox", "AXTextArea"].contains(attr(e, kAXRoleAttribute) as? String ?? ""),
              !inWebArea(e) else { return nil }
        return e
    }
    let before = field()
    let shown = before.flatMap(matchCount(near:))
    key(keyCodes["f"]!, .maskCommand)
    // With the field already focused before cmd+f, the same element is the find bar, still open.
    var bar: AXUIElement?
    guard poll(1, { bar = field(); return bar != nil && (before == nil || !CFEqual(bar, before)) }) || bar != nil, let bar else {
        return .failed("no find field opened in \(app.name)")
    }
    key(keyCodes["a"]!, .maskCommand)
    guard type(text, allowed: { field().map { CFEqual($0, bar) } ?? false }) else { return .failed("the find field lost focus") }
    guard poll(1, { axValue(bar)?.caseInsensitiveCompare(text) == .orderedSame }) else {
        return .failed("the find field shows \"\(axValue(bar) ?? "")\"")
    }
    // The count label follows the field a moment later, so take it once it has held for 250 ms.
    var count: Int?, since = CACurrentMediaTime(), start = since
    _ = poll(1.5, every: 30_000) {
        let n = matchCount(near: bar), now = CACurrentMediaTime()
        if n != count { (count, since) = (n, now) }
        return count != nil && now - since >= 0.25 && (count != shown || now - start >= 0.6)
    }
    switch count {
    case 0: return .failed("\"\(text)\" is not on this page")
    case let n?: return .ok("\(n) match\(n == 1 ? "" : "es")")
    case nil: return .ok("searched, match count not shown")
    }
}

/// The menu command with the shortcut cmd+period, Stop in browsers, and the menu it is in.
struct StopCommand: @unchecked Sendable {
    var pid: pid_t
    var menu: AXUIElement?
    var item: AXUIElement?

    init(pid: pid_t) {
        self.pid = pid
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        func children(_ e: AXUIElement) -> [AXUIElement] { attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] }
        guard let bar = attr(app, kAXMenuBarAttribute) else { return }
        for menu in children(bar as! AXUIElement).flatMap(children) {
            // Bookmark and history menus can hold hundreds of items.
            if let item = children(menu).prefix(60).first(where: {
                attr($0, kAXMenuItemCmdCharAttribute) as? String == "." && attr($0, kAXMenuItemCmdModifiersAttribute) as? Int == 0
            }) {
                (self.menu, self.item) = (menu, item)
                return
            }
        }
    }

    var enabled: Bool {
        guard let menu, let item else { return false }
        _ = attr(menu, kAXChildrenAttribute)  // makes the app update its commands
        return attr(item, kAXEnabledAttribute) as? Bool ?? false
    }
}

func inWebArea(_ e: AXUIElement) -> Bool {
    var up: AXUIElement? = e
    for _ in 0..<40 {
        guard let u = up else { return false }
        let role = attr(u, kAXRoleAttribute) as? String
        if role == "AXWebArea" { return true }
        if role == "AXWindow" { return false }
        up = attr(u, kAXParentAttribute).flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
    }
    return false
}

/// Matches in text such as "2/7", "1 of 7", "7 matches", "Not found", nil for any other text.
func matchCount(_ s: String) -> Int? {
    let t = s.lowercased().replacingOccurrences(of: ",", with: "")
    if t.wholeMatch(of: /\s*(not found|no (results|matches)( found)?)\.?\s*/) != nil { return 0 }
    if let m = t.wholeMatch(of: /\s*(?:result\s+)?\d+\s*(?:\/|of)\s*(\d+)(?:\s+match(?:es)?)?\s*/) { return Int(m.1) }
    if let m = t.wholeMatch(of: /\s*(\d+)\s+(?:match(?:es)?|results?|found)(?: found)?\s*/) { return Int(m.1) }
    return nil
}

/// The match count shown within three levels above the find field.
func matchCount(near field: AXUIElement) -> Int? {
    var up = field
    for _ in 0..<3 {
        guard let p = attr(up, kAXParentAttribute), CFGetTypeID(p) == AXUIElementGetTypeID() else { return nil }
        up = p as! AXUIElement
        var stack = [up], visited = 0
        while visited < 80, let e = stack.popLast() {
            visited += 1
            if attr(e, kAXRoleAttribute) as? String == "AXWebArea" { continue }
            for a in [kAXValueAttribute, kAXTitleAttribute, kAXDescriptionAttribute] {
                if let s = attr(e, a) as? String, let n = matchCount(s) { return n }
            }
            stack += (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
        }
    }
    return nil
}

/// Pinch factor of one zoom command. Out to the limit resets: pages do not go below their normal size this way.
public enum Zoom: String, Sendable {
    case `in`, out, reset
    var factor: Double { switch self { case .in: 1.5; case .out: 1 / 1.5; case .reset: 0.05 } }
}

/// Magnification of each event of a pinch by `factor`, eased so it starts and stops slowly. Each event scales by 1 + its value.
func pinch(_ factor: Double, steps n: Int = 14) -> [Double] {
    func ease(_ i: Int) -> Double { let t = Double(i) / Double(n); return t * t * (3 - 2 * t) }
    return (1...n).map { pow(factor, ease($0) - ease($0 - 1)) - 1 }
}

/// A trackpad pinch at `p`. CGEvent has no public API for it: type 29 is a gesture, field 110 its kind (8 is magnify),
/// 113 the magnification and 132 the phase (1 began, 2 changed, 4 ended).
func zoom(_ z: Zoom, at p: CGPoint, in app: FocusedApp?) {
    let src = CGEventSource(stateID: .privateState)
    func event(_ phase: Int64, _ m: Double) {
        guard let e = CGEvent(source: src), let type = CGEventType(rawValue: 29),
              let kind = CGEventField(rawValue: 110), let amount = CGEventField(rawValue: 113), let state = CGEventField(rawValue: 132) else { return }
        e.type = type
        e.flags = []
        e.location = p
        e.setIntegerValueField(kind, value: 8)
        e.setDoubleValueField(amount, value: m)
        e.setIntegerValueField(state, value: phase)
        post(e)
    }
    let id = app.flatMap { bundleID($0.pid) } ?? ""
    let chromium = browsers.contains(id) && !id.hasPrefix("com.apple.") && !id.hasPrefix("org.mozilla.") && !id.hasPrefix("app.zen")
    var under: AXUIElement?
    if chromium, z == .in { AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &under) }
    let width = under.flatMap(frameOf)?.width
    event(1, 0)
    for m in pinch(z.factor) { event(2, m); usleep(12_000) }
    // Chromium ignores a pinch on a page at its normal size until it exceeds 1.5, and then applies only what follows.
    if let under, let width, width > 0, !poll(0.15, { (frameOf(under)?.width ?? width) > width * 1.2 }) {
        for m in [0.02] + pinch(z.factor / 1.02) { event(2, m); usleep(12_000) }
    }
    event(4, 0)
}
