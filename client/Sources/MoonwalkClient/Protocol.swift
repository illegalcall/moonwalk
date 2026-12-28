import Carbon.HIToolbox
import CoreGraphics
import Foundation
import UniformTypeIdentifiers

/// One entry of `computer.commands`, as sent by the server.
public struct Command: Decodable, Equatable, Sendable {
    public var id: String
    public var action: String
    public var x, y, to_x, to_y, dx, dy: Double?
    public var button: String?
    public var count: Int?
    public var text: String?
    public var keys: [String]?
    public var ms: Int?
    /// How long a key or click stays down.
    public var hold_ms: Int?
    public var app: String?
    public var target: Target?
    /// Where a drag ends, instead of to_x and to_y.
    public var to_target: Target?
    /// Files a drag drops; this client is then the drag source.
    public var files: [String]?
    /// Name of a shortcut.
    public var name: String?
    /// `in`, `out` or `reset` for zoom.
    public var dir: String?
    /// Refuse the click when something else covers the target.
    public var hit_test: Bool?
    /// Use fast smooth stroke timing for canvas/drawing drags (never used in Finder or for file drops).
    public var fast: Bool?
    /// `screen` or `window` for screenshot.
    public var scope: String?
    /// Whether a screenshot is also saved as a file.
    public var save: Bool?
    public var copy: Bool?
    /// Address for open_url.
    public var url: String?
    /// `next`, `main`, `secondary`, a display id or part of its name, for switch_screen.
    public var display: String?
    /// Waypoints `[x, y]` of a drawn drag, instead of x, y, to_x and to_y.
    public var points: [[Double]]?
    /// Part of a window's title, for move_window.
    public var title: String?
    /// `left`, `right` or `full`, for move_window; for move_mic an edge, a corner such as `top left`, `center` or `home`.
    public var position: String?
    /// How many pictures a watch takes, and the id the server expects them under.
    public var frames: Int?
    public var watch_id: String?
    /// The part of the screen a when step looks at: x, y, width and height in global points.
    public var region: [Double]?
    /// For live: what the user does, the page's inputs, the steps it may ask for, its body, its width and height, and
    /// whether it corrects the page that runs.
    public var how: String?
    public var uses: [String]?
    public var steps: [String]?
    public var html: String?
    public var size: [Double]?
    public var corner: [Double]?
    public var keeps: Bool?
    public var clear: Bool?
    /// The screen.still the message names: the picture it was planned on.
    public var still: String?
}

public enum ScreenshotScope: String, Equatable, Sendable { case screen, window }

public enum MouseButton: String, Sendable { case left, right, middle }

public enum Action: Equatable, Sendable {
    case move(CGPoint)
    /// Movement alone, the pointer stays where it is.
    case turn(dx: Int, dy: Int)
    case click(CGPoint, MouseButton, count: Int)
    case drag(from: CGPoint, to: CGPoint, fast: Bool = false)
    case scroll(CGPoint, dx: Int32, dy: Int32)
    case type(String)
    case key(CGKeyCode, CGEventFlags)
    case hold(Hold)
    case wait(ms: Int)
    case openApp(String)
    case dropFiles([URL], CGPoint)
    case shortcut(Shortcut)
    case find(String)
    case zoom(Zoom, CGPoint?)
    case screenshot(scope: ScreenshotScope, save: Bool)
    /// `app`: the app to open it in, nil for the default browser.
    case openURL(URL, app: String?)
    /// Which display the video shows, as `resolveDisplay` reads it.
    case switchScreen(String)
    /// A pressed stroke through the waypoints along a smooth curve.
    case drawPath([CGPoint])
    /// Pastes the text with cmd+v, then gives the clipboard its content back.
    case clipboardPaste(String)
    /// Puts a window of `app` (the front app when nil), the one whose title contains `title`, on a display.
    case moveWindow(app: String?, title: String?, display: String, position: WindowPosition?)
    case moveMic(MicMove)
    case live(LiveOrder)
}

public enum CommandError: Error, Equatable {
    /// Client refuses: sent as `computer.input.nack` with reason `unsupported`.
    case unsupported(String)
    /// Bad arguments: sent as `computer.command.results` with `ok:false`.
    case invalid(String)
}

extension Command {
    /// The command acting at the center of `frame`, its resolved target. A drag then goes from there to `to_x`, `to_y`.
    func aimed(at frame: CGRect) -> Command {
        var c = self
        (c.x, c.y) = (frame.midX, frame.midY)
        return c
    }

    /// Validates the command against a single display at the origin, `screen` in points.
    public func parse(screen: CGSize) throws(CommandError) -> Action {
        try parse(displays: [CGRect(origin: .zero, size: screen)])
    }

    /// Validates the command against the bounds of every display, in global top-left points. A point may be on any
    /// of them, so it can be negative or past the main display.
    public func parse(displays: [CGRect]) throws(CommandError) -> Action {
        func point(_ px: Double?, _ py: Double?) throws(CommandError) -> CGPoint {
            guard let px, let py else { throw .invalid("\(action) needs x and y") }
            guard displays.contains(where: { px >= $0.minX && py >= $0.minY && px < $0.maxX && py < $0.maxY }) else {
                if displays.count == 1, let d = displays.first, d.origin == .zero {
                    throw .invalid("point (\(px), \(py)) is outside the screen \(Int(d.width))x\(Int(d.height))")
                }
                throw .invalid("point (\(px), \(py)) is outside every display")
            }
            return CGPoint(x: px, y: py)
        }
        guard hold_ms.map((1...Hold.longest).contains) ?? true else { throw .invalid("hold_ms must be 1 to \(Hold.longest)") }
        switch action {
        case "move":
            let (dx, dy) = ((dx ?? 0).rounded(), (dy ?? 0).rounded())
            guard x == nil, y == nil, dx != 0 || dy != 0 else { return .move(try point(x, y)) }
            guard abs(dx) <= 10_000, abs(dy) <= 10_000 else { throw .invalid("move dx and dy must be -10000 to 10000") }
            return .turn(dx: Int(dx), dy: Int(dy))
        case "click":
            guard let b = MouseButton(rawValue: button ?? "left") else { throw .unsupported("button \(button!)") }
            let n = count ?? 1
            guard (1...3).contains(n) else { throw .invalid("count must be 1 to 3") }
            if let hold_ms {
                guard n == 1 else { throw .invalid("a click with hold_ms has count 1") }
                return .hold(Hold(point: try point(x, y), button: b, ms: hold_ms))
            }
            return .click(try point(x, y), b, count: n)
        case "drag" where files != nil:
            let to = try point(to_x, to_y)
            do { return .dropFiles(try droppable(files!), to) } catch { throw .invalid(error.why) }
        case "drag" where points != nil:
            guard (2...80).contains(points!.count) else { throw .invalid("drag takes 2 to 80 points") }
            var path: [CGPoint] = []
            for p in points! {
                guard p.count == 2 else { throw .invalid("each drag point is [x, y]") }
                path.append(try point(p[0], p[1]))
            }
            return .drawPath(path)
        case "drag":
            return .drag(from: try point(x, y), to: try point(to_x, to_y), fast: fast == true)
        case "scroll":
            guard let sx = Int32(exactly: (dx ?? 0).rounded()), let sy = Int32(exactly: (dy ?? 0).rounded()) else {
                throw .invalid("scroll dx and dy must fit in 32 bits")
            }
            return .scroll(try point(x, y), dx: sx, dy: sy)
        case "type":
            guard let text, !text.isEmpty else { throw .invalid("type needs text") }
            return .type(text)
        case "key":
            guard let keys, !keys.isEmpty else { throw .invalid("key needs keys") }
            var flags: CGEventFlags = []
            var codes: [CGKeyCode] = []
            for k in keys.map({ $0.lowercased() }) {
                if let f = modifierFlags[k] { flags.insert(f); continue }
                guard let c = keyCodes[k] else { throw .unsupported("key \(k)") }
                if !codes.contains(c) { codes.append(c) }
            }
            if codes.count == 1, hold_ms == nil { return .key(codes[0], flags) }
            // Shift, option and control can be held alone. Command alone would turn what the user types into shortcuts.
            guard !codes.isEmpty || hold_ms != nil && flags.isSubset(of: [.maskShift, .maskAlternate, .maskControl]) else {
                throw .unsupported("no non-modifier key in \(keys)")
            }
            return .hold(Hold(keys: codes, flags: flags, ms: hold_ms ?? 50))
        case "wait":
            guard let ms, (0...60_000).contains(ms) else { throw .invalid("wait needs ms between 0 and 60000") }
            return .wait(ms: ms)
        case "open_app":
            guard let app, !app.isEmpty, !app.hasPrefix("-") else { throw .invalid("open_app needs app") }
            return .openApp(app)
        case "shortcut":
            guard let s = Shortcut(rawValue: name ?? "") else { throw .unsupported("shortcut \(name ?? "without a name")") }
            return .shortcut(s)
        case "find":
            guard let text, !text.isEmpty, !text.contains(where: \.isNewline) else { throw .invalid("find needs one line of text") }
            return .find(text)
        case "zoom":
            guard let z = Zoom(rawValue: dir ?? "") else { throw .invalid("zoom needs dir in, out or reset") }
            return .zoom(z, x == nil ? nil : try point(x, y))
        case "open_url":
            guard let u = webURL(url ?? "") ?? localDocument(url ?? "") else {
                throw .invalid("open_url needs an http or https url, or a file:// url of an existing folder or document, not of anything that runs or installs")
            }
            guard !(app?.hasPrefix("-") ?? false) else { throw .invalid("open_url app must be an app name") }
            return .openURL(u, app: app?.isEmpty == false ? app : nil)
        case "clipboard_paste":
            guard let text, !text.isEmpty, text.utf8.count <= 512 * 1024 else { throw .invalid("clipboard_paste needs text of 1 byte to 512 KB") }
            return .clipboardPaste(text)
        case "move_window":
            guard let display, !display.trimmingCharacters(in: .whitespaces).isEmpty else { throw .invalid("move_window needs display") }
            var place: WindowPosition?
            if let position {
                guard let p = WindowPosition(rawValue: position) else { throw .invalid("position must be left, right or full") }
                place = p
            }
            return .moveWindow(app: app?.isEmpty == false ? app : nil, title: title?.isEmpty == false ? title : nil,
                               display: display.trimmingCharacters(in: .whitespaces), position: place)
        case "move_mic":
            let words = Set((position ?? "").lowercased().split { " -".contains($0) }.map(String.init))
            let move = MicMove(position: words, display: display?.trimmingCharacters(in: .whitespaces), by: CGVector(dx: dx ?? 0, dy: dy ?? 0))
            guard words.isSubset(of: ["left", "right", "top", "bottom", "center", "home"]), !words.isSuperset(of: ["left", "right"]),
                  !words.isSuperset(of: ["top", "bottom"]), move != MicMove() else {
                throw .invalid("move_mic needs an edge, a corner, center or home as position, a display, or dx and dy")
            }
            return .moveMic(move)
        case "live":
            if clear == true { return .live(LiveOrder(clear: true)) }
            guard let html else { throw .invalid("live needs html") }
            guard html.isEmpty || size?.count == 2 && size!.allSatisfy({ $0 >= 1 && $0.isFinite }) && corner?.count ?? 2 == 2 else { throw .invalid("live needs the size of its page") }
            return .live(LiveOrder(plan: LivePlan(title: title ?? "", how: how ?? "", uses: uses ?? []), steps: steps ?? [], html: html,
                                   size: html.isEmpty ? .zero : CGSize(width: size![0], height: size![1]), corner: corner.map { CGPoint(x: $0[0], y: $0[1]) } ?? .zero, keeps: keeps == true, display: display))
        case "switch_screen":
            let which = (display ?? "next").trimmingCharacters(in: .whitespaces)
            return .switchScreen(which.isEmpty ? "next" : which)
        case "screenshot":
            guard let s = ScreenshotScope(rawValue: scope ?? "screen") else { throw .invalid("screenshot scope must be screen or window") }
            return .screenshot(scope: s, save: save ?? true)
        default:
            throw .unsupported("action \(action)")
        }
    }
}

let modifierFlags: [String: CGEventFlags] = [
    "cmd": .maskCommand, "command": .maskCommand,
    "shift": .maskShift,
    "alt": .maskAlternate, "option": .maskAlternate, "opt": .maskAlternate,
    "ctrl": .maskControl, "control": .maskControl,
    "fn": .maskSecondaryFn,
]

// US ANSI layout virtual key codes.
let keyCodes: [String: CGKeyCode] = {
    var m: [String: Int] = [
        "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E,
        "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J,
        "k": kVK_ANSI_K, "l": kVK_ANSI_L, "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O,
        "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
        "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X, "y": kVK_ANSI_Y,
        "z": kVK_ANSI_Z,
        "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4,
        "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
        "-": kVK_ANSI_Minus, "=": kVK_ANSI_Equal, "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket,
        ";": kVK_ANSI_Semicolon, "'": kVK_ANSI_Quote, ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period,
        "/": kVK_ANSI_Slash, "\\": kVK_ANSI_Backslash, "`": kVK_ANSI_Grave,
        "return": kVK_Return, "enter": kVK_Return, "tab": kVK_Tab, "space": kVK_Space,
        "escape": kVK_Escape, "esc": kVK_Escape,
        "delete": kVK_Delete, "backspace": kVK_Delete, "forwarddelete": kVK_ForwardDelete,
        "up": kVK_UpArrow, "down": kVK_DownArrow, "left": kVK_LeftArrow, "right": kVK_RightArrow,
        "home": kVK_Home, "end": kVK_End, "pageup": kVK_PageUp, "pagedown": kVK_PageDown,
    ]
    for (i, c) in [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12].enumerated() {
        m["f\(i + 1)"] = c
    }
    return m.mapValues { CGKeyCode($0) }
}()

extension Action {
    var isClick: Bool {
        if case .click = self { return true }
        return false
    }

    /// The single presses that the guards check, none for modifiers held alone.
    var parts: [Action] {
        guard case .hold(let h) = self else { return [self] }
        return h.point.map { [.click($0, h.button, count: 1)] } ?? h.keys.map { .key($0, h.flags) }
    }

    /// Reads or writes the user's clipboard.
    var usesClipboard: Bool {
        switch self {
        case .shortcut(.copy), .shortcut(.paste), .screenshot: true
        case .key(let code, let flags): !flags.isDisjoint(with: [.maskCommand, .maskControl]) && ["c", "x", "v"].contains(keyNames[Int(code)])
        default: false
        }
    }

    /// Points a pointer action acts at.
    var points: [CGPoint] {
        switch self {
        case .move(let p), .click(let p, _, _), .scroll(let p, _, _): [p]
        case .drag(let a, let b, _): [a, b]
        case .dropFiles(_, let p): [p]
        case .drawPath(let path): path
        case .hold(let h): h.point.map { [$0] } ?? []
        case .zoom(_, let p): p.map { [$0] } ?? []
        case .turn, .type, .key, .wait, .openApp, .shortcut, .find, .screenshot, .openURL, .switchScreen, .clipboardPaste, .moveWindow, .moveMic, .live: []
        }
    }
}

/// Nack detail when `--allow-apps` refuses a command, nil when it may run: the frontmost app must be allowed,
/// so must an app whose window covers its windows (`covering`), and so must the app that owns the element at each
/// point the command acts on (`pointOwners`). An unknown frontmost app is refused.
public func appGuard(allowed: Set<String>, frontmost: String?, covering: String? = nil, pointOwners: [String?] = []) -> String? {
    guard let frontmost, allowed.contains(frontmost), covering.map(allowed.contains) ?? true else { return "app_not_allowed" }
    guard pointOwners.allSatisfy({ $0.map(allowed.contains) ?? false }) else { return "point_not_in_allowed_app" }
    return nil
}

let shifted: [Character: String] = [
    "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0",
    "_": "-", "+": "=", "{": "[", "}": "]", "|": "\\", ":": ";", "\"": "'", "<": ",", ">": ".", "?": "/", "~": "`",
]

/// US ANSI key code and shift state that type the printable ASCII character `ch`, nil for anything else.
func asciiKey(_ ch: Character) -> (code: CGKeyCode, shift: Bool)? {
    if ch == " " { return (keyCodes["space"]!, false) }
    if ch == "\t" { return (keyCodes["tab"]!, false) }
    if ch.isASCII, ch.isUppercase, let c = keyCodes[ch.lowercased()] { return (c, true) }
    if let base = shifted[ch] { return (keyCodes[base]!, true) }
    return keyCodes[String(ch)].map { ($0, false) }
}

/// Pixel size of the encoded video: native pixels with the long edge capped, scaled down to fit
/// `maxMacroblocks` and rounded down to multiples of 16.
/// 3600 macroblocks is the H.264 level 3.1 frame limit; aiortc answers with level 3.1 (42e01f), and
/// VideoToolbox encodes nothing when the frame is larger than the negotiated level allows.
public func videoSize(points: CGSize, scale: CGFloat, maxLongEdge: CGFloat = 1440, maxMacroblocks: CGFloat = 3600) -> (width: Int, height: Int) {
    let w = points.width * scale, h = points.height * scale
    let f = min(1, maxLongEdge / max(w, h), (maxMacroblocks * 256 / (w * h)).squareRoot())
    func floor16(_ v: CGFloat) -> Int { max(16, Int(v * f) / 16 * 16) }
    return (floor16(w), floor16(h))
}

/// Builds a JSON text message for the `events` data channel.
public func message(_ type: String, _ fields: [String: Any] = [:]) -> String {
    var d = fields
    d["type"] = type
    let data = try! JSONSerialization.data(withJSONObject: d, options: [.sortedKeys])
    return String(decoding: data, as: UTF8.self)
}

/// `s` as an http or https address with a host, nil for anything else (file:, javascript:, data:, spaces).
func webURL(_ s: String) -> URL? {
    guard !s.isEmpty, !s.contains(where: \.isWhitespace), let u = URL(string: s),
          ["http", "https"].contains(u.scheme?.lowercased() ?? ""), let host = u.host, !host.isEmpty else { return nil }
    return u
}

/// `s` as the address of an existing folder or document on this Mac, by the type macOS gives it. Nil for apps and other
/// packages, scripts, programs, links to addresses, settings and everything macOS does not know as a document.
func localDocument(_ s: String) -> URL? {
    guard let u = URL(string: s), u.scheme?.lowercased() == "file", (u.host ?? "").isEmpty,
          let v = try? URL(filePath: u.path).resolvingSymlinksInPath()
              .resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .isExecutableKey, .contentTypeKey]) else { return nil }
    if v.isDirectory == true { return v.isPackage == true ? nil : u }
    guard v.isExecutable != true, let type = v.contentType else { return nil }
    func isOne(_ of: UTType...) -> Bool { of.contains(where: type.conforms) }
    // Other kinds of XML can be settings or programs, such as a configuration profile.
    guard isOne(.text, .image, .audiovisualContent, .compositeContent, .spreadsheet, .presentation), !isOne(.script, .executable),
          type == .xml || !isOne(.xml) || isOne(.image, .html) else { return nil }
    return u
}

/// The offer with loopback addresses only. The server runs on this Mac, and a packet it sends to a network address makes
/// macOS ask whether the app may accept incoming connections.
func onlyThisMac(_ sdp: String) -> String {
    sdp.components(separatedBy: "\r\n").filter { !$0.hasPrefix("a=candidate:") || $0.contains(" 127.0.0.1 ") || $0.contains(" ::1 ") }
        .joined(separator: "\r\n")
}
