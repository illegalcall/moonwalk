import AppKit
import ApplicationServices
import Foundation
import Synchronization

/// Set on takeover: a drag in progress is cancelled with Escape and the button released.
let abortDrag = Atomic(false)

/// Timing profile of a press-drag-release gesture, in milliseconds.
struct DragProfile: Equatable, Sendable {
    var settle: Int
    var press: Int
    var liftStep: Int
    var travelStep: Int
    /// Longest wait for a drag session after the pointer left the press point (0 skips polling for canvas strokes).
    var session: Int
    var hoverStep: Int
    /// Time over the target before the release, when a drag session is running.
    var hover: Int
    /// Brief settle at the end point before releasing the mouse button.
    var releaseWait: Int

    /// Reliable timing for Finder drags, window moves, and file drops (web pages answer entering drags asynchronously).
    /// The 60 ms settle lets web and Electron resize handles see the hover before the press.
    static let standard = DragProfile(settle: 60, press: 90, liftStep: 10, travelStep: 8,
                                      session: 400, hoverStep: 20, hover: 360, releaseWait: 0)
    /// Canvas and drawing drags outside Finder, about 240-275 ms in all. The settle, press and release waits each
    /// last over a 60 Hz frame, so Chrome sees the hover, pointerdown and pointerup in separate frames.
    static let fastStroke = DragProfile(settle: 25, press: 45, liftStep: 10, travelStep: 8,
                                        session: 0, hoverStep: 0, hover: 0, releaseWait: 25)
}

/// Chooses fast stroke timing only for drags marked fast outside Finder.
func dragProfile(fast: Bool, frontmostApp: String?) -> DragProfile {
    guard fast, frontmostApp?.caseInsensitiveCompare("Finder") != .orderedSame else { return .standard }
    return .fastStroke
}

/// Points of the lift (small moves that pass the drag threshold) and of the eased travel to `b`, which ends exactly on it.
func dragPath(from a: CGPoint, to b: CGPoint, fast: Bool = false) -> (lift: [CGPoint], travel: [CGPoint]) {
    let d = hypot(b.x - a.x, b.y - a.y)
    let u = d < 1 ? CGPoint(x: 1, y: 0) : CGPoint(x: (b.x - a.x) / d, y: (b.y - a.y) / d)
    let liftOffsets: [CGFloat] = fast ? [3, 8] : [2, 5, 8, 12]
    let lift = liftOffsets.map { min($0, d * (fast ? 0.35 : 0.4)) }.map { CGPoint(x: a.x + u.x * $0, y: a.y + u.y * $0) }
    let s = lift.last!
    let n = fast ? min(20, max(16, Int(d / 32))) : min(40, max(8, Int(d / 24)))
    let travel = (1...n).map { i -> CGPoint in
        guard i < n else { return b }
        let t = CGFloat(i) / CGFloat(n), e = t * t * (3 - 2 * t)
        return CGPoint(x: s.x + (b.x - s.x) * e, y: s.y + (b.y - s.y) * e)
    }
    return (lift, travel)
}

private func wait(_ ms: Int) { if ms > 0 { usleep(useconds_t(ms) * 1000) } }

/// The mouse events of one press-drag-release, all from one private event source with one event number, as a real
/// mouse sends them. Chrome drops a stroke whose down, dragged and up events come from different sources.
struct MouseStroke {
    private static let lastNumber = Atomic<Int64>(0)
    let source = CGEventSource(stateID: .privateState)
    let number = MouseStroke.lastNumber.add(1, ordering: .relaxed).newValue

    func event(_ type: CGEventType, _ p: CGPoint, delta: CGPoint = .zero) -> CGEvent? {
        let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: .left)
        e?.flags = []
        e?.setIntegerValueField(.mouseEventClickState, value: 1)
        e?.setIntegerValueField(.mouseEventNumber, value: number)
        e?.setIntegerValueField(.mouseEventDeltaX, value: Int64(delta.x.rounded()))
        e?.setIntegerValueField(.mouseEventDeltaY, value: Int64(delta.y.rounded()))
        return e
    }

    func post(_ type: CGEventType, _ p: CGPoint, delta: CGPoint = .zero) {
        MoonwalkClient.post(event(type, p, delta: delta))
    }
}

/// Presses at `a`, drags to `b` and releases. `started` says whether a drag session is running; it is polled after the lift.
/// Returns whether one ran, or nil when the drag was cancelled.
func dragGesture(from a: CGPoint, to b: CGPoint, profile: DragProfile = .standard,
                         needsSession: Bool = false, interrupted: () -> Bool = { false },
                         send: ((CGEventType, CGPoint, CGPoint) -> Void)? = nil,
                         escape: () -> Void = { key(keyCodes["escape"]!, []) }, started: () -> Bool) -> Bool? {
    abortDrag.store(false, ordering: .sequentiallyConsistent)
    let path = dragPath(from: a, to: b, fast: profile == .fastStroke)
    let stroke = MouseStroke()
    let send = send ?? { type, point, delta in stroke.post(type, point, delta: delta) }
    var at = a
    func cancel() -> Bool? {
        escape()
        wait(30)
        send(.leftMouseUp, at, .zero)
        return nil
    }
    func move(_ p: CGPoint, _ ms: Int) -> Bool {
        guard !abortDrag.load(ordering: .sequentiallyConsistent) && !interrupted() else { return false }
        send(.leftMouseDragged, p, CGPoint(x: p.x - at.x, y: p.y - at.y))
        at = p
        wait(ms)
        return true
    }
    guard !interrupted() else { return nil }
    send(.mouseMoved, a, .zero)
    wait(profile.settle)
    guard !interrupted() else { return nil }
    send(.leftMouseDown, a, .zero)
    wait(profile.press)
    for p in path.lift { guard move(p, profile.liftStep) else { return cancel() } }
    var session = false
    if profile.session > 0 || needsSession {
        session = started()
        for _ in 0..<(profile.session / 10) where !session {
            guard !abortDrag.load(ordering: .sequentiallyConsistent) && !interrupted() else { return cancel() }
            wait(10)
            session = started()
        }
        if needsSession && !session {
            send(.leftMouseUp, at, .zero)
            return false
        }
    }
    for p in path.travel { guard move(p, profile.travelStep) else { return cancel() } }
    if profile.session > 0 || needsSession {
        session = session || started()
        if session, profile.hover > 0, profile.hoverStep > 0 {
            for i in 0..<(profile.hover / profile.hoverStep) {
                guard move(CGPoint(x: b.x + (i % 2 == 0 ? 2 : 0), y: b.y), profile.hoverStep) else { return cancel() }
            }
            guard move(b, profile.hoverStep) else { return cancel() }
        }
    }
    wait(profile.releaseWait)
    guard !interrupted() else { return cancel() }
    send(.leftMouseUp, b, .zero)
    return session
}

/// The drag events of a stroke through `waypoints`: a Catmull-Rom curve through every waypoint, sampled about every
/// `spacing` points (more widely when the stroke would need over 1500 events), ending on the last waypoint.
func strokePath(_ waypoints: [CGPoint], spacing: CGFloat = 10) -> [CGPoint] {
    guard waypoints.count > 1 else { return waypoints }
    let w = waypoints
    let length = zip(w, w.dropFirst()).reduce(0) { $0 + hypot($1.1.x - $1.0.x, $1.1.y - $1.0.y) }
    let step = max(spacing, length / 1500)
    var out: [CGPoint] = []
    for i in 0..<(w.count - 1) {
        let (p0, p1, p2, p3) = (w[max(i - 1, 0)], w[i], w[i + 1], w[min(i + 2, w.count - 1)])
        let n = max(1, Int((hypot(p2.x - p1.x, p2.y - p1.y) / step).rounded(.up)))
        for k in 1...n {
            guard k < n else { out.append(p2); break }
            let t = CGFloat(k) / CGFloat(n), t2 = t * t, t3 = t2 * t
            func c(_ a: CGFloat, _ b: CGFloat, _ c: CGFloat, _ d: CGFloat) -> CGFloat {
                0.5 * (2 * b + (c - a) * t + (2 * a - 5 * b + 4 * c - d) * t2 + (3 * b - a - 3 * c + d) * t3)
            }
            out.append(CGPoint(x: c(p0.x, p1.x, p2.x, p3.x), y: c(p0.y, p1.y, p2.y, p3.y)))
        }
    }
    return out
}

/// Presses at the first waypoint, draws along `strokePath` through the others and releases, with the canvas timing
/// of `DragProfile.fastStroke` and 7 ms per event.
func drawPath(_ waypoints: [CGPoint], interrupted: () -> Bool = { false }) -> Ended {
    abortDrag.store(false, ordering: .sequentiallyConsistent)
    let profile = DragProfile.fastStroke, stroke = MouseStroke()
    var at = waypoints[0]
    stroke.post(.mouseMoved, at)
    wait(profile.settle)
    stroke.post(.leftMouseDown, at)
    wait(profile.press)
    for p in strokePath(waypoints) {
        guard !abortDrag.load(ordering: .sequentiallyConsistent) && !interrupted() else {
            stroke.post(.leftMouseUp, at)
            return .failed("stroke cancelled")
        }
        stroke.post(.leftMouseDragged, p, delta: CGPoint(x: p.x - at.x, y: p.y - at.y))
        at = p
        wait(7)
    }
    wait(profile.releaseWait)
    stroke.post(.leftMouseUp, at)
    return .ok("drew a stroke through \(waypoints.count) points")
}

/// Drags whatever is at `a` to `b`. When `fast` is false and a file drag starts onto a web page, checks that the browser did not open the file.
func drag(from a: CGPoint, to b: CGPoint, fast: Bool = false, interrupted: () -> Bool = { false }) -> Ended {
    if fast {
        guard dragGesture(from: a, to: b, profile: .fastStroke, interrupted: interrupted, started: { false }) != nil else {
            return .failed("drag cancelled, nothing was dropped")
        }
        return .ok(nil)
    }
    let board = NSPasteboard(name: .drag), before = webPage(at: b)
    let count = board.changeCount
    guard let session = dragGesture(from: a, to: b, profile: .standard, interrupted: interrupted, started: { board.changeCount != count }) else {
        return .failed("drag cancelled, nothing was dropped")
    }
    guard session, let files = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !files.isEmpty else { return .ok(nil) }
    let names = files.map(\.lastPathComponent)
    return openedInstead(names, at: b, before: before).map(Ended.failed) ?? .ok("dragged \(names.joined(separator: ", "))")
}

/// Why a drop did not upload: a browser opens a dropped file itself when the page refuses it, and still reports a copy.
/// `before` is the page that was under the drop.
private func openedInstead(_ names: [String], at p: CGPoint, before: URL?) -> String? {
    guard let before else { return nil }
    let end = CACurrentMediaTime() + 0.4
    var now: URL?
    repeat {
        wait(40)
        now = webPage(at: p)
        if let u = now, u.isFileURL, !before.isFileURL || u != before, names.contains(u.lastPathComponent) {
            return "the page refused the drop and the browser opened \(u.lastPathComponent) instead; go back and drop it on a visible drop zone"
        }
    } while CACurrentMediaTime() < end
    log("page under the drop: \(before.absoluteString) -> \(now?.absoluteString ?? "none")")
    return nil
}

/// Address of the web page under `p`.
private func webPage(at p: CGPoint) -> URL? {
    var el: AXUIElement?
    guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &el) == .success else { return nil }
    for _ in 0..<40 {
        guard let e = el else { return nil }
        if attr(e, kAXRoleAttribute) as? String == "AXWebArea" { return attr(e, kAXURLAttribute) as? URL }
        el = attr(e, kAXParentAttribute).flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
    }
    return nil
}

struct FileError: Error, Equatable { var why: String }

/// The regular, readable files `paths` name, with links resolved. A missing one is reported with similar names beside it.
func droppable(_ paths: [String]) throws(FileError) -> [URL] {
    guard (1...20).contains(paths.count) else { throw FileError(why: "drag takes 1 to 20 files") }
    var out: [URL] = []
    for raw in paths {
        let path = (raw as NSString).expandingTildeInPath
        guard path.hasPrefix("/") else { throw FileError(why: "\(raw) is not an absolute path") }
        let url = URL(filePath: path).resolvingSymlinksInPath()
        guard FileManager.default.fileExists(atPath: url.path) else {
            let want = Set(AppIndex.words(url.deletingPathExtension().lastPathComponent))
            let near = ((try? FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? [])
                .filter { !$0.hasPrefix(".") && !want.isDisjoint(with: AppIndex.words(($0 as NSString).deletingPathExtension)) }.sorted().prefix(5)
            throw FileError(why: "\(raw) does not exist" + (near.isEmpty ? "" : "; similar names there: \(near.joined(separator: ", "))"))
        }
        guard (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { throw FileError(why: "\(raw) is not a file") }
        guard FileManager.default.isReadableFile(atPath: url.path) else { throw FileError(why: "\(raw) is not readable") }
        if !out.contains(url) { out.append(url) }
    }
    return out
}

/// Why dropping `url` somewhere could give away credentials or app data, nil for an ordinary file. The text on a page
/// can ask the planner to upload one, so these are refused. Case is ignored, as the file system does.
func sensitive(_ url: URL, home: String = NSHomeDirectory()) -> String? {
    let path = url.resolvingSymlinksInPath().path.lowercased(), home = URL(filePath: home).resolvingSymlinksInPath().path.lowercased()
    let name = (path as NSString).lastPathComponent, ext = (name as NSString).pathExtension
    if path.split(separator: "/").contains(where: { $0.hasPrefix(".") }) { return "it is hidden or in a hidden folder" }
    let cloud = ["/library/mobile documents/", "/library/cloudstorage/"].contains { path.hasPrefix(home + $0) }
    if path.hasPrefix(home + "/library/"), !cloud { return "it is in your Library folder" }
    if ["/etc/", "/private/etc/", "/private/var/db/", "/library/", "/system/", "/usr/"].contains(where: path.hasPrefix) { return "it is a system file" }
    if ["pem", "p12", "pfx", "key", "keychain", "keychain-db", "kdbx", "ovpn", "gpg", "asc", "mobileprovision"].contains(ext)
        || ["id_rsa", "id_dsa", "id_ecdsa", "id_ed25519", "credentials", "credentials.json", "secrets.json"].contains(name) {
        return "its name suggests keys or credentials"
    }
    return nil
}

/// Drops `files` at `b`: this process is the drag source, so no Finder window is needed and it learns whether the
/// destination took them. The tile to press appears beside the target, outside `avoid` (this app's windows).
func dropFiles(_ files: [URL], at b: CGPoint, avoid: [CGRect], interrupted: () -> Bool = { false }) -> Ended {
    let names = files.map(\.lastPathComponent).joined(separator: ", ")
    let before = webPage(at: b)
    let screen = CGRect(origin: .zero, size: mainScreen().points).insetBy(dx: 30, dy: 30)
    let spots = [CGPoint(x: b.x - 140, y: b.y), CGPoint(x: b.x + 140, y: b.y), CGPoint(x: b.x, y: b.y - 140), CGPoint(x: b.x, y: b.y + 140)]
    guard let a = spots.first(where: { p in screen.contains(p) && !avoid.contains { $0.insetBy(dx: -30, dy: -30).contains(p) } }) else {
        return .failed("no room beside the target for the drag")
    }
    let source = DispatchQueue.main.sync { MainActor.assumeIsolated { FileSource(files: files, center: a) } }
    defer { DispatchQueue.main.async { MainActor.assumeIsolated { source.close() } } }
    var onTop = false
    for _ in 0..<40 {
        onTop = windowNumber(at: a) == source.window
        if onTop { break }
        wait(10)
    }
    guard onTop else { return .failed("could not pick up \(names): another window covers the spot beside the target") }
    switch dragGesture(from: a, to: b, needsSession: true, interrupted: interrupted, started: { source.phase.withLock { $0.started } }) {
    case nil: return .failed("drag cancelled, nothing was dropped")
    case false?: return .failed("could not start dragging \(names)")
    default: break
    }
    var op: NSDragOperation?
    for _ in 0..<200 {
        op = source.phase.withLock { $0.ended }
        if op != nil { break }
        wait(10)
    }
    guard let op else { return .failed("dropped \(names), but the drop did not finish; check the screen before trying again") }
    if op.isEmpty { return .failed("the target refused \(names), nothing was dropped; make sure a drop zone is visible there") }
    return openedInstead(files.map(\.lastPathComponent), at: b, before: before).map(Ended.failed) ?? .ok("the target accepted \(names)")
}

private func windowNumber(at p: CGPoint) -> Int? {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    return list.first {
        guard let d = $0[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: d) else { return false }
        return r.contains(p) && $0[kCGWindowAlpha as String] as? Double ?? 1 > 0.01
    }?[kCGWindowNumber as String] as? Int
}

/// The tile a file drag starts from.
final class FileSource: NSObject, NSDraggingSource, @unchecked Sendable {
    let phase = Mutex<(started: Bool, ended: NSDragOperation?)>((false, nil))
    let window: Int
    private let panel: NSPanel

    @MainActor init(files: [URL], center: CGPoint) {
        let side: CGFloat = 48
        let h = NSScreen.screens.first?.frame.height ?? 0
        panel = NSPanel(contentRect: NSRect(x: center.x - side / 2, y: h - center.y - side / 2, width: side, height: side),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .screenSaver
        (panel.isOpaque, panel.backgroundColor, panel.hidesOnDeactivate, panel.isReleasedWhenClosed) = (false, .clear, false, false)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        let view = Tile(frame: NSRect(x: 0, y: 0, width: side, height: side))
        view.files = files
        view.image = NSWorkspace.shared.icon(forFile: files[0].path)
        view.image?.size = view.frame.size
        panel.contentView = view
        panel.orderFrontRegardless()
        window = panel.windowNumber
        super.init()
        view.source = self
    }

    @MainActor func close() { panel.orderOut(nil) }

    /// Never move: a drop on a Finder folder must leave the user's file where it is.
    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? [.copy, .link, .generic] : []
    }

    func draggingSession(_ session: NSDraggingSession, willBeginAt screenPoint: NSPoint) {
        (panel.alphaValue, panel.ignoresMouseEvents) = (0, true)
        phase.withLock { $0.started = true }
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        phase.withLock { $0.ended = operation }
    }

    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }

    private final class Tile: NSImageView {
        var files: [URL] = []
        weak var source: FileSource?
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {}
        override func mouseDragged(with event: NSEvent) {
            guard let source, !source.phase.withLock({ $0.started }) else { return }
            beginDraggingSession(with: files.map { f in
                let item = NSDraggingItem(pasteboardWriter: f as NSURL)
                item.setDraggingFrame(bounds, contents: NSWorkspace.shared.icon(forFile: f.path))
                return item
            }, event: event, source: source)
            // willBeginAt comes later; a second mouseDragged before it must not start another session.
            source.phase.withLock { $0.started = true }
        }
    }
}
