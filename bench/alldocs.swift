import AppKit
import ApplicationServices
func attr(_ e: AXUIElement, _ n: String) -> AnyObject? { var v: CFTypeRef?; return AXUIElementCopyAttributeValue(e, n as CFString, &v) == .success ? v : nil }
func texts(_ e: AXUIElement, _ d: Int, _ out: inout [String]) {
    guard d < 12 else { return }
    if attr(e, kAXRoleAttribute) as? String == "AXTextArea" { out.append(attr(e, kAXValueAttribute) as? String ?? "") }
    for c in (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] { texts(c, d + 1, &out) }
}
// NSRunningApplication can report TextEdit as pid -1, so take the pid from the window list.
guard let tePid = (CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? [])
    .first(where: { $0[kCGWindowOwnerName as String] as? String == "TextEdit" })?[kCGWindowOwnerPID as String] as? Int32
else { print("TextEdit is not running"); exit(0) }
let app = AXUIElementCreateApplication(tePid)
for w in (attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? [] {
    var out: [String] = []; texts(w, 0, &out)
    print("\(attr(w, kAXTitleAttribute) as? String ?? ""): \(out.map { String(reflecting: $0) })")
}
