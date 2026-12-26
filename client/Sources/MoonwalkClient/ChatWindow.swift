import AVKit
import AppKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit

private typealias W = Look.Window

/// Something the agent made with `create_artifact`: slides, a page, a document, code, an image or a video.
public struct ArtifactItem: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var title: String
    public var kind: String
    public var mime: String
    public var filename: String
    public var size: Int
    public var createdAt: Double
    public var instruction: String?
    public var contentUrl: String
    public var previewText: String?

    enum CodingKeys: String, CodingKey {
        case id, title, kind, mime, filename, size, instruction
        case createdAt = "created_at"
        case contentUrl = "content_url"
        case previewText = "preview_text"
    }

    public init(id: String, title: String, kind: String, mime: String = "", filename: String = "", size: Int = 0,
                createdAt: Double = 0, instruction: String? = nil, contentUrl: String? = nil, previewText: String? = nil) {
        (self.id, self.title, self.kind, self.mime, self.filename, self.size) = (id, title, kind, mime, filename, size)
        (self.createdAt, self.instruction, self.previewText) = (createdAt, instruction, previewText)
        self.contentUrl = contentUrl ?? "/artifacts/\(id)/content"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? "Untitled"
        kind = (try? c.decodeIfPresent(String.self, forKey: .kind)) ?? "code"
        mime = (try? c.decodeIfPresent(String.self, forKey: .mime)) ?? ""
        filename = (try? c.decodeIfPresent(String.self, forKey: .filename)) ?? ""
        size = (try? c.decodeIfPresent(Double.self, forKey: .size)).map(Int.init) ?? 0
        createdAt = (try? c.decodeIfPresent(Double.self, forKey: .createdAt)) ?? 0
        instruction = try? c.decodeIfPresent(String.self, forKey: .instruction)
        previewText = try? c.decodeIfPresent(String.self, forKey: .previewText)
        // Only this server's artifact paths are fetched, whatever the message says.
        let url = (try? c.decodeIfPresent(String.self, forKey: .contentUrl)) ?? ""
        contentUrl = url.hasPrefix("/artifacts/") && !url.contains("..") ? url : "/artifacts/\(id)/content"
    }

    var icon: String {
        switch kind {
        case "slides": "rectangle.on.rectangle.angled"
        case "html": "globe"
        case "markdown": "doc.richtext"
        case "svg": "scribble.variable"
        case "code": "chevron.left.forwardslash.chevron.right"
        case "image": "photo"
        case "video": "play.rectangle"
        default: "doc"
        }
    }

    var kindTitle: String { ["html": "Page", "svg": "Drawing", "markdown": "Text"][kind] ?? kind.capitalized }

    /// Rendered by the web view.
    var isWeb: Bool { ["slides", "html", "svg"].contains(kind) }

    /// A file name without path parts, for Save As and the temporary copy.
    var safeFilename: String {
        let ext = (filename as NSString).pathExtension.filter { $0.isLetter || $0.isNumber }
        var base = ((filename as NSString).deletingPathExtension as NSString).lastPathComponent
            .filter { $0.isLetter || $0.isNumber || "-_ ".contains($0) }
        if base.isEmpty { base = id.filter { $0.isLetter || $0.isNumber } }
        return ext.isEmpty ? base : "\(base).\(ext)"
    }
}

struct ArtifactList: Decodable { var items: [ArtifactItem] }

/// One entry in the session's thread.
struct ChatMessage: Identifiable, Equatable {
    enum Role: Equatable { case user, agent, error }
    let id = UUID()
    var role: Role
    var text: String
    /// "voice" or "typed" for the user's instructions.
    var source: String?
    var artifact: ArtifactItem?
    var at = Date()
    /// The files that came directly after `artifact`.
    var more: [ArtifactItem] = []
}

/// Speech in pieces directly after each other as one message, with the time of its first piece; files after each other too.
func joinedSpeech(_ messages: [ChatMessage]) -> [ChatMessage] {
    var all: [ChatMessage] = [], last = Date.distantPast
    for m in messages {
        if m.source == "voice", all.last?.source == "voice", m.at.timeIntervalSince(last) <= 30 { all[all.count - 1].text += " " + m.text }
        else if m.text.isEmpty, let file = m.artifact, all.last?.artifact != nil, all.last?.text.isEmpty == true { all[all.count - 1].more.append(file) }
        else { all.append(m) }
        last = m.at
    }
    return all
}

/// Loaded content of the selected artifact.
enum ArtifactPreview: Equatable {
    case text(String)
    case image(Data)
    case video(URL)
    case failed(String)

    var failed: Bool { if case .failed = self { true } else { false } }
}

/// An artifact that is still being written, with what can be shown of it.
struct Draft: Equatable {
    var item: ArtifactItem
    var text: String
}

/// The session's thread and the artifact library behind the Chat window.
@MainActor @Observable public final class ChatStore {
    var messages: [ChatMessage] = [] {
        didSet {
            thread = joinedSpeech(messages)
            if messages.count > oldValue.count, let m = messages.last, m.id != oldValue.last?.id, m.at >= started { added(m) }
        }
    }
    private let started = Date()
    @ObservationIgnored private var restored = false
    /// The messages as the window shows them.
    private(set) var thread: [ChatMessage] = []
    /// Saved artifacts from `GET /artifacts`, newest first.
    var library: [ArtifactItem] = []
    var selectedId: String?
    var preview: ArtifactPreview? {
        // A page is drawn later than its text is loaded; ArtifactWebView says when.
        didSet { drawn = preview != nil && selected?.isWeb == false }
    }
    /// The preview is ready to be seen.
    var drawn = false { didSet { tell() } }
    var showPreview = false { didSet { tell() } }
    var draft = ""
    var notice: String?
    /// The island's state, for the goal, queue and Stop button.
    var state = LauncherState()
    /// The floating bar, whose line the running task shows.
    @ObservationIgnored var island: IslandModel?
    var windowVisible = false
    /// The window is open and not covered.
    var onScreen = false { didSet { tell() } }

    @ObservationIgnored var api: ServerAPI? {
        // The Tasks page shows files too, so the list does not wait for the Chat window.
        didSet { if api != nil { Task { await loadLibrary(); await loadLast() } } }
    }
    @ObservationIgnored var send: (String) -> Void = { _ in }
    @ObservationIgnored var stop: () -> Void = {}
    @ObservationIgnored var talk: () -> Void = {}
    /// From `artifact.writing`, until the finished artifact with the same id is there.
    private(set) var drafts: [Draft] = []
    /// The page that stands in the pane as it was written, until the finished one is drawn.
    private(set) var growing: Draft?
    /// How far the user scrolled the growing page.
    @ObservationIgnored var scrolled: () async -> Double = { 0 }
    /// What the pane showed before it opened on a draft.
    @ObservationIgnored private var before: (file: String?, pane: Bool, window: Bool)?
    /// Closes the window, unless the user works in it.
    @ObservationIgnored var close: () -> Void = {}

    /// Opens the window, on an artifact when given; `focus` false leaves keyboard focus where it is.
    @ObservationIgnored var open: (_ artifact: String?, _ focus: Bool) -> Void = { _, _ in }
    /// An artifact arrived; the island offers it.
    @ObservationIgnored var created: (ArtifactItem) -> Void = { _ in }
    /// Sends `artifact.preview` to the server.
    @ObservationIgnored var report: ([String: String]) -> Void = { _ in }
    @ObservationIgnored private var told: [String: String] = [:]
    /// A message was added to the thread; the island shows the latest ones.
    @ObservationIgnored var added: (ChatMessage) -> Void = { _ in }
    /// Seconds a page gets to draw something.
    @ObservationIgnored var pageLimit = 8.0
    @ObservationIgnored var openFile: (URL) -> Bool = { openOutside($0) }
    /// Asks where to save a file of this name; nil when the user cancels.
    @ObservationIgnored var askWhere: (String) -> URL? = { name in
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        return panel.runModal() == .OK ? panel.url : nil
    }
    /// Asks for the files of a page's file field; nil when the user cancels.
    @ObservationIgnored var chooseFiles: (WKOpenPanelParameters) -> [URL]? = { wanted in
        let panel = NSOpenPanel()
        (panel.allowsMultipleSelection, panel.canChooseDirectories) = (wanted.allowsMultipleSelection, wanted.allowsDirectories)
        return panel.runModal() == .OK ? panel.urls : nil
    }
    /// Shows a page's message on its window; a page nobody can see gets no answer.
    @ObservationIgnored var ask: @MainActor (NSAlert, NSWindow?) async -> NSApplication.ModalResponse = { alert, window in
        guard let window, window.isVisible else { return .cancel }
        return await alert.beginSheetModal(for: window)
    }
    @ObservationIgnored var loadTask: Task<Void, Never>?

    public init() {}

    /// The session's artifacts and the saved ones, newest first, each once.
    var artifacts: [ArtifactItem] {
        var seen = Set<String>()
        return (drafts.map(\.item) + messages.compactMap(\.artifact).reversed() + library).filter { seen.insert($0.id).inserted }
    }

    var selected: ArtifactItem? { artifacts.first { $0.id == selectedId } }

    /// A message from the events channel, or `input.text.append` for an instruction this client sent.
    func received(_ type: String, _ data: Data) {
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let text = (obj["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        switch type {
        case "input.text.append", "transcript.final":
            // Filler ("mm-hmm") is not an instruction; the reply on show stays.
            guard !text.isEmpty, obj["filler"] as? Bool != true else { return }
            messages.append(ChatMessage(role: .user, text: text, source: type == "transcript.final" ? "voice" : "typed"))
        case "transcript.dropped":
            if obj["reason"] as? String == "not_directed", messages.last?.source == "voice" { messages.removeLast() }
        case "agent.message":
            guard !text.isEmpty else { return }
            messages.append(ChatMessage(role: .agent, text: text))
        case "error":
            messages.append(ChatMessage(role: .error, text: obj["message"] as? String ?? "error"))
        case "artifact.writing":
            struct Written: Decodable { var artifact: ArtifactItem; var content: String? }
            guard let w = try? JSONDecoder().decode(Written.self, from: data) else { return log("cannot read artifact.writing") }
            if let text = w.content { write(w.artifact, text) } else { drop(w.artifact.id) }
        case "artifact.created":
            struct Created: Decodable { var artifact: ArtifactItem; var auto_open: Bool? }
            guard let c = try? JSONDecoder().decode(Created.self, from: data) else { return log("cannot read artifact.created") }
            let drafted = drafts.contains { $0.item.id == c.artifact.id }
            drafts.removeAll { $0.item.id == c.artifact.id }
            // Another draft that does not come goes back to this file.
            if drafts.isEmpty { before = nil } else if drafted || c.auto_open == true { before = (c.artifact.id, true, true) }
            messages.append(ChatMessage(role: .agent, text: "", artifact: c.artifact))
            library.removeAll { $0.id == c.artifact.id }
            created(c.artifact)
            // The user may have closed its draft or gone on to another file.
            if drafted { if selectedId == c.artifact.id { load(keeping: true) } } else if c.auto_open == true { open(c.artifact.id, false) }
        case "chat.open":
            let artifact = obj["artifact"] as? String
            open(artifact, artifact == nil)
        default: break
        }
    }

    private func write(_ a: ArtifactItem, _ text: String) {
        if let i = drafts.firstIndex(where: { $0.item.id == a.id }) { drafts[i].text = text } else {
            before = before ?? (selectedId, showPreview, windowVisible)
            drafts.append(Draft(item: a, text: text))
            open(a.id, false)
        }
        if selectedId == a.id { showDraft() }
    }

    private func showDraft() {
        guard let d = drafts.first(where: { $0.item.id == selectedId }) else { return }
        if d.item.isWeb { growing = d } else { preview = .text(d.text) }
    }

    /// The artifact does not come: what was shown of it goes, and the pane and the window are as they were before.
    private func drop(_ id: String) {
        guard drafts.contains(where: { $0.item.id == id }) else { return }
        drafts.removeAll { $0.item.id == id }
        defer { if drafts.isEmpty { before = nil } }
        guard selectedId == id else { return }
        (selectedId, showPreview) = (before?.file, before?.pane == true)
        load()
        if before?.window == false { close() }
    }

    /// The server that wrote them is gone.
    func dropDrafts() { drafts.map(\.item.id).forEach(drop) }

    /// Tells the server whether the user can see the selected artifact, when that changed.
    private func tell() {
        guard let id = selectedId, !drafts.contains(where: { $0.item.id == id }) else { return }
        var now = ["id": id]
        if case .failed(let why)? = preview { (now["state"], now["reason"]) = ("failed", why) }
        else if drawn { now["state"] = onScreen && showPreview ? "shown" : "hidden" }
        else { return }
        guard now != told else { return }
        told = now
        report(now)
    }

    func submit() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        send(text)
        draft = ""
    }

    func loadLibrary() async {
        guard let api else { return }
        do { library = (try await api.call("GET", "/artifacts?limit=200") as ArtifactList).items } catch {
            if windowVisible { notice = "Your saved files could not be loaded: \(error.localizedDescription)" }
        }
        // The artifact was chosen before the list or the server was there.
        if selected != nil, preview == nil ? loadTask == nil : preview?.failed == true { load() }
    }

    /// The last conversation before this start of the app: the last requests with less than an hour between them.
    func loadLast() async {
        guard !restored, let api, let data = try? await api.raw("GET", "/telemetry/requests?limit=50"),
              let list: TelemetryList<TelemetryRequest> = try? decodeTelemetry(data), !restored else { return }
        restored = true
        func end(_ r: TelemetryRequest) -> Double { r.startedAt + Double(r.durationMs ?? 0) / 1000 }
        // A file is saved shortly before the request ends.
        func files(_ r: TelemetryRequest, before next: TelemetryRequest? = nil) -> [ArtifactItem] {
            let until = min(r.durationMs == nil ? .infinity : end(r) + 5, next?.startedAt ?? started.timeIntervalSince1970)
            return library.filter { $0.createdAt >= r.startedAt && $0.createdAt < until }
        }
        var last: [TelemetryRequest] = []
        // Without an answer and a file it was speech not meant for moonwalk.
        for r in list.items where r.date < started && (r.status != "done" || r.reply?.isEmpty == false || !files(r).isEmpty) {
            if let next = last.first, next.startedAt - end(r) > 3600 { break }
            last.insert(r, at: 0)
        }
        var old: [ChatMessage] = []
        for (i, r) in last.enumerated() {
            let at = Date(timeIntervalSince1970: end(r)), reply = r.reply ?? ""
            // The turn after a wait has the words of the request that waited.
            if r.source != "watch" || !old.contains(where: { $0.text == r.instruction }) { old.append(ChatMessage(role: .user, text: r.instruction, source: r.source, at: r.date)) }
            old += files(r, before: i + 1 < last.count ? last[i + 1] : nil).reversed().map { ChatMessage(role: .agent, text: "", artifact: $0, at: at) }
            if !reply.isEmpty || !["done", "waiting"].contains(r.status) { old.append(ChatMessage(role: r.failed ? .error : .agent, text: reply.isEmpty ? (r.failed ? r.outcome : "Stopped.") : reply, at: at)) }
        }
        messages.insert(contentsOf: old, at: 0)
    }

    /// Shows the preview pane on `id` and loads its content.
    func select(_ id: String) {
        defer { showPreview = true }
        if id == selectedId, let preview, !preview.failed { return }
        selectedId = id
        load()
    }

    /// Loads the selected artifact, again after a failure. `keeping`: what is shown of it stays until then.
    func load(keeping: Bool = false) {
        loadTask?.cancel()
        loadTask = nil
        guard !drafts.contains(where: { $0.item.id == selectedId }) else {
            (preview, growing) = (nil, nil)
            return showDraft()
        }
        if !keeping { (preview, growing) = (nil, nil) }
        notice = nil
        guard let a = selected else { return }
        loadTask = Task { [weak self] in
            let p = await self?.content(a)
            guard !Task.isCancelled, let self, self.selectedId == a.id else { return }
            self.preview = p
            if p?.failed == true { self.growing = nil }
        }
    }

    /// The page of `id` was drawn, or could not be for the reason given.
    func rendered(_ id: String, failure why: String?) {
        guard id == selectedId else { return }
        if let why { preview = .failed(why) } else { drawn = true }
        growing = nil
    }

    /// The picture of an image artifact, for the island's answer card.
    func images(_ a: ArtifactItem) async -> [NSImage] {
        guard a.kind == "image", case .image(let data) = await content(a) else { return [] }
        return [NSImage(data: data)].compactMap { $0 }
    }

    /// The small picture of a file for the conversation, drawn once. Pages are drawn one after the other.
    func thumbnail(_ a: ArtifactItem) async -> NSImage? {
        guard api != nil else { return nil }
        if let task = thumbnails[a.id] { return await task.value }
        let before = a.isWeb ? lastPage : nil
        let task = Task { [api] () -> NSImage? in
            guard a.kind == "image" || a.isWeb, let data = try? await api?.raw("GET", a.contentUrl) else { return nil }
            if a.isWeb {
                _ = await before?.value
                return await ArtifactWebView.picture(String(decoding: data, as: UTF8.self), kind: a.kind)
            }
            return await Task.detached {
                let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 880] as CFDictionary
                return CGImageSourceCreateWithData(data as CFData, nil).flatMap { CGImageSourceCreateThumbnailAtIndex($0, 0, options) }
            }.value.map { NSImage(cgImage: $0, size: .zero) }
        }
        thumbnails[a.id] = task
        if a.isWeb { lastPage = task }
        let image = await task.value
        if image == nil { thumbnails[a.id] = nil }
        return image
    }
    @ObservationIgnored private var thumbnails: [String: Task<NSImage?, Never>] = [:]
    @ObservationIgnored private var lastPage: Task<NSImage?, Never>?

    private func content(_ a: ArtifactItem) async -> ArtifactPreview {
        guard let api else { return .failed("The server is not running.") }
        do {
            let data = try await api.raw("GET", a.contentUrl)
            guard !data.isEmpty else { return .failed("The file is empty.") }
            switch a.kind {
            case "image":
                return NSImage(data: data)?.isValid == true ? .image(data) : .failed("This Mac cannot read the image.")
            case "video":
                let url = try Self.writeTemporary(a, data)
                let playable = (try? await AVURLAsset(url: url).load(.isPlayable)) == true
                return playable ? .video(url) : .failed("This Mac cannot play the video.")
            default: return .text(String(decoding: data, as: UTF8.self))
            }
        } catch ServerAPI.Failure.missing {
            return .failed("The saved file is gone.")
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Copies the artifact to a private temporary folder of its own, for the video player and other apps.
    static func writeTemporary(_ a: ArtifactItem, _ data: Data) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appending(path: "moonwalk-artifacts")
            .appending(path: a.id.filter { $0.isLetter || $0.isNumber })
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = dir.appending(path: a.safeFilename)
        try data.write(to: url, options: [.atomic])
        return url
    }

    private func bytes(_ a: ArtifactItem) async throws -> Data {
        switch preview {
        case .text(let s) where selectedId == a.id: return Data(s.utf8)
        case .image(let d) where selectedId == a.id: return d
        case .video(let u) where selectedId == a.id: return try Data(contentsOf: u)
        default:
            guard let api else { throw ServerAPI.Failure.refused("The server is not running.") }
            return try await api.raw("GET", a.contentUrl)
        }
    }

    func saveAs(_ a: ArtifactItem) {
        guard let url = askWhere(a.safeFilename) else { return }
        Task { await save(a, to: url) }
    }

    func save(_ a: ArtifactItem, to url: URL) async {
        do { try await bytes(a).write(to: url, options: .atomic) } catch { notice = "The file could not be saved: \(error.localizedDescription)" }
    }

    func copy(_ a: ArtifactItem, to pb: NSPasteboard = .general) async {
        do {
            let data = try await bytes(a)
            let item: any NSPasteboardWriting = switch a.kind {
            case "image": NSImage(data: data) ?? NSImage()
            case "video": try Self.writeTemporary(a, data) as NSURL
            default: String(decoding: data, as: UTF8.self) as NSString
            }
            pb.clearContents()
            if !pb.writeObjects([item]) { notice = "The file could not be copied." }
        } catch {
            notice = "The file could not be copied: \(error.localizedDescription)"
        }
    }

    /// Opens a copy in the default app for its type, which is the browser for pages and slides.
    func openExternally(_ a: ArtifactItem) async {
        do {
            if !openFile(try Self.writeTemporary(a, try await bytes(a))) { notice = "No app can open \(a.safeFilename)." }
        } catch {
            notice = "The file could not be opened: \(error.localizedDescription)"
        }
    }

    func delete(_ a: ArtifactItem) {
        Task {
            do {
                guard let api else { throw ServerAPI.Failure.refused("The server is not running.") }
                _ = try await api.raw("DELETE", "/artifacts/\(a.id)")
                library.removeAll { $0.id == a.id }
                for i in messages.indices where messages[i].artifact?.id == a.id { messages[i].artifact = nil }
                messages.removeAll { $0.text.isEmpty && $0.artifact == nil && $0.role == .agent }
                if selectedId == a.id { (selectedId, preview) = (nil, nil) }
            } catch { notice = "The file could not be deleted: \(error.localizedDescription)" }
        }
    }
}

// MARK: Markdown

struct MarkdownText: View {
    let text: String
    /// Body text size; headings are larger and code a point smaller.
    var size: CGFloat = 15
    /// Code stands on a tile; without it, behind a line at its left.
    var boxes = true
    var selects = true

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(markdownBlocks(text).enumerated()), id: \.offset) { i, block in
                switch block {
                case .heading(let level, let s):
                    Text(linked(s)).font(.system(size: size + (level == 1 ? 5 : level == 2 ? 2 : 0), weight: .semibold)).padding(.top, i == 0 ? 0 : 8)
                case .bullet(let s):
                    HStack(alignment: .firstTextBaseline, spacing: 8) { Text("•").foregroundStyle(W.dim); Text(linked(s)) }
                case .numbered(let n, let s):
                    HStack(alignment: .firstTextBaseline, spacing: 8) { Text("\(n).").monospacedDigit().foregroundStyle(W.dim); Text(linked(s)) }
                case .code(let lang, let s):
                    CodeBlock(language: lang, text: s, size: size - 2, box: boxes, selects: selects)
                case .paragraph(let s):
                    Text(linked(s))
                case .table(let rows):
                    TableRows(rows: rows, line: W.line) { cell, name in Text(linked(cell)).fontWeight(name ? .semibold : nil) }
                case .picture(let file, let s):
                    if let image = NSImage(contentsOf: file) {
                        Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: image.size.width * min(1, 420 / image.size.height))
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .accessibilityLabel(String(inline(s).characters))
                    } else {
                        Text(linked(s))
                    }
                }
            }
        }
        .font(.system(size: size))
        .lineSpacing(3)
        .tint(W.ink)
        .selectable(selects)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// A table with a thin line under each row. A column of short values with a number stands at the right.
struct TableRows<Cell: View>: View {
    let rows: [[String]]
    let line: Color
    /// The view of a cell, with true for the names: the first row and the first column.
    @ViewBuilder let cell: (String, Bool) -> Cell

    private func right(_ column: Int) -> Bool {
        let values = rows.dropFirst().map { $0[column] }
        return column > 0 && values.contains { $0.contains(where: \.isNumber) } && values.allSatisfy { $0.count <= 14 }
    }

    var body: some View {
        Grid(alignment: .topLeading, horizontalSpacing: 18, verticalSpacing: 9) {
            ForEach(Array(rows.enumerated()), id: \.offset) { i, row in
                GridRow {
                    ForEach(Array(row.enumerated()), id: \.offset) { j, text in
                        cell(text, i == 0 || j == 0).multilineTextAlignment(right(j) ? .trailing : .leading)
                            .frame(maxWidth: .infinity, alignment: right(j) ? .trailing : .leading).opacity(i == 0 ? 0.65 : 1)
                    }
                }
                if i < rows.count - 1 { line.frame(height: 1).gridCellUnsizedAxes(.horizontal) }
            }
        }
        .padding(.top, 8).padding(.bottom, 4)
    }
}

private extension View {
    @ViewBuilder func selectable(_ on: Bool) -> some View { if on { textSelection(.enabled) } else { self } }
}

struct CodeBlock: View {
    let language: String
    let text: String
    var size: CGFloat = 13
    var box = true
    var selects = true

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(language.isEmpty ? "Code" : language).font(W.small).foregroundStyle(W.dim)
                Spacer()
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                .buttonStyle(.plain).font(W.small.weight(.medium))
            }
            ScrollView(.horizontal) {
                Text(text).font(.system(size: size, design: .monospaced)).lineSpacing(2).selectable(selects).fixedSize()
            }
        }
        .padding(box ? 12 : 0)
        .padding(.leading, box ? 0 : 14)
        .background { if box { RoundedRectangle(cornerRadius: W.tileRadius, style: .continuous).fill(W.tile) } }
        .overlay(alignment: .leading) { if !box { W.bar.frame(width: 2) } }
    }
}

// MARK: Window content

/// One surface: the conversation at the left, the open file at the right, a hairline between them.
struct ChatView: View {
    @Bindable var store: ChatStore
    /// The width of the file's side, changed by dragging the hairline.
    @State private var paneWidth: CGFloat = 500
    @State private var dragStart: CGFloat?
    @Environment(\.colorScheme) private var scheme

    static let stripHeight: CGFloat = 52
    /// Lines longer than this are hard to read.
    private static let column: CGFloat = 720
    private static let running = "running"

    var body: some View {
        GeometryReader { g in
            HStack(spacing: 0) {
                VStack(spacing: 0) {
                    strip.frame(height: Self.stripHeight)
                    conversation
                }
                if store.showPreview {
                    W.line.frame(width: 1).overlay { handle(g.size.width) }.zIndex(1)
                    ArtifactPane(store: store).frame(width: fitted(paneWidth, g.size.width))
                }
            }
        }
        .environment(\.glassTone, scheme == .dark ? .dark : .light)
        .glassWindow(wash: AnyShapeStyle(Look.Chat.surface), solid: Look.Chat.solid)
    }

    private func fitted(_ width: CGFloat, _ total: CGFloat) -> CGFloat { min(max(width, 320), max(320, total - 340)) }

    private func handle(_ total: CGFloat) -> some View {
        Color.clear.frame(width: 9).contentShape(Rectangle())
            .pointerStyle(.columnResize)
            .gesture(DragGesture(coordinateSpace: .global).onChanged { d in
                if dragStart == nil { dragStart = fitted(paneWidth, total) }
                paneWidth = fitted(dragStart! - d.translation.width, total)
            }.onEnded { _ in dragStart = nil })
            .accessibilityHidden(true)
    }

    /// Beside the window's buttons.
    private var strip: some View {
        HStack(spacing: 12) {
            Text("Chat").font(W.cardTitle).accessibilityAddTraits(.isHeader)
            Spacer()
            if !store.showPreview, !store.artifacts.isEmpty {
                LineButton("sidebar.right", "Show the files") {
                    if store.selectedId == nil, let first = store.artifacts.first { store.select(first.id) } else { store.showPreview = true }
                }
            }
        }
        .padding(.leading, 96)
        .padding(.trailing, 20)
    }

    private var conversation: some View {
        VStack(spacing: 0) {
            if let n = store.notice {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Look.failure).accessibilityLabel("Failed")
                    Text(n).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    LineButton("xmark", "Close") { store.notice = nil }
                }
                .frame(maxWidth: Self.column)
                .padding(.horizontal, Look.Chat.margin).padding(.bottom, 8)
            }
            if store.messages.isEmpty, !store.state.active {
                EmptyNote("text.bubble", "Nothing said yet", "What you ask, the answers, and the files moonwalk makes for you appear here.")
            } else {
                thread
            }
            Composer(store: store)
                .frame(maxWidth: Self.column)
                .padding(.horizontal, Look.Chat.margin)
                .padding(.top, 10)
                .padding(.bottom, 14)
        }
    }

    private var thread: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(store.thread) { m in
                        ChatEntry(message: m, thumbnail: store.thumbnail) { store.select($0) }.id(m.id)
                    }
                    if store.state.active {
                        VStack(alignment: .leading, spacing: 8) {
                            RunningLine(activity: store.island?.activity, stop: store.stop)
                            if let next = store.state.queue.first {
                                Text(store.state.queue.count == 1 ? "Next: \(next)" : "Next: \(next), and \(store.state.queue.count - 1) more")
                                    .font(Look.Chat.said).foregroundStyle(W.dim).lineLimit(1)
                            }
                        }
                        .padding(.top, 10)
                        .id(Self.running)
                    }
                }
                .frame(maxWidth: Self.column)
                .padding(.horizontal, Look.Chat.margin)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity)
            }
            .defaultScrollAnchor(.bottom, for: .sizeChanges)
            .onChange(of: store.messages.count, initial: true) { toEnd(proxy) }
            .onChange(of: store.state.active) { toEnd(proxy) }
        }
    }

    private func toEnd(_ proxy: ScrollViewProxy) {
        if store.state.active { proxy.scrollTo(Self.running, anchor: .bottom) }
        else if let last = store.thread.last { proxy.scrollTo(last.id, anchor: .bottom) }
    }
}

/// The field for the next request. A view of its own, so that a change in it does not build the conversation again.
private struct Composer: View {
    @Bindable var store: ChatStore
    @State private var fieldHeight: CGFloat = 20
    private static let field = NSFont.systemFont(ofSize: 16)

    var body: some View {
        let empty = store.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(alignment: .bottom, spacing: 13) {
            Button(action: store.talk) { Image(systemName: store.state.mic ? "mic.fill" : "mic").font(.system(size: 17, weight: .semibold)) }
                .buttonStyle(DiscStyle())
                .help(store.state.mic ? "Stop listening" : "Talk")
                .accessibilityLabel(store.state.mic ? "Stop listening" : "Talk")
            ComposerField(text: $store.draft, placeholder: "Say or type the next thing",
                          font: Self.field, height: fieldHeight, onSubmit: store.submit)
                // The text as it wraps in the field gives the field its height, up to six lines.
                .background(alignment: .top) {
                    Text(store.draft + " ").font(Font(Self.field)).lineLimit(6).fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading).hidden()
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { fieldHeight = ceil($0) }
                }
                .padding(.vertical, 9)
            LineButton("arrow.up", "Send", size: 19, action: store.submit)
                .help("Send (Return). Shift and Return start a new line.")
                .disabled(empty)
                .frame(height: Look.Chat.disc)
        }
    }
}

/// The app's round disc: white with a dark symbol, dark with a white one in the light appearance.
private struct DiscStyle: ButtonStyle {
    @Environment(\.glassTone) private var tone
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.foregroundStyle(tone.onSolid).frame(width: Look.Chat.disc, height: Look.Chat.disc)
            .background(tone.solid, in: Circle()).contentShape(Circle()).opacity(configuration.isPressed ? 0.8 : 1)
    }
}

/// A symbol without a shape around it.
struct LineButton: View {
    let symbol: String, name: String
    var size: CGFloat
    let action: () -> Void
    @State private var over = false

    init(_ symbol: String, _ name: String, size: CGFloat = 15, action: @escaping () -> Void) {
        (self.symbol, self.name, self.size, self.action) = (symbol, name, size, action)
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: size, weight: .medium)).foregroundStyle(W.ink.opacity(over ? 0.7 : 1))
                .frame(width: 30, height: 30).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { over = $0 }
        .help(name)
        .accessibilityLabel(name)
    }
}

/// What moonwalk does now, where its answer will stand, with the floating bar's icon and words.
struct RunningLine: View {
    let activity: Activity?
    let stop: () -> Void
    @Environment(\.glassTone) private var tone

    var body: some View {
        let line = activity?.text ?? "Thinking"
        HStack(spacing: 13) {
            Circle().fill(tone.solid).frame(width: Look.Chat.disc, height: Look.Chat.disc)
                .overlay { ActivityIcon(kind: activity?.kind ?? .think, color: tone.onSolid) }
            ZStack(alignment: .leading) {
                Text(line).font(.system(size: 17, weight: .semibold)).lineLimit(1).help(line).id(line).transition(.handover)
            }
            .animation(Look.fade, value: line)
            Spacer(minLength: 8)
            LineButton("stop.fill", "Stop task", size: 14, action: stop)
        }
    }
}

/// What the user said is a bubble on the right; the answer stands below it, the first sentence of a longer one bold.
struct ChatEntry: View {
    let message: ChatMessage
    /// Selectable text takes most of the time a row needs to appear, so a row that only scrolls past stays without it.
    @State private var selects = false
    var thumbnail: (ArtifactItem) async -> NSImage? = { _ in nil }
    let open: (String) -> Void

    init(message: ChatMessage, thumbnail: @escaping (ArtifactItem) async -> NSImage? = { _ in nil }, open: @escaping (String) -> Void) {
        (self.message, self.thumbnail, self.open) = (message, thumbnail, open)
    }

    var body: some View {
        // In a stack a row is known to be one view; without it the lazy stack builds every row to count them.
        VStack(alignment: .leading, spacing: 0) { entry }.task {
            try? await Task.sleep(for: .milliseconds(300))
            if !Task.isCancelled { selects = true }
        }
    }

    @ViewBuilder private var entry: some View {
        let time = message.at.formatted(date: .omitted, time: .shortened)
        switch message.role {
        case .user:
            Text(message.text).font(.system(size: 16)).lineSpacing(2).selectable(selects)
                .writingDirection(strategy: .contentBased).multilineTextAlignment(strategy: .writingDirectionBased)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(W.tile, in: RoundedRectangle(cornerRadius: 17, style: .continuous))
                .padding(.leading, 60).frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.top, 24).padding(.bottom, 8)
                .help((message.source == "voice" ? "Said at " : "Typed at ") + time)
                .accessibilityLabel("You: \(message.text)")
        case .agent:
            VStack(alignment: .leading, spacing: 4) {
                if !message.text.isEmpty { answer }
                if let a = message.artifact {
                    // Two pages stand beside each other; a picture has its own row.
                    let files = [a] + message.more, pages = files.filter { ["html", "slides"].contains($0.kind) }
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(files.filter { !pages.contains($0) }) { a in FilePreview(artifact: a, thumbnail: thumbnail) { open(a.id) } }
                        if !pages.isEmpty {
                            LazyVGrid(columns: Array(repeating: GridItem(.flexible(maximum: 300), spacing: 14, alignment: .topLeading), count: 2), alignment: .leading, spacing: 14) {
                                ForEach(pages) { a in FilePreview(artifact: a, thumbnail: thumbnail) { open(a.id) } }
                            }
                        }
                    }
                    .padding(.top, 5).padding(.bottom, 8)
                }
            }
            .padding(.top, 4)
            .help(time)
        case .error:
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Look.failure).accessibilityLabel("Failed")
                Text(message.text).lineSpacing(3).selectable(selects)
            }
            .font(.system(size: 16))
            .padding(.top, 6)
            .help(time)
        }
    }

    @ViewBuilder private var answer: some View {
        let parts = titleAndRest(message.text, shortIsTitle: false)
        if ["Stopped.", "Stopped listening."].contains(message.text) {
            Text(parts.title).font(Look.Chat.said).foregroundStyle(W.dim)
        } else {
            if !parts.title.isEmpty, !parts.body.isEmpty {
                Text(linked(parts.title)).font(Look.Chat.title).tint(W.ink).selectable(selects)
                    .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
            }
            MarkdownText(text: parts.body.isEmpty ? message.text : parts.body, size: 16, boxes: false, selects: selects)
                .foregroundStyle(W.ink.opacity(Look.detailOpacity))
        }
    }
}

/// A file moonwalk made; a click opens it.
struct ArtifactCard: View {
    let artifact: ArtifactItem
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 13) {
                Image(systemName: artifact.icon)
                    .font(.system(size: 17, weight: .medium))
                    .frame(width: 40, height: 40)
                    .background(W.tile, in: RoundedRectangle(cornerRadius: W.tileRadius, style: .continuous))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(artifact.title).font(W.body).lineLimit(1)
                    Text([artifact.kindTitle, artifact.size > 0 ? ByteCountFormatter.string(fromByteCount: Int64(artifact.size), countStyle: .file) : nil]
                        .compactMap { $0 }.joined(separator: ", "))
                        .font(W.secondary).foregroundStyle(W.dim)
                }
                Spacer(minLength: 8)
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(W.dim).accessibilityHidden(true)
            }
            .card(padding: 11)
        }
        .buttonStyle(RowStyle(radius: W.cardRadius))
        .frame(maxWidth: 380)
        .help(artifact.previewText ?? "")
        .accessibilityLabel("Open \(artifact.title)")
    }
}

/// A file moonwalk made, as a small picture with its name; a click opens it. Without a picture it is a link.
struct FilePreview: View {
    let artifact: ArtifactItem
    let thumbnail: (ArtifactItem) async -> NSImage?
    let open: () -> Void
    @State private var image: NSImage?
    @State private var failed = false

    private var isPage: Bool { ["html", "slides"].contains(artifact.kind) }
    /// "5 slides: One, Two" from the server.
    private var slides: Int? { artifact.kind == "slides" ? artifact.previewText.flatMap { Int($0.prefix(while: \.isNumber)) } : nil }

    var body: some View {
        Group {
            if !failed, artifact.kind == "image" || artifact.isWeb {
                Button(action: open) {
                    VStack(alignment: .leading, spacing: 7) {
                        picture
                            .overlay(alignment: .bottomTrailing) {
                                if let slides, slides > 1 {
                                    Text("1 of \(slides)").font(W.small).foregroundStyle(.white).padding(.horizontal, 7).padding(.vertical, 2)
                                        .background(.black.opacity(0.5), in: Capsule()).padding(8)
                                }
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(W.line) }
                            .frame(height: isPage ? nil : 200, alignment: .bottomLeading)
                        HStack(alignment: .firstTextBaseline, spacing: 7) {
                            Text(artifact.title).fontWeight(.semibold).lineLimit(1)
                            Text(artifact.kindTitle).foregroundStyle(W.dim).fixedSize()
                        }
                        .font(.system(size: 14))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .pointerStyle(.link)
                .accessibilityLabel("Open \(artifact.title)")
            } else {
                FileLink(artifact: artifact, open: open)
            }
        }
        .task(id: artifact.id) {
            image = await thumbnail(artifact)
            failed = image == nil && !Task.isCancelled
        }
    }

    /// Has its place before the image is there, so the text around it does not move.
    @ViewBuilder private var picture: some View {
        if isPage {
            W.tile.overlay { if let image { Image(nsImage: image).resizable().background(.white) } }.aspectRatio(16 / 9, contentMode: .fit).frame(maxWidth: 300)
        } else if let image {
            Image(nsImage: image).resizable().scaledToFit().background(.white).frame(maxWidth: image.size.width * min(1, 440 / image.size.width, 200 / image.size.height))
        } else {
            W.tile.frame(maxWidth: 267)
        }
    }
}

/// A file moonwalk made, as a link in the text; a click opens it.
struct FileLink: View {
    let artifact: ArtifactItem
    let open: () -> Void
    @State private var over = false

    var body: some View {
        Button(action: open) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: artifact.icon).font(.system(size: 14, weight: .medium)).accessibilityHidden(true)
                Text(artifact.title).fontWeight(.semibold).underline(over).lineLimit(1)
                Text(artifact.kindTitle).foregroundStyle(W.dim)
            }
            .font(Look.Chat.said)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
        .onHover { over = $0 }
        .help(artifact.previewText ?? "")
        .accessibilityLabel("Open \(artifact.title)")
    }
}

/// The open file, up to the edges of its side.
struct ArtifactPane: View {
    @Bindable var store: ChatStore
    /// The background of a page with its own colours: the whole side takes it.
    @State private var paper: NSColor?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(spacing: 0) {
            header.frame(height: ChatView.stripHeight)
                .background(paper.map(Color.init(nsColor:)) ?? .clear)
                .environment(\.colorScheme, paper.map { $0.isLight ? .light : .dark } ?? scheme)
            ZStack {
                content.opacity(store.growing == nil ? 1 : 0).allowsHitTesting(store.growing == nil)
                if let d = store.growing { GrowingPage(content: d.text, kind: d.item.kind, store: store, paper: { paper = $0 }).id(d.item.id) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onChange(of: store.selectedId) { paper = nil }
        .clipShape(UnevenRoundedRectangle(bottomTrailingRadius: W.radius - 1, topTrailingRadius: W.radius - 1, style: .continuous))
    }

    private var header: some View {
        HStack(spacing: 8) {
            if store.artifacts.isEmpty { Text("Files").font(W.cardTitle) } else {
                Menu {
                    ForEach(store.artifacts) { a in
                        Button { store.select(a.id) } label: { Label(a.title, systemImage: a.icon) }
                    }
                    if let a = store.selected, !store.drafts.contains(where: { $0.item.id == a.id }) {
                        Divider()
                        Button("Copy", systemImage: "doc.on.doc") { Task { await store.copy(a) } }
                        Button("Delete", systemImage: "trash", role: .destructive) { store.delete(a) }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(store.selected?.title ?? "Choose a file").font(W.cardTitle).lineLimit(1)
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(W.dim).accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.plain)
                .accessibilityLabel("File: \(store.selected?.title ?? "none")")
            }
            Spacer(minLength: 6)
            if store.drafts.contains(where: { $0.item.id == store.selectedId }) {
                ProgressView().controlSize(.small).accessibilityLabel("Being written")
            } else if let a = store.selected {
                LineButton("square.and.arrow.down", "Save as") { store.saveAs(a) }
                LineButton("arrow.up.right", a.isWeb ? "Open in the browser" : "Open in its app") { Task { await store.openExternally(a) } }
            }
            LineButton("xmark", "Close the file") { store.showPreview = false }
        }
        .padding(.leading, Look.Chat.margin)
        .padding(.trailing, 16)
    }

    @ViewBuilder private var content: some View {
        if let a = store.selected {
            switch store.preview {
            case nil:
                ProgressView().controlSize(.small)
            case .failed(let why):
                failure(a, why)
            case .text(let s) where a.isWeb:
                ArtifactWebView(content: s, kind: a.kind, store: store, limit: store.pageLimit, paper: { paper = $0 }) { store.rendered(a.id, failure: $0) }.id(a.id)
            case .text(let s) where a.kind == "markdown":
                ScrollView { MarkdownText(text: s, size: 16, boxes: false).padding(.horizontal, Look.Chat.margin).padding(.top, 6).padding(.bottom, W.pagePadding) }
            case .text(let s):
                ArtifactCode(text: s)
            case .image(let d):
                ArtifactImage(data: d)
            case .video(let url):
                ArtifactVideo(url: url)
            }
        } else if store.artifacts.isEmpty {
            EmptyNote("doc", "No files yet", "Slides, pages and texts that moonwalk makes for you appear here.")
        } else {
            EmptyNote("doc", store.selectedId == nil ? "Choose a file" : "This file is gone",
                      store.selectedId == nil ? "The menu above has every file." : "It is not saved any more. The menu above has the others.")
        }
    }

    private func failure(_ a: ArtifactItem, _ why: String) -> some View {
        EmptyNote("exclamationmark.triangle", "\(a.title) cannot be shown", why) {
            HStack(spacing: 8) {
                Button("Try again") { store.load() }.buttonStyle(PillStyle())
                Button("Open in another app") { Task { await store.openExternally(a) } }.buttonStyle(PillStyle())
            }
        }
    }
}

/// An image scaled to the pane; an animated GIF plays.
struct ArtifactImage: NSViewRepresentable {
    let data: Data

    func makeNSView(context: Context) -> NSImageView {
        let view = NSImageView()
        view.imageScaling = .scaleProportionallyUpOrDown
        view.animates = true
        return view
    }

    func updateNSView(_ view: NSImageView, context: Context) {
        let image = NSImage(data: data)
        view.image = image
        // Black or white lines on a transparent background stay visible on grey.
        view.wantsLayer = true
        view.layer?.backgroundColor = image?.representations.contains(where: \.hasAlpha) == true ? NSColor.gray.cgColor : nil
    }

    func sizeThatFits(_ size: ProposedViewSize, nsView: NSImageView, context: Context) -> CGSize? {
        size.replacingUnspecifiedDimensions()
    }
}

/// Code in a text view that scrolls both ways, which also shows long files.
struct ArtifactCode: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.hasHorizontalScroller = true
        let view = scroll.documentView as! NSTextView
        view.isEditable = false
        view.drawsBackground = false
        scroll.drawsBackground = false
        view.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        view.textColor = .labelColor
        view.textContainerInset = NSSize(width: 12, height: 14)
        view.isHorizontallyResizable = true
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        view.textContainer?.widthTracksTextView = false
        view.textContainer?.size = view.maxSize
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let view = scroll.documentView as! NSTextView
        if view.string != text { view.string = text }
    }
}

struct ArtifactVideo: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> AVPlayerView { AVPlayerView() }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if (view.player?.currentItem?.asset as? AVURLAsset)?.url != url { view.player = AVPlayer(url: url) }
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) { view.player?.pause() }
}

extension NSColor {
    /// Dark text reads better on it than white text.
    var isLight: Bool {
        guard let c = usingColorSpace(.sRGB) else { return false }
        return 0.2126 * c.redComponent + 0.7152 * c.greenComponent + 0.0722 * c.blueComponent > 0.5
    }
}

/// Every nth pixel of the image on white, as 0xXXBBGGRR.
func pixels(_ image: CGImage, every n: Int) -> [UInt32] {
    let (w, h) = (image.width, image.height)
    var all = [UInt32](repeating: 0xFFFF_FFFF, count: w * h)
    all.withUnsafeMutableBytes {
        CGContext(data: $0.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
    }
    return stride(from: 0, to: all.count, by: n).map { all[$0] }
}

/// A page while it is being written. What came is added to it, so what stands there does not move or flash. Its scripts
/// stay off, and its opening moves are over at once.
struct GrowingPage: NSViewRepresentable {
    let content: String
    let kind: String
    let store: ChatStore
    var paper: (NSColor) -> Void = { _ in }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate {
        private var shown = "", wanted = "", plain = true, writing = false, ready = false
        private var background: NSKeyValueObservation?, colour: NSColor?
        let paper: (NSColor) -> Void

        init(_ paper: @escaping (NSColor) -> Void) { self.paper = paper }

        func start(_ view: WKWebView) async {
            // Without the first value: that is the window's colour, not the page's.
            background = view.observe(\.underPageBackgroundColor) { [weak self] view, _ in
                MainActor.assumeIsolated { self?.colour = view.underPageBackgroundColor; self?.tellColour() }
            }
            // Without the rules the page stays empty until the finished one says why.
            do { try await ArtifactWebView.keepOffline(view) } catch { return }
            view.load(Data("<!doctype html>".utf8), mimeType: "text/html", characterEncodingName: "utf-8", baseURL: ArtifactWebView.address)
        }

        func show(_ content: String, kind: String, in view: WKWebView) {
            wanted = ArtifactWebView.page(content, kind: kind)
            plain = ArtifactWebView.plain(content, kind: kind)
            write(view)
        }

        private func write(_ view: WKWebView) {
            guard ready, !writing, wanted != shown else { return }
            let all = wanted, more = !shown.isEmpty && all.hasPrefix(shown), plain = plain
            writing = true
            Task {
                _ = try? await view.callAsyncJavaScript("""
                if (!more) document.open()
                document.write(text)
                const s = new CSSStyleSheet()
                s.replaceSync('*,*::before,*::after{animation-duration:1ms!important;animation-delay:0s!important;transition:none!important}'
                    + 'noscript{display:none!important}img:not([src^="data:"]){visibility:hidden}' + style)
                document.adoptedStyleSheets = [s]
                """, arguments: ["text": more ? String(all.dropFirst(shown.count)) : all, "more": more, "style": plain ? ArtifactWebView.plainStyle : ""], contentWorld: .defaultClient)
                shown = all
                if !plain { view.setValue(true, forKey: "drawsBackground"); tellColour() }
                writing = false
                write(view)
            }
        }

        private func tellColour() {
            if !plain, let colour { paper(colour) }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard !ready else { return }
            ready = true
            write(webView)
        }

        /// Nothing but the empty page it starts with; a link works in the finished page.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            !ready && action.request.url == ArtifactWebView.address ? .allow : .cancel
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(paper) }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.mediaTypesRequiringUserActionForPlayback = .all
        let view = WKWebView(frame: .zero, configuration: config)
        view.setValue(false, forKey: "drawsBackground")
        view.navigationDelegate = context.coordinator
        store.scrolled = { [weak view] in (try? await view?.evaluateJavaScript("scrollY")) as? Double ?? 0 }
        Task { await context.coordinator.start(view) }
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) { context.coordinator.show(content, kind: kind, in: view) }
}

/// Renders slides, pages and SVG with scripts on and nothing loaded from the network.
struct ArtifactWebView: NSViewRepresentable {
    let content: String
    let kind: String
    /// Asks the user and opens links for the page.
    let store: ChatStore
    /// Seconds until a page that drew nothing counts as failed.
    var limit = 8.0
    /// Called with the background of a page that has its own colours, when it is drawn and when it changes.
    var paper: (NSColor) -> Void = { _ in }
    /// Called with nil when the page is drawn, or with the reason when it cannot be shown.
    let done: (String?) -> Void

    /// Blocks every network load, so an artifact cannot fetch from or report to a remote host. WebKit's rules have no
    /// "a|b", so each scheme has its own rule.
    static let offlineRules = "[" + ["https?", "wss?", "ftp"].map {
        #"{"trigger":{"url-filter":"^\#($0)://"},"action":{"type":"block"}}"#
    }.joined(separator: ",") + "]"

    /// An SVG goes inside a page: the HTML parser also draws one without xmlns or with a bare "&".
    var page: String { Self.page(content, kind: kind) }
    static func page(_ content: String, kind: String) -> String {
        guard kind == "svg" else { return content }
        return "<!doctype html><style>body{margin:0}svg{display:block;margin:auto}svg[viewBox]{max-width:100%;max-height:100vh;height:auto}</style>" + content
    }

    /// The page sets no text colour and no solid background, so it stands on the window's surface with the window's text
    /// colour. See-through marks look right on both. The text of a drawing is black unless it is set.
    nonisolated static func plain(_ content: String, kind: String) -> Bool {
        let own = /(?i)(?:^|[^-\w])color\s*[:=](?!\s*["']?(?:currentcolor|inherit))|\bfill\s*[:=]|bgcolor|gradient|color-scheme|<svg|<canvas|background[-\w]*\s*[:=](?!\s*["']?(?:none|transparent|inherit|currentcolor|#(?:[\da-f]{8}|[\da-f]{4})\b|(?:rgb|hsl)a?\([^)]*[,\/]\s*(?:0?\.\d+|\d\d?%)\s*\)))/
        return kind != "svg" && withoutData(content).firstRange(of: own) == nil
    }
    /// The page without the bytes of the files inside it.
    private nonisolated static func withoutData(_ content: String) -> String {
        content.withCString {
            var rest = $0, out = ""
            while let data = strstr(rest, ";base64,") {
                out += String(decoding: UnsafeRawBufferPointer(start: rest, count: UnsafePointer(data) - rest), as: UTF8.self)
                rest = UnsafePointer(data) + strcspn(data, "\"') >")
            }
            return out + String(cString: rest)
        }
    }
    static let plainStyle = ":root{color-scheme:light dark}html{background:transparent;color:#141414}@media(prefers-color-scheme:dark){html{color:#fff}}"
    private static let plainColours = """
    const s = document.createElement('style');
    s.textContent = '\(plainStyle)';
    document.documentElement.prepend(s)
    """

    static func keepOffline(_ view: WKWebView) async throws {
        guard let rules = try await WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "moonwalk-offline", encodedContentRuleList: offlineRules) else { throw CocoaError(.featureUnsupported) }
        view.configuration.userContentController.add(rules)
    }

    /// The page's own address, which leads nowhere. Without one a page has no storage.
    static let address = URL(string: "https://preview.invalid/")!

    /// Knows when the user last clicked or typed in it. WebKit also counts what this app asks the page.
    final class Page: WKWebView {
        var used = -Double.infinity
        var inUse: Bool { CACurrentMediaTime() - used < 5 }
        override func mouseUp(with e: NSEvent) { used = CACurrentMediaTime(); super.mouseUp(with: e) }
        override func keyDown(with e: NSEvent) { used = CACurrentMediaTime(); super.keyDown(with: e) }
    }

    /// The offline rules also stop new windows, without a word to the app. A link that opens one gets through.
    private static let newWindows = "window.open = url => { Object.assign(document.createElement('a'), { href: url, target: '_blank' }).click(); return null }"

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKDownloadDelegate {
        private let store: ChatStore, page: String
        let done: (String?) -> Void
        private var asked = 0, asking = false, silent = false
        private let paper: (NSColor) -> Void
        private var tasks: [Task<Void, Never>] = []
        private var loaded = false
        private var background: NSKeyValueObservation?

        init(_ web: ArtifactWebView) { (store, page, paper, done) = (web.store, web.page, web.paper, web.done) }

        private func load(_ view: WKWebView?) {
            view?.load(Data(page.utf8), mimeType: "text/html", characterEncodingName: "utf-8", baseURL: ArtifactWebView.address)
        }

        /// The finished page takes the place of the one that grew as it stood: scrolled as far, its opening moves done.
        private func takeOver(_ view: WKWebView) async {
            guard store.growing != nil else { return }
            let y = await store.scrolled()
            _ = try? await view.evaluateJavaScript("document.getAnimations().forEach(a => { try { a.finish() } catch {} }); scrollTo(0, \(y)); 0")
        }

        func start(_ view: WKWebView, plain: Bool, limit: Double) {
            tasks = [Task { [weak self, weak view] in
                do {
                    if let view { try await ArtifactWebView.keepOffline(view) }
                } catch {
                    // Without the rules, show nothing rather than a page that can reach the network.
                    self?.fail("The rules that keep the page offline did not compile: \(error.localizedDescription)")
                    return
                }
                self?.load(view)
                while !Task.isCancelled, let view {
                    if plain ? await Self.hasContent(view) : await Self.drew(view) {
                        await self?.takeOver(view)
                        self?.stop()
                        self?.done(nil)
                        if !plain {
                            self?.background = view.observe(\.underPageBackgroundColor, options: .initial) { view, _ in
                                MainActor.assumeIsolated { if let color = view.underPageBackgroundColor { self?.paper(color) } }
                            }
                        }
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(150))
                }
            }, Task { [weak self, weak view] in
                // A page waits while its question is open.
                repeat { try? await Task.sleep(for: .seconds(limit)) } while self?.asking == true && !Task.isCancelled
                guard !Task.isCancelled else { return }
                self?.fail(view?.isLoading == true ? "The page did not finish loading."
                    : "The page is blank. It may need files from the internet, which previews do not load.")
            }]
        }

        func stop() { tasks.forEach { $0.cancel() } }

        private func fail(_ why: String) {
            stop()
            log("artifact preview: \(why)")
            done(why)
        }

        /// Whether the page has a pixel that is not white. Every third pixel is enough to find text.
        static func drew(_ view: WKWebView) async -> Bool {
            guard let image = try? await view.takeSnapshot(configuration: nil).cgImage(forProposedRect: nil, context: nil, hints: nil) else { return false }
            return pixels(image, every: 3).contains { $0 & 0xF8F8F8 != 0xF8F8F8 }
        }

        /// A plain page has no background, so white text would look like nothing in a picture.
        static func hasContent(_ view: WKWebView) async -> Bool {
            (try? await view.evaluateJavaScript("!!document.body && (document.body.innerText.trim() != '' || !!document.querySelector('img,canvas,svg,video'))")) as? Bool == true
        }

        /// Only the content itself loads in the view; a clicked web or mail link opens in its app.
        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = action.request.url else { return .cancel }
            if action.shouldPerformDownload, ["data", "blob"].contains(url.scheme) { return (webView as? Page)?.inUse == true ? .download : .cancel }
            let inPage = url.absoluteString.hasPrefix(ArtifactWebView.address.absoluteString + "#")
            if action.navigationType == .linkActivated, !inPage {
                open(url, from: webView)
                return .cancel
            }
            // Its in-page links and its frames; the network is blocked by the rules.
            if inPage || action.targetFrame?.isMainFrame == false { return .allow }
            guard url == ArtifactWebView.address else { return .cancel }
            if !loaded { loaded = true; return .allow }
            // The page starts itself again.
            loaded = false
            load(webView)
            return .cancel
        }

        private func open(_ url: URL, from view: WKWebView) {
            guard (view as? Page)?.inUse == true, ["http", "https", "mailto"].contains(url.scheme), url.host() != ArtifactWebView.address.host() else { return }
            // One click opens one link.
            (view as? Page)?.used = -.infinity
            _ = store.openFile(url)
        }

        /// Shows a page's message. From the second one on the user can end them.
        private func ask(_ text: String, cancel: Bool, field: NSTextField? = nil, _ view: WKWebView) async -> Bool {
            guard !silent else { return false }
            let alert = NSAlert()
            alert.messageText = text
            alert.addButton(withTitle: "OK")
            if cancel { alert.addButton(withTitle: "Cancel") }
            alert.accessoryView = field
            alert.window.initialFirstResponder = field
            asked += 1
            alert.showsSuppressionButton = asked > 1
            alert.suppressionButton?.title = "Show no more messages from this page"
            asking = true
            defer { asking = false }
            let answer = await store.ask(alert, view.window)
            // .cancel: nobody saw the question.
            if answer != .cancel { (view as? Page)?.used = CACurrentMediaTime() }
            silent = asked > 1 && alert.suppressionButton?.state == .on
            return answer == .alertFirstButtonReturn
        }

        func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async {
            _ = await ask(message, cancel: false, webView)
        }

        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async -> Bool {
            await ask(message, cancel: true, webView)
        }

        func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                     initiatedByFrame frame: WKFrameInfo) async -> String? {
            let field = NSTextField(string: defaultText ?? "")
            field.frame.size = CGSize(width: 230, height: 24)
            return await ask(prompt, cancel: true, field: field, webView) ? field.stringValue : nil
        }

        func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo) async -> [URL]? {
            (webView as? Page)?.inUse == true ? store.chooseFiles(parameters) : nil
        }

        func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { download.delegate = self }

        func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename name: String) async -> URL? {
            guard let url = store.askWhere(name) else { return nil }
            // The user agreed to replace it, and WebKit writes only new files.
            try? FileManager.default.removeItem(at: url)
            return url
        }

        func download(_ download: WKDownload, didFailWithError error: any Error, resumeData: Data?) {
            guard (error as? URLError)?.code != .cancelled else { return }
            store.notice = "The file could not be saved: \(error.localizedDescription)"
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { fail(error.localizedDescription) }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
            fail(error.localizedDescription)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { fail("The page stopped working.") }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> WKWebView { view(context.coordinator, plain: Self.plain(content, kind: kind)) }

    /// The first screen of a page or the first slide, drawn in a window that never shows; nil when it stays blank.
    static func picture(_ content: String, kind: String) async -> NSImage? {
        var drawn: Bool?
        let web = ArtifactWebView(content: content, kind: kind, store: ChatStore()) { drawn = drawn ?? ($0 == nil) }
        let plain = await Task.detached { Self.plain(content, kind: kind) }.value
        let coordinator = web.makeCoordinator(), view = web.view(coordinator, plain: plain, quiet: true)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 960, height: 540), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = view
        while drawn == nil { try? await Task.sleep(for: .milliseconds(50)) }
        guard drawn == true else { return nil }
        if kind == "slides" {
            _ = try? await view.evaluateJavaScript("""
            document.head.insertAdjacentHTML('beforeend', '<style>.deck{inset:0;padding:0}.slide{width:100vw;border-radius:0;box-shadow:none}.bar,.progress{display:none}</style>'); 0
            """)
        }
        let shot = WKSnapshotConfiguration()
        shot.snapshotWidth = 600
        return try? await view.takeSnapshot(configuration: shot)
    }

    /// `quiet`: nothing in it plays by itself.
    private func view(_ coordinator: Coordinator, plain: Bool, quiet: Bool = false) -> WKWebView {
        let config = WKWebViewConfiguration()
        if quiet { config.mediaTypesRequiringUserActionForPlayback = .all }
        config.websiteDataStore = .nonPersistent()
        config.userContentController.addUserScript(WKUserScript(source: Self.newWindows, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        if plain { config.userContentController.addUserScript(WKUserScript(source: Self.plainColours, injectionTime: .atDocumentStart, forMainFrameOnly: true)) }
        let view = Page(frame: .zero, configuration: config)
        if plain { view.setValue(false, forKey: "drawsBackground") }
        (view.navigationDelegate, view.uiDelegate) = (coordinator, coordinator)
        coordinator.start(view, plain: plain, limit: limit)
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {}

    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) { coordinator.stop() }
}
