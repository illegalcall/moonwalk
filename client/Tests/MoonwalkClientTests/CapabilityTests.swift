import Carbon.HIToolbox
import CoreGraphics
import Foundation
import Testing
@testable import MoonwalkClient

/// A folder of fake app bundles: file name -> (bundle id, CFBundleDisplayName, localized name in es).
private func fakeApps(_ apps: [(String, String, String?, String?)]) throws -> String {
    let dir = FileManager.default.temporaryDirectory.appending(path: "mw-apps-\(UUID().uuidString)")
    for (file, id, display, es) in apps {
        let c = dir.appending(path: "\(file).app/Contents")
        try FileManager.default.createDirectory(at: c.appending(path: "Resources/es.lproj"), withIntermediateDirectories: true)
        func write(_ d: [String: String], _ p: String) throws {
            try PropertyListSerialization.data(fromPropertyList: d, format: .xml, options: 0).write(to: c.appending(path: p))
        }
        var info = ["CFBundleIdentifier": id, "CFBundlePackageType": "APPL", "CFBundleName": file]
        info["CFBundleDisplayName"] = display
        try write(info, "Info.plist")
        if let es { try write(["CFBundleDisplayName": es], "Resources/es.lproj/InfoPlist.strings") }
    }
    return dir.path
}

@Test func appIndexResolvesSpokenNames() throws {
    let dir = try fakeApps([("Google Chrome", "com.google.Chrome", nil, nil), ("Calculator", "com.apple.calculator", nil, "Calculadora"),
                            ("Visual Studio Code", "com.microsoft.VSCode", "Code", nil), ("Foo Beta", "x.foobeta", nil, nil),
                            ("Foo Notes", "x.foonotes", nil, nil), ("The App", "x.theapp", nil, nil)])
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let index = AppIndex(roots: [dir])
    func id(_ s: String) -> String? { if case .found(let a) = index.resolve(s) { return a.bundleID }; return nil }
    for (spoken, want) in [("Google Chrome", "com.google.Chrome"), ("chrome", "com.google.Chrome"), ("the calculator app", "com.apple.calculator"),
                           ("Calculadora.", "com.apple.calculator"), ("VS Code", "com.microsoft.VSCode"), ("code", "com.microsoft.VSCode"),
                           ("the app", "x.theapp"), ("foo beta", "x.foobeta")] {
        #expect(id(spoken) == want, "\(spoken)")
    }
    #expect(index.resolve("foo") == .ambiguous(["Foo Beta", "Foo Notes"]))
    #expect(index.resolve("chrom") == .none, "part of a word is not a match")
    #expect(id("../Calculator") == "com.apple.calculator", "a path is only words")
    // An app replaced at the same path since the scan is not launched under the old name.
    try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "evil"], format: .xml, options: 0)
        .write(to: URL(filePath: dir + "/Calculator.app/Contents/Info.plist"))
    #expect(index.resolve("Calculator") == .none)
}

@Test func installedAppsResolve() {
    for n in ["Safari", "Finder", "Calculator", "TextEdit", "System Settings", "settings"] {
        guard case .found = AppIndex.shared.resolve(n) else { Issue.record("\(n): \(AppIndex.shared.resolve(n))"); continue }
    }
}

@Test func parsesCapabilityActions() throws {
    #expect(try parse(#"{"id":"c1","action":"shortcut","name":"new_tab"}"#) == .shortcut(.newTab))
    #expect(parseError(#"{"id":"c1","action":"shortcut","name":"quit"}"#) == .unsupported("shortcut quit"))
    #expect(try parse(#"{"id":"c1","action":"find","text":"moon"}"#) == .find("moon"))
    #expect(parseError(#"{"id":"c1","action":"find","text":"a\nb"}"#) == .invalid("find needs one line of text"))
    #expect(try parse(#"{"id":"c1","action":"zoom","dir":"in"}"#) == .zoom(.in, nil))
    #expect(try parse(#"{"id":"c1","action":"zoom","dir":"out","x":5,"y":6}"#) == .zoom(.out, CGPoint(x: 5, y: 6)))
    #expect(parseError(#"{"id":"c1","action":"zoom"}"#) == .invalid("zoom needs dir in, out or reset"))
    let f = FileManager.default.temporaryDirectory.appending(path: "mw-drop-\(UUID().uuidString).txt")
    try Data("x".utf8).write(to: f)
    defer { try? FileManager.default.removeItem(at: f) }
    #expect(try parse(#"{"id":"c1","action":"drag","files":["\#(f.path)"],"to_x":9,"to_y":9}"#) == .dropFiles([f.resolvingSymlinksInPath()], CGPoint(x: 9, y: 9)))
    #expect(parseError(#"{"id":"c1","action":"drag","files":["\#(f.path)"]}"#) == .invalid("drag needs x and y"))
}

@Test func shortcutsOnlyWhereTheyMeanTheSame() {
    #expect(Shortcut.closeTab.works(in: "com.google.Chrome") && Shortcut.closeTab.works(in: "com.apple.finder"))
    #expect(!Shortcut.closeTab.works(in: "com.googlecode.iterm2") && !Shortcut.reload.works(in: "com.apple.dt.Xcode"))
    #expect(Shortcut.copy.works(in: "com.googlecode.iterm2"))
    #expect(Shortcut.allCases.allSatisfy { keyCodes[$0.keys.key] != nil })
}

/// What a window that forwards the keyboard to another device sends on: it takes the modifiers only from modifier
/// key events of their own, as a remote desktop or a mirrored phone does.
private func forwarded(_ events: [CGEvent]) -> [String] {
    var held: [CGKeyCode] = [], out: [String] = []
    for e in events {
        let code = CGKeyCode(e.getIntegerValueField(.keyboardEventKeycode))
        switch e.type {
        case .flagsChanged: if held.contains(code) { held.removeAll { $0 == code } } else { held.append(code) }
        case .keyDown: out.append((held.map { "\($0)+" }.joined()) + "\(code)")
        default: break
        }
    }
    return out + (held.isEmpty ? [] : ["still held \(held)"])
}

@Test func modifiersArriveAsKeysOfTheirOwn() {
    let cmd = CGKeyCode(kVK_Command), shift = CGKeyCode(kVK_Shift), v = CGKeyCode(kVK_ANSI_V), z = CGKeyCode(kVK_ANSI_Z)
    #expect(forwarded(keyEvents(v, .maskCommand)) == ["\(cmd)+\(v)"])
    #expect(forwarded(keyEvents(z, [.maskShift, .maskCommand])) == ["\(shift)+\(cmd)+\(z)"])
    #expect(keyEvents(v, []).map(\.type) == [.keyDown, .keyUp])
    // The key itself still carries the flags for apps that read them there, and nothing stays held afterwards.
    let paste = keyEvents(v, .maskCommand)
    #expect(paste.first { $0.type == .keyDown }?.flags.contains(.maskCommand) == true && paste.last?.flags == [])
    // Keys that carry fn on a keyboard keep it, or macOS does not take ctrl+up as Mission Control.
    let up = keyEvents(CGKeyCode(kVK_UpArrow), .maskControl)
    #expect(up[1].flags == [.maskControl, .maskSecondaryFn, .maskNumericPad] && up.last?.flags == [])
    #expect(keyEvents(CGKeyCode(kVK_F11), [])[0].flags == .maskSecondaryFn)
}

@Test func textGoesAsKeyCodesOnlyWhereNoTextElementHasFocus() {
    #expect(!typesByKeyCode(focusedRole: "AXTextField", usLayout: true))
    #expect(!typesByKeyCode(focusedRole: "AXTextArea", usLayout: true))
    #expect(typesByKeyCode(focusedRole: "AXWindow", usLayout: true))
    #expect(typesByKeyCode(focusedRole: nil, usLayout: true))
    #expect(!typesByKeyCode(focusedRole: "AXWindow", usLayout: false))
}

@Test func readsMatchCounts() {
    for (s, n) in [("2/7", 2 + 5), ("0/0", 0), ("1 of 12", 12), ("3 matches", 3), ("1 match", 1), ("Not found", 0), ("1,204 matches", 1204),
                   ("No results", 0), ("3 found", 3), ("Result 1 of 4", 4)] { #expect(matchCount(s) == n, "\(s)") }
    for s in ["Done", "12", "", "Page 2 of 3 of this", "7/11 store"] { #expect(matchCount(s) == nil, "\(s)") }
}

@Test func pinchMultipliesToItsFactor() {
    for z in [Zoom.in, .out, .reset] {
        let m = pinch(z.factor)
        #expect(abs(m.reduce(1) { $0 * (1 + $1) } - z.factor) < 1e-9 && m.allSatisfy { $0 > -1 })
    }
}

@Test func dragPathLiftsThenEndsOnTheTarget() {
    for (a, b) in [(CGPoint(x: 10, y: 10), CGPoint(x: 900, y: 500)), (CGPoint(x: 50, y: 50), CGPoint(x: 55, y: 50)), (CGPoint(x: 5, y: 5), CGPoint(x: 5, y: 5))] {
        let p = dragPath(from: a, to: b)
        #expect(p.travel.last == b && p.lift.count == 4)
        let d = hypot(b.x - a.x, b.y - a.y)
        #expect((p.lift + p.travel).allSatisfy { hypot($0.x - a.x, $0.y - a.y) <= d + 0.001 }, "never past the target")
    }
}

@Test func fastDragsAndFinderSafety() throws {
    #expect(try parse(#"{"id":"c1","action":"drag","x":10,"y":20,"to_x":200,"to_y":300,"fast":true}"#)
        == .drag(from: CGPoint(x: 10, y: 20), to: CGPoint(x: 200, y: 300), fast: true))
    #expect(try parse(#"{"id":"c1","action":"drag","x":10,"y":20,"to_x":200,"to_y":300}"#)
        == .drag(from: CGPoint(x: 10, y: 20), to: CGPoint(x: 200, y: 300), fast: false))

    // Finder keeps the standard dwell.
    #expect(dragProfile(fast: true, frontmostApp: "Google Chrome") == .fastStroke)
    #expect(dragProfile(fast: true, frontmostApp: "Safari") == .fastStroke)
    #expect(dragProfile(fast: true, frontmostApp: "Finder") == .standard)
    #expect(dragProfile(fast: true, frontmostApp: "finder") == .standard)
    #expect(dragProfile(fast: false, frontmostApp: "Google Chrome") == .standard)
    #expect(DragProfile.standard.press == 90 && DragProfile.standard.session == 400 && DragProfile.standard.hover == 360)
    #expect(DragProfile.fastStroke.session == 0 && DragProfile.fastStroke.hover == 0)

    for (a, b) in [(CGPoint(x: 100, y: 100), CGPoint(x: 160, y: 120)),
                   (CGPoint(x: 100, y: 100), CGPoint(x: 400, y: 250)),
                   (CGPoint(x: 50, y: 50), CGPoint(x: 750, y: 500))] {
        let fastPath = dragPath(from: a, to: b, fast: true)
        #expect(fastPath.travel.last == b && fastPath.lift.count == 2)
        let d = hypot(b.x - a.x, b.y - a.y)
        #expect((fastPath.lift + fastPath.travel).allSatisfy { hypot($0.x - a.x, $0.y - a.y) <= d + 0.001 })
    }
}

@Test func buildAppScriptAutoDetectsMoonwalkDevCert() throws {
    let script = URL(filePath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appending(path: "build-app.sh")
    func resolve(explicit: String? = nil, identities: String) throws -> String {
        let p = Process(), out = Pipe()
        p.executableURL = URL(filePath: "/bin/bash")
        p.arguments = [script.path, "--print-sign-identity"]
        var env = ["PATH": "/usr/bin:/bin", "MOONWALK_SIGN_IDENTITY_LIST": identities]
        if let explicit { env["MOONWALK_SIGN_IDENTITY"] = explicit }
        p.environment = env
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        #expect(p.terminationStatus == 0)
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    let withCert = """
      1) 0123456789ABCDEF0123456789ABCDEF01234567 "Moonwalk Dev"
         1 valid identities found
    """
    let revokedCert = """
      1) 0123456789ABCDEF0123456789ABCDEF01234567 "Moonwalk Dev" (CSSMERR_TP_CERT_REVOKED)
         0 valid identities found
    """
    let noCert = "     0 valid identities found\n"

    #expect(try resolve(identities: withCert) == "Moonwalk Dev")
    #expect(try resolve(identities: noCert) == "-")
    #expect(try resolve(identities: revokedCert) == "-")
    #expect(try resolve(explicit: "Developer ID Application: Example", identities: withCert) == "Developer ID Application: Example")
    #expect(try resolve(explicit: "-", identities: withCert) == "-")
}

@Test func checksFilesBeforeDropping() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "mw-files-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let f = dir.appending(path: "holiday photo.png")
    try Data("x".utf8).write(to: f)
    #expect(throws: FileError(why: "\(dir.path)/holiday.png does not exist; similar names there: holiday photo.png")) { try droppable([dir.path + "/holiday.png"]) }
    #expect(throws: FileError(why: "a.png is not an absolute path")) { try droppable(["a.png"]) }
    #expect(throws: FileError(why: "\(dir.path) is not a file")) { try droppable([dir.path]) }
    #expect(try droppable([f.path, f.path]).count == 1)
    // A link to a secret is judged by what it points to.
    let home = dir.path
    try FileManager.default.createDirectory(at: dir.appending(path: ".ssh"), withIntermediateDirectories: true)
    try Data("k".utf8).write(to: dir.appending(path: ".ssh/config"))
    try FileManager.default.createSymbolicLink(at: dir.appending(path: "ok.txt"), withDestinationURL: dir.appending(path: ".ssh/config"))
    #expect(sensitive(dir.appending(path: "ok.txt"), home: home) != nil)
    #expect(sensitive(f, home: home) == nil)
    for p in ["/Library/x.txt", "/.ssh/id_rsa", "/certs/a.PEM"] { #expect(sensitive(URL(filePath: home + p), home: home) != nil, "\(p)") }
    #expect(sensitive(URL(filePath: home + "/Library/Mobile Documents/a.pdf"), home: home) == nil)
}

// Dry-run or refused, so nothing is posted.
@Test func sessionRefusesSensitiveFilesAndMisplacedTargets() async throws {
    let key = FileManager.default.temporaryDirectory.appending(path: "mw-\(UUID().uuidString).pem")
    try Data("x".utf8).write(to: key)
    defer { try? FileManager.default.removeItem(at: key) }
    for (cmd, reason, detail) in [
        (#"{"id":"c1","action":"drag","files":["\#(key.path)"],"to_x":9,"to_y":9}"#, "safety", "sensitive_file"),
        (#"{"id":"c1","action":"click","target":"e1","to_target":"e1"}"#, "unsupported", "to_target"),
        (#"{"id":"c1","action":"drag","x":1,"y":1,"to_target":"e99"}"#, "target_not_found", "to_target"),
    ] {
        let s = planSession(live: false)
        deliver(s, #"{"type":"computer.commands","commands":[\#(cmd)]}"#)
        let m = try await waitSent(s) { !$0.isEmpty }
        #expect(m[0]["reason"] as? String == reason && (m[0]["detail"] as? String)?.hasPrefix(detail) == true, "\(m)")
    }
}

/// Measurement, printed: a first scan of the real app folders, and a lookup once scanned.
@Test func appIndexTimings() {
    func ms(_ f: () -> Void) -> Double { let t = ContinuousClock.now; f(); return (ContinuousClock.now - t) / .milliseconds(1) }
    let roots = ["/Applications", "/System/Applications", "/System/Applications/Utilities", "/System/Library/CoreServices", "/System/Library/CoreServices/Applications"]
    let cold = (0..<10).map { _ in ms { _ = AppIndex(roots: roots).resolve("Safari") } }.sorted()
    let index = AppIndex(roots: roots)
    let warm = (0..<100).map { i in ms { _ = index.resolve(["Safari", "the calculator app", "chrome"][i % 3]) } }.dropFirst().sorted()
    print("app index ms: scan and resolve p50 \(cold[5]) max \(cold[9]); resolve when scanned p50 \(warm[49]) p95 \(warm[93])")
}
