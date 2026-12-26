// A backup error dialog for r_error, built as $W/Backup.app; it exits when the dialog closes.
import AppKit
final class Delegate: NSObject, NSApplicationDelegate {
    // After launch, so AppKit serves the dialog's accessibility like any app's.
    func applicationDidFinishLaunching(_ n: Notification) {
        let alert = NSAlert()
        alert.alertStyle = .critical
        alert.messageText = "The backup couldn’t be completed."
        alert.informativeText = "The backup disk “MW Backup” doesn’t have enough space. This backup needs 412.3 GB, but only 38.6 GB is available. (Error 45)"
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Backup Settings…")
        NSApp.activate()
        alert.runModal()
        NSApp.terminate(nil)
    }
}
let app = NSApplication.shared
let delegate = Delegate()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
