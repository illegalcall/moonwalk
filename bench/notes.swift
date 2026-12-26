// The suite's hold on Notes. It never prints or changes a note whose id is not in DIR/notes-owned.
//   notes DIR folders        sidebar rows: kind only, and which is selected
//   notes DIR local          select the first folder of the local (not synced) account; fails if there is none
//   notes DIR new [TEXT]     create a new note in the local folder, record it in DIR/notes-owned, and set TEXT
//   notes DIR state          readback of the open note if it is the suite's
//   notes DIR set TEXT       set the open note's text if it is the suite's
//   notes DIR delete         delete the suite's notes
import ApplicationServices
import CoreGraphics
import Foundation
func attr(_ e: AXUIElement, _ n: String) -> AnyObject? { var v: CFTypeRef?; return AXUIElementCopyAttributeValue(e, n as CFString, &v) == .success ? v : nil }
func kids(_ e: AXUIElement) -> [AXUIElement] { (attr(e, "AXChildren") as? [AXUIElement]) ?? [] }
func role(_ e: AXUIElement) -> String { attr(e, "AXRole") as? String ?? "" }
func ident(_ e: AXUIElement) -> String { attr(e, "AXIdentifier") as? String ?? "" }
func noteID(_ s: String) -> String? { s.range(of: "Note[id=").map { String(s[$0.upperBound...].prefix { $0 != "]" && $0 != "," }) } }
func find(_ e: AXUIElement, _ ok: (AXUIElement) -> Bool) -> AXUIElement? {
    if ok(e) { return e }
    for c in kids(e) { if let f = find(c, ok) { return f } }
    return nil
}
func fail(_ s: String) -> Never { print(s); exit(1) }
let dir = CommandLine.arguments[1], cmd = CommandLine.arguments[2]
guard let pid = (CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []).first(where: { $0[kCGWindowOwnerName as String] as? String == "Notes" })?[kCGWindowOwnerPID as String] as? Int32 else { fail("Notes is not running") }
let app = AXUIElementCreateApplication(pid)
guard let win = (attr(app, "AXWindows") as? [AXUIElement])?.first else { fail("Notes has no window") }
let owned = Set(((try? String(contentsOfFile: dir + "/notes-owned", encoding: .utf8)) ?? "").split(separator: "\n").map(String.init))
func editor() -> AXUIElement? { find(win) { role($0) == "AXTextArea" && noteID(ident($0)) != nil } }
func ownedEditor() -> AXUIElement? { editor().flatMap { owned.contains(noteID(ident($0))!) ? $0 : nil } }

func allNoteIDs(_ root: AXUIElement) -> Set<String> {
    var ids: Set<String> = [], stack = [root]
    while let e = stack.popLast() {
        if let id = noteID(ident(e)) { ids.insert(id); continue }
        stack += kids(e)
    }
    return ids
}

func selectLocal(_ listOnly: Bool) {
    if let o = find(win, { role($0) == "AXOutline" }),
       let r = kids(o).first(where: { r in find(r) { ident($0) == "Account[id=LocalAccount]" } != nil }), attr(r, "AXDisclosing") as? Bool != true {
        print("expand local account: \(AXUIElementSetAttributeValue(r, "AXDisclosing" as CFString, kCFBooleanTrue).rawValue)")
        usleep(800_000)
    }
    guard let outline = find(win, { role($0) == "AXOutline" }) else { fail("no sidebar") }
    var local = false, target: AXUIElement?
    for r in kids(outline) where role(r) == "AXRow" {
        let header = find(r) { ident($0).contains("Account[id=") }.map(ident) ?? ""
        if !header.isEmpty && find(r, { ident($0).hasPrefix("Account[id=") }) != nil { local = header.contains("LocalAccount") }
        let folder = find(r) { ident($0).contains("Folder") } != nil
        if listOnly { print(header.hasPrefix("Account[") ? (local ? "local account" : "account") : folder ? "  folder" : "  other", "selected:", attr(r, "AXSelected") as? Bool ?? false) }
        if local, folder, !header.hasPrefix("Account["), target == nil { target = r }
    }
    if !listOnly {
        guard let target else { fail("no folder in a local account") }
        AXUIElementSetAttributeValue(target, "AXSelected" as CFString, kCFBooleanTrue)
        usleep(800_000)
        guard attr(target, "AXSelected") as? Bool == true else { fail("the local folder is not selected") }
        print("local folder selected")
    }
}

switch cmd {
case "folders", "local":
    selectLocal(cmd == "folders")
case "new":
    selectLocal(false)
    let existing = allNoteIDs(win)
    guard let btn = find(win, { role($0) == "AXButton" && ((attr($0, "AXDescription") as? String) == "New Note" || (attr($0, "AXTitle") as? String) == "New Note") })
            ?? attr(app, "AXMenuBar").flatMap({ find($0 as! AXUIElement) { role($0) == "AXMenuItem" && attr($0, "AXTitle") as? String == "New Note" } }) else {
        fail("no New Note button")
    }
    AXUIElementPerformAction(btn, kAXPressAction as CFString)
    var created: (AXUIElement, String)?
    for _ in 0..<40 {
        usleep(100_000)
        if let e = editor(), let id = noteID(ident(e)), !existing.contains(id),
           (attr(e, "AXValue") as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            created = (e, id); break
        }
    }
    guard let (e, id) = created else { fail("new note did not appear") }
    let path = dir + "/notes-owned"
    let next = (owned.union([id])).sorted().map { $0 + "\n" }.joined()
    try? next.write(toFile: path, atomically: true, encoding: .utf8)
    print("new note: \(id)")
    if CommandLine.arguments.count > 3 {
        print("set: \(AXUIElementSetAttributeValue(e, "AXValue" as CFString, CommandLine.arguments[3] as CFString).rawValue)")
    }
case "state":
    guard let e = ownedEditor() else { fail("readback: the open note is not the suite's") }
    print("readback: note \(String(reflecting: attr(e, "AXValue") as? String ?? ""))")
case "set":
    guard let e = ownedEditor() else { fail("the open note is not the suite's") }
    print("set: \(AXUIElementSetAttributeValue(e, "AXValue" as CFString, CommandLine.arguments[3] as CFString).rawValue)")
case "delete":
    // Only with Notes in front, one row selected, and both that row and the open note being the suite's.
    func rows() -> [(AXUIElement, String)] {
        guard let table = find(win, { role($0) == "AXTable" && ident($0).contains("NoteList") }) else { return [] }
        return kids(table).filter { role($0) == "AXRow" }.compactMap { r in find(r) { noteID(ident($0)) != nil }.map { (r, noteID(ident($0))!) } }
    }
    func deleteItem() -> AXUIElement? {
        attr(app, "AXMenuBar").flatMap { find($0 as! AXUIElement) { role($0) == "AXMenuItem" && attr($0, "AXTitle") as? String == "Delete Note" } }
    }
    var left = owned
    for id in owned {
        let before = rows()
        guard let row = before.first(where: { $0.1 == id })?.0 else { print("\(id) is not in the list"); continue }
        // The menu command is "Delete Note" only while the list has focus; in the editor it deletes text.
        if let table = find(win, { role($0) == "AXTable" && ident($0).contains("NoteList") }) { AXUIElementSetAttributeValue(table, "AXFocused" as CFString, kCFBooleanTrue) }
        AXUIElementSetAttributeValue(row, "AXSelected" as CFString, kCFBooleanTrue)
        usleep(900_000)
        let selected = rows().filter { attr($0.0, "AXSelected") as? Bool == true }.map(\.1)
        guard selected == [id], let e = editor(), noteID(ident(e)) == id else { print("\(id) not deleted: it is not the only selected, open note"); continue }
        let text = (attr(e, "AXValue") as? String ?? "").lowercased()
        // MW_NOTE_WORDS: comma list of other texts the suite's own notes may hold (the unseen tasks' answers).
        let words = (ProcessInfo.processInfo.environment["MW_NOTE_WORDS"] ?? "").split(separator: ",").map { $0.lowercased() }
        guard text.isEmpty || text.hasPrefix("moonwalk test") || words.contains(where: { text.contains($0) }) else { print("\(id) not deleted: unexpected text"); continue }
        guard attr(app, "AXFrontmost") as? Bool == true else { print("\(id) not deleted: Notes is not in front"); continue }
        guard let item = deleteItem() else { print("\(id) not deleted: no Delete Note command"); continue }
        AXUIElementPerformAction(item, kAXPressAction as CFString)
        usleep(1_200_000)
        let after = Set(rows().map(\.1)), gone = Set(before.map(\.1)).subtracting(after)
        print("\(id) deleted: \(gone == [id]); rows \(before.count) -> \(after.count)")
        if gone == [id] { left.remove(id) }
    }
    try? left.sorted().map { $0 + "\n" }.joined().write(toFile: dir + "/notes-owned", atomically: true, encoding: .utf8)
    if !left.isEmpty { fail("\(left.count) test notes left") }
default: fail("usage: notes DIR folders|local|state|set TEXT|delete")
}
