import Carbon.HIToolbox
import Foundation
import Testing
@testable import MoonwalkClient

private func allowed(_ keys: [String], in app: String?, symbolic: [[String]] = []) throws -> Bool {
    let json = String(decoding: try JSONSerialization.data(withJSONObject: ["id": "c1", "action": "key", "keys": keys]), as: UTF8.self)
    guard case .key(let code, let flags) = try parse(json) else { return false }
    return keyAllowed(code: code, flags: flags, symbolic: symbolic, app: app)
}

@Test func navigationKeysWorkInEveryApp() throws {
    let navigation = [["cmd", "["], ["cmd", "]"], ["cmd", "shift", "["], ["cmd", "shift", "]"], ["ctrl", "tab"], ["ctrl", "shift", "tab"],
                      ["cmd", "f"]] + (1...9).map { ["cmd", "\($0)"] }
    for app in ["Agent Orchestrator", "Code", "Notion", "Slack", "Xcode", nil] {
        for keys in navigation { #expect(try allowed(keys, in: app), "\(keys) in \(app ?? "no app")") }
        for keys in [["cmd", "q"], ["cmd", "w"], ["cmd", "space"], ["cmd", "tab"], ["cmd", "h"], ["cmd", "m"], ["cmd", "0"],
                     ["ctrl", "cmd", "["], ["ctrl", "space"], ["cmd", "l"], ["cmd", "t"]] {
            #expect(try !allowed(keys, in: app), "\(keys) in \(app ?? "no app")")
        }
    }
    // A macOS hotkey set on one of them still wins.
    #expect(try !allowed(["ctrl", "tab"], in: "Notion", symbolic: [["ctrl", "tab"]]))
    #expect(try !allowed(["cmd", "]"], in: "Code", symbolic: [["cmd", "]"]]))
}

@Test func tabAndHistoryShortcutsWorkOutsideBrowsers() {
    let apps = ["com.microsoft.VSCode", "notion.id", "com.tinyspeck.slackmacgap", "com.apple.dt.Xcode", "com.apple.Notes", "com.apple.Terminal"]
    for s in [Shortcut.back, .forward, .nextTab, .previousTab, .newTab] {
        for app in apps { #expect(s.works(in: app), "\(s) in \(app)") }
    }
    for app in ["com.apple.Notes", "com.apple.dt.Xcode"] {
        for s in [Shortcut.reload, .reopenTab, .addressBar, .closeTab] { #expect(!s.works(in: app), "\(s) in \(app)") }
    }
    // cmd+w ends a shell in a terminal, Electron ones too.
    for app in ["com.apple.Terminal", "com.googlecode.iterm2", "co.zeit.hyper"] { #expect(!Shortcut.closeTab.works(in: app), "\(app)") }
    #expect(Shortcut.closeTab.works(in: "com.google.Chrome") && Shortcut.closeTab.works(in: "com.apple.finder"))
    if electronApp("com.microsoft.VSCode") { #expect(Shortcut.closeTab.works(in: "com.microsoft.VSCode")) }
}
