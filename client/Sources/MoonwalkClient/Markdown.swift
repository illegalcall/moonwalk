import AppKit
import SwiftUI

/// Block structure of a reply; inline styling is left to AttributedString.
enum MarkdownBlock: Equatable {
    case heading(Int, String)
    case bullet(String)
    case numbered(String, String)
    case code(language: String, text: String)
    case paragraph(String)
    /// The first row holds the names of the columns.
    case table([[String]])
    /// A line that is only a picture on this Mac, and that line.
    case picture(URL, String)

    var text: String {
        switch self {
        case .table(let rows): rows.map { $0.joined(separator: ", ") }.joined(separator: "\n")
        case .heading(_, let s), .bullet(let s), .numbered(_, let s), .code(_, let s), .paragraph(let s), .picture(_, let s): s
        }
    }
}

/// The cells of a line of a table, nil for any other line.
private func cells(_ line: String) -> [String]? {
    var t = line.trimmingCharacters(in: .whitespaces).replacing("\\|", with: "\u{0}")
    guard t.contains("|") else { return nil }
    if t.hasPrefix("|") { t.removeFirst() }
    if t.hasSuffix("|") { t.removeLast() }
    return t.components(separatedBy: "|").map { $0.replacing("\u{0}", with: "|").trimmingCharacters(in: .whitespaces) }
}

func markdownBlocks(_ text: String) -> [MarkdownBlock] {
    var blocks: [MarkdownBlock] = [], paragraph: [String] = [], code: (String, [String])?
    func flush() {
        if !paragraph.isEmpty { blocks.append(.paragraph(paragraph.joined(separator: "\n"))) }
        paragraph = []
    }
    for line in text.components(separatedBy: "\n") {
        let t = line.trimmingCharacters(in: .whitespaces)
        if let open = code {
            if t.hasPrefix("```") {
                blocks.append(.code(language: open.0, text: open.1.joined(separator: "\n")))
                code = nil
            } else { code?.1.append(line) }
        } else if t.hasPrefix("```") {
            flush()
            code = (String(t.dropFirst(3)).trimmingCharacters(in: .whitespaces), [])
        } else if t.isEmpty || t.wholeMatch(of: /-{3,}|\*{3,}|_{3,}/) != nil {
            flush()
        } else if let hashes = t.firstIndex(where: { $0 != "#" }), hashes != t.startIndex, t.distance(from: t.startIndex, to: hashes) <= 6,
                  t[hashes] == " " {
            flush()
            blocks.append(.heading(t.distance(from: t.startIndex, to: hashes), String(t[hashes...]).trimmingCharacters(in: .whitespaces)))
        } else if t.hasPrefix("- ") || t.hasPrefix("* ") || t.hasPrefix("• ") {
            flush()
            blocks.append(.bullet(String(t.dropFirst(2))))
        } else if let dot = t.firstIndex(of: "."), dot != t.startIndex, t[..<dot].allSatisfy(\.isNumber),
                  t[t.index(after: dot)...].hasPrefix(" ") {
            flush()
            blocks.append(.numbered(String(t[..<dot]), String(t[t.index(dot, offsetBy: 2)...])))
        } else if let row = cells(t), case .table(var rows)? = blocks.last, paragraph.isEmpty {
            rows.append((0..<rows[0].count).map { $0 < row.count ? row[$0] : "" })
            blocks[blocks.count - 1] = .table(rows)
        } else if let marks = cells(t), marks.allSatisfy({ $0.wholeMatch(of: /:?-+:?/) != nil }), let head = paragraph.last.flatMap(cells), head.count == marks.count {
            paragraph.removeLast()
            flush()
            blocks.append(.table([head]))
        } else if let m = t.wholeMatch(of: /!\[[^\]]*\]\((.+)\)/), let file = localFile(String(m.1)) {
            flush()
            blocks.append(.picture(file, t))
        } else {
            paragraph.append(line)
        }
    }
    if let open = code { blocks.append(.code(language: open.0, text: open.1.joined(separator: "\n"))) }
    flush()
    return blocks
}

/// A line's text with signs that are no Markdown escaped: in a name (__init__.py), a sum (2*3*4), a file pattern (*.txt).
/// Code and addresses stay as they are.
private func escapingPlainSigns(_ s: String) -> String {
    guard s.contains("*") || s.contains("__") else { return s }
    return s.replacing(/\\.|(`+)[\s\S]*?\1|https?:\/\/\S+|__[a-z0-9]+(?:_[a-z0-9]+)*__|\*+(?=\.[A-Za-z])|(\*+)?[A-Za-z0-9_.()]+(?:(?:\*|\*\*(?=[0-9]))[A-Za-z0-9_.(]+)+/) { m in
        let t = String(m.0)
        if t.hasPrefix("\\") || t.hasPrefix("`") || t.hasPrefix("http") { return t }
        if t.hasPrefix("__") { return t.replacing("_", with: "\\_") }
        guard let lead = m.2 else { return t.hasPrefix("*") ? (t == "*" ? "\\*" : t) : t.replacing("*", with: "\\*") }
        return lead == "**" ? "**" + t.dropFirst(2).replacing("*", with: "\\*") : t
    }
}

/// A folder or document on this Mac that Markdown names by its path or `file:` address.
func localFile(_ s: String) -> URL? {
    if s.lowercased().hasPrefix("file:") { return localDocument(s) }
    guard s.hasPrefix("/") || s.hasPrefix("~/") else { return nil }
    let path = (s as NSString).expandingTildeInPath
    return [path, path.removingPercentEncoding ?? path].lazy.compactMap { localDocument(URL(filePath: $0).absoluteString) }.first
}

/// Bold, italic, code and links inside a line. A picture is a link to it, and a path leads to its file.
func inline(_ s: String) -> AttributedString {
    // Markdown reads no address with a space in it, which paths often have.
    let s = escapingPlainSigns(s).replacing(/\]\(((?:~?\/|file:)[^)]*)\)/) { "](\($0.1.replacing(" ", with: "%20")))" }
    guard var text = try? AttributedString(markdown: s, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)) else { return AttributedString(s) }
    for run in text.runs {
        guard let url = run.link ?? run.imageURL else { continue }
        text[run.range].imageURL = nil
        text[run.range].link = switch url.scheme?.lowercased() {
        case nil, "file": localFile(url.relativeString)
        case "http", "https", "mailto", "x-apple.systempreferences": url
        default: nil
        }
    }
    return text
}

/// The same with underlined links, for text in the colour of its links.
func linked(_ s: String) -> AttributedString {
    var text = inline(s)
    for run in text.runs where run.link != nil { text[run.range].underlineStyle = .single }
    return text
}

/// Markdown as one text with the same lines: a list item gets a dot, a heading is bold.
func styled(_ markdown: String) -> AttributedString {
    var all = AttributedString()
    for (i, line) in markdown.components(separatedBy: "\n").enumerated() {
        if i > 0 { all += AttributedString("\n") }
        switch markdownBlocks(line).first {
        case .heading(_, let s): all += inline(s).mergingAttributes(.init([.inlinePresentationIntent: InlinePresentationIntent.stronglyEmphasized.rawValue]))
        case .bullet(let s): all += AttributedString("• ") + inline(s)
        case .numbered(let n, let s): all += AttributedString("\(n). ") + inline(s)
        case .paragraph(let s), .picture(_, let s): all += inline(s)
        case .table, .code, nil: break
        }
    }
    return all
}

/// The words of a text without its Markdown signs.
func plain(_ markdown: String) -> String { String(styled(markdown).characters) }

/// The same for text drawn without SwiftUI.
func drawn(_ markdown: String, font: NSFont, color: NSColor) -> NSAttributedString {
    let out = NSMutableAttributedString(), text = styled(markdown)
    for run in text.runs {
        let intent = run.inlinePresentationIntent ?? []
        var f = intent.contains(.code) ? NSFont.monospacedSystemFont(ofSize: font.pointSize, weight: .semibold) : font
        var traits = f.fontDescriptor.symbolicTraits
        if intent.contains(.stronglyEmphasized) { traits.insert(.bold) }
        if intent.contains(.emphasized) { traits.insert(.italic) }
        if traits != f.fontDescriptor.symbolicTraits { f = NSFont(descriptor: f.fontDescriptor.withSymbolicTraits(traits), size: f.pointSize) ?? f }
        var look: [NSAttributedString.Key: Any] = [.font: f, .foregroundColor: color]
        if run.link != nil { look[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        out.append(NSAttributedString(string: String(text[run.range].characters), attributes: look))
    }
    return out
}

/// The signs `line` opens and does not close, and where each stands. `end` leaves out a sign that is only half there.
private func openMarks(_ line: String) -> (marks: [(mark: String, at: Int)], end: Int) {
    let c = Array(line)
    var open: [(mark: String, at: Int)] = [], end = c.count, i = 0
    while i < c.count {
        let sign = c[i]
        if sign == "\\" { i += 2; continue }
        guard "`*_~".contains(sign) else { i += 1; continue }
        var n = 1
        while i + n < c.count, c[i + n] == sign { n += 1 }
        let next = i + n < c.count ? c[i + n] : nil, before = i > 0 ? c[i - 1] : nil
        if sign == "`" {
            var j = i + n, closed = false
            while j < c.count, !closed {
                guard c[j] == "`" else { j += 1; continue }
                var k = 1
                while j + k < c.count, c[j + k] == "`" { k += 1 }
                closed = k == n
                j += k
            }
            if closed { i = j; continue }
            open.append((String(repeating: "`", count: n), i))
            break
        }
        var left = n
        let after = before.map { !$0.isWhitespace } == true, inWord = sign == "_" && next.map { $0.isLetter || $0.isNumber } == true
        if after, !inWord {
            while let last = open.last, last.mark.first == sign, last.mark.count <= left { left -= last.mark.count; open.removeLast() }
        }
        if left > 0 {
            if let next {
                let single = left == 1 && !(next.isLetter || "\"“`[".contains(next))
                let word = before.map { $0.isLetter || $0.isNumber } == true
                if !next.isWhitespace, !single, !(sign == "_" && word), sign != "~" || left == 2 {
                    open.append((String(repeating: sign, count: left), i + n - left))
                }
            } else if !after || open.last?.mark.first == sign { end = i + n - left }
        }
        i += n
    }
    return (open, end)
}

/// A reply that is still being written, as it will look once its last signs are closed: "**Any" is bold already, and
/// a link shows its words. So no sign flashes, and the text keeps its size when the closing sign comes.
func finishingMarks(_ text: String) -> String {
    let cut = text.lastIndex(of: "\n").map(text.index(after:)) ?? text.startIndex
    let before = text[..<cut], line = text[cut...]
    if before.components(separatedBy: "\n").count(where: { $0.trimmingCharacters(in: .whitespaces).hasPrefix("```") }) % 2 == 1 { return text }
    if line.trimmingCharacters(in: .whitespaces).wholeMatch(of: /[-*•+]{1,3}|#{1,6}|\d{1,2}[.)]|`{1,2}|```\w*/) != nil { return String(before) }
    var s = escapingPlainSigns(String(line))
    if openMarks(s).marks.last?.mark.hasPrefix("`") != true,
       let link = s.firstMatch(of: /(^|[^\w\]])!?\[(|[^\[\]]*\p{L}[^\[\]]*)(?:\](?:\([^)\s]*)?)?$/) {
        s.replaceSubrange(link.range, with: String(link.1) + String(link.2))
    }
    var (marks, end) = openMarks(s)
    let c = Array(s)
    func trim() { while end > 0, c[end - 1].isWhitespace { end -= 1 } }
    if !marks.isEmpty || end < c.count { trim() }
    while let last = marks.last, last.at + last.mark.count >= end { end = min(end, last.at); marks.removeLast(); trim() }
    return before + String(c[..<end]) + marks.reversed().map(\.mark).joined()
}

/// An answer's first sentence or heading as its title, and the rest. A short answer is all title, or only when it is
/// one sentence. A sign that goes over the end of the title is closed there and opened again in the rest.
func titleAndRest(_ answer: String, shortIsTitle: Bool = true) -> (title: String, body: String) {
    let text = answer.trimmingCharacters(in: .whitespacesAndNewlines)
    let firstLine = text.components(separatedBy: "\n").first ?? text
    let first = markdownBlocks(firstLine).first
    if case .heading(_, let s) = first {
        return (s.replacing(/[.:]([*_]*)$/) { $0.1 }, String(text.dropFirst(firstLine.count)).trimmingCharacters(in: .whitespacesAndNewlines))
    }
    switch cells(firstLine) == nil ? first : markdownBlocks(text).first {
    case .bullet, .picture, .table: return ("", text)
    default: break
    }
    let shown = plain(text)
    if shown.count <= 64, !text.contains("\n"), shortIsTitle || shown.firstRange(of: /[.!?]\s/) == nil { return (text.replacing(/\.([*_]*)$/) { $0.1 }, "") }
    // A list item is no title.
    if replyPoints(firstLine) == [firstLine], let end = firstLine.firstRange(of: /[.!?][*_]*(\s|$)|:[*_]*$/) {
        let sentence = String(firstLine[..<end.upperBound]).trimmingCharacters(in: .whitespaces)
        let open = openMarks(escapingPlainSigns(sentence)).marks.map(\.mark)
        let rest = String(text.dropFirst(sentence.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        if plain(sentence).count <= 90, !open.contains(where: { $0.hasPrefix("`") }) {
            let title = sentence.replacing(/[.:]([*_]*)$/) { $0.1 } + open.reversed().joined()  // a title has no full stop
            return (title, rest.isEmpty ? "" : open.joined() + rest)
        }
    }
    return ("", text)
}

// MARK: On glass

/// Marks the words of a link, so a click on them can be found in the laid out text.
private struct LinkMark: TextAttribute { let url: URL }

/// Markdown text in the glass's own ink; a link is underlined.
func glassText(_ s: AttributedString) -> Text {
    s.runs.reduce(Text(verbatim: "")) { all, run in
        var piece = AttributedString(s[run.range])
        guard let url = run.link else { return Text("\(all)\(Text(piece))") }
        piece.link = nil
        piece.underlineStyle = .single
        return Text("\(all)\(Text(piece).customAttribute(LinkMark(url: url)))")
    }
}

extension View {
    /// Opens the links of the texts in here on the first click; the rest of a card stays its own control.
    func linkClicks(_ open: @escaping (URL) -> Void) -> some View {
        overlayPreferenceValue(Text.LayoutKey.self) { texts in
            GeometryReader { g in
                let links = texts.flatMap { t in
                    t.layout.flatMap { line in line.compactMap { run in run[LinkMark.self].map { ($0.url, run.typographicBounds.rect.offsetBy(dx: g[t.origin].x, dy: g[t.origin].y)) } } }
                }
                ForEach(Array(links.enumerated()), id: \.offset) { _, link in
                    Color.clear.frame(width: link.1.width, height: link.1.height)
                        .firstClick("Open \(link.0.host() ?? "link")") { open(link.0) }
                        .position(x: link.1.midX, y: link.1.midY)
                }
            }
        }
    }
}
