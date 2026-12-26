// winctl                    prints the displays and the on-screen windows (layer 0, front to back) as JSON
// winctl close PID X Y W H  presses the close button of the window of PID with that frame
import ApplicationServices
import CoreGraphics
import Foundation

func attr(_ e: AXUIElement, _ n: String) -> AnyObject? { var v: CFTypeRef?; return AXUIElementCopyAttributeValue(e, n as CFString, &v) == .success ? v : nil }
func frame(_ e: AXUIElement) -> CGRect? {
    var p = CGPoint.zero, s = CGSize.zero
    guard let pv = attr(e, kAXPositionAttribute), let sv = attr(e, kAXSizeAttribute),
          AXValueGetValue(pv as! AXValue, .cgPoint, &p), AXValueGetValue(sv as! AXValue, .cgSize, &s) else { return nil }
    return CGRect(origin: p, size: s)
}

let a = CommandLine.arguments
if a.count == 7, a[1] == "close" {
    let pid = pid_t(a[2])!, want = CGRect(x: Double(a[3])!, y: Double(a[4])!, width: Double(a[5])!, height: Double(a[6])!)
    let app = AXUIElementCreateApplication(pid)
    AXUIElementSetMessagingTimeout(app, 2)
    for w in attr(app, kAXWindowsAttribute) as? [AXUIElement] ?? [] {
        guard let f = frame(w), abs(f.minX - want.minX) < 2, abs(f.minY - want.minY) < 2, abs(f.width - want.width) < 2,
              abs(f.height - want.height) < 2 else { continue }
        guard let b = attr(w, kAXCloseButtonAttribute), AXUIElementPerformAction(b as! AXUIElement, kAXPressAction as CFString) == .success
        else { print("no close button"); exit(1) }
        print("closed")
        exit(0)
    }
    print("no window with that frame")
    exit(1)
}

var ids = [CGDirectDisplayID](repeating: 0, count: 16), n: UInt32 = 0
CGGetActiveDisplayList(16, &ids, &n)
let displays = ids.prefix(Int(n)).map { id -> [String: Any] in
    let b = CGDisplayBounds(id)
    return ["id": Int(id), "x": b.minX, "y": b.minY, "w": b.width, "h": b.height, "builtin": CGDisplayIsBuiltin(id) != 0,
            "main": CGDisplayIsMain(id) != 0]
}
let windows = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? [])
    .compactMap { w -> [String: Any]? in
        guard w[kCGWindowLayer as String] as? Int == 0, let b = w[kCGWindowBounds as String] as? [String: Any],
              let r = CGRect(dictionaryRepresentation: b as CFDictionary), r.width >= 40, r.height >= 40 else { return nil }
        let center = CGPoint(x: r.midX, y: r.midY)
        let display = ids.prefix(Int(n)).first { CGDisplayBounds($0).contains(center) }.map { Int($0) } ?? Int(CGMainDisplayID())
        return ["id": w[kCGWindowNumber as String] as? Int ?? 0, "pid": w[kCGWindowOwnerPID as String] as? Int ?? 0,
                "app": w[kCGWindowOwnerName as String] as? String ?? "", "title": w[kCGWindowName as String] as? String ?? "",
                "x": r.minX, "y": r.minY, "w": r.width, "h": r.height, "display": display]
    }
let data = try! JSONSerialization.data(withJSONObject: ["displays": displays, "windows": windows], options: [.sortedKeys])
print(String(decoding: data, as: UTF8.self))
