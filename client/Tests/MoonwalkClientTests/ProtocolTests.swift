import Carbon.HIToolbox
import CoreGraphics
import Foundation
import Testing
@testable import MoonwalkClient

let screen = CGSize(width: 1512, height: 982)

func parse(_ json: String) throws -> Action {
    try JSONDecoder().decode(Command.self, from: Data(json.utf8)).parse(screen: screen)
}

func parseError(_ json: String) -> CommandError? {
    do { _ = try parse(json); return nil } catch { return error as? CommandError }
}

@Test func parsesEveryAction() throws {
    #expect(try parse(#"{"id":"c1","action":"move","x":10,"y":20}"#) == .move(CGPoint(x: 10, y: 20)))
    #expect(try parse(#"{"id":"c1","action":"move","dx":-3000,"dy":12.6}"#) == .turn(dx: -3000, dy: 13))
    #expect(try parse(#"{"id":"c1","action":"move","dy":5}"#) == .turn(dx: 0, dy: 5))
    #expect(try parse(#"{"id":"c1","action":"click","x":100,"y":200,"button":"left"}"#) == .click(CGPoint(x: 100, y: 200), .left, count: 1))
    #expect(try parse(#"{"id":"c1","action":"click","x":1,"y":2,"button":"right","count":2}"#) == .click(CGPoint(x: 1, y: 2), .right, count: 2))
    #expect(try parse(#"{"id":"c1","action":"drag","x":1,"y":2,"to_x":30,"to_y":40}"#) == .drag(from: CGPoint(x: 1, y: 2), to: CGPoint(x: 30, y: 40)))
    #expect(try parse(#"{"id":"c1","action":"scroll","x":5,"y":6,"dx":0,"dy":-120}"#) == .scroll(CGPoint(x: 5, y: 6), dx: 0, dy: -120))
    #expect(try parse(#"{"id":"c1","action":"type","text":"hello"}"#) == .type("hello"))
    #expect(try parse(#"{"id":"c1","action":"key","keys":["cmd","l"]}"#) == .key(CGKeyCode(kVK_ANSI_L), .maskCommand))
    #expect(try parse(#"{"id":"c1","action":"key","keys":["Cmd","Shift","Return"]}"#) == .key(CGKeyCode(kVK_Return), [.maskCommand, .maskShift]))
    #expect(try parse(#"{"id":"c1","action":"wait","ms":500}"#) == .wait(ms: 500))
    #expect(try parse(#"{"id":"c1","action":"open_app","app":"Calculator"}"#) == .openApp("Calculator"))
    #expect(parseError(#"{"id":"c1","action":"open_app","app":"-n"}"#) == .invalid("open_app needs app"))
}

@Test func rejectsBadCommands() {
    #expect(parseError(#"{"id":"c1","action":"teleport"}"#) == .unsupported("action teleport"))
    #expect(parseError(#"{"id":"c1","action":"click","x":1,"y":1,"button":"back"}"#) == .unsupported("button back"))
    #expect(parseError(#"{"id":"c1","action":"key","keys":["cmd","hyper"]}"#) == .unsupported("key hyper"))
    #expect(parseError(#"{"id":"c1","action":"key","keys":["cmd"]}"#) == .unsupported("no non-modifier key in [\"cmd\"]"))
    #expect(parseError(#"{"id":"c1","action":"move","x":1}"#) == .invalid("move needs x and y"))
    #expect(parseError(#"{"id":"c1","action":"move","dx":0,"dy":0}"#) == .invalid("move needs x and y"))
    #expect(parseError(#"{"id":"c1","action":"move","dx":10001}"#) == .invalid("move dx and dy must be -10000 to 10000"))
    #expect(parseError(#"{"id":"c1","action":"wait","ms":-1}"#) == .invalid("wait needs ms between 0 and 60000"))
    #expect(parseError(#"{"id":"c1","action":"scroll","x":1,"y":1,"dx":0,"dy":1e12}"#) == .invalid("scroll dx and dy must fit in 32 bits"))
}

@Test func coordinatesAreBoundedByScreenPoints() {
    #expect((try? parse(#"{"id":"c1","action":"move","x":1511,"y":981}"#)) == .move(CGPoint(x: 1511, y: 981)))
    #expect(parseError(#"{"id":"c1","action":"move","x":1512,"y":10}"#) == .invalid("point (1512.0, 10.0) is outside the screen 1512x982"))
    #expect(parseError(#"{"id":"c1","action":"drag","x":1,"y":1,"to_x":-1,"to_y":10}"#) != nil)
}

@Test func videoSizeFitsLongEdgeAndLevel31() {
    // 2560x1440 at 1x: the macroblock limit wins over the 1440 cap.
    #expect(videoSize(points: CGSize(width: 2560, height: 1440), scale: 1) == (1280, 720))
    // 1512x982 points at 2x is 3024x1964 pixels.
    #expect(videoSize(points: CGSize(width: 1512, height: 982), scale: 2) == (1184, 768))
    #expect(videoSize(points: CGSize(width: 982, height: 1512), scale: 2) == (768, 1184))
    #expect(videoSize(points: CGSize(width: 1024, height: 768), scale: 1) == (1024, 768))
    // Without the macroblock limit only the long-edge cap applies.
    #expect(videoSize(points: CGSize(width: 2560, height: 1440), scale: 1, maxMacroblocks: .infinity) == (1440, 800))
    for (w, h, s) in [(1512.0, 982.0, 2.0), (1728, 1117, 2), (1920, 1080, 1), (1280, 800, 1), (5120, 2880, 1)] {
        let v = videoSize(points: CGSize(width: w, height: h), scale: s)
        #expect(max(v.width, v.height) <= 1440 && (v.width / 16) * (v.height / 16) <= 3600 && v.width % 16 == 0 && v.height % 16 == 0)
    }
}

@Test func messagesAreJSONWithType() throws {
    let s = message("computer.input.nack", ["id": "c1", "reason": "dry_run"])
    #expect(s == #"{"id":"c1","reason":"dry_run","type":"computer.input.nack"}"#)
}

@Test func appGuardNeedsAllowedFrontmostAppAndPointOwner() {
    let allowed: Set = ["TextEdit", "Calculator"]
    #expect(appGuard(allowed: allowed, frontmost: "TextEdit") == nil)
    #expect(appGuard(allowed: allowed, frontmost: "Safari") == "app_not_allowed")
    #expect(appGuard(allowed: allowed, frontmost: nil) == "app_not_allowed")
    #expect(appGuard(allowed: allowed, frontmost: "TextEdit", pointOwners: ["TextEdit"]) == nil)
    // Frontmost is allowed but the point is on the Dock, or on nothing the hit test can name.
    #expect(appGuard(allowed: allowed, frontmost: "TextEdit", pointOwners: ["Dock"]) == "point_not_in_allowed_app")
    #expect(appGuard(allowed: allowed, frontmost: "TextEdit", pointOwners: [nil]) == "point_not_in_allowed_app")
    #expect(appGuard(allowed: allowed, frontmost: "Calculator", pointOwners: ["Calculator", "Finder"]) == "point_not_in_allowed_app")
}

@Test func pointerActionsReportTheirPoints() throws {
    #expect(try parse(#"{"id":"c1","action":"drag","x":1,"y":2,"to_x":30,"to_y":40}"#).points == [CGPoint(x: 1, y: 2), CGPoint(x: 30, y: 40)])
    #expect(try parse(#"{"id":"c1","action":"type","text":"hi"}"#).points == [])
}

@Test func asciiCharactersMapToUSKeyCodes() {
    #expect(asciiKey("m")! == (CGKeyCode(kVK_ANSI_M), false))
    #expect(asciiKey("M")! == (CGKeyCode(kVK_ANSI_M), true))
    #expect(asciiKey(" ")! == (CGKeyCode(kVK_Space), false))
    #expect(asciiKey("7")! == (CGKeyCode(kVK_ANSI_7), false))
    #expect(asciiKey("*")! == (CGKeyCode(kVK_ANSI_8), true))
    #expect(asciiKey("\"")! == (CGKeyCode(kVK_ANSI_Quote), true))
    #expect(asciiKey("?")! == (CGKeyCode(kVK_ANSI_Slash), true))
    #expect(asciiKey("é") == nil && asciiKey("✓") == nil)
    for ch in "moonwalk plan test LINE two (12+30)*2 = 84; a@b.c ~_|{}<>?" { #expect(asciiKey(ch) != nil) }
}

@Test func frontmostAppWithoutWindowIsReportedItself() {
    let calculator = FocusedApp(pid: 794, name: "Calculator")
    // TextEdit is frontmost with no window and Calculator's window is next: TextEdit, not Calculator.
    #expect(frontmostApp(ax: nil, workspace: FocusedApp(pid: 791, name: "TextEdit"), windows: [calculator]) == FocusedApp(pid: 791, name: "TextEdit"))
    #expect(frontmostApp(ax: nil, workspace: FocusedApp(pid: -1, name: "TextEdit"), windows: [calculator, FocusedApp(pid: 791, name: "TextEdit")])
        == FocusedApp(pid: 791, name: "TextEdit"))
    #expect(frontmostApp(ax: nil, workspace: FocusedApp(pid: -1, name: "TextEdit"), windows: [calculator]) == FocusedApp(pid: 0, name: "TextEdit"))
    #expect(frontmostApp(ax: FocusedApp(pid: 7, name: "Quickbar"), workspace: calculator, windows: []) == FocusedApp(pid: 7, name: "Quickbar"))
    #expect(frontmostApp(ax: nil, workspace: nil, windows: [calculator]) == nil)
}

@Test func guardRefusesInputWhenFrontmostAppIsNotAllowed() {
    let allowed: Set = ["TextEdit", "Calculator"]
    func guarded(_ frontmost: String?, _ onScreen: [String]) -> String? {
        appGuard(allowed: allowed, frontmost: frontmost, covering: coveringApp(frontmost: frontmost, onScreen: onScreen))
    }
    // Finder is frontmost with no window, above an allowed app's window: refused.
    #expect(guarded("Finder", ["Calculator", "TextEdit"]) == "app_not_allowed")
    #expect(guarded(nil, ["Calculator"]) == "app_not_allowed")
    // An allowed app without a window may get input, whatever window is next.
    #expect(guarded("TextEdit", ["Google Chrome", "Calculator"]) == nil)
    #expect(guarded("TextEdit", []) == nil)
    // NSWorkspace still says TextEdit, but Chrome's window is already in front of TextEdit's.
    #expect(guarded("TextEdit", ["Google Chrome", "TextEdit"]) == "app_not_allowed")
    #expect(guarded("TextEdit", ["Calculator", "TextEdit", "Google Chrome"]) == nil)
    #expect(guarded("TextEdit", ["TextEdit", "Google Chrome"]) == nil)
}

@Test func theOfferNamesOnlyThisMac() {
    func sdp(_ candidates: String...) -> String {
        (["v=0", "m=application 9 UDP/DTLS/SCTP webrtc-datachannel"] + candidates.map { "a=candidate:1 1 udp 2122 \($0) typ host generation 0" } + ["a=mid:0", ""])
            .joined(separator: "\r\n")
    }
    #expect(onlyThisMac(sdp("192.168.1.5 58575", "127.0.0.1 57818", "2001:db8::1 60889", "::1 64119")) == sdp("127.0.0.1 57818", "::1 64119"))
}
