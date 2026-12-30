import AppKit
import ApplicationServices
import Carbon.HIToolbox
import AVFoundation
import CoreGraphics
import Foundation
import QuartzCore
import Synchronization

/// Written into `eventSourceUserData` of every event we post, so the takeover tap can skip them.
let postedMarker: Int64 = 0x6D6F_6F6E

func execute(_ action: Action, completed: (String) -> Void = { _ in }, readField: (() -> TypingField?)? = nil, allowed: () -> Bool = { true }) -> Bool {
    switch action {
    case .move(let p):
        mouse(.mouseMoved, p)
    case .click(let p, let button, let count):
        let (down, up, b) = button.events
        mouse(.mouseMoved, p)
        for i in 1...count {
            if i > 1 { usleep(40_000) }  // Finder misses a double click whose clicks arrive together
            mouse(down, p, b, clickState: Int64(i))
            mouse(up, p, b, clickState: Int64(i))
        }
    case .scroll(let p, let dx, let dy):
        mouse(.mouseMoved, p)
        post(wheelEvent(dx, dy, at: p))
    case .type(let text):
        let role = focusedElement().flatMap { attr($0, kAXRoleAttribute) as? String }
        return type(text, allowed: allowed, byKeyCode: typesByKeyCode(focusedRole: role, usLayout: usLayout.load(ordering: .relaxed)),
                    readField: readField, completed: completed)
    case .key(let code, let flags):
        guard allowed() else { return false }
        key(code, flags)
    case .wait(let ms):
        usleep(useconds_t(ms) * 1000)
    case .turn, .openApp, .drag, .dropFiles, .shortcut, .find, .zoom, .screenshot, .openURL, .switchScreen, .drawPath, .clipboardPaste, .moveWindow, .moveMic, .live, .hold:
        return true  // run by `act`, `press` and `turn`
    }
    return true
}

func typingChunk(_ text: Substring, limit: Int) -> String {
    var chunk = ""
    for character in text {
        let next = String(character)
        if next == "\n" { return chunk.isEmpty ? next : chunk }
        if !chunk.isEmpty, chunk.utf16.count + next.utf16.count > limit { break }
        chunk += next
    }
    return chunk
}

private func receivedPrefix(_ text: String, before: TypingField, after: TypingField) -> String? {
    var expected = before
    expected.append(text)
    if after == expected { return text }
    if after == before { return "" }
    expected = before
    expected.append("")
    if after == expected { return "" }
    var prefix = ""
    for character in text {
        prefix.append(character)
        expected = before
        expected.append(prefix)
        if after == expected { return prefix }
    }
    return nil
}

/// Whether the letters and digits before the caret end with those of `text`. A field with a pattern of its own, such as
/// hh:mm:ss, replaces that in place or adds the characters between them.
private func formatted(_ text: String, _ after: TypingField) -> Bool {
    let typed = text.filter { $0.isLetter || $0.isNumber }
    let caret = (after.value as NSString).substring(to: min(after.selection.location, after.value.utf16.count))
    return !typed.isEmpty && after.selection.length == 0 && caret.filter { $0.isLetter || $0.isNumber }.hasSuffix(typed)
}

/// What arrived of `text`, and the field after it. While nothing of it shows, waits up to 1 s as long as `allowed`.
private func confirmTyping(_ text: String, before: TypingField, read: () -> TypingField?, wait: () -> Void,
                           allowed: () -> Bool) -> (String, TypingField)? {
    var prefix: String?, last: TypingField?, stable = 0, tries = 0, arrived = false
    let end = CACurrentMediaTime() + 1
    while tries <= 20 || prefix?.isEmpty != false && CACurrentMediaTime() < end && allowed() {
        if tries > 0 { wait() }
        tries += 1
        guard let after = read() else { stable = 0; continue }
        guard let received = receivedPrefix(text, before: before, after: after) else {
            if formatted(text, after) { return (text, after) }
            stable = 0
            last = nil
            prefix = nil
            continue
        }
        if received == text { return (received, after) }
        if !arrived, !received.isEmpty { (arrived, tries) = (true, 1) }  // the rest gets its full time too
        stable = after == last ? stable + 1 : 1
        last = after
        prefix = received
    }
    guard stable >= 2, let last, last != before, let prefix else { return nil }
    return (prefix, last)
}

/// Confirms readable fields before continuing and never repeats their confirmed prefix.
func type(_ text: String, allowed: () -> Bool, byKeyCode: Bool = usLayout.load(ordering: .relaxed),
          sendKey: (CGKeyCode, CGEventFlags) -> Void = key,
          sendUnicode: (String) -> Bool = { postUnicodeText($0) }, pause: () -> Void = { usleep(5_000) },
          readField: (() -> TypingField?)? = nil, readbackWait: () -> Void = { usleep(2_000) },
          completed: (String) -> Void = { _ in }) -> Bool {
    var cursor = text.startIndex, limit = byKeyCode ? 1 : 20
    var before = readField?()
    if readField != nil, before == nil { return false }
    while cursor < text.endIndex {
        guard allowed() else { return false }
        let chunk = byKeyCode ? String(text[cursor]) : typingChunk(text[cursor...], limit: limit)
        if chunk == "\n" {
            sendKey(CGKeyCode(keyCodes["return"]!), [])
            completed(chunk)
            cursor = text.index(after: cursor)
            before = readField?()
            if readField != nil, before == nil, cursor < text.endIndex { return false }
            continue
        }
        if byKeyCode, let character = chunk.first, let k = asciiKey(character) {
            sendKey(k.code, k.shift ? .maskShift : [])
        } else if !sendUnicode(chunk) { return false }
        if let field = before, let readField {
            guard let (received, after) = confirmTyping(chunk, before: field, read: readField, wait: readbackWait,
                                                         allowed: allowed) else { return false }
            if received != chunk { limit = max(1, min(limit / 2, received.utf16.count)) }
            before = after
            completed(received)
            cursor = text.index(cursor, offsetBy: received.count)
        } else {
            completed(chunk)
            cursor = text.index(cursor, offsetBy: chunk.count)
            pause()
        }
    }
    return true
}

func unicodeTextEvent(_ text: String, keyDown: Bool = true) -> CGEvent? {
    let units = Array(text.utf16)
    let source = CGEventSource(stateID: .privateState)
    guard let event = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: keyDown) else { return nil }
    event.flags = []
    event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
    return event
}

/// Without the key up, macOS reports key code 0 (A) as held from then on.
func postUnicodeText(_ text: String, post: (CGEvent?) -> Void = post) -> Bool {
    guard let down = unicodeTextEvent(text), let up = unicodeTextEvent(text, keyDown: false) else { return false }
    post(down)
    post(up)
    return true
}

/// Runs an action that reports how it went, nil for the ones `execute` posts. `front` is the frontmost app, `avoid`
/// the launcher panel and `onlyApps` the `--allow-apps` list.
func act(_ action: Action, front: FocusedApp?, avoid: [CGRect], onlyApps: Set<String>? = nil,
         display: CGDirectDisplayID = CGMainDisplayID(), smooth: Bool = false,
         interrupted: @escaping @Sendable () -> Bool = { false }) -> Ended? {
    switch action {
    case .scroll(let p, let dx, let dy) where smooth:
        mouse(.mouseMoved, p)
        return smoothScroll(dx, dy, interrupted: interrupted) { post(wheelEvent($0, $1, at: p)) } ? .ok(nil) : .failed("the scroll was stopped")
    case .openApp(let name):
        switch AppIndex.shared.resolve(name) {
        case .found(let app): return (scopeGuard.map { $0.launch(app) } ?? launch(app)).map(Ended.failed) ?? .ok(nil)
        case .none: return .failed("no app named \(name) is installed")
        case .ambiguous(let names): return .failed("\(name) could be \(names.joined(separator: ", ")); use the full name")
        }
    case .drag(let a, let b, let fast):
        let profile = dragProfile(fast: fast, frontmostApp: front?.name)
        return drag(from: a, to: b, fast: profile == .fastStroke, interrupted: interrupted)
    case .dropFiles(let files, let b): return dropFiles(files, at: b, avoid: avoid, interrupted: interrupted)
    case .shortcut(let s): return press(s)
    case .drawPath(let path): return drawPath(path, interrupted: interrupted)
    case .clipboardPaste(let text): return paste(text, shown: { focusedElement().flatMap(axValue) }, stopped: interrupted)
    case .openURL(let url, let name):
        if let scopeGuard { return scopeGuard.open(url, front: front).map(Ended.failed) ?? .ok(nil) }
        guard let name else { return open(url, in: nil).map(Ended.failed) ?? .ok(nil) }
        switch AppIndex.shared.resolve(name) {
        case .found(let app): return open(url, in: app).map(Ended.failed) ?? .ok(nil)
        case .none: return .failed("no app named \(name) is installed")
        case .ambiguous(let names): return .failed("\(name) could be \(names.joined(separator: ", ")); use the full name")
        }
    case .screenshot(let scope, let save): return screenshot(scope, save: save, front: front, onlyApps: onlyApps, display: display)
    case .find(let text): return front.map { find(text, in: $0) } ?? .failed("no app in front")
    case .zoom(let z, let p):
        let at = p ?? CGEvent(source: nil)?.location ?? .zero
        if p != nil { mouse(.mouseMoved, at); usleep(50_000) }
        zoom(z, at: at, in: front)
        return .ok(nil)
    default: return nil
    }
}

/// AX facts about the element a step acts on: the resolved target of a click, the focused element for typing.
struct BackgroundTarget: Equatable {
    var role: String
    var actions: [String] = []
    /// Whether AXSelectedText can be set, which inserts text at the caret.
    var textSettable = false
    /// Inside web content, where an AX edit skips the page's own input events.
    var web = false
    /// In a browser or a Chromium-based app, whose fields need real key events (Return, autocomplete).
    var browserOrElectron = false
}

let editableRoles: Set<String> = ["AXTextField", "AXTextArea", "AXSearchField", "AXComboBox"]
let textInputRoles = editableRoles.union(["AXSecureTextField"])

/// Whether `action` can run through AX on `target` instead of posted events, which leaves the user's mouse and
/// keyboard alone. Keys, drags, scrolls, zoom, file drops, raw-point and multi clicks always post events.
// ponytail: keys stay foreground; CGEventPostToPid for plain keys if typing alongside the agent matters.
func canDeliverInBackground(_ action: Action, target: BackgroundTarget?, enabled: Bool) -> Bool {
    guard enabled, let target else { return false }
    switch action {
    case .click(_, .left, 1): return target.actions.contains(kAXPressAction)
    case .click(_, .right, 1): return target.actions.contains(kAXShowMenuAction)
    case .type(let text):
        return editableRoles.contains(target.role) && target.textSettable && !target.web && !target.browserOrElectron
            && !text.contains(where: \.isNewline)
    default: return false
    }
}

/// The focused element `e` as a background typing target.
func backgroundTarget(_ e: AXUIElement) -> BackgroundTarget {
    let settable = isSettable(e, kAXSelectedTextAttribute)
    var pid: pid_t = 0
    AXUIElementGetPid(e, &pid)
    return BackgroundTarget(role: attr(e, kAXRoleAttribute) as? String ?? "", textSettable: settable, web: inWebArea(e),
                            browserOrElectron: browsers.contains(bundleID(pid) ?? "") || isChromium(pid))
}

func isChromium(_ pid: pid_t) -> Bool { NSRunningApplication(processIdentifier: pid)?.bundleURL.map(chromiumBased) == true }

/// Whether the app at `bundle` embeds Electron or Chromium.
func chromiumBased(_ bundle: URL) -> Bool {
    let frameworks = bundle.appending(path: "Contents/Frameworks")
    return ["Electron Framework", "Google Chrome Framework", "Chromium Framework"].contains {
        FileManager.default.fileExists(atPath: frameworks.appending(path: "\($0).framework").path)
    }
}

enum BackgroundDelivery: Equatable { case applied, refused, unverified }

struct BackgroundClickElement: Hashable, @unchecked Sendable {
    let value: AXUIElement
}

struct BackgroundClicks<Key: Hashable & Sendable>: Sendable {
    private var mouseOnly: [Key: Set<String>] = [:]

    mutating func deliver(_ element: Key, action: String, perform: () -> AXError) -> BackgroundDelivery {
        guard mouseOnly[element]?.contains(action) != true else { return .refused }
        switch perform() {
        case .success: return .applied
        case .actionUnsupported, .invalidUIElement, .notImplemented: return .refused
        default:
            mouseOnly[element, default: []].insert(action)
            return .unverified
        }
    }
}

func unverifiedDeliveryDetail(_ action: Action, readValue: () -> String?) -> String {
    if case .type = action {
        let value = readValue().map { String(reflecting: String($0.suffix(200))) } ?? "unreadable"
        return "unverified: AX text write may have landed. Current field value: \(value). Inspect the field before retrying."
    }
    return "unverified: AX click may have run. Inspect the screen before retrying."
}

/// `replaces`: the whole value is selected, so the same text again is what `text` leaves.
func insertThroughAX(_ text: String, secure: Bool, replaces: Bool = false, read: () -> String?, write: () -> AXError,
                     wait: () -> Void = { usleep(20_000) }) -> BackgroundDelivery {
    guard !secure else { return .refused }
    let before = read()
    let error = write()
    let rejected = error == .attributeUnsupported || error == .notImplemented
    var readable = true
    for attempt in 0...12 {
        if attempt > 0 { wait() }
        guard let after = read() else { readable = false; continue }
        if after == text, before != text || replaces && !rejected { return .applied }  // an empty field can have had no value
        if let before, after != before { return after.contains(text) ? .applied : .unverified }
    }
    return rejected && readable && before != nil ? .refused : .unverified
}

/// Runs an AX action and distinguishes a refused write from an unverified write.
func deliverInBackground(_ action: Action, to e: AXUIElement, clicks: inout BackgroundClicks<BackgroundClickElement>,
                         press: (AXUIElement, String) -> AXError = axPerform) -> BackgroundDelivery {
    switch action {
    case .click(_, .left, _):
        return clicks.deliver(BackgroundClickElement(value: e), action: kAXPressAction) { press(e, kAXPressAction) }
    case .click(_, .right, _):
        return clicks.deliver(BackgroundClickElement(value: e), action: kAXShowMenuAction) { press(e, kAXShowMenuAction) }
    case .type(let text):
        let secure = attr(e, kAXRoleAttribute) as? String == "AXSecureTextField"
            || attr(e, kAXSubroleAttribute) as? String == "AXSecureTextField"
        let whole = secure ? nil : typingField(e)
        return insertThroughAX(text, secure: secure, replaces: whole.map { $0.selection == NSRange(location: 0, length: $0.value.utf16.count) } ?? false,
                               read: { axValue(e) }, write: {
            axSet(e, kAXSelectedTextAttribute, text as CFString)
        })
    default: return .refused
    }
}

public struct FocusedApp: Equatable, Sendable {
    public var pid: pid_t
    public var name: String
}

/// The frontmost app: what AX reports, else what NSWorkspace does, whether or not the app has a window. It is never
/// another app whose window happens to be next. NSWorkspace can report a pid of -1; `windows` (every window's owner)
/// then supplies it, and 0 means unknown.
func frontmostApp(ax: FocusedApp?, workspace: FocusedApp?, windows: [FocusedApp]) -> FocusedApp? {
    if let ax { return ax }
    guard var app = workspace else { return nil }
    if app.pid <= 0 { app.pid = windows.first { $0.name == app.name }?.pid ?? 0 }
    return app
}

/// The app whose window is on top although `frontmost` has a window too, nil when there is none: NSWorkspace can lag
/// behind a switch, and input would then reach this app. `onScreen` are the owners of ordinary windows, front to back.
func coveringApp(frontmost: String?, onScreen: [String]) -> String? {
    guard let frontmost, let top = onScreen.first, top != frontmost, onScreen.contains(frontmost) else { return nil }
    return top
}

private func owners(_ list: [[String: Any]]) -> [FocusedApp] {
    list.compactMap { w in
        guard let pid = w[kCGWindowOwnerPID as String] as? Int, pid != Int(getpid()),
              let name = w[kCGWindowOwnerName as String] as? String else { return nil }
        return FocusedApp(pid: pid_t(pid), name: name)
    }
}

func workspacePid() -> pid_t { workspaceFront()?.pid ?? 0 }

/// The front app as the workspace knows it, without asking the app.
func workspaceFront() -> FocusedApp? {
    NSWorkspace.shared.frontmostApplication.flatMap { a in a.localizedName.map { FocusedApp(pid: a.processIdentifier, name: $0) } }
}

/// Reads the sources of `frontmostApp`. NSWorkspace follows app switches as long as the main run loop runs.
func focusedApp() -> FocusedApp? {
    var v: CFTypeRef?
    var pid: pid_t = 0
    var ax: FocusedApp?
    // An ordinary window of this app with focus makes it the front app; the island leaves the app behind it in front.
    if launcherFocused.load(ordering: .sequentiallyConsistent), !islandFocused.load(ordering: .sequentiallyConsistent) {
        return FocusedApp(pid: getpid(), name: appName(getpid()))
    }
    if !launcherFocused.load(ordering: .sequentiallyConsistent),
       AXUIElementCopyAttributeValue(AXUIElementCreateSystemWide(), kAXFocusedApplicationAttribute as CFString, &v) == .success,
       let v, CFGetTypeID(v) == AXUIElementGetTypeID(), AXUIElementGetPid(v as! AXUIElement, &pid) == .success, pid > 0, pid != getpid() {
        ax = FocusedApp(pid: pid, name: appName(pid))
    }
    let workspace = workspaceFront()
    let all = { owners(CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []) }
    return frontmostApp(ax: ax, workspace: workspace, windows: ax == nil && (workspace?.pid ?? 1) <= 0 ? all() : [])
}

/// The `--allow-apps` guard on the current screen, nil when input may be sent.
func appGuardNow(allowed: Set<String>, pointOwners: [String?] = []) -> String? {
    let front = frontmostAppName()
    let onScreen = owners(windowList().filter { $0[kCGWindowLayer as String] as? Int == 0 }).map(\.name)
    return appGuard(allowed: allowed, frontmost: front, covering: coveringApp(frontmost: front, onScreen: onScreen), pointOwners: pointOwners)
}

func frontmostAppName() -> String? { focusedApp()?.name }

/// Whether the US or ABC layout is selected. Key codes are physical positions, so they type the intended ASCII
/// characters only with those layouts. Read on the main thread: with NSApplication running (the launcher), HIToolbox
/// traps TIS calls made on any other queue.
let usLayout = Atomic(false)

/// Reads the layout now and again whenever the selected input source changes. Call on the main thread at startup.
@MainActor public func trackKeyboardLayout() {
    usLayout.store(usKeyboardLayout(), ordering: .relaxed)
    DistributedNotificationCenter.default().addObserver(
        forName: Notification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String), object: nil, queue: .main
    ) { _ in usLayout.store(usKeyboardLayout(), ordering: .relaxed) }
}

func usKeyboardLayout() -> Bool {
    guard let src = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
          let p = TISGetInputSourceProperty(src, kTISPropertyInputSourceID) else { return false }
    let id = Unmanaged<CFString>.fromOpaque(p).takeUnretainedValue() as String
    return ["com.apple.keylayout.US", "com.apple.keylayout.ABC"].contains(id)
}

private func windowList() -> [[String: Any]] {
    CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
}

/// NSRunningApplication can lose track of a running app (it reported TextEdit as pid -1), so the window list is the fallback.
func appName(_ pid: pid_t) -> String {
    NSRunningApplication(processIdentifier: pid)?.localizedName
        ?? windowList().first { $0[kCGWindowOwnerPID as String] as? Int == Int(pid) }?[kCGWindowOwnerName as String] as? String
        ?? ""
}

/// Name of the app that owns the accessibility element at `p`, from a system-wide AX hit test.
/// The window list cannot answer this: the Dock owns a transparent full-screen window above every app.
func appNameAt(_ p: CGPoint) -> String? {
    var el: AXUIElement?
    var pid: pid_t = 0
    guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &el) == .success,
          let el, AXUIElementGetPid(el, &pid) == .success else { return nil }
    return appName(pid)
}

/// Where this app last put the pointer.
final class PostedPointer: Sendable {
    static let shared = PostedPointer()
    let point = Mutex<CGPoint?>(nil)
}

private let pointerEvents: Set<CGEventType> = [.mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDragged, .rightMouseDown,
                                               .rightMouseUp, .rightMouseDragged, .otherMouseDown, .otherMouseUp, .scrollWheel]

/// Gives a move or drag without them its dx and dy: an app that locks the pointer reads only those. It also holds the
/// cursor still, so a step of a drag counts from the point posted before it.
func addMovement(_ e: CGEvent, cursor: CGPoint, posted: CGPoint?) {
    guard [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged].contains(e.type) else { return }
    let from = e.type == .mouseMoved ? cursor : posted ?? cursor
    var x = e.getIntegerValueField(.mouseEventDeltaX), y = e.getIntegerValueField(.mouseEventDeltaY)
    if x == 0, y == 0 { (x, y) = (Int64((e.location.x - from.x).rounded()), Int64((e.location.y - from.y).rounded())) }
    e.setIntegerValueField(.mouseEventDeltaX, value: x)
    e.setIntegerValueField(.mouseEventDeltaY, value: y)
    // The same without the speed-up of a mouse, which some games ask for.
    e.setDoubleValueField(.eventUnacceleratedPointerMovementX, value: Double(x))
    e.setDoubleValueField(.eventUnacceleratedPointerMovementY, value: Double(y))
}

func post(_ e: CGEvent?) {
    guard let e else { return }
    guard mayReachOutside else { return refuseOutside("post an event of type \(e.type.rawValue)") }
    if pointerEvents.contains(e.type) {
        let cursor = CGEvent(source: nil)?.location
        PostedPointer.shared.point.withLock {
            addMovement(e, cursor: cursor ?? e.location, posted: $0)
            $0 = e.location
        }
    }
    e.setIntegerValueField(.eventSourceUserData, value: postedMarker)
    e.post(tap: .cghidEventTap)
}

extension MouseButton {
    var events: (down: CGEventType, up: CGEventType, button: CGMouseButton) {
        switch self {
        case .left: (.leftMouseDown, .leftMouseUp, .left)
        case .right: (.rightMouseDown, .rightMouseUp, .right)
        case .middle: (.otherMouseDown, .otherMouseUp, .center)
        }
    }
}

func mouse(_ type: CGEventType, _ p: CGPoint, _ b: CGMouseButton = .left, clickState: Int64 = 1) {
    post(mouseEvent(type, p, b, clickState: clickState, flags: HeldInput.modifiers.withLock { $0 }))
}

func mouseEvent(_ type: CGEventType, _ p: CGPoint, _ b: CGMouseButton = .left, clickState: Int64 = 1, delta: CGPoint = .zero,
                flags: CGEventFlags) -> CGEvent? {
    let e = CGEvent(mouseEventSource: CGEventSource(stateID: .privateState), mouseType: type, mouseCursorPosition: p, mouseButton: b)
    e?.flags = flags
    e?.setIntegerValueField(.mouseEventClickState, value: clickState)
    e?.setIntegerValueField(.mouseEventDeltaX, value: Int64(delta.x.rounded()))
    e?.setIntegerValueField(.mouseEventDeltaY, value: Int64(delta.y.rounded()))
    return e
}

/// The modifier keys in `flags` with their masks, in the order they go down.
func modifierKeys(_ flags: CGEventFlags) -> [(code: CGKeyCode, mask: CGEventFlags)] {
    [(kVK_Control, CGEventFlags.maskControl), (kVK_Option, .maskAlternate), (kVK_Shift, .maskShift),
     (kVK_Command, .maskCommand), (kVK_Function, .maskSecondaryFn)]
        .filter { flags.contains($0.1) }.map { (CGKeyCode($0.0), $0.1) }
}

/// The modifier that the key `code`, left or right, sets; nil for other keys.
func modifierMask(_ code: Int64) -> CGEventFlags? {
    switch Int(code) {
    case kVK_Control, kVK_RightControl: .maskControl
    case kVK_Option, kVK_RightOption: .maskAlternate
    case kVK_Shift, kVK_RightShift: .maskShift
    case kVK_Command, kVK_RightCommand: .maskCommand
    case kVK_Function: .maskSecondaryFn
    default: nil
    }
}

func keyEvent(_ code: CGKeyCode, _ down: Bool, _ flags: CGEventFlags, modifier: Bool = false, again: Bool = false) -> CGEvent? {
    let e = CGEvent(keyboardEventSource: CGEventSource(stateID: .privateState), virtualKey: code, keyDown: down)
    // Arrows, F keys and the like carry fn on a keyboard, and macOS takes its own hotkeys, such as ctrl+up, only with it.
    let own = modifier ? [] : e?.flags.intersection([.maskSecondaryFn, .maskNumericPad]) ?? []
    if modifier { e?.type = .flagsChanged }
    e?.flags = flags.union(own)
    if again { e?.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
    return e
}

/// One key press as a keyboard makes it: each modifier goes down as a key of its own before the key and up after it.
/// Windows that forward the keyboard to another device (mirroring, remote desktop, virtual machines) take the
/// modifiers only from those, so a flag on the key alone arrives there as the bare key. The last event also clears
/// the modifier state, so later clicks are not modified. `held`: the modifiers that are down already and stay down.
func keyEvents(_ code: CGKeyCode, _ flags: CGEventFlags, held: CGEventFlags = []) -> [CGEvent] {
    let mods = modifierKeys(flags.subtracting(held))
    var held = held, events: [CGEvent?] = []
    for m in mods { held.insert(m.mask); events.append(keyEvent(m.code, true, held, modifier: true)) }
    events += [keyEvent(code, true, held), keyEvent(code, false, held)]
    for m in mods.reversed() { held.remove(m.mask); events.append(keyEvent(m.code, false, held, modifier: true)) }
    return events.compactMap { $0 }
}

func key(_ code: CGKeyCode, _ flags: CGEventFlags) { keyEvents(code, flags, held: HeldInput.modifiers.withLock { $0 }).forEach(post) }

/// Whether typing into the focused element goes as key codes, like a keyboard. A text element takes the faster
/// Unicode events; anything else may be a window that forwards the keyboard, which passes on key codes and drops the
/// text of a Unicode event. Key codes type the intended characters only with the US layout.
func typesByKeyCode(focusedRole: String?, usLayout: Bool) -> Bool {
    usLayout && !editableRoles.contains(focusedRole ?? "")
}

struct LocalInput {
    /// Type, location, userData and source pid of the event.
    var why: String
    var escape = false
    var move = false
    var key = false
    /// A mouse button went down.
    var down = false
    var release = false
    var scroll = false
    var control: Int64? = nil
    var recorded = false
    var point: CGPoint? = nil
}

/// Observes local input without changing its delivery.
final class TakeoverTap: @unchecked Sendable {
    static let eventTapOptions: CGEventTapOptions = .listenOnly
    private let onInput: (LocalInput) -> Void
    private let talkControls: TalkControlKeys
    private let input: InputActivity?
    private var port: CFMachPort?

    init?(talkControls: TalkControlKeys = TalkControlKeys(), input: InputActivity? = nil, onInput: @escaping (LocalInput) -> Void) {
        self.onInput = onInput
        self.talkControls = talkControls
        self.input = input
        let types: [CGEventType] = [.keyDown, .keyUp, .flagsChanged, .mouseMoved, .leftMouseDown, .rightMouseDown,
                                    .otherMouseDown, .leftMouseUp, .rightMouseUp, .otherMouseUp,
                                    .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        guard mayReachOutside, let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: Self.eventTapOptions, eventsOfInterest: mask,
            callback: { _, type, event, info in
                let tap = Unmanaged<TakeoverTap>.fromOpaque(info!).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let p = tap.port { CGEvent.tapEnable(tap: p, enable: true) }
                } else if event.getIntegerValueField(.eventSourceUserData) != postedMarker,
                          event.getIntegerValueField(.eventSourceUnixProcessID) != Int64(getpid()) {
                    if tap.talkControls.ignores(type: type, code: CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode)), flags: event.flags) {
                        return Unmanaged.passUnretained(event)
                    }
                    let p = event.location
                    let isKey = type == .keyDown || type == .keyUp || type == .flagsChanged
                    let code = event.getIntegerValueField(.keyboardEventKeycode)
                    let button = [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
                                  .otherMouseDown, .otherMouseUp].contains(type)
                    let local = LocalInput(
                        why: "type \(type.rawValue) at (\(Int(p.x)), \(Int(p.y))) userData \(event.getIntegerValueField(.eventSourceUserData)) "
                            + "source pid \(event.getIntegerValueField(.eventSourceUnixProcessID))",
                        escape: type == .keyDown && event.getIntegerValueField(.keyboardEventKeycode) == kVK_Escape,
                        move: type == .mouseMoved,
                        key: isKey,
                        down: [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(type),
                        release: type == .keyUp || [.leftMouseUp, .rightMouseUp, .otherMouseUp].contains(type),
                        scroll: type == .scrollWheel,
                        control: isKey ? (code == kVK_CapsLock ? nil : code)
                            : button ? 1000 + event.getIntegerValueField(.mouseEventButtonNumber) : nil,
                        recorded: tap.input != nil,
                        point: isKey ? nil : p)
                    tap.input?.withLock { $0.observe(local, at: CACurrentMediaTime()) }
                    tap.onInput(local)
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return nil }
        self.port = port
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
    }

    func stop() {
        if let port { CGEvent.tapEnable(tap: port, enable: false) }
    }
}

/// Names of the TCC permissions this process does not have yet.
public func missingPermissions() -> [String] {
    var missing: [String] = []
    if !CGPreflightScreenCaptureAccess() { missing.append("Screen Recording") }
    if !AXIsProcessTrusted() { missing.append(Permission.accessibility.name()) }
    if AVCaptureDevice.authorizationStatus(for: .audio) != .authorized { missing.append("Microphone") }
    if !CGPreflightListenEventAccess() { missing.append("Input Monitoring") }
    return missing
}

/// Opens `url` in `app`, else in the default browser. Finder shows a file selected in its folder.
/// Returns why it failed, nil when it opened.
func open(_ url: URL, in app: InstalledApp?) -> String? {
    guard mayReachOutside else {
        refuseOutside("open \(url.absoluteString)")
        return "not opened by a test"
    }
    if app?.bundleID == "com.apple.finder", (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == false {
        NSWorkspace.shared.activateFileViewerSelecting([url])
        return nil
    }
    let config = NSWorkspace.OpenConfiguration()
    config.activates = true
    let done = DispatchSemaphore(value: 0)
    let error = Mutex<String?>(nil)
    let finish: @Sendable (NSRunningApplication?, (any Error)?) -> Void = { _, e in
        error.withLock { $0 = e?.localizedDescription }
        done.signal()
    }
    if let app {
        NSWorkspace.shared.open([url], withApplicationAt: app.url, configuration: config, completionHandler: finish)
    } else {
        NSWorkspace.shared.open(url, configuration: config, completionHandler: finish)
    }
    guard done.wait(timeout: .now() + 10) == .success else { return "\(url.host ?? "the page") did not open within 10 s" }
    return error.withLock { $0 }.map { "could not open \(url.absoluteString): \($0)" }
}

/// File name of the app that opens `url` by default, nil when there is none.
func defaultHandler(_ url: URL) -> String? {
    NSWorkspace.shared.urlForApplication(toOpen: url)?.deletingPathExtension().lastPathComponent
}

/// Whether `url` opens in a browser, in `app` or by default.
func opensInBrowser(_ url: URL, app: String?) -> Bool {
    var opener = NSWorkspace.shared.urlForApplication(toOpen: url)
    if let app, case .found(let named) = AppIndex.shared.resolve(app) { opener = named.url }
    return opener.flatMap { Bundle(url: $0)?.bundleIdentifier }.map(browsers.contains) ?? false
}

/// Pastes `text` as plain text with cmd+v. The clipboard gets the user's content back afterwards.
/// `shown` reads the field, which ends the wait for the app to take the text.
func paste(_ text: String, clipboard: Clipboard = .general, press: () -> Void = { key(keyCodes["v"]!, .maskCommand) },
           shown: () -> String? = { nil }, stopped: () -> Bool = { false }, within: Double = 0.08) -> Ended {
    let before = shown()
    guard clipboard.put(text) else { return .failed("could not put the text on the clipboard") }
    usleep(40_000)
    defer { clipboard.restoreLater() }
    guard !stopped() else { return .failed("the paste was stopped") }
    press()
    let end = CACurrentMediaTime() + within
    repeat { usleep(10_000) } while CACurrentMediaTime() < end && !(shown().map { $0 != before && $0.contains(text) } ?? false)
    return .ok("pasted \(text.count) chars")
}
