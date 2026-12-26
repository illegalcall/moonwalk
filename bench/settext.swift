// Sets the text of TextEdit's front document through AX, for suite fixtures: settext "alpha beta gamma".
import ApplicationServices
import CoreGraphics
func attr(_ e: AXUIElement, _ n: String) -> AnyObject? { var v: CFTypeRef?; return AXUIElementCopyAttributeValue(e, n as CFString, &v) == .success ? v : nil }
guard let pid = (CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? [])
    .first(where: { $0[kCGWindowOwnerName as String] as? String == "TextEdit" })?[kCGWindowOwnerPID as String] as? Int32,
      let w = attr(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute) else { print("no TextEdit window"); exit(1) }
var area: AXUIElement?
func walk(_ e: AXUIElement, _ d: Int) {
    guard d < 12, area == nil else { return }
    if attr(e, kAXRoleAttribute) as? String == "AXTextArea" { area = e; return }
    for c in (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] { walk(c, d + 1) }
}
walk(w as! AXUIElement, 0)
guard let area else { print("no text area"); exit(1) }
let r = AXUIElementSetAttributeValue(area, kAXValueAttribute as CFString, CommandLine.arguments[1] as CFString)
print("settext: \(r.rawValue)")
