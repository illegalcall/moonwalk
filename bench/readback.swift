// Read-only: prints the text, fonts and font sizes of TextEdit's focused text area, or the static texts of Calculator's window.
import AppKit
import ApplicationServices
func attr(_ e: AXUIElement, _ n: String) -> AnyObject? { var v: CFTypeRef?; return AXUIElementCopyAttributeValue(e, n as CFString, &v) == .success ? v : nil }
let appName = CommandLine.arguments[1]
let wins = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
guard let pid = wins.first(where: { $0[kCGWindowOwnerName as String] as? String == appName && $0[kCGWindowLayer as String] as? Int == 0 })?[kCGWindowOwnerPID as String] as? Int32
else { print("readback: no \(appName) window"); exit(0) }
let app = AXUIElementCreateApplication(pid)
if appName == "TextEdit" {
    guard let f = attr(app, kAXFocusedUIElementAttribute), CFGetTypeID(f) == AXUIElementGetTypeID() else { print("readback: no focused element"); exit(0) }
    let e = f as! AXUIElement
    let text = attr(e, kAXValueAttribute) as? String ?? ""
    var range = CFRange(location: 0, length: (text as NSString).length)
    var fonts = Set<String>(), sizes = Set<Int>()
    if let r = AXValueCreate(.cfRange, &range) {
        var v: CFTypeRef?
        if AXUIElementCopyParameterizedAttributeValue(e, kAXAttributedStringForRangeParameterizedAttribute as CFString, r, &v) == .success,
           let s = v as? NSAttributedString {
            s.enumerateAttribute(NSAttributedString.Key("AXFont"), in: NSRange(location: 0, length: s.length)) { f, _, _ in
                if let d = f as? [String: Any], let n = d["AXFontName"] as? String { fonts.insert(n) }
                if let d = f as? [String: Any], let z = d["AXFontSize"] as? Double { sizes.insert(Int(z.rounded())) }
            }
        }
    }
    print("readback: window \"\(attr(attr(app, kAXFocusedWindowAttribute) as! AXUIElement, kAXTitleAttribute) as? String ?? "")\" text \(String(reflecting: text)) fonts \(fonts.sorted()) sizes \(sizes.sorted())")
} else {
    var texts: [String] = []
    func walk(_ e: AXUIElement, _ d: Int) {
        guard d < 20 else { return }
        if attr(e, kAXRoleAttribute) as? String == "AXStaticText", let v = attr(e, kAXValueAttribute) as? String ?? attr(e, kAXDescriptionAttribute) as? String { texts.append(v) }
        for c in (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] { walk(c, d + 1) }
    }
    for w in (attr(app, kAXWindowsAttribute) as? [AXUIElement]) ?? [] { walk(w, 0) }
    print("readback: static texts \(texts)")
}
