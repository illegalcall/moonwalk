// Posts input for live drivers, marked "benc" in eventSourceUserData so inputwatch can tell it from the user's.
// moonwalk only skips its own marker, so it takes this input as the user's.
// poke move DX DY | poke scroll DY | poke key shift|escape | poke combo cmd+shift+j | poke click X Y | poke where
import Carbon.HIToolbox
import CoreGraphics
import Foundation

let marker: Int64 = 0x6265_6E63
let source = CGEventSource(stateID: .hidSystemState)
let codes: [String: Int] = ["j": kVK_ANSI_J, "escape": kVK_Escape, "return": kVK_Return, "space": kVK_Space]
let mods: [String: CGEventFlags] = ["cmd": .maskCommand, "shift": .maskShift, "ctrl": .maskControl, "option": .maskAlternate]

func post(_ e: CGEvent?) {
    e?.setIntegerValueField(.eventSourceUserData, value: marker)
    e?.post(tap: .cghidEventTap)
}
func here() -> CGPoint { CGEvent(source: nil)?.location ?? .zero }
func mouse(_ t: CGEventType, _ p: CGPoint) {
    post(CGEvent(mouseEventSource: source, mouseType: t, mouseCursorPosition: p, mouseButton: .left))
}
func key(_ code: Int, _ flags: CGEventFlags) {
    for down in [true, false] {
        let e = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(code), keyDown: down)
        e?.flags = flags
        post(e)
        usleep(8_000)
    }
}

let a = CommandLine.arguments
func num(_ i: Int) -> Double { a.count > i ? Double(a[i]) ?? 0 : 0 }
switch a.count > 1 ? a[1] : "" {
case "move":
    let p = here()
    mouse(.mouseMoved, CGPoint(x: p.x + num(2), y: p.y + num(3)))
case "scroll":
    post(CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 1, wheel1: Int32(-num(2)), wheel2: 0, wheel3: 0))
case "key" where a.count > 2 && a[2] == "shift":
    for down in [true, false] {
        let e = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_Shift), keyDown: down)
        e?.type = .flagsChanged
        e?.flags = down ? .maskShift : []
        post(e)
        usleep(30_000)
    }
case "key" where a.count > 2 && codes[a[2]] != nil:
    key(codes[a[2]]!, [])
case "combo" where a.count > 2:
    var flags: CGEventFlags = [], code: Int?
    for p in a[2].split(separator: "+").map(String.init) {
        if let f = mods[p] { flags.insert(f) } else { code = codes[p] }
    }
    guard let code else { print("no key in \(a[2])"); exit(2) }
    key(code, flags)
case "click" where a.count > 3:
    let p = CGPoint(x: num(2), y: num(3))
    mouse(.mouseMoved, p)
    usleep(40_000)
    mouse(.leftMouseDown, p)
    usleep(60_000)
    mouse(.leftMouseUp, p)
case "where":
    let p = here()
    print(Int(p.x), Int(p.y))
default:
    print("usage: poke move DX DY | scroll DY | key shift|escape | combo KEYS | click X Y | where")
    exit(2)
}
