import AppKit
import Foundation
import Testing
@testable import MoonwalkClient

@Test func screenshotCommandParsesScopeAndSave() throws {
    #expect(try action(["action": "screenshot"]) == .screenshot(scope: .screen, save: true))
    #expect(try action(["action": "screenshot", "scope": "window", "save": false]) == .screenshot(scope: .window, save: false))
    #expect(throws: CommandError.invalid("screenshot scope must be screen or window")) {
        try action(["action": "screenshot", "scope": "region"])
    }
    let shot = Action.screenshot(scope: .screen, save: true)
    #expect(shot.points.isEmpty && isStill(shot) && !canDeliverInBackground(shot, target: BackgroundTarget(role: "AXButton"), enabled: true))
    // Posts nothing, so a new dialog or moved window does not stop it.
    var modal = WindowGuardState(pid: 2)
    modal.modals = [CGRect(x: 0, y: 0, width: 10, height: 10)]
    #expect(preActionAbort(shot, at: nil, raw: false, baseline: WindowGuardState(pid: 1), now: modal, openedApp: false) == nil)
}

@Test func pasteShortcutPostsCmdVInEveryApp() throws {
    #expect(try action(["action": "shortcut", "name": "paste"]) == .shortcut(.paste))
    #expect(Shortcut.paste.keys.key == "v" && Shortcut.paste.keys.flags == .maskCommand)
    for app in ["com.google.Chrome", "com.apple.Notes", "com.tinyspeck.slackmacgap", "com.apple.MobileSMS", "com.apple.Terminal", ""] {
        #expect(Shortcut.paste.works(in: app), "\(app)")
    }
}

@Test func screenshotGoesToThePasteboardAsPNGAndTIFF() throws {
    let ctx = CGContext(data: nil, width: 4, height: 3, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: 4, height: 3))
    let png = try #require(pngData(ctx.makeImage()!))
    #expect(png.starts(with: [0x89, 0x50, 0x4E, 0x47]))
    #expect(NSBitmapImageRep(data: png)?.pixelsWide == 4)

    let board = NSPasteboard(name: NSPasteboard.Name("moonwalk-test-\(UUID())"))
    defer { board.releaseGlobally() }
    board.setString("old", forType: .string)
    #expect(copyImage(png, to: board))
    #expect(board.data(forType: .png) == png && board.data(forType: .tiff) != nil && board.string(forType: .string) == nil)
    #expect(!copyImage(Data("not an image".utf8), to: board))
}

@Test func screenshotFileNamesAndFallback() throws {
    var c = DateComponents(year: 2026, month: 12, day: 20, hour: 9, minute: 5, second: 7)
    c.timeZone = .current
    let date = Calendar.current.date(from: c)!
    let dir = FileManager.default.temporaryDirectory.appending(path: "mw-shot-\(UUID())")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let files = screenshotFiles(date, desktop: URL(filePath: "/Users/x/Desktop"), tmp: dir)
    #expect(files.map(\.lastPathComponent) == ["Moonwalk Screenshot 2026-12-20 at 09.05.07.png",
                                               "moonwalk-screenshot-\(Int(date.timeIntervalSince1970)).png"])
    #expect(screenshotFiles(date, desktop: nil, tmp: dir).count == 1)
    // An unwritable Desktop falls back to the next place.
    let saved = savePNG(Data([1, 2, 3]), to: [URL(filePath: "/nonexistent-\(UUID())/a.png"), dir.appending(path: "b.png")])
    #expect(saved?.lastPathComponent == "b.png" && (try? Data(contentsOf: saved!)) == Data([1, 2, 3]))
    #expect(savePNG(Data([1]), to: [URL(filePath: "/nonexistent-\(UUID())/a.png")]) == nil)
}

/// The calls `ScopeGuard.refuse` makes for paste (typing cmd+v) and screenshot (reading the focus) under --test-scope.
@Test func testScopeGatesPasteLikeTypingAndScreenshotLikeReading() {
    let scope = Scope(dir: "/tmp/mw")
    let paste = Action.key(keyCodes["v"]!, .maskCommand)
    let mine = "AAAA-1", users = "BBBB-2"
    func note(_ id: String) -> ScopeFocus { ScopeFocus(role: "AXTextArea", tags: ScopeTags(note: id)) }
    #expect(scope.mayType(app: "Notes", paste, focus: note(mine), folder: nil, owned: [mine]))
    #expect(!scope.mayType(app: "Notes", paste, focus: note(users), folder: nil, owned: [mine]))
    #expect(scope.mayType(app: "Mail", paste, focus: ScopeFocus(role: "AXTextArea", tags: ScopeTags(compose: true)), folder: nil, owned: []))
    #expect(!scope.mayType(app: "Mail", paste, focus: ScopeFocus(role: "AXTextArea"), folder: nil, owned: []))
    #expect(!scope.mayType(app: "System Settings", paste, focus: ScopeFocus(role: "AXTextField"), folder: nil, owned: []))
    #expect(!scope.mayType(app: "Finder", paste, focus: ScopeFocus(role: "AXList"), folder: "/Users/me/Documents", owned: []))
    #expect(scope.mayType(app: "Finder", paste, focus: ScopeFocus(role: "AXList"), folder: "/tmp/mw/finder-test", owned: []))

    #expect(scope.mayRead(app: "Notes", focus: note(mine), folder: nil, owned: [mine]))
    #expect(!scope.mayRead(app: "Notes", focus: note(users), folder: nil, owned: [mine]))
    #expect(!scope.mayRead(app: "Mail", focus: ScopeFocus(role: "AXTextArea"), folder: nil, owned: []))
    #expect(!scope.mayRead(app: "Finder", focus: ScopeFocus(role: "AXList"), folder: "/Users/me", owned: []))
}

@Test func plannerScreenshotRequestsAFrameWithoutClipboardWork() async throws {
    let s = planSession(live: false)
    deliver(s, #"{"type":"computer.commands","commands":[{"id":"look","action":"screenshot","copy":false,"save":false}]}"#)
    let replies = try await waitSent(s) { $0.contains { $0["id"] as? String == "look" } }
    let reply = replies.first { $0["id"] as? String == "look" }!
    #expect(reply["ok"] as? Bool == true)
    #expect((reply["detail"] as? String)?.contains("clipboard unchanged") == true)
}
