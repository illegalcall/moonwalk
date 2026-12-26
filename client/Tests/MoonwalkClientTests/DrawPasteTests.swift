import Foundation
import Testing
@testable import MoonwalkClient

private func command(_ fields: [String: Any]) throws -> Command {
    try JSONDecoder().decode(Command.self, from: JSONSerialization.data(withJSONObject: fields.merging(["id": "c1"]) { a, _ in a }))
}

private let twoDisplays = [CGRect(x: 0, y: 0, width: 2560, height: 1440), CGRect(x: -1512, y: 300, width: 1512, height: 982)]

@Test func dragWithPointsIsAStrokeCheckedOnEveryDisplay() throws {
    let smile = [[100.0, 100.0], [150, 140], [200, 150], [250, 140], [300, 100]]
    let a = try command(["action": "drag", "points": smile]).parse(displays: twoDisplays)
    #expect(a == .drawPath(smile.map { CGPoint(x: $0[0], y: $0[1]) }))
    #expect(a.points.count == 5 && !isStill(a))
    #expect(try command(["action": "drag", "points": [[-800, 500], [100, 100]]]).parse(displays: twoDisplays)
        == .drawPath([CGPoint(x: -800, y: 500), CGPoint(x: 100, y: 100)]))
    #expect(throws: CommandError.invalid("point (-800.0, 100.0) is outside every display")) {
        try command(["action": "drag", "points": [[100, 100], [-800, 100]]]).parse(displays: twoDisplays)
    }
    #expect(throws: CommandError.invalid("drag takes 2 to 80 points")) {
        try command(["action": "drag", "points": [[1, 1]]]).parse(displays: twoDisplays)
    }
    #expect(throws: CommandError.invalid("drag takes 2 to 80 points")) {
        try command(["action": "drag", "points": Array(repeating: [1.0, 1.0], count: 81)]).parse(displays: twoDisplays)
    }
    #expect(throws: CommandError.invalid("each drag point is [x, y]")) {
        try command(["action": "drag", "points": [[1, 1], [2, 2, 2]]]).parse(displays: twoDisplays)
    }
    // A plain drag is unchanged.
    #expect(try command(["action": "drag", "x": 1, "y": 1, "to_x": 5, "to_y": 5]).parse(displays: twoDisplays)
        == .drag(from: CGPoint(x: 1, y: 1), to: CGPoint(x: 5, y: 5)))
}

@Test func strokeCurvesThroughEveryWaypointInSmallSteps() {
    let w = [CGPoint(x: 100, y: 100), CGPoint(x: 200, y: 160), CGPoint(x: 300, y: 100), CGPoint(x: 400, y: 160)]
    let path = strokePath(w)
    #expect(path.last == w.last)
    for p in w.dropFirst() { #expect(path.contains(p), "\(p)") }
    let gaps = zip([w[0]] + path, path).map { hypot($1.x - $0.x, $1.y - $0.y) }
    #expect(gaps.allSatisfy { $0 > 0 && $0 <= 14 }, "gaps \(gaps.min()!)...\(gaps.max()!)")
    // Between waypoints the stroke bends instead of following the straight line.
    let mid = path[path.count / 6]
    #expect(abs((mid.y - 100) / (mid.x - 100) - 0.6) > 0.01)
    // A long scribble stays near 1500 events.
    let long = (0..<80).map { CGPoint(x: Double($0 % 2) * 2500, y: Double($0) * 10) }
    #expect(strokePath(long).count <= 1500 + 80)
    #expect(strokePath([CGPoint(x: 5, y: 5), CGPoint(x: 5, y: 5)]) == [CGPoint(x: 5, y: 5)])
}

@Test func clipboardPasteTakesTextUpTo512KB() throws {
    let screen = CGSize(width: 100, height: 100)
    #expect(try command(["action": "clipboard_paste", "text": "{\"type\":\"excalidraw/clipboard\"}"]).parse(screen: screen)
        == .clipboardPaste("{\"type\":\"excalidraw/clipboard\"}"))
    #expect(try command(["action": "clipboard_paste", "text": String(repeating: "a", count: 512 * 1024)]).parse(screen: screen)
        == .clipboardPaste(String(repeating: "a", count: 512 * 1024)))
    for bad: [String: Any] in [["action": "clipboard_paste"], ["action": "clipboard_paste", "text": ""],
                               ["action": "clipboard_paste", "text": String(repeating: "a", count: 512 * 1024 + 1)]] {
        #expect(throws: CommandError.invalid("clipboard_paste needs text of 1 byte to 512 KB")) { try command(bad).parse(screen: screen) }
    }
    let a = Action.clipboardPaste("hi")
    #expect(a.points.isEmpty && !isStill(a) && !canDeliverInBackground(a, target: BackgroundTarget(role: "AXTextField", textSettable: true), enabled: true))

    // --test-scope: the same rules as typing the text.
    let scope = Scope(dir: "/tmp/mw")
    func note(_ id: String) -> ScopeFocus { ScopeFocus(role: "AXTextArea", tags: ScopeTags(note: id)) }
    #expect(scope.mayType(app: "Notes", .type("long text"), focus: note("mine"), folder: nil, owned: ["mine"]))
    #expect(!scope.mayType(app: "Notes", .type("long text"), focus: note("users"), folder: nil, owned: ["mine"]))
}

@Test func fillerFinalEndsNoTakeover() {
    let s = testSession()
    s.q.sync { s.takenOver = true }
    receive(s, #"{"type":"transcript.final","text":"Mm-hmm","filler":true}"#)
    #expect(s.q.sync { s.takenOver })
    receive(s, #"{"type":"transcript.final","text":"open Notes","late":true}"#)
    #expect(s.q.sync { s.takenOver })
    receive(s, #"{"type":"transcript.final","text":""}"#)
    #expect(s.q.sync { !s.takenOver })
}
