// AX queries for unseen.tsv readbacks and fixtures. ROLES is a comma list or "*", REGEX matches (case-insensitive)
// any of the element's title, description, value or help.
//   axq PID find ROLES REGEX [DEPTH]   JSON list of matching elements: role, label, value, frame, selected
//   axq PID press ROLES REGEX          AXPress the first match
//   axq PID select ROLES REGEX         set AXSelected on the first match, as clicking a row does
//   axq PID action ROLES REGEX NAME    run the first match's action called NAME, such as a Reminders row's Delete
//   axq PID menu ITEM...               press a menu bar path, such as Edit Delete
//   axq PID place INDEX X Y W H        move and size window INDEX
//   axq PID closedoc DIR               close each window whose document file is inside DIR
//   axq PID manual                     set AXManualAccessibility, so an Electron app builds its AX tree
import ApplicationServices
import Foundation
func attr(_ e: AXUIElement, _ n: String) -> AnyObject? { var v: CFTypeRef?; return AXUIElementCopyAttributeValue(e, n as CFString, &v) == .success ? v : nil }
func kids(_ e: AXUIElement) -> [AXUIElement] { (attr(e, "AXChildren") as? [AXUIElement]) ?? [] }
func str(_ e: AXUIElement, _ n: String) -> String {
    switch attr(e, n) { case let s as String: s; case let v as NSNumber: v.stringValue; default: "" }
}
func frame(_ e: AXUIElement) -> [Double] {
    var p = CGPoint.zero, s = CGSize.zero
    if let v = attr(e, "AXPosition") { AXValueGetValue(v as! AXValue, .cgPoint, &p) }
    if let v = attr(e, "AXSize") { AXValueGetValue(v as! AXValue, .cgSize, &s) }
    return [p.x, p.y, s.width, s.height].map { (Double($0) * 10).rounded() / 10 }
}
let a = CommandLine.arguments
let pid = pid_t(a[1])!
let app = AXUIElementCreateApplication(pid)
AXUIElementSetMessagingTimeout(app, 3)
func matches(_ roles: String, _ re: NSRegularExpression) -> (AXUIElement) -> Bool {
    let want = Set(roles.split(separator: ",").map(String.init))
    return { e in
        guard roles == "*" || want.contains(str(e, "AXRole")) else { return false }
        return ["AXTitle", "AXDescription", "AXValue", "AXHelp"].contains { n in
            let s = str(e, n); return !s.isEmpty && re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
        }
    }
}
func walk(_ e: AXUIElement, _ depth: Int, _ max: Int, _ f: (AXUIElement) -> Bool) -> Bool {
    if f(e) { return true }
    guard depth < max else { return false }
    for c in kids(e) where walk(c, depth + 1, max, f) { return true }
    return false
}
func regex(_ s: String) -> NSRegularExpression { try! NSRegularExpression(pattern: s, options: .caseInsensitive) }
switch a[2] {
case "find":
    let ok = matches(a[3], regex(a[4])), max = a.count > 5 ? Int(a[5])! : 60
    var out: [[String: Any]] = []
    _ = walk(app, 0, max) { e in
        if ok(e) {
            out.append(["role": str(e, "AXRole"), "title": str(e, "AXTitle"), "desc": str(e, "AXDescription"),
                        "value": str(e, "AXValue"), "frame": frame(e), "selected": str(e, "AXSelected"), "doc": str(e, "AXDocument")])
        }
        return false
    }
    print(String(data: try! JSONSerialization.data(withJSONObject: out, options: [.sortedKeys]), encoding: .utf8)!)
case "press":
    let ok = matches(a[3], regex(a[4]))
    var hit: AXUIElement?
    _ = walk(app, 0, 60) { e in if ok(e) { hit = e; return true }; return false }
    guard let hit else { print("no match"); exit(1) }
    print(AXUIElementPerformAction(hit, kAXPressAction as CFString) == .success ? "pressed" : "press failed")
case "select":
    let ok = matches(a[3], regex(a[4]))
    var hit: AXUIElement?
    _ = walk(app, 0, 60) { e in if ok(e) { hit = e; return true }; return false }
    guard let hit else { print("no match"); exit(1) }
    // A table cell is selected through its row.
    let row = str(hit, "AXRole") == "AXCell" ? attr(hit, "AXParent") as! AXUIElement : hit
    print(AXUIElementSetAttributeValue(row, "AXSelected" as CFString, kCFBooleanTrue) == .success ? "selected" : "select failed")
case "action":
    let ok = matches(a[3], regex(a[4]))
    var hit: AXUIElement?
    _ = walk(app, 0, 60) { e in if ok(e) { hit = e; return true }; return false }
    guard let hit else { print("no match"); exit(1) }
    var names: CFArray?
    AXUIElementCopyActionNames(hit, &names)
    guard let name = (names as? [String] ?? []).first(where: { $0 == a[5] || $0.hasPrefix("Name:\(a[5])\n") }) else { print("no action \(a[5])"); exit(1) }
    print(AXUIElementPerformAction(hit, name as CFString) == .success ? "done" : "action failed")
case "menu":
    var e: AXUIElement = attr(app, "AXMenuBar") as! AXUIElement
    for name in a[3...] {
        let items = kids(e).flatMap { [$0] + kids($0) }
        guard let next = items.first(where: { str($0, "AXTitle") == name }) else { print("no menu item \(name)"); exit(1) }
        AXUIElementPerformAction(next, kAXPressAction as CFString)
        usleep(300_000)
        e = next
    }
    print("pressed")
case "place":
    let wins = attr(app, "AXWindows") as? [AXUIElement] ?? []
    let i = Int(a[3])!, n = a[4...7].map { Double($0)! }
    guard i < wins.count else { print("no window \(i)"); exit(1) }
    var p = CGPoint(x: n[0], y: n[1]), s = CGSize(width: n[2], height: n[3])
    AXUIElementSetAttributeValue(wins[i], "AXPosition" as CFString, AXValueCreate(.cgPoint, &p)!)
    AXUIElementSetAttributeValue(wins[i], "AXSize" as CFString, AXValueCreate(.cgSize, &s)!)
    print("placed")
case "closedoc":
    func plain(_ p: String) -> String { p.hasPrefix("/private/") ? String(p.dropFirst(8)) : p }
    for w in attr(app, "AXWindows") as? [AXUIElement] ?? [] {
        guard let doc = attr(w, "AXDocument") as? String, let path = URL(string: doc)?.path,
              plain(path).hasPrefix(plain(a[3]) + "/"), let close = attr(w, "AXCloseButton") else { continue }
        AXUIElementPerformAction(close as! AXUIElement, kAXPressAction as CFString)
        print("closed \(path)")
    }
case "manual":
    print(AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue) == .success ? "on" : "failed")
default:
    print("unknown command"); exit(2)
}
