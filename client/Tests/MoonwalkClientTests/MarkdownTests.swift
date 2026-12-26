import AppKit
import SwiftUI
import Testing
@testable import MoonwalkClient

private let shared = "The folder is shared. Link sharing is set to **Anyone with the link**, so your team can open it."

private func bold(_ s: AttributedString) -> [String] {
    s.runs.filter { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true }.map { String(s[$0.range].characters) }
}

@MainActor private func model(_ text: String, streaming: Bool = false) -> IslandModel {
    let m = IslandModel()
    (m.state.status, m.micBlocked) = (.connected, false)
    m.state.received(streaming ? "agent.message.partial" : "agent.message", ["text": text])
    return m
}

/// The island laid out without a window.
@MainActor private func island(_ m: IslandModel, _ actions: IslandActions = IslandActions()) -> NSView {
    let host = NSHostingView(rootView: IslandView(model: m, actions: actions))
    host.frame = CGRect(origin: .zero, size: host.fittingSize)
    host.layoutSubtreeIfNeeded()
    return host
}

@MainActor func targets(_ v: NSView) -> [ClickTarget] { (v as? ClickTarget).map { [$0] } ?? v.subviews.flatMap(targets) }

@MainActor @Test func theAnswerCardShowsBoldInsteadOfItsSigns() {
    let m = model(shared)
    #expect(m.answerParts.title == "The folder is shared")
    #expect(plain(m.answerParts.body) == "Link sharing is set to Anyone with the link, so your team can open it.")
    #expect(bold(styled(m.answerParts.body)) == ["Anyone with the link"])
    // A sign over the end of the title is closed there and opened again.
    #expect(titleAndRest("**The folder is shared. Anyone with the link can open it, also without an account.**")
        == ("**The folder is shared**", "**Anyone with the link can open it, also without an account.**"))
}

@Test func aHalfWrittenSignNeverShows() {
    for text in [shared, "Set it to *all people* now", "Run `make notes` now", "Open [the agenda](https://example.com/agenda) now", "This is ***very*** good"] {
        for n in 1...text.count {
            let part = String(text.prefix(n)), shown = plain(finishingMarks(part))
            #expect(!shown.contains(/[*`\[\]]|https?:/), "\(part) -> \(shown)")
            #expect(plain(text).hasPrefix(shown), "\(part) -> \(shown)")
        }
        #expect(finishingMarks(text) == text)
    }
    #expect(bold(styled(finishingMarks("set to **Any"))) == ["Any"])
    #expect(finishingMarks("```sh\nls *") == "```sh\nls *")
    #expect(finishingMarks("Look for *.txt and 2 * 3 and a_file") == "Look for *.txt and 2 * 3 and a_file".replacing("*.txt", with: "\\*.txt"))
}

@MainActor @Test func theCardKeepsItsSizeWhenTheClosingSignComes() {
    func size(_ s: String) -> CGSize { island(model("The folder is shared. Link sharing is set to " + s, streaming: true)).frame.size }
    let done = size("**Anyone with the link**")
    #expect(size("**Anyone with the link") == done && size("**Anyone with the link*") == done)
    let link = size("[Anyone with the link](https://example.com/a/long/address/that/is/never/shown)")
    #expect(size("[Anyone with the link") == link && size("[Anyone with the link](https://example.com/a/long/address") == link)
}

@MainActor @Test func theAnswerCardShowsHeadingsListsAndCode() {
    let m = model("## Three things\n\n1. **Book** the room\n2. Call *Maya*\n\n### Later\n- Order the cake\n\n---\n\n```sh\nmake serve\n```")
    #expect(m.answerParts.title == "Three things")
    #expect(m.cardBlocks == [.numbered("1", "**Book** the room"), .numbered("2", "Call *Maya*"), .heading(3, "Later"), .bullet("Order the cake"), .code(language: "sh", text: "make serve")])
    #expect(m.copyable == "make serve")
    #expect(model("It is [here](https://example.com/r).").copyable == "https://example.com/r")
}

@MainActor @Test func aLinkInTheCardOpensOnAClickAndTheRestOfTheCardDoesNot() throws {
    let m = model("The report is ready. You find it in [Reports](https://example.com/r) and in your mail, and it has four pages about sales.")
    var opened: [URL] = []
    var actions = IslandActions()
    actions.link = { opened.append($0) }
    let view = island(m, actions)
    let link = try #require(targets(view).first { $0.accessibilityLabel() == "Open example.com" })
    #expect(link.bounds.width > 40 && link.bounds.width < 70 && link.bounds.height < 24)
    #expect(link.accessibilityPerformPress())
    #expect(opened == [URL(string: "https://example.com/r")!])
}

@Test func signsThatAreNoMarkdownStay() {
    for text in ["file_name_here.txt", "2 * 3 * 4", "2*3*4", "2**3**4", "__init__.py", "*.txt and *.md", "my_file and your_file", "a * b", "~/Dev/my_notes", "snake_case_name = 3", "f(a*b)*c", "It costs 5* or more"] {
        #expect(plain(text) == text)
        #expect(plain(finishingMarks(text)) == text, "\(text) while it is written")
    }
    #expect(plain("**2*3*4** is `2*3*4`, see https://example.com/a_b_c") == "2*3*4 is 2*3*4, see https://example.com/a_b_c")
}

@MainActor @Test func theOtherPlacesShowNoSigns() {
    #expect(oneLine("## Setting **General access** to `Anyone`") == "Setting General access to Anyone")
    #expect(oneLine("1. Open [Reports](https://example.com)") == "1. Open Reports")
    #expect(IslandModel().isQuestion("**Shall I send it?**"))
    let note = drawn("Click **Share** here", font: .systemFont(ofSize: 14, weight: .regular), color: .black)
    #expect(note.string == "Click Share here")
    let font = note.attribute(.font, at: 7, effectiveRange: nil) as? NSFont
    #expect(font?.fontDescriptor.symbolicTraits.contains(.bold) == true && font?.pointSize == 14)
    #expect(drawn("- one\n- two", font: .systemFont(ofSize: 14), color: .black).string == "• one\n• two")
}

/// A path leads to its document, never to a program; a picture on this Mac is drawn, one on the web is a link.
@MainActor @Test func pathsAndPicturesInMarkdownLeadSomewhere() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "mw md \(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let note = dir.appending(path: "a.txt"), picture = dir.appending(path: "p.png")
    try Data("hi".utf8).write(to: note)
    let image = NSImage(size: CGSize(width: 90, height: 60), flipped: false) { NSColor.red.setFill(); $0.fill(); return true }
    try #require(image.tiffRepresentation.flatMap(NSBitmapImageRep.init)?.representation(using: .png, properties: [:])).write(to: picture)
    func link(_ s: String) -> URL? { inline(s).runs.lazy.compactMap(\.link).first }

    #expect(link("[a](\(note.path))")?.path == note.path)
    #expect(link("[a](\(note.absoluteString))")?.path == note.path)
    #expect(link("[home](~/)")?.path == NSHomeDirectory())
    #expect(link("[a](/bin/ls)") == nil && link("[a](\(dir.path)/none.txt)") == nil && link("[a](a.txt)") == nil)
    #expect(link("![pic](https://example.com/a.png)")?.host() == "example.com")
    for s in ["shortcuts://run-shortcut?name=x", "ssh://example.com", "javascript:1"] { #expect(link("[x](\(s))") == nil, "\(s)") }
    for s in ["mailto:a@example.com", "x-apple.systempreferences:com.apple.preference.security"] { #expect(link("[x](\(s))") != nil, "\(s)") }

    let line = "![The chart](\(picture.path))"
    #expect(markdownBlocks("One\n\(line)").last?.text == line && plain(line) == "The chart" && link(line)?.path == picture.path)
    #expect(markdownBlocks("![x](\(dir.path)/none.png)") == [.paragraph("![x](\(dir.path)/none.png)")])
    let host = NSHostingView(rootView: MarkdownText(text: line).frame(width: 300))
    #expect(host.fittingSize.height == 60)
}

@MainActor @Test func aTableHasRowsAndALinkALine() {
    let table = "The mills:\n| Mill | 40 bags | Note |\n|---|--:|:-:|\n| **Pellgrain** | 604 | a \\| b |\n| Harrowfen | 628 |\n\nPellgrain is cheapest."
    #expect(markdownBlocks(table) == [.paragraph("The mills:"), .table([["Mill", "40 bags", "Note"], ["**Pellgrain**", "604", "a | b"], ["Harrowfen", "628", ""]]), .paragraph("Pellgrain is cheapest.")])
    #expect(markdownBlocks("a | b\nc | d") == [.paragraph("a | b\nc | d")] && markdownBlocks("One\n---\nTwo").count == 2)
    #expect(oneLine(table).hasPrefix("The mills: Mill, 40 bags, Note Pellgrain, 604"))
    let host = NSHostingView(rootView: MarkdownText(text: table).frame(width: 500))
    #expect(host.fittingSize.height > 130)

    let link = linked("See [the form](https://example.com) now")
    #expect(link.runs.map { $0.underlineStyle != nil } == [false, true, false])
}
