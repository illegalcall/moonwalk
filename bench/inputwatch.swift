// Prints "MS TYPE X Y" for each input event that neither poke ("benc") nor moonwalk ("moon") posted, so a live driver
// can stop when the user is back. A pointer move within 6 pt of where marked input last put the pointer is the system
// settling the cursor and is left out. `inputwatch test` checks that filter.
import CoreGraphics
import Foundation

let bench: Int64 = 0x6265_6E63, moon: Int64 = 0x6D6F_6F6E
let pointer: Set<CGEventType> = [.mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown, .rightMouseUp,
                                 .otherMouseDown, .scrollWheel]

/// Whether an event is the user's. `last` is where marked input last put the pointer.
func isUser(_ type: CGEventType, userData: Int64, at p: CGPoint, last: inout CGPoint?) -> Bool {
    if userData == bench || userData == moon {
        if pointer.contains(type) { last = p }
        return false
    }
    if type == .mouseMoved, let l = last, hypot(p.x - l.x, p.y - l.y) <= 6 { return false }
    return true
}

if CommandLine.arguments.dropFirst().first == "test" {
    var last: CGPoint?
    precondition(!isUser(.leftMouseDown, userData: moon, at: CGPoint(x: 780, y: 1385), last: &last))
    precondition(!isUser(.mouseMoved, userData: 0, at: CGPoint(x: 780, y: 1384), last: &last))
    precondition(!isUser(.mouseMoved, userData: bench, at: CGPoint(x: 900, y: 900), last: &last))
    precondition(!isUser(.mouseMoved, userData: 0, at: CGPoint(x: 905, y: 902), last: &last))
    precondition(isUser(.mouseMoved, userData: 0, at: CGPoint(x: 920, y: 900), last: &last))
    precondition(isUser(.keyDown, userData: 0, at: .zero, last: &last))
    precondition(!isUser(.keyDown, userData: bench, at: .zero, last: &last))
    print("inputwatch filter ok")
    exit(0)
}

nonisolated(unsafe) var last: CGPoint?
nonisolated(unsafe) var port: CFMachPort?
let types: [CGEventType] = [.keyDown, .flagsChanged, .mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown,
                            .leftMouseDragged, .rightMouseDragged, .scrollWheel]
let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .listenOnly, eventsOfInterest: mask,
                                  callback: { _, type, event, _ in
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let port { CGEvent.tapEnable(tap: port, enable: true) }
    } else if isUser(type, userData: event.getIntegerValueField(.eventSourceUserData), at: event.location, last: &last) {
        print(Int(Date().timeIntervalSince1970 * 1000), type.rawValue, Int(event.location.x), Int(event.location.y))
        fflush(stdout)
    }
    return Unmanaged.passUnretained(event)
}, userInfo: nil) else {
    print("no event tap: this process needs Input Monitoring")
    exit(2)
}
port = tap
CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
print("watching")
fflush(stdout)
CFRunLoopRun()
