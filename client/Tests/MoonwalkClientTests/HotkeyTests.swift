import AppKit
import Carbon.HIToolbox
import Foundation
import Testing
@testable import MoonwalkClient

@Test func mapsCarbonAndCocoaModifiers() {
    #expect(hotkeyKeys(code: kVK_Space, modifiers: carbonModifiers(cmdKey)) == ["cmd", "space"])
    #expect(hotkeyKeys(code: kVK_ANSI_3, modifiers: carbonModifiers(cmdKey | shiftKey | controlKey)) == ["ctrl", "shift", "cmd", "3"])
    #expect(hotkeyKeys(code: kVK_ANSI_D, modifiers: carbonModifiers(cmdKey | optionKey)) == ["alt", "cmd", "d"])
    // Carbon sets fn on function and arrow keys; it is not reported for them.
    #expect(hotkeyKeys(code: kVK_F2, modifiers: carbonModifiers(controlKey | 1 << 17)) == ["ctrl", "f2"])
    #expect(hotkeyKeys(code: kVK_UpArrow, modifiers: carbonModifiers(controlKey | 1 << 17)) == ["ctrl", "up"])
    #expect(hotkeyKeys(code: kVK_ANSI_E, modifiers: carbonModifiers(1 << 17)) == ["fn", "e"])
    #expect(hotkeyKeys(code: kVK_LeftArrow, modifiers: carbonModifiers(1 << 17)) == ["fn", "left"])
    #expect(hotkeyKeys(code: kVK_F11, modifiers: carbonModifiers(1 << 17)) == ["f11"])
    #expect(hotkeyKeys(code: kVK_Escape, modifiers: carbonModifiers(cmdKey | optionKey)) == ["alt", "cmd", "escape"])
    #expect(hotkeyKeys(code: kVK_Delete, modifiers: []) == ["delete"])
    #expect(hotkeyKeys(code: kVK_Return, modifiers: []) == ["return"])
    // Cocoa flags as stored in com.apple.symbolichotkeys: cmd 1<<20, shift 1<<17, fn 1<<23.
    #expect(hotkeyKeys(code: kVK_ANSI_5, modifiers: cocoaModifiers(1 << 20 | 1 << 17)) == ["shift", "cmd", "5"])
    #expect(hotkeyKeys(code: kVK_LeftArrow, modifiers: cocoaModifiers(1 << 18 | 1 << 23)) == ["ctrl", "left"])
    // No protocol name: F13, keypad 1, and 65535 (no key assigned).
    #expect(hotkeyKeys(code: kVK_F13, modifiers: []) == nil)
    #expect(hotkeyKeys(code: kVK_ANSI_Keypad1, modifiers: []) == nil)
    #expect(hotkeyKeys(code: 65535, modifiers: []) == nil)
}

@Test func namesHotkeysFromOverridesThenDefaults() {
    let out = symbolicHotkeys(
        enabled: [["cmd", "space"], ["ctrl", "up"], ["alt", "cmd", "k"], ["cmd", "tab"], ["cmd", "space"], ["ctrl", "down"]],
        // 32 (Mission Control) moved off ctrl+up; 200 is an id with no known name.
        overrides: [32: ["ctrl", "alt", "m"], 200: ["alt", "cmd", "k"], 33: []])
    #expect(out == [
        ["keys": ["cmd", "space"], "action": "Show Spotlight search"],
        ["keys": ["ctrl", "up"], "action": "unknown"],
        ["keys": ["alt", "cmd", "k"], "action": "hotkey 200"],
        ["keys": ["cmd", "tab"], "action": "unknown"],
        // 33 is in the overrides as disabled, so its default keys are not attributed to it.
        ["keys": ["ctrl", "down"], "action": "unknown"],
    ])
    #expect(symbolicHotkeys(enabled: [["ctrl", "alt", "m"]], overrides: [32: ["ctrl", "alt", "m"]])
        == [["keys": ["ctrl", "alt", "m"], "action": "Mission Control"]])
}

@Test func readsThisMachinesHotkeys() {
    let t = Date()
    let hk = readSymbolicHotkeys()
    print("symbolic_hotkeys: \(hk.count) in \(String(format: "%.1f", -t.timeIntervalSinceNow * 1000)) ms")
    for h in hk { print("  \(h["keys"]!) \(h["action"]!)") }
    #expect(!hk.isEmpty)
    #expect(message("state_snapshot", ["symbolic_hotkeys": hk]).contains(#""keys":["#))
}

@Test func onlyAllowlistedKeysMayBeSentInATestRun() throws {
    // The enabled macOS hotkeys of this test: a remapped one on an allowed combination, and the arrows macOS lists.
    func allowed(_ keys: [String], symbolic: [[String]] = [["alt", "right"], ["right"]]) throws -> Bool {
        let json = String(decoding: try JSONSerialization.data(withJSONObject: ["id": "c1", "action": "key", "keys": keys]), as: UTF8.self)
        guard case .key(let code, let flags) = try parse(json) else { return false }
        return keyAllowed(code: code, flags: flags, symbolic: symbolic)
    }
    for keys in [["cmd", "n"], ["cmd", "z"], ["cmd", "shift", "z"], ["cmd", "b"], ["command", "a"], ["return"], ["escape"], ["tab"],
                 ["shift", "tab"], ["delete"], ["backspace"], ["forwarddelete"], ["option", "delete"], ["right"], ["cmd", "up"],
                 ["option", "right"], ["shift", "option", "left"], ["7"], ["shift", "8"], ["="], ["space"], ["m"]] {
        #expect(try allowed(keys), "\(keys)")
    }
    for keys in [["cmd", "space"], ["option", "space"], ["ctrl", "space"], ["ctrl", "option", "space"], ["cmd", "tab"],
                 ["cmd", "shift", "tab"], ["cmd", "option", "escape"], ["ctrl", "up"], ["ctrl", "down"],
                 ["ctrl", "left"], ["ctrl", "right"], ["cmd", "q"], ["cmd", "w"], ["cmd", "option", "w"], ["cmd", "shift", "q"],
                 ["ctrl", "cmd", "q"], ["cmd", "s"], ["cmd", "o"], ["cmd", "p"], ["cmd", "h"], ["cmd", "m"], ["cmd", ","], ["cmd", "`"],
                 ["cmd", "c"], ["cmd", "v"], ["cmd", "delete"], ["cmd", "return"], ["cmd", "shift", "3"], ["cmd", "shift", "5"],
                 ["ctrl", "a"], ["option", "cmd", "d"], ["f3"], ["f11"], ["cmd", "f5"], ["shift", "f1"], ["fn", "left"]] {
        #expect(try !allowed(keys), "\(keys)")
    }
    #expect(try !allowed(["cmd", "b"], symbolic: [["cmd", "b"]]))  // a macOS hotkey set on an allowed combination
    for keys in [["cmd", "end"], ["cmd", "home"], ["shift", "cmd", "end"], ["alt", "pagedown"]] {
        #expect(try allowed(keys), "\(keys) moves through text")
    }
}

@Test func everyFunctionKeyAndCtrlComboIsRefused() {
    for (name, code) in keyCodes {
        // ctrl+tab is the next tab in most apps.
        if name != "tab" { #expect(!keyAllowed(code: code, flags: .maskControl, symbolic: []), "ctrl+\(name)") }
        #expect(!keyAllowed(code: code, flags: [.maskCommand, .maskAlternate], symbolic: []), "cmd+option+\(name)")
        if functionKeys.contains(name) { #expect(!keyAllowed(code: code, flags: [], symbolic: []), "\(name)") }
    }
}

@Test func thisProcessHasNoAudioInput() {
    #expect(!processUsesAudioInput(getpid()))
}

@Test func browserKeysOnlyInTheirApp() {
    let code = { (k: String) in CGKeyCode(keyNames.first { $0.value == k }!.key) }
    for k in ["l", "t", "f"] { #expect(keyAllowed(code: code(k), flags: .maskCommand, symbolic: [], app: "Google Chrome"), "cmd+\(k)") }
    #expect(keyAllowed(code: code("f"), flags: .maskCommand, symbolic: [], app: "Safari"))  // find works in every app
    #expect(!keyAllowed(code: code("l"), flags: .maskCommand, symbolic: [], app: "Notes"))
    #expect(keyAllowed(code: code("s"), flags: .maskCommand, symbolic: [], app: "TextEdit"))
    #expect(keyAllowed(code: code("g"), flags: [.maskShift, .maskCommand], symbolic: [], app: "TextEdit"))
    #expect(!keyAllowed(code: code("s"), flags: .maskCommand, symbolic: [], app: "Safari"))
    #expect(!keyAllowed(code: code("w"), flags: .maskCommand, symbolic: [], app: "Google Chrome"))
}
