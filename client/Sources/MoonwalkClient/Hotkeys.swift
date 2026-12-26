import AppKit
import Carbon.HIToolbox
import Synchronization

/// Protocol name of each virtual key code: `keyCodes` without its aliases.
let keyNames: [Int: String] = Dictionary(
    keyCodes.filter { !["enter", "esc", "backspace"].contains($0.key) }.map { (Int($0.value), $0.key) },
    uniquingKeysWith: { a, _ in a })

let functionKeys = Set((1...12).map { "f\($0)" })
let navigationKeys: Set<String> = ["up", "down", "left", "right", "home", "end", "pageup", "pagedown", "forwarddelete"]

func modifierNames(_ m: Int, ctrl: Int, alt: Int, shift: Int, cmd: Int, fn: Int) -> [String] {
    [("ctrl", ctrl), ("alt", alt), ("shift", shift), ("cmd", cmd), ("fn", fn)].filter { m & $0.1 != 0 }.map(\.0)
}

/// Modifiers of a CopySymbolicHotKeys entry (Carbon flags).
func carbonModifiers(_ m: Int) -> [String] {
    modifierNames(m, ctrl: controlKey, alt: optionKey, shift: shiftKey, cmd: cmdKey, fn: 1 << 17)
}

/// Modifiers of a com.apple.symbolichotkeys entry (Cocoa flags).
func cocoaModifiers(_ m: Int) -> [String] {
    typealias F = NSEvent.ModifierFlags
    return modifierNames(m, ctrl: Int(F.control.rawValue), alt: Int(F.option.rawValue), shift: Int(F.shift.rawValue),
                         cmd: Int(F.command.rawValue), fn: Int(F.function.rawValue))
}

/// Protocol `keys` for a hotkey, modifiers first, or nil if the key has no protocol name.
/// macOS sets the fn flag on function and navigation keys whether or not fn is held. It is dropped for F1 to F12,
/// and for navigation keys when another modifier is present, since no system hotkey is a bare arrow.
func hotkeyKeys(code: Int, modifiers: [String]) -> [String]? {
    guard let key = keyNames[code] else { return nil }
    let implicitFn = functionKeys.contains(key) || (navigationKeys.contains(key) && modifiers.count > 1)
    return modifiers.filter { $0 != "fn" || !implicitFn } + [key]
}

/// Names and default keys of symbolic hotkey ids. macOS has no API for either; these are the System Settings labels.
// ponytail: only well-known ids; others are reported as "hotkey <id>" or "unknown".
let knownHotkeys: [Int: (name: String, keys: [String])] = {
    var m: [Int: (name: String, keys: [String])] = [
        7: ("Move focus to the menu bar", ["ctrl", "f2"]),
        8: ("Move focus to the Dock", ["ctrl", "f3"]),
        9: ("Move focus to the active or next window", ["ctrl", "f4"]),
        10: ("Move focus to the window toolbar", ["ctrl", "f5"]),
        11: ("Move focus to the floating window", ["ctrl", "f6"]),
        12: ("Turn keyboard access on or off", ["ctrl", "f1"]),
        13: ("Change the way Tab moves focus", ["ctrl", "f7"]),
        27: ("Move focus to the next window", ["cmd", "`"]),
        28: ("Save picture of screen as a file", ["shift", "cmd", "3"]),
        29: ("Copy picture of screen to the clipboard", ["ctrl", "shift", "cmd", "3"]),
        30: ("Save picture of selected area as a file", ["shift", "cmd", "4"]),
        31: ("Copy picture of selected area to the clipboard", ["ctrl", "shift", "cmd", "4"]),
        32: ("Mission Control", ["ctrl", "up"]),
        33: ("Application windows", ["ctrl", "down"]),
        36: ("Show Desktop", ["f11"]),
        52: ("Turn Dock hiding on or off", ["alt", "cmd", "d"]),
        57: ("Move focus to status menus", ["ctrl", "f8"]),
        59: ("Turn VoiceOver on or off", ["cmd", "f5"]),
        60: ("Select the previous input source", ["ctrl", "space"]),
        61: ("Select next source in Input menu", ["ctrl", "alt", "space"]),
        64: ("Show Spotlight search", ["cmd", "space"]),
        65: ("Show Finder search window", ["alt", "cmd", "space"]),
        70: ("Look up in Dictionary", ["ctrl", "cmd", "d"]),
        79: ("Move left a space", ["ctrl", "left"]),
        81: ("Move right a space", ["ctrl", "right"]),
        98: ("Show Help menu", ["shift", "cmd", "/"]),
        162: ("Show Accessibility controls", ["alt", "cmd", "f5"]),
        184: ("Screenshot and recording options", ["shift", "cmd", "5"]),
    ]
    for i in 1...9 { m[117 + i] = ("Switch to Desktop \(i)", ["ctrl", "\(i)"]) }
    return m
}()

/// `symbolic_hotkeys` entries for the `enabled` key lists from CopySymbolicHotKeys, which carry no id.
/// `overrides` maps ids changed from their default in com.apple.symbolichotkeys to their keys, or [] when disabled. An id comes from an override with the same keys, else from a default.
func symbolicHotkeys(enabled: [[String]], overrides: [Int: [String]]) -> [[String: AnyHashable]] {
    var out: [[String: AnyHashable]] = []
    for keys in enabled {
        let id = overrides.filter { $0.value == keys }.keys.min()
            ?? knownHotkeys.filter { overrides[$0.key] == nil && $0.value.keys == keys }.keys.min()
        let e: [String: AnyHashable] = ["keys": keys, "action": id.map { knownHotkeys[$0]?.name ?? "hotkey \($0)" } ?? "unknown"]
        if !out.contains(e) { out.append(e) }
    }
    return out
}

/// The only key commands a test run may send, by modifiers; everything else is refused, so no launcher, app switcher,
/// quit or close shortcut gets through, including ones other apps register that macOS cannot list.
let allowedKeys: [Set<String>: Set<String>] = {
    // Moving through text: arrows, and home, end and page keys, which the planner also uses for that.
    let arrows: Set<String> = ["up", "down", "left", "right", "home", "end", "pageup", "pagedown"]
    let text = Set(keyNames.values).subtracting(functionKeys)  // letters, digits, punctuation, return, tab, delete, ...
    // Navigation most Mac apps share: back and forward, find, tab or workspace 1 to 9, previous and next tab.
    let navigation: Set<String> = Set((1...9).map(String.init)).union(["[", "]", "f"])
    return [
        []: text,
        ["shift"]: text,
        ["cmd"]: arrows.union(["a", "b", "i", "u", "n", "z"]).union(navigation),
        ["shift", "cmd"]: arrows.union(["z", "[", "]"]),
        ["ctrl"]: ["tab"],
        ["shift", "ctrl"]: ["tab"],
        ["alt"]: arrows.union(["delete", "forwarddelete"]),
        ["shift", "alt"]: arrows,
    ]
}()

/// Combinations allowed only while that app is frontmost.
let allowedAppKeys: [String: [Set<String>: Set<String>]] = [
    "Safari": [["cmd"]: ["l", "t"]],  // address bar, new tab
    "Google Chrome": [["cmd"]: ["l", "t"]],
    "Finder": [["shift", "cmd"]: ["n", "g"]],  // new folder, Go to Folder
    "TextEdit": [["cmd"]: ["s"], ["shift", "cmd"]: ["g"]],  // save (held by server), Go to Folder in Save sheet
]

/// The only combinations refused for the user, because they lose work at once: log out, with and without asking, force
/// quit, and empty the Trash without asking.
let losesWork: Set<[String]> = [["shift", "cmd", "q"], ["alt", "shift", "cmd", "q"], ["alt", "shift", "cmd", "escape"],
                                ["alt", "shift", "cmd", "delete"]]

/// Refused in a test run whatever menus list: also lock and the force quit window.
let sessionKeys = losesWork.union([["ctrl", "cmd", "q"], ["alt", "cmd", "escape"]])

/// Whether a key command may be sent to `app` in a test run. `symbolic` are the enabled macOS hotkeys as protocol keys:
/// one set on an allowed combination is refused too. `menus` are the shortcuts that the front app's menus and this app list, and
/// the hotkeys this app registered: those are allowed as well.
func keyAllowed(code: CGKeyCode, flags: CGEventFlags, symbolic: @autoclosure () -> [[String]], app: String? = nil, menus: Set<[String]> = []) -> Bool {
    let mods = cocoaModifiers(Int(flags.rawValue))
    guard let key = keyNames[Int(code)], !sessionKeys.contains(mods + [key]),
          allowedKeys[Set(mods)]?.contains(key) == true || app.flatMap({ allowedAppKeys[$0]?[Set(mods)]?.contains(key) }) == true
            || menus.contains(mods + [key]) else { return false }
    // macOS lists bare and option arrows as enabled hotkeys although they only move the cursor; arrows with ctrl,
    // which do act outside the app, are not allowed above.
    if navigationKeys.contains(key) { return true }
    return !(hotkeyKeys(code: Int(code), modifiers: mods).map { symbolic().contains($0) } ?? true)
}

/// Enabled macOS symbolic hotkeys whose key has a protocol name.
func readSymbolicHotkeys() -> [[String: AnyHashable]] {
    var raw: Unmanaged<CFArray>?
    guard CopySymbolicHotKeys(&raw) == noErr, let list = raw?.takeRetainedValue() as? [[String: Any]] else { return [] }
    let enabled = list.compactMap { d -> [String]? in
        guard d["kHISymbolicHotKeyEnabled"] as? Bool == true, let code = d["kHISymbolicHotKeyCode"] as? Int,
              let m = d["kHISymbolicHotKeyModifiers"] as? Int else { return nil }
        return hotkeyKeys(code: code, modifiers: carbonModifiers(m))
    }
    CFPreferencesAppSynchronize("com.apple.symbolichotkeys" as CFString)
    let plist = CFPreferencesCopyAppValue("AppleSymbolicHotKeys" as CFString, "com.apple.symbolichotkeys" as CFString)
        as? [String: Any] ?? [:]
    var overrides: [Int: [String]] = [:]
    for (k, v) in plist {
        guard let id = Int(k) else { continue }
        let d = v as? [String: Any]
        let p = (d?["value"] as? [String: Any])?["parameters"] as? [Int] ?? []
        if d?["enabled"] as? Bool != true {
            overrides[id] = []
        } else if p.count == 3 {
            overrides[id] = hotkeyKeys(code: p[1], modifiers: cocoaModifiers(p[2])) ?? []
        }
    }
    return symbolicHotkeys(enabled: enabled, overrides: overrides)
}

/// Protocol keys of a menu item's shortcut from its AX attributes (AXMenuItemCmdChar, AXMenuItemCmdVirtualKey and
/// AXMenuItemCmdModifiers), nil when it has none or its key has no protocol name.
func menuItemKeys(char: String?, virtualKey: Int?, modifiers: Int?) -> [String]? {
    // Apps list zoom in as cmd and +, and take the key without shift.
    let key = char.map { $0 == "+" ? "=" : $0.lowercased() }.flatMap { keyCodes[$0] != nil ? $0 : nil } ?? virtualKey.flatMap { keyNames[$0] }
    guard let key else { return nil }
    let m = modifiers ?? 0
    let mods = [("ctrl", 4), ("alt", 2), ("shift", 1)].filter { m & $0.1 != 0 }.map(\.0) + (m & 8 == 0 ? ["cmd"] : [])
    return mods + [key]
}

/// The shortcuts listed in an app's menus, and whether all of its menus could be read.
struct MenuShortcuts: Equatable, Sendable {
    var keys: Set<[String]> = []
    var complete = false
}

private let menuAttributes = [kAXMenuItemCmdCharAttribute, kAXMenuItemCmdVirtualKeyAttribute, kAXMenuItemCmdModifiersAttribute,
                              kAXChildrenAttribute]

/// The shortcuts in the menus of the app `pid`, through accessibility: one call per element, at most `budget` seconds
/// for the whole walk. The Apple menu is skipped: its shortcuts are the system's. A complete reading is kept for 5
/// minutes per app, and read again (`fresh`) each time the app comes to the front; one that timed out or failed in part
/// is not kept, since what it misses is not known to be absent.
func menuShortcuts(_ pid: pid_t, budget: Double = 0.3, fresh: Bool = false, now: () -> CFTimeInterval = CACurrentMediaTime) -> MenuShortcuts {
    let start = now()
    if !fresh, let c = menuCache.withLock({ $0[pid] }), start - c.at < 300 { return c.read }
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, Float(budget))
    var read = MenuShortcuts(complete: true)
    var stack = attr(app, kAXMenuBarAttribute).flatMap { attr($0 as! AXUIElement, kAXChildrenAttribute) as? [AXUIElement] }
        .map { Array($0.dropFirst()) } ?? []
    if stack.isEmpty { read.complete = false }
    var visited = 0
    while let e = stack.popLast() {
        visited += 1
        guard visited <= 3000, now() - start < budget else { read.complete = false; break }
        var raw: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(e, menuAttributes as CFArray, [], &raw) == .success, let v = raw as? [AnyObject], v.count == 4 else {
            read.complete = false
            continue
        }
        if let k = menuItemKeys(char: v[0] as? String, virtualKey: v[1] as? Int, modifiers: v[2] as? Int) { read.keys.insert(k) }
        stack += v[3] as? [AXUIElement] ?? []
    }
    if read.complete { menuCache.withLock { $0[pid] = (start, read) } }
    return read
}

private let menuCache = Mutex<[pid_t: (at: CFTimeInterval, read: MenuShortcuts)]>([:])

/// Reads the menus of each app that comes to the front, off the main thread, so a key step finds them read.
@MainActor public func readMenusOfFrontApps() {
    let reading = DispatchQueue(label: "moonwalk.menus", qos: .utility)
    NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil) { note in
        guard let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier,
              pid != getpid() else { return }
        reading.async { _ = menuShortcuts(pid, budget: 1, fresh: true) }
    }
}

/// Protocol keys of this app's registered hotkeys, which the agent may press as the user can.
let registeredHotkeys = Mutex<Set<[String]>>([])

/// Marks this app's menu items that open one of its own pages; only those may run while another app is in front.
let opensOwnPage = NSUserInterfaceItemIdentifier("moonwalk.opensOwnPage")

/// One of this app's menu items, as the key check needs it.
struct OwnMenuItem: Sendable {
    var title: String
    /// It opens one of this app's pages (`opensOwnPage`).
    var opensPage = false
    var quits = false
    /// Runs the item on the main thread.
    var run: @Sendable () -> Void = {}
}

/// This app's menu items with a shortcut, read on the main thread; empty when the main thread does not get to it.
func ownMenu() -> [[String]: OwnMenuItem] {
    onMain(timeout: 1) {
        MainActor.assumeIsolated {
            UnsafeTransfer(ownMenuItems().mapValues { item in
                nonisolated(unsafe) let item = item
                return OwnMenuItem(title: item.title, opensPage: item.identifier == opensOwnPage,
                                   quits: item.action == #selector(NSApplication.terminate(_:))) {
                    _ = onMain(timeout: 1) {
                        MainActor.assumeIsolated {
                            guard let action = item.action else { return }
                            if let target = item.target as? NSObject { _ = target.perform(action, with: item) }
                            else { NSApp?.sendAction(action, to: nil, from: item) }
                        }
                    }
                }
            })
        }
    }?.value ?? [:]
}

/// This app's own menu items with a shortcut, by protocol keys.
@MainActor func ownMenuItems(_ menu: NSMenu? = NSApp?.mainMenu) -> [[String]: NSMenuItem] {
    var out: [[String]: NSMenuItem] = [:]
    for item in menu?.items ?? [] {
        if let sub = item.submenu { out.merge(ownMenuItems(sub)) { a, _ in a } }
        let k = item.keyEquivalent
        guard !k.isEmpty, let key = keyCodes[k.lowercased()] != nil ? k.lowercased() : ["\u{1b}": "escape", "\r": "return"][k] else { continue }
        var mods = cocoaModifiers(Int(item.keyEquivalentModifierMask.rawValue))
        if k != k.lowercased(), !mods.contains("shift") { mods.insert("shift", at: mods.firstIndex(of: "cmd") ?? mods.endIndex) }
        out[mods + [key]] = item
    }
    return out
}
