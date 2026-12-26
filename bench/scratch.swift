// An empty window titled "moonwalk bench scratch" at top-left X Y (default 200 200) of the main display, built as
// $W/Scratch.app, for drivers that click in another window. It quits on SIGTERM.
import AppKit

final class Delegate: NSObject, NSApplicationDelegate {
    var window: NSWindow?
    func applicationDidFinishLaunching(_ n: Notification) {
        let a = CommandLine.arguments, x = a.count > 2 ? Double(a[1]) ?? 200 : 200, y = a.count > 2 ? Double(a[2]) ?? 200 : 200
        let height = NSScreen.screens.first?.frame.height ?? 900
        let w = NSWindow(contentRect: NSRect(x: x, y: height - y - 400, width: 600, height: 400), styleMask: [.titled, .closable],
                         backing: .buffered, defer: false)
        w.title = "moonwalk bench scratch"
        w.makeKeyAndOrderFront(nil)
        window = w
    }
}
let app = NSApplication.shared
let delegate = Delegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
