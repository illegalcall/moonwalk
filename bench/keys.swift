// Posts keyboard input for the launcher drivers: `keys combo ctrl+option+space`, `keys text "words"`, `keys return`.
// US layout key codes; the drivers only use it to open the moonwalk launcher panel and type into it.
import Carbon.HIToolbox
import CoreGraphics
import Foundation

let codes: [String: Int] = [
    "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E, "f": kVK_ANSI_F, "g": kVK_ANSI_G,
    "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J, "k": kVK_ANSI_K, "l": kVK_ANSI_L, "m": kVK_ANSI_M, "n": kVK_ANSI_N,
    "o": kVK_ANSI_O, "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T, "u": kVK_ANSI_U,
    "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X, "y": kVK_ANSI_Y, "z": kVK_ANSI_Z,
    "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4, "5": kVK_ANSI_5, "6": kVK_ANSI_6,
    "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9, "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, ",": kVK_ANSI_Comma,
    ".": kVK_ANSI_Period, "/": kVK_ANSI_Slash, "'": kVK_ANSI_Quote, ";": kVK_ANSI_Semicolon, " ": kVK_Space, "space": kVK_Space,
    "return": kVK_Return, "escape": kVK_Escape,
]
let shifted: [Character: String] = ["\"": "'", "(": "9", ")": "0", "*": "8", "+": "=", "?": "/", ":": ";", "!": "1"]
let mods: [String: CGEventFlags] = ["ctrl": .maskControl, "option": .maskAlternate, "alt": .maskAlternate,
                                    "cmd": .maskCommand, "shift": .maskShift]

func post(_ code: Int, _ flags: CGEventFlags) {
    for down in [true, false] {
        let e = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(code), keyDown: down)
        e?.flags = flags
        e?.post(tap: .cghidEventTap)
        usleep(4_000)
    }
    usleep(8_000)
}

let args = CommandLine.arguments
switch args.count > 1 ? args[1] : "" {
case "combo":
    var flags: CGEventFlags = []
    var key = 0
    for p in args[2].split(separator: "+").map(String.init) {
        if let f = mods[p] { flags.insert(f) } else { key = codes[p]! }
    }
    post(key, flags)
case "text":
    for ch in args[2] {
        if ch.isUppercase, let c = codes[ch.lowercased()] { post(c, .maskShift) }
        else if let base = shifted[ch] { post(codes[base]!, .maskShift) }
        else if let c = codes[String(ch)] { post(c, []) }
        else { FileHandle.standardError.write("no key for \(ch)\n".data(using: .utf8)!); exit(1) }
    }
case "return":
    post(kVK_Return, [])
default:
    print("usage: keys combo KEYS | keys text TEXT | keys return"); exit(2)
}
