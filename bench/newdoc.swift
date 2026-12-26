// Presses "New Document" in TextEdit's Open panel, so a test run starts from an empty document.
import ApplicationServices
import CoreGraphics
func attr(_ e: AXUIElement, _ n: String) -> AnyObject? { var v: CFTypeRef?; return AXUIElementCopyAttributeValue(e, n as CFString, &v) == .success ? v : nil }
guard let pid = (CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? [])
    .first(where: { $0[kCGWindowOwnerName as String] as? String == "TextEdit" })?[kCGWindowOwnerPID as String] as? Int32
else { print("TextEdit is not running"); exit(1) }
var found: AXUIElement?
func walk(_ e: AXUIElement, _ depth: Int) {
    guard depth < 25, found == nil else { return }
    if attr(e, kAXRoleAttribute) as? String == "AXButton", attr(e, kAXTitleAttribute) as? String == "New Document" { found = e; return }
    for c in (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] { walk(c, depth + 1) }
}
for w in (attr(AXUIElementCreateApplication(pid), kAXWindowsAttribute) as? [AXUIElement]) ?? [] { walk(w, 0) }
guard let b = found else { print("no New Document button"); exit(1) }
print("New Document: \(AXUIElementPerformAction(b, kAXPressAction as CFString).rawValue)")
