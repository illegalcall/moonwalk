// Readback of Safari or Finder for the suite: appstate Safari|Finder DIR. Only pages and folders under DIR are named.
import ApplicationServices
import CoreGraphics
import Foundation
func attr(_ e: AXUIElement, _ n: String) -> AnyObject? { var v: CFTypeRef?; return AXUIElementCopyAttributeValue(e, n as CFString, &v) == .success ? v : nil }
func plain(_ p: String) -> String { p.hasPrefix("/private/") ? String(p.dropFirst(8)) : p }
let name = CommandLine.arguments[1], dir = CommandLine.arguments[2]
guard let pid = (CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []).first(where: { $0[kCGWindowOwnerName as String] as? String == name })?[kCGWindowOwnerPID as String] as? Int32,
      let win = attr(AXUIElementCreateApplication(pid), "AXFocusedWindow") else { print("readback: no \(name) window"); exit(0) }
if name == "Finder" {
    let items = ((try? FileManager.default.subpathsOfDirectory(atPath: dir + "/finder-test")) ?? []).filter { !$0.contains(".DS_Store") }.sorted().map { p in
        var d: ObjCBool = false
        FileManager.default.fileExists(atPath: dir + "/finder-test/" + p, isDirectory: &d)
        return p + (d.boolValue ? "/" : "")
    }
    let p = Process(), out = Pipe()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    p.arguments = ["-e", "tell application \"Finder\" to return POSIX path of (target of front Finder window as alias)"]
    (p.standardOutput, p.standardError) = (out, FileHandle.nullDevice)
    try! p.run()
    var folder = plain(String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .newlines))
    if !folder.hasPrefix(dir + "/finder-test") { folder = "(outside the test folder)" }
    if folder.count > 1, folder.hasSuffix("/") { folder.removeLast() }
    print("readback: files \(items) folder \"\(folder)\"")
} else {
    var page: URL?, tabs = 0
    func walk(_ e: AXUIElement) {
        let role = attr(e, "AXRole") as? String ?? ""
        if role == "AXWebArea" { page = page ?? attr(e, "AXURL") as? URL; return }
        if role == "AXRadioButton", attr(e, "AXSubrole") as? String == "AXTabButton" { tabs += 1 }
        for c in (attr(e, "AXChildren") as? [AXUIElement]) ?? [] { walk(c) }
    }
    walk(win as! AXUIElement)
    let path = page.map { $0.isFileURL ? plain($0.path) : "(outside)" } ?? "(no page)"
    print("readback: page \"\(path.hasPrefix(dir + "/safari-test") || path.hasPrefix("(") ? path : "(outside)")\" tabs \(max(tabs, 1))")
}
