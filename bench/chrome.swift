// Readback of the suite's own Chrome instance: chrome PID PAGES_DIR. Prints JSON with the front window's page, title,
// tab count, find bar text and the page's text fields. Says nothing about a page outside PAGES_DIR.
import ApplicationServices
import Foundation
func attr(_ e: AXUIElement, _ n: String) -> AnyObject? { var v: CFTypeRef?; return AXUIElementCopyAttributeValue(e, n as CFString, &v) == .success ? v : nil }
func kids(_ e: AXUIElement) -> [AXUIElement] { (attr(e, "AXChildren") as? [AXUIElement]) ?? [] }
func name(_ e: AXUIElement) -> String {
    for a in ["AXTitle", "AXDescription", "AXPlaceholderValue"] { if let s = attr(e, a) as? String, !s.isEmpty { return s } }
    return ""
}
func plain(_ p: String) -> String { p.hasPrefix("/private/") ? String(p.dropFirst(8)) : p }
let pid = Int32(CommandLine.arguments[1])!, dir = CommandLine.arguments[2]
let app = AXUIElementCreateApplication(pid)
AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
func out(_ d: [String: Any]) -> Never {
    print(String(decoding: try! JSONSerialization.data(withJSONObject: d, options: .sortedKeys), as: UTF8.self)); exit(0)
}
// The find bar is a window of its own, so read every window; the title is the one with the page.
let wins = (attr(app, "AXWindows") as? [AXUIElement]) ?? []
guard !wins.isEmpty else { out(["page": "(no window)"]) }
var page: URL?, tabs = 0, find = "", fields: [String: String] = [:]
func walk(_ e: AXUIElement, inPage: Bool, depth: Int) {
    guard depth < 60 else { return }
    let role = attr(e, "AXRole") as? String ?? ""
    if role == "AXWebArea", page == nil { page = attr(e, "AXURL") as? URL }
    let isPage = inPage || role == "AXWebArea"
    if role == "AXTab" || attr(e, "AXSubrole") as? String == "AXTabButton" { tabs += 1 }
    if role == "AXTextField" || role == "AXSearchField" || role == "AXTextArea" {
        let v = attr(e, "AXValue") as? String ?? ""
        if isPage { fields[name(e)] = v } else if name(e) != "Address and search bar" { find = v }
    }
    for c in kids(e) { walk(c, inPage: isPage, depth: depth + 1) }
}
var win = wins[0]
for w in wins {
    let had = page
    walk(w, inPage: false, depth: 0)
    if had == nil, page != nil { win = w }
}
// With the find bar open Chrome leaves the page out of AX.
guard let page else { out(["page": "(no page)", "find": find]) }
guard page.isFileURL, plain(page.path).hasPrefix(dir + "/") else { out(["page": "(outside)"]) }
let path = plain(page.path) + (page.query.map { "?" + $0 } ?? "")
out(["page": path, "title": attr(win, "AXTitle") as? String ?? "", "tabs": max(tabs, 1), "find": find, "fields": fields])
