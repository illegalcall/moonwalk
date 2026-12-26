import AppKit
import ApplicationServices
var args = CommandLine.arguments.dropFirst().compactMap(Double.init)
while args.count >= 2 {
    let (x, y) = (args.removeFirst(), args.removeFirst())
    var el: AXUIElement?; var pid: pid_t = 0
    let r = AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(x), Float(y), &el)
    if r == .success, let el { AXUIElementGetPid(el, &pid) }
    var role: CFTypeRef?; if let el { AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &role) }
    print("(\(x),\(y)) ->", NSRunningApplication(processIdentifier: pid)?.localizedName ?? "nil (\(r.rawValue))", role as? String ?? "")
}
print("frontmost:", NSWorkspace.shared.frontmostApplication?.localizedName ?? "nil")
