import AppKit
import SwiftUI
import Testing
@testable import MoonwalkClient

/// Invented facts of every origin.
func sampleMemory(now: Date = Date(), summary: String = "") -> MemoryState {
    let day = 86_400.0, t = now.timeIntervalSince1970
    func note(_ id: Int, _ text: String, _ ago: Double?, _ origin: String?, _ quote: String?, _ subject: String?) -> MemoryState.Note {
        MemoryState.Note(id: id, text: text, at: ago.map { t - $0 * day } ?? 0, origin: origin, quote: quote, subject: subject)
    }
    return MemoryState(notes: [
        note(6, "Private things go in the Home calendar", 0, "asked", "Private things always go in the Home calendar", "How you like it"),
        note(5, "Maya is your sister", 1, "request", "Maya is my sister, send her the photos", "People"),
        note(4, "You own Harbour Bikes", 11, "request", "Harbour Bikes is mine, change its opening hours", "Work"),
        note(3, "Tom is a friend", nil, "summary", nil, "People"),
        note(2, "Invoices go in the folder Taxes 2026", 14, "typed", nil, "Work"),
        note(1, "Meetings go in the Work calendar", 20, nil, nil, "Work"),
    ], tasks: [.init(id: 1, instruction: "open Notes", state: "done")], summary: summary, readable: true, refused: false)
}

@Test func everyFactSaysWhereItComesFromAndInventsNothing() {
    let now = Date(timeIntervalSince1970: 1_797_600_000)
    let sources = Dictionary(uniqueKeysWithValues: sampleMemory(now: now).notes.map { ($0.id, $0.source(now: now)?.text) })
    let day = { (ago: Double) in Date(timeInterval: -ago * 86_400, since: now).formatted(.dateTime.day().month(.wide)) }
    #expect(sources[6] == "“Private things always go in the Home calendar”, today")
    #expect(sources[5] == "“Maya is my sister, send her the photos”, yesterday")
    #expect(sources[4] == "“Harbour Bikes is mine, change its opening hours”, \(day(11))")
    #expect(sources[3] == "From a summary of earlier requests")
    #expect(sources[2] == "Written by you on this page, \(day(14))")
    #expect(sources[1] == day(20), "a note of an older version has only its date")
    #expect(MemoryState.Note(id: 1, text: "x").source(now: now) == nil)
}

@Test func factsAreGroupedAndFound() {
    let m = sampleMemory()
    #expect(m.groups().map(\.title) == ["How you like it", "People", "Work"] && m.groups().flatMap(\.notes).count == 6)
    #expect(m.groups("harbour hours").flatMap(\.notes).map(\.id) == [4], "the words it comes from are searched too")
    #expect(m.groups("nothing like it").isEmpty)
    var some = m
    some.notes[0].subject = nil
    #expect(some.groups().map(\.title) == ["People", "Work", "Other"])
    for i in some.notes.indices { some.notes[i].subject = nil }
    #expect(some.groups().map(\.title) == [""])
}

@MainActor @Test func aReplyBringsWhatChangedAndWhatItUsed() {
    let m = IslandModel()
    m.micBlocked = false
    m.state.received("agent.message", ["text": "In Home.", "body": "In Home.", "memory": [["kind": "used", "id": 1, "text": "Private things go in Home"], ["kind": "new kind"]]])
    #expect(m.bubble?.notes?.changes == [NoteChange(kind: .used, id: 1, text: "Private things go in Home")])
    #expect(m.answerParts.title == "In Home" && m.bubble?.notes?.changes[0].line == "Used: Private things go in Home")
    m.state.received("agent.message", ["text": "Changed: Tom owns it", "body": "", "memory": [["kind": "changed", "id": 1, "text": "Tom owns it", "old": "You own it"]]])
    #expect(m.bubble?.notes?.changes.first?.old == "You own it" && m.points.isEmpty && m.answerParts.title.isEmpty && m.glassState == .done)
    m.addTurn(ChatMessage(role: .agent, text: "Changed: Tom owns it"))  // the chat brings the same reply
    #expect(m.bubble?.notes != nil)
    m.state.received("agent.message", ["text": "It is late."])
    #expect(m.bubble?.notes == nil && m.answerParts.title == "It is late")
}

@MainActor @Test func typingInALineSavesItAndTheFieldClosesWhenTheServerHasIt() async throws {
    let m = AppModel(defaults: TestDefaults())
    var sent: [String] = []
    m.request = { sent.append("\($0) \($1["id"] ?? "") \($1["text"] ?? "")") }
    m.memory = sampleMemory()
    m.editNote = 4
    let host = NSHostingView(rootView: MemoryPage(model: m).frame(width: 760, height: 900))
    // A borderless window cannot take the keyboard from the app in front.
    let w = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 760, height: 900), styleMask: .borderless, backing: .buffered, defer: true)
    w.isReleasedWhenClosed = false
    w.contentView = host
    host.layoutSubtreeIfNeeded()
    func type(_ text: String) async throws {
        let field = try #require(fields(host).first { $0.isEditable })
        #expect(w.makeFirstResponder(field) && !w.isKeyWindow)
        let editor = try #require(field.currentEditor() as? NSTextView)
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
        // At once: SwiftUI focuses the field itself a moment after it is drawn, which gives it another editor.
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        try await Task.sleep(for: .milliseconds(50))
    }
    #expect(await until { fields(host).first { $0.isEditable }?.stringValue == "You own Harbour Bikes" })
    try await type("Tom owns  Harbour Bikes ")
    #expect(await until { sent == ["memory.list  ", "memory.change 4 Tom owns Harbour Bikes"] } && m.editNote == 4)
    m.memory?.refused = true
    try await Task.sleep(for: .milliseconds(50))
    #expect(m.editNote == 4, "a refused text can be corrected")
    m.memory?.refused = false
    m.memory?.notes[2].text = "Tom owns Harbour Bikes"
    #expect(await until { m.editNote == nil && !fields(host).contains { $0.isEditable } })
    m.editNote = 4
    #expect(await until { fields(host).contains { $0.isEditable } })
    try await type("Tom owns Harbour Bikes")
    #expect(await until { m.editNote == nil } && sent.count == 2, "an unchanged text is not sent")
}
