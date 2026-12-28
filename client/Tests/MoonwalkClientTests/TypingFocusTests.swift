import ApplicationServices
import QuartzCore
import Synchronization
import Testing
@testable import MoonwalkClient

private enum Part: Int32, CaseIterable {
    case page, name, city, button, option, next, window, clock, box, entry
    var ref: AXUIElement { AXUIElementCreateApplication(96_000 + rawValue) }
    init?(_ e: AXUIElement?) {
        guard let p = Part.allCases.first(where: { p in e.map { CFEqual($0, p.ref) } ?? false }) else { return nil }
        self = p
    }
    var node: AXNode {
        switch self {
        case .page: MoonwalkClientTests.node("AXWebArea", "Form")
        case .name: MoonwalkClientTests.node("AXTextField", "Name", x: 100)
        case .city: MoonwalkClientTests.node("AXTextField", "City", x: 200)
        case .button: MoonwalkClientTests.node("AXButton", "Edit", x: 300)
        case .option, .next: MoonwalkClientTests.node("AXMenuItem", "Fruit", x: 400)
        case .window: MoonwalkClientTests.node("AXWindow", "Form")
        case .clock: MoonwalkClientTests.node("AXStaticText", "12:01", x: 500)
        case .box: MoonwalkClientTests.node("AXCheckBox", "I agree", x: 600)
        case .entry: MoonwalkClientTests.node("AXButton", "Nashik, Maharashtra", x: 700)
        }
    }
}

/// A page whose focus moves some time after a click, as in a web page.
private final class Page: @unchecked Sendable {
    let s = planSession()
    private let focus: Mutex<[(at: CFTimeInterval, part: Part)]>
    private let typed = Mutex<[(character: Character, into: Part)]>([])
    private let shown = Mutex([Part.name, .city, .button])
    private let clicks = Mutex(0)

    /// `arrives`: what gets the focus how long after a click. `during`: called before each character.
    init(from start: Part = .page, arrives: [(Double, Part)] = [], during: @escaping @Sendable (Page, Int) -> Void = { _, _ in }) {
        focus = Mutex([(0, start)])
        s.focused = { [unowned self] in current.ref }
        s.captureContext = { [unowned self] in InputContext(pid: 42, focus: current.ref) }
        s.role = { Part($0)!.node.role }
        s.windowGuard = { WindowGuardState(pid: 42) }
        let read: @Sendable (FocusedApp, ((AXNode) -> Bool)?) -> AXWindowSnapshot = { [unowned self] _, _ in
            AXWindowSnapshot(title: "", elements: shown.withLock { $0.map { ($0.ref, $0.node) } })
        }
        s.ax = AXTracker(app: { FocusedApp(pid: 0, name: "Test") }, reader: read, elementReader: { Part($0)?.node }) { [s] text in s.q.async { s.axMessage(text) } }
        s.ax.q.sync {
            s.ax.pid = 0
            _ = s.ax.state.update([Part.name, .city, .button].map { ($0.ref, $0.node) })
        }
        s.post = { [unowned self] (action: Action, allowed: () -> Bool) -> Bool in
            guard case .type(let text) = action else {
                if case .click = action { clicks.withLock { $0 += 1 }; for a in arrives { move(to: a.1, after: a.0) } }
                return true
            }
            for (i, c) in text.enumerated() {
                during(self, i)
                guard allowed() else { return false }
                let into = current
                typed.withLock { $0.append((c, into)) }
            }
            return true
        }
    }

    /// Lets clicks go through AX, where they do only what `press` does.
    func pressed(_ press: @escaping @Sendable (Page) -> Void = { _ in }) {
        s.ax.actions = { _ in [kAXPressAction] }
        s.press = { [unowned self] _, _ in press(self); return .success }
    }
    func show(_ parts: Part...) { shown.withLock { $0 = parts } }
    var realClicks: Int { clicks.withLock { $0 } }

    var current: Part { focus.withLock { f in f.last { $0.at <= CACurrentMediaTime() }!.part } }
    func move(to part: Part, after delay: Double = 0) { focus.withLock { $0.append((CACurrentMediaTime() + delay, part)) } }
    func text(in part: Part) -> String { typed.withLock { String($0.filter { $0.into == part }.map(\.character)) } }

    /// Runs a plan and returns whether all of its steps passed.
    func run(_ steps: String...) async throws -> Bool {
        s.q.sync { s.outbox = [] }
        deliver(s, plan(steps))
        let m = try await waitSent(s) { $0.contains { $0["type"] as? String == "plan.completed" || $0["ok"] as? Bool == false || $0["reason"] != nil } }
        return m.contains { $0["type"] as? String == "plan.completed" }
    }
}

@Test(arguments: [(["cmd", "tab"], false, true), (["ctrl", "up"], true, true), (["ctrl", "up"], false, false), (["alt", "left"], false, true)])
func aMacOSShortcutThatChangesNoWindowIsNotReportedAsDone(keys: [String], reacts: Bool, done: Bool) async throws {
    let p = Page(), pressed = Mutex(false)
    p.s.systemHotkeys = { [["ctrl", "up"], ["alt", "left"]] }
    p.s.windowOrder = { pressed.withLock { $0 } && reacts ? ["2", "1"] : ["1", "2"] }
    let post = p.s.post!
    p.s.post = { action, allowed in pressed.withLock { $0 = true }; return post(action, allowed) }
    let names = keys.map { "\"\($0)\"" }.joined(separator: ",")
    #expect(try await p.run(#"{"id":"k","action":"key","keys":[\#(names)]}"#) == done)
    #expect("\(sent(p.s))".contains("no window changed") == !done)
}

private func click(_ name: String) -> String { #"{"id":"c1","action":"click","target":{"name":"\#(name)"}}"# }
private let kiwi = #"{"id":"c2","action":"type","text":"kiwi"}"#

@Test(.inTime, arguments: [0.02, 0.4]) func typingWaitsForTheFocusOfTheClickedField(delay: Double) async throws {
    let p = Page(from: .name, arrives: [(delay, .city)])
    #expect(try await p.run(click("City"), kiwi))
    #expect(p.text(in: .city) == "kiwi" && p.text(in: .name) == "")
}

@Test(.inTime) func typingNeverGoesToTheFieldThatHadTheFocusBeforeTheClick() async throws {
    let p = Page(from: .name)
    #expect(try await !p.run(click("City"), kiwi))
    #expect(p.text(in: .name) == "")
    // The focus came after all, and the step is repeated without a click.
    p.move(to: .city)
    #expect(try await p.run(kiwi))
    #expect(p.text(in: .city) == "kiwi" && p.text(in: .name) == "")
}

private let cityId = "e2"
private let clickCity = #"{"id":"c1","action":"click","target":"e2"}"#
private func intoCity(_ id: String = "c2") -> String { #"{"id":"\#(id)","action":"type","target":"e2","text":"kiwi"}"# }

@Test(.inTime) func textForAFieldGoesOnlyThereAlsoWhenAnotherTookTheFocus() async throws {
    let p = Page(arrives: [(0.02, .name)])
    p.s.valueReader = { [unowned p] e in Part(e).map(p.text) }
    #expect(p.s.ax.q.sync { p.s.ax.state.nodes[cityId]?.name } == "City")
    #expect(try await !p.run(clickCity, intoCity()))
    #expect(try await !p.run(intoCity()), "without its click")
    #expect(p.text(in: .name) == "" && p.text(in: .city) == "")
    p.move(to: .page)
    let ok = Page(arrives: [(0.02, .city)])
    ok.s.valueReader = { [unowned ok] e in Part(e).map(ok.text) }
    #expect(try await ok.run(clickCity, intoCity()))
    #expect(ok.text(in: .city) == "kiwi")
}

@Test(.inTime, arguments: [true, false]) func aFieldOfAFormGetsTheFocusWithoutAClickIfItTakesIt(takes: Bool) async throws {
    let p = Page(from: .name, arrives: [(0.02, .city)])
    p.s.valueReader = { [unowned p] e in Part(e).map(p.text) }
    p.s.focusField = { [unowned p] e in
        if takes { p.move(to: Part(e)!) }
        return takes
    }
    let clickCity = #"{"id":"c1","action":"click","target":"e2","hit_test":true}"#
    #expect(try await p.run(clickCity, intoCity()))
    #expect(p.text(in: .city) == "kiwi" && p.text(in: .name) == "")
    #expect(p.realClicks == (takes ? 0 : 1))
    #expect(try await p.run(clickCity))
    #expect(p.realClicks == (takes ? 1 : 2), "no text follows")
}

@Test(.inTime, arguments: ["takes text after a click", "takes none", "is not empty"]) func aFieldWithoutAClickThatTakesNoTextIsClickedOnce(field: String) async throws {
    let p = Page(arrives: [(0.02, .city)]), tries = Mutex(0)
    p.s.valueReader = { [unowned p] e in field == "is not empty" ? "old" : Part(e).map(p.text) }
    p.s.selectAll = { _ in true }
    p.s.focusField = { [unowned p] e in p.move(to: Part(e)!); return true }
    let post = p.s.post!
    p.s.post = { [unowned p] action, allowed in
        guard case .type = action else { return post(action, allowed) }
        tries.withLock { $0 += 1 }
        return field == "takes text after a click" && p.realClicks > 0 && post(action, allowed)
    }
    let clickCity = #"{"id":"c1","action":"click","target":"e2","hit_test":true}"#
    #expect(try await p.run(clickCity, intoCity()) == (field == "takes text after a click"))
    #expect(p.text(in: .city) == (field == "takes text after a click" ? "kiwi" : ""))
    #expect(p.realClicks == (field == "is not empty" ? 0 : 1) && tries.withLock { $0 } == (field == "is not empty" ? 1 : 2))
}

@Test(.inTime) func textForAFieldDoesNotGoToANewOneOfTheSameName() async throws {
    let p = Page(arrives: [(0.02, .name)])
    p.s.ax.q.sync { _ = p.s.ax.state.update([Part.city, .button].map { ($0.ref, $0.node) }) }  // the first Name is gone
    p.s.ax.q.sync { _ = p.s.ax.state.update([(Part.next.ref, node("AXTextField", "Name", x: 100))] + [Part.city, .button].map { ($0.ref, $0.node) }) }
    #expect(try await !p.run(#"{"id":"c1","action":"click","target":"e1"}"#, #"{"id":"c2","action":"type","target":"e1","text":"kiwi"}"#))
    #expect(Part.allCases.allSatisfy { p.text(in: $0) == "" } && p.realClicks == 0)
}

/// A form where a click brings the focus to what is at its point. `holds`: what the fields hold at first. The button is Edit.
private final class Filled: @unchecked Sendable {
    let p: Page
    var s: Session { p.s }
    private let texts: Mutex<[Part: String?]>
    private let selected = Mutex<Part?>(nil)
    /// Called after a click, a text or when the focus left the fields, with what got it.
    let after = Mutex<(@Sendable (Filled, Part) -> Void)?>(nil)

    init(_ holds: [Part: String] = [:]) {
        p = Page()
        texts = Mutex([.name: "", .city: ""].merging(holds) { $1 })
        let post = p.s.post!
        s.valueReader = { [unowned self] e in Part(e).flatMap { self[$0] } }
        s.selectAll = { [unowned self] e in selected.withLock { $0 = Part(e) }; return true }
        s.leaveFields = { [unowned self] in p.move(to: .page); tell(.page); return true }
        s.post = { [unowned self] action, allowed in
            if case .type(let text) = action {
                let into = p.current, all = selected.withLock { s in defer { s = nil }; return s == into }
                guard post(action, allowed) else { return false }
                self[into] = (all ? "" : self[into] ?? "") + text
                tell(into)
                return true
            }
            guard post(action, allowed) else { return false }
            if case .click(let at, _, _) = action, let hit = Part.allCases.first(where: { $0.node.role != "AXWebArea" && $0.node.frame.contains(at) }) {
                p.move(to: hit)
                tell(hit)
            }
            return true
        }
    }

    subscript(part: Part) -> String? {
        get { texts.withLock { $0[part] ?? nil } }
        set { texts.withLock { $0[part] = .some(newValue) } }
    }
    private func tell(_ part: Part) { after.withLock { $0 }?(self, part) }
    /// Whether the button was clicked.
    var sent: Bool { p.current == .button }
    var why: String { "\(MoonwalkClientTests.sent(s))" }
    /// As a client of the server does: every step a plan of its own, planned on the same picture.
    func run(_ steps: String..., still: String? = nil) async throws -> Bool {
        for step in steps {
            s.q.sync { s.outbox = [] }
            deliver(s, plan([step]).replacingOccurrences(of: #""type":"computer.plan""#, with: #""type":"computer.plan","still":"\#(still ?? "s1")""#))
            let m = try await waitSent(s) { $0.contains { $0["type"] as? String == "plan.completed" || $0["ok"] as? Bool == false || $0["reason"] != nil } }
            guard m.contains(where: { $0["type"] as? String == "plan.completed" }) else { return false }
        }
        return true
    }
}

private func into(_ target: String, _ text: String) -> [String] {
    [#"{"id":"a\#(target)","action":"click","target":"\#(target)"}"#, #"{"id":"b\#(target)","action":"type","target":"\#(target)","text":"\#(text)"}"#]
}
private let edit = #"{"id":"c9","action":"click","target":"e3"}"#

@Test(arguments: [
    ("AXTextField", "AXStaticText", true, false, true), ("AXTextArea", "AXRow", true, true, true),  // a suggestion
    ("AXTextField", "AXStaticText", false, true, false), ("AXTextField", "AXButton", true, true, false),
    ("AXTextField", "AXTextField", true, true, false), ("AXSecureTextField", "AXStaticText", false, true, false),
    ("AXGroup", "AXGroup", false, true, true), ("AXGroup", "AXGroup", false, false, false),  // the same window, a dialog
    ("AXGroup", "AXButton", false, true, false), ("AXGroup", "AXTextField", false, true, false), ("AXMenuItem", "AXMenu", false, false, true)])
func typingGoesOnWhereTheKeysStillArrive(field: String, focus: String, readable: Bool, sameWindow: Bool, goesOn: Bool) {
    #expect(typingGoesOn(from: field, to: focus, readable: readable, sameWindow: sameWindow) == goesOn)
}

@Test(.inTime) func fieldsAreNotNewOnesAfterAMomentWithoutAnAppInFront() async throws {
    let f = Filled()
    #expect(try await f.run(into("e1", "Asha")[0], into("e1", "Asha")[1]), "\(f.why)")
    f.s.ax.setPaused(true, sync: true)
    f.s.ax.setPaused(false, sync: true)
    f.s.q.sync { f.s.ax.flush() }
    #expect(try await f.run(edit), "\(f.why)")
    #expect(f.sent)
}

@Test(.inTime) func aFormThatIsAsFilledIsSent() async throws {
    for (shown, text) in [("Nashik ", "Nashik"), ("(0253) 555-0142", "02535550142")] {
        let f = Filled()
        f.after.withLock { $0 = { f, part in if part == .city, f[.city] == text { f[.city] = shown } } }
        #expect(try await f.run(into("e1", "Asha")[0], into("e1", "Asha")[1], into("e2", text)[0], into("e2", text)[1], edit), "\(f.why)")
        #expect(f.sent)
    }
}

@Test(.inTime, arguments: ["emptied on leaving", "changed when left for the button", "unreadable", "new box", "gone"])
func aFormThatIsNotAsFilledIsNotSent(how: String) async throws {
    let f = Filled(), name = into("e1", "Asha"), city = into("e2", "Nashik")
    f.after.withLock { $0 = { f, part in
        switch how {
        case "emptied on leaving": if part == .city { f[.name] = "" }
        case "changed when left for the button": if part == .page { f[.city] = "" }
        case "unreadable": f[.name] = nil
        // The page turns by itself a moment after the last text.
        case "gone": if part == .city, f[.city] == "Nashik" { f.s.q.asyncAfter(deadline: .now() + 0.1) { (f[.name], f[.city]) = (nil, nil) } }
        default: if part == .city, f[.city] == "Nashik" { f.s.q.asyncAfter(deadline: .now() + 0.1) { f.p.show(.name, .city, .button, .box) } }
        }
    } }
    #expect(try await !f.run(name[0], name[1], city[0], city[1], edit))
    #expect(!f.sent && f.why.contains("Nothing was pressed after the fields"), "\(f.why)")
    // It was told. The next press is its own decision.
    #expect(try await f.run(edit))
}

@Test(.inTime) func aFieldHoldsOnlyTheTextMeantForIt() async throws {
    let same = Filled([.city: "Nashik"]), city = into("e2", "Nashik")
    #expect(try await same.run(city[0], city[1], city[0], city[1], edit))
    #expect(same.p.text(in: .city) == "", "it is there already")
    let other = Filled([.city: "Pune"])
    #expect(try await other.run(city[0], city[1]))
    #expect(other[.city] == "Nashik" && other.why.contains(#"replaced \"Pune\""#) || other.why.contains("Pune"), "\(other.why)")
    #expect(try await other.run(edit))
    let fixed = Filled([.city: "Pune"])
    fixed.s.selectAll = { _ in false }
    #expect(try await !fixed.run(city[0], city[1]))
    #expect(fixed.p.text(in: .city) == "" && fixed.why.contains("Pune"))
    let box = Filled([.city: "Dear all"])
    box.s.role = { Part($0) == .city ? "AXTextArea" : Part($0)!.node.role }
    #expect(try await !box.run(city[0], city[1]))
    #expect(box[.city] == "Dear all" && box.why.contains("Dear all"))
}

@Test(.inTime) func aTextCutShortIsReplacedWhenTheStepIsRepeated() async throws {
    let f = Filled(), city = into("e2", "Nashik")
    #expect(try await f.run(city[0], city[1]))
    f[.city] = "Nas"  // what a stop left
    #expect(try await f.run(city[0], city[1], edit))
    #expect(f[.city] == "Nashik")
}

private let both = into("e1", "Asha") + into("e2", "Nashik")
private extension Filled {
    func fill(_ steps: [String] = both) async throws { for step in steps { #expect(try await run(step), "\(why)") } }
}

@Test(.inTime) func aFieldChangedOnPurposeDoesNotStopTheForm() async throws {
    let typed = Filled()
    try await typed.fill()
    #expect(try await typed.run(#"{"id":"c5","action":"type","text":" Road"}"#, edit))
    #expect(typed[.city] == "Nashik Road" && typed.sent)
    let chosen = Filled()
    try await chosen.fill()
    chosen.p.show(.name, .city, .button, .option)
    chosen.after.withLock { $0 = { f, part in if part == .page { f.p.show(.name, .city, .button) } } }  // the list closes when it is left
    chosen.s.ax.flush()
    #expect(try await chosen.run(#"{"id":"c5","action":"click","target":{"name":"Fruit"}}"#), "\(chosen.why)")
    chosen[.city] = "Nashik, MH"
    #expect(try await chosen.run(edit), "\(chosen.why)")
    chosen[.city] = ""  // emptied by what the button chose
    #expect(try await !chosen.run(edit))
}

@Test(.inTime, arguments: ["emptied", "new box"]) func aLaterChangeStopsThePressOnce(how: String) async throws {
    let f = Filled()
    try await f.fill()
    #expect(try await f.run(edit), "a list of countries that is a button")
    if how == "emptied" { f[.name] = "" } else { f.p.show(.name, .city, .button, .box) }
    #expect(try await !f.run(edit))
    #expect(try await f.run(edit), "it was told")
    f[.name] = "Ravi"
    #expect(try await !f.run(edit), "it changed since")
}

@Test(.inTime) func thePageAfterThePressIsNotChecked() async throws {
    let f = Filled()
    try await f.fill()
    f.after.withLock { $0 = { f, part in if part == .button { (f[.name], f[.city]) = (nil, nil); f.p.show(.button, .box) } } }
    #expect(try await f.run(edit, edit), "\(f.why)")
}

@Test(.inTime) func aFormBuiltAnewByAPressIsNotSentEmpty() async throws {
    let f = Filled()
    try await f.fill()
    // A country button builds the form again: other elements under the same names, both empty.
    f.after.withLock { $0 = { f, part in if part == .button { (f[.name], f[.city]) = (nil, nil) } } }
    #expect(try await f.run(edit))
    #expect(try await !f.run(edit), "\(f.why)")
    #expect(f.why.contains("City"))
    #expect(try await f.run(edit), "it was told")
}

@Test(.inTime) func theLastFieldIsLeftBeforeAButtonThatCameIntoView() async throws {
    let f = Filled()
    f.p.show(.name, .city)
    f.s.ax.flush()
    try await f.fill()
    f.after.withLock { $0 = { f, part in if part == .page { f[.city] = "" } } }
    try await f.fill([#"{"id":"c8","action":"scroll","x":1,"y":1,"dy":9}"#])
    f.p.show(.name, .city, .button)
    f.s.ax.flush()
    #expect(try await !f.run(#"{"id":"c9","action":"click","target":{"name":"Edit"}}"#), "\(f.why)")
}

@Test(.inTime) func anInputThatTheFirstClickBroughtIsTold() async throws {
    let f = Filled()
    try await f.fill([into("e1", "")[0]])
    f.p.show(.name, .city, .button, .box)
    f.s.ax.flush()
    try await f.fill(into("e1", "Asha") + into("e2", "Nashik"))
    #expect(try await !f.run(edit))
    #expect(f.why.contains("I agree"), "\(f.why)")
    #expect(try await f.run(edit), "it was told")
}

/// The text must not go to the field that was clicked before without a text.
@Test(.inTime) func aKeyOfTheUserWhileAFieldGetsTheFocusStopsTheText() async throws {
    let f = Filled()
    f.s.restoreContext = { [unowned f] context, _ in f.p.move(to: Part(context.field) ?? .page); return true }
    #expect(try await f.run(into("e1", "")[0]))
    f.s.focusField = { [unowned f] e in
        f.p.move(to: Part(e)!)
        f.s.inputQuiet.withLock { $0.observe(LocalInput(why: "key", key: true), at: CACurrentMediaTime()) }
        return true
    }
    #expect(try await !f.p.run(#"{"id":"c1","action":"click","target":"e2","hit_test":true}"#, into("e2", "Nashik")[1]))
    #expect(f[.name] == "" && f.why.contains("Local input overlapped"), "name \(f[.name] ?? "") \(f.why)")
}

/// City takes only what is picked from its list, which closes when the field is left. Nothing is typed or clicked for it.
@Test(.inTime, arguments: [true, false]) func aFieldThatEmptiedItselfIsToldWithItsList(hasList: Bool) async throws {
    let f = Filled(), city = into("e2", "Nashik")
    f.after.withLock { $0 = { f, part in
        switch part {
        case .city where f[.city] == "Nashik" && hasList: f.p.show(.name, .city, .button, .entry)
        case .page where f[.city] == "Nashik": f[.city] = ""; f.p.show(.name, .city, .button, .option)
        case .entry: f[.city] = "Nashik, Maharashtra"; f.p.show(.name, .city, .button)
        default: return
        }
        f.s.ax.flush()
    } }
    try await f.fill(into("e1", "Asha") + city)
    let clicks = f.p.realClicks
    #expect(try await !f.run(edit))
    #expect(!f.sent && f[.city] == "" && f.p.realClicks == clicks, "\(f.why)")
    #expect(f.why.contains(hasList ? #"this showed: AXButton "Nashik, Maharashtra"; if one"# : "entry of its list"), "\(f.why)")
    guard hasList else { return }
    try await f.fill(city + [#"{"id":"c7","action":"click","target":{"role":"AXButton","name":"Nashik, Maharashtra"}}"#])
    #expect(try await f.run(edit.replacingOccurrences(of: "c9", with: "d9")), "\(f.why)")
    #expect(f.sent && f[.city] == "Nashik, Maharashtra")
}

@Test(.inTime) func aFieldThatCameLaterAndWasFilledIsNotNew() async throws {
    let f = Filled()
    f.p.show(.name, .button)
    f.s.ax.flush()
    try await f.fill(into("e1", "Asha"))
    f.p.show(.name, .city, .button)
    f.s.ax.flush()
    let id = f.s.ax.q.sync { f.s.ax.state.nodes.first { $0.value.name == "City" }!.key }
    try await f.fill(into(id, "Nashik") + [edit])
}

private let plainCity = [into("e2", "")[0], #"{"id":"c6","action":"type","text":"Nashik"}"#]

@Test(.inTime, arguments: ["lost when it is left", "emptied after its list"]) func aFieldOfTheFormTypedIntoWithoutItsIdIsChecked(how: String) async throws {
    let f = Filled()
    try await f.fill(into("e1", "Asha") + plainCity)
    if how == "emptied after its list" {
        f.p.show(.name, .city, .button, .option)
        f.s.ax.flush()
        try await f.fill([#"{"id":"c5","action":"click","target":{"name":"Fruit"}}"#])
        f[.city] = "Nashik, MH"
        f.p.move(to: .city)
        f.p.show(.name, .city, .button)
        f.s.ax.flush()
        try await f.fill([edit])
        f[.city] = ""
    } else {
        f.after.withLock { $0 = { f, part in if part == .page { f[.city] = "" } } }
    }
    #expect(try await !f.run(edit))
    #expect(f.why.contains("City"), "\(f.why)")
    #expect(try await f.run(edit), "it was told")
}

@Test(.inTime) func aFieldThatHeldTextOnlyMustNotBeEmpty() async throws {
    let f = Filled([.city: "Old "])
    try await f.fill(into("e1", "Asha") + plainCity + [edit])
    #expect(f[.city] == "Old Nashik")
}

@Test(.inTime, arguments: [plainCity, into("e2", "Nashik")]) func aBoxThatEmptiesItselfWhenSentStopsNothing(steps: [String]) async throws {
    let f = Filled()
    try await f.fill(steps + [#"{"id":"c7","action":"key","keys":["return"]}"#])
    f[.city] = ""
    f.after.withLock { $0 = { f, part in if part == .button { f[.city] = "" } } }
    try await f.fill([edit] + steps + [edit, edit])
}

@Test(.inTime) func aFormThatAButtonEmptiedIsNotSent() async throws {
    let f = Filled()
    try await f.fill()
    f.after.withLock { $0 = { f, part in if part == .button { (f[.name], f[.city]) = ("", "") } } }
    try await f.fill([edit])
    #expect(try await !f.run(edit))
    #expect(f.why.contains("Name") && f.why.contains("City"), "\(f.why)")
}

@Test(.inTime, arguments: [false, true]) func aButtonOfAListThatOpenedFindsItOpen(scrolls: Bool) async throws {
    let f = Filled(), left = Mutex(false)
    f.p.show(.name, .city)
    f.s.ax.flush()
    try await f.fill(into("e1", "Asha") + [#"{"id":"c8","action":"scroll","x":1,"y":1,"dy":9}"#] + into("e2", "Nash"))
    f.after.withLock { $0 = { _, part in if part == .page { left.withLock { $0 = true } } } }
    if scrolls { try await f.fill([#"{"id":"c8","action":"scroll","x":1,"y":1,"dy":9}"#]) }
    f.p.show(.name, .city, .button)
    f.s.ax.flush()
    try await f.fill([#"{"id":"c9","action":"click","target":{"name":"Edit"}}"#])
    #expect(left.withLock { $0 } == scrolls, "Next that a scroll brought in is pressed after the field was left")
    if !scrolls {
        f[.city] = "Nashik, MH"
        try await f.fill([edit])
    }
}

@Test(.inTime) func aListItemClickedByItsPlaceFindsTheListOpen() async throws {
    let f = Filled(), left = Mutex(false)
    try await f.fill()
    f.after.withLock { $0 = { _, part in if part == .page { left.withLock { $0 = true } } } }
    try await f.fill([#"{"id":"c5","action":"click","x":405,"y":5}"#])
    #expect(!left.withLock { $0 })
}

@Test(.inTime) func theFormIsForgottenWhenTheTaskEnds() async throws {
    let f = Filled()
    try await f.fill()
    deliver(f.s, #"{"type":"agent.status","phase":"acting"}"#)
    #expect(f.s.q.sync { f.s.filled.count } == 2)
    deliver(f.s, #"{"type":"agent.status","phase":"done"}"#)
    #expect(f.s.q.sync { f.s.filled.isEmpty })
}

@Test(.inTime) func theFieldIsLeftBeforeAButtonMadeOfPlainText() async throws {
    let f = Filled()
    f.p.show(.name, .city, .button, .clock)
    f.s.ax.flush()
    f.after.withLock { $0 = { f, part in if part == .page { f[.city] = "" } } }
    try await f.fill()
    #expect(try await !f.run(#"{"id":"c9","action":"click","target":{"name":"12:01"}}"#))
}

@Test func aNumberIsTheSameOnlyWithTheSameParts() {
    for (value, text) in [("98765 43210", "9876543210"), ("4111111111111111", "4111 1111 1111 1111"), ("1,000", "1000"), ("1000000", "1.000.000"),
                          ("-1,000", "-1000"), ("(0253) 5550142", "0253 5550142"), ("Nashik\u{a0}", "Nashik")] {
        #expect(fieldHolds(value, text), "\(value) \(text)")
    }
    for (value, text) in [("11-1-2026", "1-11-2026"), ("-100", "100"), ("100", "-100"), ("1.5", "15"), ("1,5", "15"), ("10.00", "1000"), ("1,000", "1.000"),
                          ("Flat 12", "Flat 1 2"), ("", "0"), ("1250", "1.250"), ("100", "(100)"), ("+91 98765", "9198765")] {
        #expect(!fieldHolds(value, text), "\(value) \(text)")
    }
}

@Test(.inTime) func aFieldThatWritesInCapitalsHoldsItsText() async throws {
    let f = Filled([.city: "ab12 3cd"])
    f.after.withLock { $0 = { f, part in if part == .page { f[.city] = "AB12 3CD" } } }
    let step = into("e2", "Ab12 3cd")
    #expect(try await f.run(step[0], step[1]), "\(f.why)")
    #expect(f[.city] == "Ab12 3cd", "typed, though only its capitals differ")
    #expect(try await f.run(edit), "\(f.why)")
    #expect(f[.city] == "AB12 3CD")
}

@Test(.inTime) func aPasswordShowsDotsAndIsNeverRepeated() async throws {
    let f = Filled([.city: "••••••••"])  // one of the same length that the browser put there
    f.after.withLock { $0 = { f, part in if part == .city, f[.city] == "hunter22" { f[.city] = "••••••••" } } }
    try await f.fill(into("e2", "hunter22"))
    #expect(f.p.text(in: .city) == "hunter22" && !f.why.contains("•"))
    #expect(try await f.run(edit), "\(f.why)")
    f[.city] = "•••"
    #expect(try await !f.run(edit))
    #expect(f.why.contains("the password field") && !f.why.contains("hunter22") && !f.why.contains("•"), "\(f.why)")
}

@Test func theLogHidesATextThatTheServerMarked() throws {
    let s = planSession()
    for key in ["steps", "commands"] {
        let raw = Data(#"{"type":"x","\#(key)":[{"id":"c1","action":"type","text":"Asha"},{"id":"c2","action":"type","text":"hun\"ter","hidden":"password"}]}"#.utf8)
        let line = s.shown(try #require(try JSONSerialization.jsonObject(with: raw) as? [String: Any]), raw)
        #expect(line.contains("Asha") && line.contains("[hidden]") && !line.contains("ter"))
    }
}

@Test func aPasswordFieldIsMarkedInTheList() {
    var field = node("AXTextField", "Password")
    #expect(field.json("e1")["password"] == nil)
    field.password = true
    #expect(field.json("e1")["password"] as? Bool == true)
}

@Test(.inTime) func aTextBoxWithOnlyALineBreakIsEmpty() async throws {
    let f = Filled([.city: "\n"])
    f.s.role = { Part($0) == .city ? "AXTextArea" : Part($0)!.node.role }
    try await f.fill(into("e2", "Hello"))
}

@Test(.inTime, arguments: [#""action":"key","keys":["return"]"#, #""action":"key","keys":["space"]"#, #""action":"type","text":"\n""#,
                           #""action":"click","target":"e3","hold_ms":500"#])
func everyPressIsChecked(step: String) async throws {
    let f = Filled(), pressed = Mutex(false), post = f.s.post!
    try await f.fill()
    f[.name] = ""
    f.s.post = { a, allowed in pressed.withLock { $0 = true }; return post(a, allowed) }
    #expect(try await !f.run("{\"id\":\"c9\",\(step)}"))
    #expect(!pressed.withLock { $0 } && f.why.contains("Nothing was pressed after the fields"), "\(f.why)")
}

@Test(.inTime) func whatLiesOverAFieldGetsNoClick() async throws {
    let f = Filled(), city = into("e2", "Nashik"), name = into("e1", "Asha")
    f.s.cover = { e, _ in Part(e) == .city ? #"AXMenuItem "Nashville""# : nil }
    #expect(try await !f.run(name[0], name[1], city[0]))
    #expect(f.p.realClicks == 1 && f.why.contains("Nashville"))
}

@Test(.inTime) func aFocusThatMovesRightBeforeTypingGetsNoText() async throws {
    let f = Filled(), city = into("e2", "Nashik")
    f.s.valueReader = { [unowned f] e in
        if f.p.current == .city { f.p.move(to: .name) }
        return Part(e).flatMap { f[$0] }
    }
    #expect(try await !f.run(city[0], city[1]))
    #expect(f.p.text(in: .name) == "" && f.p.text(in: .city) == "")
}

@Test(.inTime) func aListItemThatGotTheFocusFromTheClickGetsTheText() async throws {
    // Its first letter moves the focus to the item it picks.
    let p = Page(from: .name, arrives: [(0.02, .page), (0.05, .option)]) { p, i in if i == 1 { p.move(to: .next) } }
    #expect(try await p.run(click("City"), kiwi))
    #expect(p.text(in: .option) == "k" && p.text(in: .next) == "iwi")
}

@Test(.inTime) func aPasteIsRefusedOnlyWhenAnotherTextFieldHasTheFocus() async throws {
    let paste = #"{"id":"c3","action":"clipboard_paste","text":"kiwi"}"#
    for (start, pastes) in [(Part.name, false), (.page, true)] {
        let p = Page(from: start)
        #expect(try await !p.run(click("City"), kiwi))
        #expect(try await p.run(paste) == pastes)
        #expect(p.text(in: .name) == "")
    }
}

@Test(.inTime) func keysWaitForTheFocusOnlyOnceAfterAClick() async throws {
    let p = Page(from: .page), key = #"{"id":"c2","action":"key","keys":["down"]}"#
    #expect(try await p.run(click("City")))
    let until = p.s.q.sync { p.s.inputContext?.clicked?.until }
    #expect(try await p.run(key, key.replacingOccurrences(of: "c2", with: "c3")))
    #expect(until != nil && p.s.q.sync { p.s.inputContext?.clicked?.until } == until)
}

@Test(.inTime) func typingStopsWhenTheFocusLeavesTheFieldInTheMiddle() async throws {
    let p = Page(arrives: [(0.02, .city)]) { p, i in if i == 2 { p.move(to: .name) } }
    #expect(try await !p.run(click("City"), kiwi))
    #expect(p.text(in: .city) == "ki" && p.text(in: .name) == "")
}

@Test(.inTime, arguments: [click("Edit"), #"{"id":"c1","action":"key","keys":["tab"]}"#]) func withoutAClickOnAFieldTextGoesToWhatHasTheFocus(first: String) async throws {
    let p = Page(from: .name)
    p.move(to: .city, after: 0.08)
    #expect(try await p.run(first, kiwi))
    #expect(p.text(in: .city) == "kiwi" && p.text(in: .name) == "")
}

@Test(.inTime) func afterTheUserClickedElsewhereTheClickedFieldGetsTheFocusBack() async throws {
    let p = Page(arrives: [(0.05, .city)])
    #expect(try await p.run(click("City")))
    p.s.restoreContext = { context, _ in p.move(to: Part(context.field) ?? .page); return true }
    p.move(to: .name)
    p.s.q.sync { p.s.localInput(LocalInput(why: "click elsewhere", down: true, release: true, control: 1000, point: CGPoint(x: 105, y: 5))) }
    #expect(try await p.run(kiwi))
    #expect(p.text(in: .city) == "kiwi" && p.text(in: .name) == "")
}

@Test(.inTime, arguments: [Part.name, .page]) fileprivate func aFieldThatIgnoresAPressGetsARealClick(start: Part) async throws {
    let p = Page(from: start, arrives: [(0.02, .city)])
    p.pressed { $0.show(.name, .city, .button, .clock) }  // a clock on the page goes on
    #expect(try await p.run(click("City"), kiwi))
    #expect(p.text(in: .city) == "kiwi" && p.text(in: .name) == "" && p.realClicks == 1)
}

@Test(.inTime) func aPressThatBringsTheFocusIsNotFollowedByAClick() async throws {
    let p = Page(from: .name)
    p.pressed { $0.move(to: .page, after: 0.02); $0.move(to: .city, after: 0.1) }
    #expect(try await p.run(click("City"), kiwi))
    #expect(p.text(in: .city) == "kiwi" && p.realClicks == 0)
}

@Test(.inTime) func aPressIsNotFollowedByAClickWhenTheAppReportsNoFocus() async throws {
    let p = Page(from: .window)
    p.pressed()
    #expect(try await p.run(click("City")))
    #expect(p.realClicks == 0)
}

@Test(.inTime) func aPressThatOpenedSomethingIsNotFollowedByAClick() async throws {
    let presses: [@Sendable (Page) -> Void] = [
        { $0.show(.name, .city, .button, .option) },  // a list
        { $0.move(to: .option, after: 0.05) },  // a list with the focus
        { $0.show(.option) },  // another page
    ]
    for press in presses {
        let p = Page(from: .name)
        p.pressed(press)
        #expect(try await p.run(click("City")))
        #expect(p.realClicks == 0)
    }
}

@Test(.inTime) func theUsersClickAfterAPressIsNotFollowedByAnother() async throws {
    let p = Page(from: .name)
    p.pressed { p in p.s.q.async { p.s.localInput(LocalInput(why: "click elsewhere", down: true, release: true, control: 1000, point: CGPoint(x: 105, y: 5))) } }
    #expect(try await !p.run(click("City")))
    #expect(p.realClicks == 0)
}

@Test(.inTime) func aPressIsNotFollowedByAClickWhenTheScreenIsGone() async throws {
    let p = Page(from: .name)
    p.pressed { p in p.s.q.sync { p.s.displays = { [] }; p.s.checkDisplay() } }
    #expect(try await !p.run(click("City")))
    #expect(p.realClicks == 0 && sent(p.s).contains { $0["reason"] as? String == "screen_away" })
}

/// A page that keeps changing for 3 s after each click, as one with an animation does.
private func restless(_ p: Page) {
    let post = p.s.post!
    p.s.post = { [s = p.s] action, allowed in
        if case .click = action {
            // The end counts as the last change from the start: a Mac that stands still a moment would look like a quiet page.
            let end = CACurrentMediaTime() + 3
            for i in 0..<150 { s.q.asyncAfter(deadline: .now() + Double(i) * 0.02) { s.axActivity(); s.frames += 1; (s.axAt, s.lastRealFrameAt) = (end, end) } }
        }
        return post(action, allowed)
    }
    p.s.valueReader = { [unowned p] e in Part(e).map(p.text) }
}

private func settleMs(_ s: Session, _ id: String) -> Int? {
    sent(s).first { $0["type"] as? String == "plan.step_result" && $0["id"] as? String == id }?["settle_ms"] as? Int
}

@Test func stepsInFieldsDoNotWaitForTheRestOfThePage() async throws {
    let p = Page(from: .city, arrives: [(0.02, .name)])
    restless(p)
    #expect(try await p.run(click("Name"), kiwi, #"{"id":"c3","action":"click","target":{"name":"Name"}}"#))
    #expect(p.text(in: .name) == "kiwi")
    for id in ["c1", "c2", "c3"] { #expect(try #require(settleMs(p.s, id)) < 1400, "\(id)") }
}

@Test func whatIsNoFieldWaitsForThePageAfterAStepInAField() async throws {
    let p = Page(arrives: [(0, .name)]), at = Mutex<[CFTimeInterval]>([])
    restless(p)
    let post = p.s.post!
    p.s.post = { action, allowed in at.withLock { $0.append(CACurrentMediaTime()) }; return post(action, allowed) }
    #expect(try await p.run(click("Name"), #"{"id":"c2","action":"click","target":{"name":"Edit"}}"#))
    let t = at.withLock { $0 }
    #expect(t.count == 2 && t[1] - t[0] >= 1.4, "the button was clicked while the page still changed")
}

@Test func aFieldThatMovesIsClickedOnlyWhenThePageIsStill() async throws {
    let p = Page(arrives: [(0, .name)])
    p.s.q.sync { p.s.unsettled = (CACurrentMediaTime(), 0, 0) }
    let step = try Step(["id": "c1", "action": "click", "target": ["name": "City"]])
    #expect(p.s.q.sync { p.s.needsOnlyItsField(step) })
    p.s.ax.q.sync { _ = p.s.ax.state.update([(Part.city.ref, node("AXTextField", "City", x: 240))]) }
    #expect(!p.s.q.sync { p.s.needsOnlyItsField(step) }, "it is not where the last walk saw it")
}

@Test func thePictureAfterAStepInAFieldWaitsForThePage() async throws {
    let s = planSession()
    func pending() -> Int { types(s).count { $0 == "screen.still.pending" } }
    s.q.sync { s.unsettled = (.infinity, 0, 0) }  // never settles by itself
    deliver(s, #"{"type":"screen.still","id":"s1"}"#)
    _ = try await waitSent(s) { _ in pending() == 1 }
    try await Task.sleep(for: .milliseconds(100))
    #expect(pending() == 1, "it says so once")
    s.q.sync { s.unsettled = nil }
    _ = try await waitSent(s) { _ in pending() == 2 }  // the next one waits for a first frame, which this session has not
}

@Test func aFieldThatOpensAnotherPageIsWaitedFor() async throws {
    let p = Page(arrives: [(0, .name)]), clicked = Mutex(false)
    restless(p)
    let post = p.s.post!
    p.s.post = { action, allowed in clicked.withLock { $0 = true }; return post(action, allowed) }
    p.s.pageReader = {
        clicked.withLock { $0 } ? PageState(area: Part.window.ref, url: "http://test/search", loaded: true)
            : PageState(area: Part.page.ref, url: "http://test/", loaded: true)
    }
    #expect(try await p.run(click("Name")))
    #expect(try #require(settleMs(p.s, "c1")) >= 1400)
}

@Test(arguments: ["escape", "button", "server"]) func aStopWhileAClickIsPreparedKeepsItFromBeingPosted(how: String) async throws {
    let p = Page(), s = p.s
    // The windows are listed right before the click is posted.
    s.windowEntries = {
        switch how {
        case "escape": s.q.async { s.localInput(LocalInput(why: "esc", escape: true)) }
        case "button": s.stop()
        default: deliver(s, #"{"type":"plan.cancel","plan_id":"p1"}"#)
        }
        return []
    }
    deliver(s, plan([click("Edit")]))
    for _ in 0..<300 where s.q.sync(execute: { s.planRuns == 0 || s.busy || s.plan != nil }) { try await Task.sleep(for: .milliseconds(10)) }
    #expect(s.q.sync { s.planRuns > 0 && !s.busy && s.plan == nil })
    #expect(p.realClicks == 0)
}

@Test(arguments: [("draft.txt", 5, "final.txt", true), ("draft.txt", 5, "final.TXT\n", true), ("draft.txt", 5, "final.txt\t", true), ("draft.txt", 5, "final.md", true),
                  ("100 px", 3, "200 px", true), ("draft.txt", 5, "final", false), ("draft.txt", 5, "v1.2", false),
                  ("draft.txt", 9, "final.txt", false), ("draft.txt", 0, "final.txt", false), ("hello world", 5, "bye", false)])
func aTextThatBringsAlongTheRestIsTheWholeValue(value: String, selected: Int, text: String, whole: Bool) {
    #expect(isWholeValue(text, for: TypingField(value: value, selection: NSRange(location: 0, length: selected))) == whole)
}

@Test(.inTime, arguments: [("type", "final.txt"), ("clipboard_paste", "final.txt"), ("type", "final")])
func aNameOfWhichTheAppSelectedAPartIsReplacedAsAWhole(action: String, text: String) async throws {
    let f = Filled([.name: "draft.txt"]), asked = Mutex(0)
    f.s.fieldReader = { [unowned f] _ in f[.name].map { TypingField(value: $0, selection: NSRange(location: 0, length: 5)) } }
    let select = f.s.selectAll
    f.s.selectAll = { e in asked.withLock { $0 += 1 }; return select(e) }
    #expect(try await f.run(#"{"id":"c1","action":"click","target":"e1"}"#, #"{"id":"c2","action":"\#(action)","text":"\#(text)"}"#), "\(f.why)")
    #expect(asked.withLock { $0 } == (text == "final" ? 0 : 1))
}
