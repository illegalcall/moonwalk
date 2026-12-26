import AppKit
import ApplicationServices

/// One window in the list of open windows the planner gets.
struct WindowEntry: Equatable, Sendable {
    var app: String
    var title: String
    var display: CGDirectDisplayID
    var minimized = false

    var json: [String: AnyHashable] { ["app": app, "title": title, "display": Int(display), "minimized": minimized] }
}

/// The ordinary windows in `list`, a CGWindowList front to back, without the invisible or tiny ones. This app's
/// ordinary windows count like any app's; its floating parts are not on layer 0.
func visibleWindows(_ list: [[String: Any]], displays: [DisplayInfo]) -> [WindowEntry] {
    let main = displays.first { $0.main }?.id ?? CGMainDisplayID()
    let bounds = displays.map { ($0.id, $0.bounds) }
    return list.compactMap { w in
        guard w[kCGWindowLayer as String] as? Int == 0, (w[kCGWindowAlpha as String] as? Double ?? 1) > 0,
              let app = w[kCGWindowOwnerName as String] as? String,
              let b = w[kCGWindowBounds as String] as? [String: Any], let r = CGRect(dictionaryRepresentation: b as CFDictionary),
              r.width >= 40, r.height >= 40 else { return nil }
        return WindowEntry(app: app, title: w[kCGWindowName as String] as? String ?? "",
                           display: activeDisplayID(frontWindowFrame: r, displays: bounds, main: main))
    }
}

/// What the planner is told: windows of allowed apps only, titles hidden where `hideTitle` says, minimized windows
/// after the visible ones, at most `limit` windows and 80 characters of each title.
func windowList(visible: [WindowEntry], minimized: [WindowEntry], allowedApps: Set<String>?, hideTitle: (String) -> Bool,
                limit: Int = 24) -> [WindowEntry] {
    (visible + minimized).filter { appAllowed($0.app, allowedApps: allowedApps) }.prefix(limit).map { w in
        var w = w
        w.title = hideTitle(w.app) ? "" : String(w.title.prefix(80))
        return w
    }
}

func onScreenWindowList() -> [[String: Any]] {
    CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
}

/// The other programs' windows on the screen with their places, from front to back.
func windowOrder() -> [String] {
    onScreenWindowList().filter { $0[kCGWindowOwnerPID as String] as? pid_t != getpid() && $0[kCGWindowOwnerName as String] as? String != "Window Server" }
        .map { "\($0[kCGWindowNumber as String] ?? 0) \($0[kCGWindowBounds as String] ?? "")" }
}

/// The windows at `p` in a list from front to back, down to the first normal one. Those above it, such as an overlay, can let a
/// click through.
func windowsAt(_ p: CGPoint, in list: [[String: Any]]) -> String {
    var found: [String] = []
    for w in list {
        guard let b = w[kCGWindowBounds as String] as? NSDictionary, let f = CGRect(dictionaryRepresentation: b), f.contains(p) else { continue }
        let layer = w[kCGWindowLayer as String] as? Int ?? 0
        found.append("window \(w[kCGWindowNumber as String] as? Int ?? 0) of \(w[kCGWindowOwnerName as String] as? String ?? "?")\(layer == 0 ? "" : ", layer \(layer)")")
        if layer == 0 { break }
    }
    return found.isEmpty ? "no window" : found.joined(separator: "; ")
}

/// Minimized windows of the apps with a Dock icon, read through accessibility.
func minimizedWindows(displays: [DisplayInfo]) -> [WindowEntry] {
    let main = displays.first { $0.main }?.id ?? CGMainDisplayID()
    let bounds = displays.map { ($0.id, $0.bounds) }
    var out: [WindowEntry] = []
    for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
        let el = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(el, 0.1)
        for w in attr(el, kAXWindowsAttribute) as? [AXUIElement] ?? [] where attr(w, kAXMinimizedAttribute) as? Bool == true {
            out.append(WindowEntry(app: app.localizedName ?? "", title: attr(w, kAXTitleAttribute) as? String ?? "",
                                   display: activeDisplayID(frontWindowFrame: frameOf(w), displays: bounds, main: main), minimized: true))
        }
    }
    return out
}

public enum WindowPosition: String, Sendable { case left, right, full }

/// Where a window of `size` goes in a display's visible area `v`: its left or right half, all of it, or centered at its
/// own size, shrunk to fit.
func placement(size: CGSize, in v: CGRect, position: WindowPosition?) -> CGRect {
    let half = (v.width / 2).rounded(.down)
    switch position {
    case .left: return CGRect(x: v.minX, y: v.minY, width: half, height: v.height)
    case .right: return CGRect(x: v.maxX - half, y: v.minY, width: half, height: v.height)
    case .full: return v
    case nil:
        let s = CGSize(width: min(size.width, v.width), height: min(size.height, v.height))
        return CGRect(x: (v.midX - s.width / 2).rounded(), y: (v.midY - s.height / 2).rounded(), width: s.width, height: s.height)
    }
}

/// The app `name` asks for: the front one when it has that name, as an app such as Chrome can run more than once, else
/// the first that runs.
func appPid(_ name: String, front: FocusedApp?, running: [(pid: pid_t, name: String)]) -> pid_t? {
    if let front, sameApp(front.name, name) { return front.pid }
    return running.first { sameApp($0.name, name) }?.pid
}

/// Puts a window of `app` (the front app when nil) on display `d`: the one whose title contains `title`, else the
/// app's front window. Sets its position and size through accessibility and reads the frame back.
func moveWindow(app name: String?, title: String?, to d: DisplayInfo, position: WindowPosition?, front: FocusedApp?) -> Ended {
    let label = name ?? front?.name ?? "The front app"
    let pid = name.map { n in
        appPid(n, front: front, running: NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
            .compactMap { a in a.localizedName.map { (a.processIdentifier, $0) } }) ?? 0
    } ?? front?.pid ?? 0
    guard pid > 0 else { return .failed("\(label) has no window to move") }
    let el = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(el, 0.5)
    let windows = attr(el, kAXWindowsAttribute) as? [AXUIElement] ?? []
    let picked = title.map { t in windows.first { contains(attr($0, kAXTitleAttribute) as? String ?? "", t) } }
        ?? attr(el, kAXFocusedWindowAttribute).map { $0 as! AXUIElement } ?? windows.first
    guard let win = picked else { return .failed(title.map { "\(label) has no window titled \"\($0)\"" } ?? "\(label) has no window to move") }
    let shown = attr(win, kAXTitleAttribute) as? String ?? ""
    let named = shown.isEmpty ? label : "\(label) \"\(shown.prefix(60))\""
    if attr(win, "AXFullScreen") as? Bool == true { return .failed("\(named) is in full screen, so it cannot be moved; leave full screen first") }
    if attr(win, kAXMinimizedAttribute) as? Bool == true {
        axSet(win, kAXMinimizedAttribute, kCFBooleanFalse)
        usleep(400_000)
    }
    guard isSettable(win, kAXPositionAttribute), let current = frameOf(win) else { return .failed("\(named) cannot be moved") }
    let target = placement(size: current.size, in: d.visible ?? d.bounds, position: position)
    var origin = target.origin, size = target.size
    func set(_ attribute: String, _ value: AXValue?) -> Bool {
        value.map { axSet(win, attribute, $0) == .success } ?? false
    }
    let moved = set(kAXPositionAttribute, AXValueCreate(.cgPoint, &origin))
    _ = set(kAXSizeAttribute, AXValueCreate(.cgSize, &size))
    _ = set(kAXPositionAttribute, AXValueCreate(.cgPoint, &origin))  // the old display may have limited the size
    usleep(100_000)
    guard moved, let now = frameOf(win) else { return .failed("\(named) did not move") }
    let frame = rectArray(now) ?? []
    guard d.bounds.contains(CGPoint(x: now.midX, y: now.midY)) else { return .failed("\(named) did not move to \(d.name); its frame is \(frame)") }
    return .ok("moved \(named) to \(d.name), frame \(frame)")
}
