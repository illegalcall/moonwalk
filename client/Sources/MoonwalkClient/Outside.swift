import AppKit
import ScreenCaptureKit

/// Whether this process may read and change other apps. A test runner may not, except for the tests that ask for it.
let mayReachOutside: Bool = {
    let p = ProcessInfo.processInfo
    guard ["swiftpm-testing-helper", "xctest"].contains(p.processName) else { return true }
    return ["MOONWALK_SCREEN_TESTS", "MOONWALK_AX_LIVE_TEST"].contains { p.environment[$0] == "1" }
}()

/// Told when a test tries to read the real focus, or to send input or text to another app. Tests fail with it.
nonisolated(unsafe) var refusedOutside: @Sendable (String) -> Void = { fatalError($0) }

func refuseOutside(_ what: String) {
    refusedOutside("A test tried to \(what). Set the hook of the session it uses.\n"
        + Thread.callStackSymbols.dropFirst(2).prefix(12).joined(separator: "\n"))
}

/// Opens `url` in its default app, but not for a test.
@discardableResult func openOutside(_ url: URL) -> Bool {
    guard mayReachOutside else {
        refuseOutside("open \(url.absoluteString)")
        return false
    }
    return NSWorkspace.shared.open(url)
}

/// The displays, apps and windows that every picture of the screen starts from, but not for a test. macOS asks the user
/// about a process that reads the screen and ends at once, as a test runner does.
func screenContent() async throws -> sending SCShareableContent {
    guard mayReachOutside else {
        refuseOutside("read the screen")
        throw URLError(.noPermissionsToReadFile)
    }
    return try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
}

private func reachable(_ e: AXUIElement) -> Bool { mayReachOutside || isOwn(e) }

/// Runs `call`, on the main thread when it is about this app's `own` windows: macOS answers that on the calling thread,
/// and SwiftUI and WebKit hang or throw on any other. macOS swallows what they throw, and the app crashes later.
func answer<T>(own: Bool, _ value: UnsafeMutablePointer<T?>, _ call: @escaping (UnsafeMutablePointer<T?>) -> AXError) -> AXError {
    guard own, !Thread.isMainThread else { return call(value) }
    guard let (result, v) = onMain({
        var v: T?
        let result = call(&v)
        return (result, v)
    }) else { return .cannotComplete }
    value.pointee = v
    return result
}

/// Whether one of this app's windows in macOS's list is at `p`, apart from the drawings, which cover a whole display.
func ownWindowListed(_ list: [[String: Any]], at p: CGPoint, displays: [CGRect]) -> Bool {
    list.contains {
        guard ($0[kCGWindowOwnerPID as String] as? Int).map({ $0 == Int(getpid()) }) == true,
              let d = $0[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: d) else { return false }
        return r.contains(p) && !($0[kCGWindowLayer as String] as? Int != 0 && displays.contains(r))
    }
}

/// Whether a click at `p` goes to a window of this app, nil when the main thread is too busy to say. It is asked only
/// when macOS lists such a window there, so a question about another app never waits for it.
private func ownWindow(at p: CGPoint) -> Bool? {
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
    var ids = [CGDirectDisplayID](repeating: 0, count: 16), n: UInt32 = 0
    CGGetActiveDisplayList(16, &ids, &n)
    guard ownWindowListed(list, at: p, displays: ids.prefix(Int(n)).map(CGDisplayBounds)) else { return false }
    return onMain {
        MainActor.assumeIsolated {
            let h = NSScreen.screens.first?.frame.height ?? 0
            return NSApp.windows.contains { $0.isVisible && !$0.ignoresMouseEvents && topLeft($0.frame, primaryHeight: h).contains(p) }
        }
    }
}

// These take the place of the system's functions in this module, so that no caller gets past the check.

func AXUIElementCopyAttributeValue(_ e: AXUIElement, _ name: CFString, _ value: UnsafeMutablePointer<CFTypeRef?>) -> AXError {
    guard reachable(e) else {
        if CFEqual(e, AXUIElementCreateSystemWide()), name as String == kAXFocusedUIElementAttribute { refuseOutside("read the real focus") }
        return .cannotComplete
    }
    var asked = e
    // The system-wide element asks the app with the focus, which can be this one.
    if name as String == kAXFocusedUIElementAttribute, CFEqual(e, AXUIElementCreateSystemWide()) {
        var app: CFTypeRef?
        let result = ApplicationServices.AXUIElementCopyAttributeValue(e, kAXFocusedApplicationAttribute as CFString, &app)
        guard result == .success, let app, CFGetTypeID(app) == AXUIElementGetTypeID() else { return result == .success ? .noValue : result }
        asked = app as! AXUIElement
    }
    return answer(own: isOwn(asked), value) { ApplicationServices.AXUIElementCopyAttributeValue(asked, name, $0) }
}

func AXUIElementCopyMultipleAttributeValues(_ e: AXUIElement, _ names: CFArray, _ options: AXCopyMultipleAttributeOptions,
                                            _ values: UnsafeMutablePointer<CFArray?>) -> AXError {
    guard reachable(e) else { return .cannotComplete }
    return answer(own: isOwn(e), values) { ApplicationServices.AXUIElementCopyMultipleAttributeValues(e, names, options, $0) }
}

func AXUIElementCopyParameterizedAttributeValue(_ e: AXUIElement, _ name: CFString, _ parameter: CFTypeRef,
                                                _ value: UnsafeMutablePointer<CFTypeRef?>) -> AXError {
    guard reachable(e) else { return .cannotComplete }
    return answer(own: isOwn(e), value) { ApplicationServices.AXUIElementCopyParameterizedAttributeValue(e, name, parameter, $0) }
}

func AXUIElementIsAttributeSettable(_ e: AXUIElement, _ name: CFString, _ settable: UnsafeMutablePointer<DarwinBoolean>) -> AXError {
    reachable(e) ? ApplicationServices.AXUIElementIsAttributeSettable(e, name, settable) : .cannotComplete
}

func AXUIElementCopyActionNames(_ e: AXUIElement, _ names: UnsafeMutablePointer<CFArray?>) -> AXError {
    guard reachable(e) else { return .cannotComplete }
    return answer(own: isOwn(e), names) { ApplicationServices.AXUIElementCopyActionNames(e, $0) }
}

@discardableResult func AXUIElementCopyElementAtPosition(_ e: AXUIElement, _ x: Float, _ y: Float, _ hit: UnsafeMutablePointer<AXUIElement?>) -> AXError {
    guard reachable(e) else { return .cannotComplete }
    guard let own = isOwn(e) || Thread.isMainThread ? true : ownWindow(at: CGPoint(x: Double(x), y: Double(y))) else { return .cannotComplete }
    return answer(own: own, hit) { ApplicationServices.AXUIElementCopyElementAtPosition(e, x, y, $0) }
}

func AXUIElementSetAttributeValue(_ e: AXUIElement, _ name: CFString, _ value: CFTypeRef) -> AXError {
    guard reachable(e) else {
        refuseOutside("set \(name) in another app")
        return .cannotComplete
    }
    return ApplicationServices.AXUIElementSetAttributeValue(e, name, value)
}

func AXUIElementPerformAction(_ e: AXUIElement, _ action: CFString) -> AXError {
    guard reachable(e) else {
        refuseOutside("do \(action) in another app")
        return .cannotComplete
    }
    return ApplicationServices.AXUIElementPerformAction(e, action)
}
