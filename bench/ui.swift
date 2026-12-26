// ui PID                 prints role, label and frame of every element in the process's windows and menu bar item
// ui PID press LABEL     presses the first element with that label or title
// ui PID type TEXT       sends TEXT and return as key events to that process only, so nothing reaches another app
import ApplicationServices
import Foundation
func attr(_ e: AXUIElement, _ n: String) -> AnyObject? { var v: CFTypeRef?; return AXUIElementCopyAttributeValue(e, n as CFString, &v) == .success ? v : nil }
func rect(_ e: AXUIElement) -> CGRect {
    var p = CGPoint.zero, s = CGSize.zero
    if let v = attr(e, "AXPosition") { AXValueGetValue(v as! AXValue, .cgPoint, &p) }
    if let v = attr(e, "AXSize") { AXValueGetValue(v as! AXValue, .cgSize, &s) }
    return CGRect(origin: p, size: s)
}
func labels(_ e: AXUIElement) -> [String] { ["AXTitle", "AXDescription", "AXValue"].compactMap { attr(e, $0) as? String }.filter { !$0.isEmpty } }
func each(_ e: AXUIElement, _ depth: Int, _ f: (AXUIElement, Int) -> Bool) -> Bool {
    if f(e, depth) { return true }
    for c in attr(e, "AXChildren") as? [AXUIElement] ?? [] where each(c, depth + 1, f) { return true }
    return false
}
let a = CommandLine.arguments
let app = AXUIElementCreateApplication(pid_t(a[1])!)
AXUIElementSetMessagingTimeout(app, 2)
if a.count > 3, a[2] == "type" {
    for ch in a[3] + "\r" {
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: nil, virtualKey: ch == "\r" ? 36 : 49, keyDown: down)
            if ch != "\r" { let u = Array(String(ch).utf16); e?.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u) }
            e?.postToPid(pid_t(a[1])!)
            usleep(8_000)
        }
    }
    exit(0)
}
let roots = (attr(app, "AXWindows") as? [AXUIElement] ?? []) + [attr(app, "AXExtrasMenuBar")].compactMap { $0.map { $0 as! AXUIElement } }
for r in roots {
    if a.count > 3 {
        if each(r, 0, { e, _ in labels(e).contains(a[3]) && AXUIElementPerformAction(e, "AXPress" as CFString) == .success }) { print("pressed \(a[3])"); exit(0) }
    } else {
        _ = each(r, 0) { e, d in print(String(repeating: "  ", count: d) + (attr(e, "AXRole") as? String ?? "?"), labels(e), rect(e), attr(e, "AXFocused") as? Bool == true ? "focused" : ""); return false }
    }
}
if a.count > 3 { print("no element \(a[3])"); exit(1) }
