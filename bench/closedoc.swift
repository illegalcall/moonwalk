import CoreGraphics
// Usage: closedoc <window title> <button to press in the save sheet>. Read the sheet's buttons first with "Cancel".
import ApplicationServices
import Foundation
func attr(_ e: AXUIElement, _ n: String) -> AnyObject? { var v: CFTypeRef?; return AXUIElementCopyAttributeValue(e, n as CFString, &v) == .success ? v : nil }
func kids(_ e: AXUIElement) -> [AXUIElement] { (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] }
let (title, choice) = (CommandLine.arguments[1], CommandLine.arguments[2])
// NSRunningApplication can report TextEdit as pid -1, so take the pid from the window list.
guard let tePid = (CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? [])
    .first(where: { $0[kCGWindowOwnerName as String] as? String == "TextEdit" })?[kCGWindowOwnerPID as String] as? Int32
else { print("TextEdit is not running"); exit(0) }
let app = AXUIElementCreateApplication(tePid)
guard let w = ((attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? []).first(where: { attr($0, kAXTitleAttribute) as? String == title }),
      let close = attr(w, kAXCloseButtonAttribute) else { print("no window \(title)"); exit(1) }
AXUIElementPerformAction(close as! AXUIElement, kAXPressAction as CFString)
usleep(700_000)
guard let sheet = kids(w).first(where: { attr($0, kAXRoleAttribute) as? String == "AXSheet" }) else { print("\(title): closed without a sheet"); exit(0) }
var buttons: [(String, AXUIElement)] = []
func walk(_ e: AXUIElement) { for c in kids(e) { if attr(c, kAXRoleAttribute) as? String == "AXButton" { buttons.append((attr(c, kAXTitleAttribute) as? String ?? "", c)) }; walk(c) } }
walk(sheet)
print("\(title): sheet buttons \(buttons.map { $0.0 })")
guard let b = buttons.first(where: { $0.0 == choice }) else { print("no button \(choice)"); exit(1) }
print("pressing \(choice): \(AXUIElementPerformAction(b.1, kAXPressAction as CFString).rawValue)")
