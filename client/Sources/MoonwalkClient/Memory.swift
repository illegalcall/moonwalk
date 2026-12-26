import SwiftUI

private typealias W = Look.Window

/// What a request did with the notes: from `agent.message` `memory`.
public struct NoteChange: Equatable, Sendable {
    public enum Kind: String, Sendable { case kept, changed, forgot, used, refused }
    var kind: Kind
    var id: Int?
    var text = ""
    var old = ""

    init(kind: Kind, id: Int? = nil, text: String = "", old: String = "") { (self.kind, self.id, self.text, self.old) = (kind, id, text, old) }

    init?(_ d: [String: Any]) {
        guard let kind = (d["kind"] as? String).flatMap(Kind.init) else { return nil }
        self.init(kind: kind, id: d["id"] as? Int, text: d["text"] as? String ?? "", old: d["old"] as? String ?? "")
    }

    /// The line under an answer.
    var line: String {
        switch kind {
        case .kept: "I’ll remember: \(text)"
        case .changed: "Changed: \(text)"
        case .forgot: "Forgot: \(old)"
        case .used: "Used: \(text)"
        case .refused: "I did not change what I remember"
        }
    }
}

/// The changes a reply comes with, and its text without the lines about them.
public struct ReplyNotes: Equatable, Sendable {
    var changes: [NoteChange]
    var body: String

    init?(_ message: [String: Any]) {
        let changes = (message["memory"] as? [[String: Any]] ?? []).compactMap(NoteChange.init)
        guard !changes.isEmpty else { return nil }
        (self.changes, body) = (changes, message["body"] as? String ?? message["text"] as? String ?? "")
    }
}

extension MemoryState.Note {
    /// "today", "yesterday" or "3 December"; nil when it is not known.
    func day(now: Date = Date(), calendar: Calendar = .current) -> String? {
        guard let at, at > 0 else { return nil }
        let date = Date(timeIntervalSince1970: at)
        if calendar.isDate(date, inSameDayAs: now) { return "today" }
        if let y = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: y) { return "yesterday" }
        let style = Date.FormatStyle.dateTime.day().month(.wide)
        return date.formatted(calendar.isDate(date, equalTo: now, toGranularity: .year) ? style : style.year())
    }

    /// Where it comes from, with its symbol. A note of an older version has only its date.
    func source(now: Date = Date()) -> (symbol: String, text: String)? {
        let words = quote.map { "“\($0)”" }
        let (symbol, text): (String, String?) = switch origin {
        case "asked", "request": ("quote.opening", words)
        case "summary": ("text.alignleft", "From a summary of earlier requests")
        case "typed": ("pencil", "Written by you on this page")
        default: ("calendar", nil)
        }
        let parts = [text, day(now: now)].compactMap { $0 }
        return parts.isEmpty ? nil : (symbol, parts.joined(separator: ", "))
    }
}

extension MemoryState {
    /// The notes that contain every word of `search`, below their subject. Without any subject there is one group
    /// without a title; else those without one come last.
    func groups(_ search: String = "") -> [(title: String, notes: [Note])] {
        let words = search.split(whereSeparator: \.isWhitespace)
        let found = notes.filter { n in words.allSatisfy { w in [n.text, n.quote ?? "", n.subject ?? ""].contains { $0.localizedStandardContains(w) } } }
        let sorted = notes.contains { $0.subject != nil }
        let bySubject = Dictionary(grouping: found) { $0.subject ?? "" }
        return bySubject.keys.sorted { a, b in a.isEmpty != b.isEmpty ? b.isEmpty : a.localizedStandardCompare(b) == .orderedAscending }
            .map { (sorted && $0.isEmpty ? "Other" : $0, bySubject[$0]!) }
    }
}

/// Everything moonwalk knows about the user, each line with where it comes from.
struct MemoryPage: View {
    @Bindable var model: AppModel
    @State var search = ""
    @State var searching = false
    @State var showsSummary = false
    @State private var confirming = false

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 10) {
                        Text("Memory").font(W.pageTitle).accessibilityAddTraits(.isHeader)
                        Spacer(minLength: 16)
                        if searching { SearchField(placeholder: "Search what moonwalk knows", text: $search) {}.frame(maxWidth: 260) }
                        if model.memory?.notes.isEmpty == false {
                            Button { (searching, search) = (!searching, "") } label: { Image(systemName: searching ? "xmark" : "magnifyingglass") }
                                .buttonStyle(RoundStyle()).accessibilityLabel(searching ? "Close search" : "Search")
                        }
                    }
                    if let memory = model.memory { content(memory) } else { ProgressView().controlSize(.small).padding(.top, 24) }
                }
                .padding(W.pagePadding)
            }
            .onChange(of: model.openNote, initial: true) {
                guard let id = model.openNote else { return }
                search = ""
                DispatchQueue.main.async { proxy.scrollTo(id, anchor: .center) }  // after the rows are there
            }
        }
        .onAppear { model.request("memory.list", [:]) }
        .onDisappear { (model.openNote, model.editNote) = (nil, nil) }
        .confirmationDialog("Forget all facts?", isPresented: $confirming) {
            Button("Forget all facts", role: .destructive) { model.request("memory.forget", ["all": true]) }
        }
    }

    @ViewBuilder private func content(_ memory: MemoryState) -> some View {
        let groups = memory.groups(search)
        if memory.readable == false {
            Notice(title: "moonwalk cannot read its memory file", detail: "This page may leave out what was kept before.", bad: true) { EmptyView() }
                .padding(.top, 12)
        }
        if memory.notes.isEmpty, memory.readable != false {
            EmptyNote("bookmark", "Nothing remembered yet", "Say “remember that my desk is on the third floor”. What moonwalk knows about you is on this page.")
                .frame(minHeight: 260)
        } else if groups.isEmpty, !memory.notes.isEmpty {
            EmptyNote("magnifyingglass", "Nothing found", "No fact has these words.").frame(minHeight: 260)
        }
        ForEach(groups, id: \.title) { group in
            VStack(alignment: .leading, spacing: 4) {
                if !group.title.isEmpty { GroupTitle(group.title) }
                Rows { ForEach(group.notes) { NoteRow(model: model, note: $0).id($0.id) } }
            }
            .padding(.top, 24)
        }
        VStack(alignment: .leading, spacing: 6) {
            if !memory.tasks.isEmpty || memory.summary?.isEmpty == false || memory.notes.count > 1 { GroupTitle("Everything") }
            Rows {
                if let summary = memory.summary, !summary.isEmpty {
                    SettingRow(title: "Summary of earlier requests", detail: showsSummary ? summary : "Facts in it are not sorted into lines yet. Say what is wrong and moonwalk changes it.") {
                        Button(showsSummary ? "Hide" : "Show") { showsSummary.toggle() }.buttonStyle(PillStyle()).accessibilityLabel(showsSummary ? "Hide the summary" : "Show the summary")
                    }
                }
                if !memory.tasks.isEmpty {
                    SettingRow(title: "Recent requests", detail: "moonwalk also knows what you said in them. Clearing them forgets that and the facts taken from them, not what you asked it to remember.") {
                        Button("Clear") { model.request("memory.forget", ["tasks": true]) }.buttonStyle(PillStyle()).accessibilityLabel("Clear recent requests")
                    }
                }
                if memory.notes.count > 1 {
                    SettingRow(title: "All facts", detail: "\(memory.notes.count) facts") { Button("Forget all…") { confirming = true }.buttonStyle(PillStyle()) }
                }
            }
            if !memory.notes.isEmpty {
                Text("Kept on this Mac. The agent gets these facts with your requests.").font(W.small).foregroundStyle(W.dim)
            }
        }
        .padding(.top, 24)
    }
}

/// One fact with its origin. A click opens it for typing; the buttons show while the pointer is on it.
struct NoteRow: View {
    let model: AppModel
    let note: MemoryState.Note
    @State var draft = ""
    @State private var over = false
    @FocusState private var typing: Bool

    var body: some View {
        let editing = model.editNote == note.id, lit = over || editing || model.openNote == note.id
        VStack(alignment: .leading, spacing: 6) {
            if editing { field } else {
                HStack(alignment: .center, spacing: 8) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(note.text).font(W.body).fixedSize(horizontal: false, vertical: true)
                        source
                    }
                    Spacer(minLength: 8)
                    HStack(spacing: 8) {
                        Button("Change", action: edit).buttonStyle(PillStyle())
                        Button("Forget", action: forget).buttonStyle(PillStyle())
                    }
                    .opacity(lit ? 1 : 0).allowsHitTesting(lit).accessibilityHidden(true)
                }
            }
        }
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, minHeight: W.row, alignment: .leading)
        .background { RoundedRectangle(cornerRadius: W.sidebarRowRadius, style: .continuous).fill(lit ? W.tile : .clear).padding(.horizontal, -10) }
        .contentShape(Rectangle())
        .onHover { over = $0 }
        .onTapGesture { if !editing { edit() } }
        .accessibilityElement(children: editing ? .contain : .combine)
        .accessibilityAction(named: "Change", edit)
        .accessibilityAction(named: "Forget", forget)
        .onChange(of: editing, initial: true) { if editing { (draft, typing) = (note.text, true) } }
        // The field closes when the server has the new text.
        .onChange(of: note) { if editing { model.editNote = nil } }
    }

    @ViewBuilder private var source: some View {
        if let source = note.source() {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: source.symbol).font(.system(size: 10, weight: .medium)).frame(width: 14).accessibilityHidden(true)
                Text(source.text).font(W.secondary).lineLimit(3).fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(W.dim)
        }
    }

    private var field: some View {
        let shape = RoundedRectangle(cornerRadius: W.tileRadius, style: .continuous)
        return VStack(alignment: .leading, spacing: 8) {
            TextField("Fact", text: $draft, axis: .vertical).textFieldStyle(.plain).font(W.body).focused($typing).onSubmit(save).onExitCommand { model.editNote = nil }
                .padding(.horizontal, 11).padding(.vertical, 8)
                .background(W.tile, in: shape).overlay { shape.strokeBorder(W.ink.opacity(0.7), lineWidth: 1.2) }
            source
            if model.memory?.refused == true {
                Text("Not kept: it is empty or looks like a password, key or card number.").font(W.secondary).foregroundStyle(Look.failure)
            }
            HStack(spacing: 8) {
                Button("Save", action: save).buttonStyle(PillStyle(strong: true))
                Button("Cancel") { model.editNote = nil }.buttonStyle(PillStyle())
                Button("Forget", action: forget).buttonStyle(PillStyle())
            }
        }
    }

    private func edit() { (model.editNote, model.openNote) = (note.id, nil) }
    private func forget() { model.request("memory.forget", ["id": note.id]) }
    private func save() {
        let text = draft.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if text == note.text { model.editNote = nil } else { model.request("memory.change", ["id": note.id, "text": text]) }
    }
}

// MARK: On the glass

/// What a request changed in the notes, when that is the whole reply.
struct NotesCard: View {
    let changes: [NoteChange]
    let open: (Int?, Bool) -> Void
    @Environment(\.glassTone) private var tone

    var body: some View {
        VStack(alignment: .leading, spacing: Look.space(3)) {
            ForEach(Array(changes.enumerated()), id: \.offset) { _, c in
                HStack(spacing: Look.space(3)) {
                    if c.kind == .kept { StepMark(status: .done).frame(width: 26, height: 26) }
                    VStack(alignment: .leading, spacing: 2) {
                        switch c.kind {
                        case .kept, .used:
                            title("I’ll remember that")
                            detail(c.text)
                        case .changed:
                            detail("Changed")
                            detail(c.old).strikethrough()
                            title(c.text)
                        case .forgot:
                            title("Forgotten")
                            detail(c.old).strikethrough()
                        case .refused: title(c.line)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if c.kind == .kept { CardButton(title: "Change") { open(c.id, true) } }
                }
                .accessibilityElement(children: .contain)
            }
        }
        .glassScrim()
    }

    private func title(_ s: String) -> some View {
        glassText(inline(s)).font(Look.what).tracking(Look.whatTracking).fixedSize(horizontal: false, vertical: true).onGlass()
    }
    private func detail(_ s: String) -> Text { glassText(inline(s)).font(Look.detail).foregroundStyle(tone.ink.opacity(Look.detailOpacity)) }
}

/// A line under an answer: the note it used, or what it changed. A click opens it on the Memory page.
struct NoteLine: View {
    let change: NoteChange
    let open: (Int?, Bool) -> Void
    @Environment(\.glassTone) private var tone

    var body: some View {
        VStack(spacing: 0) {
            Rectangle().fill(tone.hairline).frame(height: 1)
            HStack(spacing: Look.space(2)) {
                Image(systemName: "bookmark.fill").font(.system(size: 10)).accessibilityHidden(true)
                Text(oneLine(change.line)).font(Look.detail).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).accessibilityHidden(true)
            }
            .onGlass(opacity: Look.detailOpacity)
            .frame(height: 34)
        }
        .glassScrim()
        .help(change.line)
        .firstClick(change.line, hint: "Opens Memory") { open(change.id, false) }
    }
}
