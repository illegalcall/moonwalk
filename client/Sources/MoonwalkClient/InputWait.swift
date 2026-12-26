import AppKit
import ApplicationServices
import QuartzCore
import Synchronization

let inputQuietSeconds: CFTimeInterval = 0.7

/// How many 20 ms polls one command waits for the user in all, about 2 s. Then it runs whatever the user does.
let inputWaitPolls = 100

/// When the user last pressed or dragged something. A held key repeats and a drag moves, so both count while they
/// last. Whether a control is down is not asked: macOS can report a key as down for hours that nobody touches.
struct InputQuiet {
    var lastAt = -CFTimeInterval.infinity
    var lastKeyAt = -CFTimeInterval.infinity
    var revision = 0
    var buttonRevision = 0

    mutating func observe(_ input: LocalInput, at now: CFTimeInterval) {
        guard !input.move, !input.scroll, !input.escape else { return }
        lastAt = now
        if input.key { lastKeyAt = now }
        revision += 1
        if input.down || input.release && (input.control ?? 0) >= 1000 { buttonRevision += 1 }
    }

    func waiting(at now: CFTimeInterval, keysOnly: Bool = false) -> Bool {
        now - (keysOnly ? lastKeyAt : lastAt) < inputQuietSeconds
    }
}

final class InputActivity: @unchecked Sendable {
    private let state = Mutex(InputQuiet())

    func withLock<R>(_ body: (inout InputQuiet) -> R) -> R {
        state.withLock { body(&$0) }
    }

    func unchanged(at now: CFTimeInterval, revision: Int) -> Bool {
        state.withLock { !$0.waiting(at: now) && $0.revision == revision }
    }
}

struct TypingField: Equatable {
    var value: String
    var selection: NSRange

    mutating func append(_ text: String) {
        value = (value as NSString).replacingCharacters(in: selection, with: text)
        selection = NSRange(location: selection.location + text.utf16.count, length: 0)
    }
}

func typingField(_ element: AXUIElement?) -> TypingField? {
    guard let element, let value = axValue(element),
          let selected = attr(element, kAXSelectedTextRangeAttribute) else { return nil }
    var range = CFRange()
    guard CFGetTypeID(selected) == AXValueGetTypeID(),
          AXValueGetValue(selected as! AXValue, .cfRange, &range),
          range.location >= 0, range.length >= 0,
          range.location <= value.utf16.count, range.length <= value.utf16.count - range.location else { return nil }
    return TypingField(value: value, selection: NSRange(location: range.location, length: range.length))
}

struct InputContext: @unchecked Sendable {
    var pid: pid_t
    var window: AXUIElement?
    var focus: AXUIElement?
    /// Whether `focus` was a text field. Asked while it was there: a field that is gone has no role.
    var text = false
    /// The text field of the click before, until text was typed.
    var clicked: ClickedField?
    var field: AXUIElement? { clicked?.ref ?? focus }
}

/// Lists and their items, which pick by typed letters.
let listRoles: Set<String> = ["AXMenuItem", "AXMenu", "AXList", "AXStaticText", "AXRow", "AXCell", "AXOutline", "AXTable"]

/// Whether typing that began in an element with the role `field` goes on when another one, `focus`, has the focus.
/// `readable`: the field shows what arrives.
func typingGoesOn(from field: String, to focus: String, readable: Bool, sameWindow: Bool) -> Bool {
    // Some apps report the marked suggestion of a text field as focused, while the field still gets the keys.
    if textInputRoles.contains(field) { return readable && listRoles.contains(focus) }
    // The next space or Return would press a button that gets the focus, as in a page's dialog.
    return !textInputRoles.contains(focus) && (sameWindow && !interactiveRoles.contains(focus) || listRoles.contains(field) && listRoles.contains(focus))
}

/// A clicked text field. A web page moves the focus there some time after the click.
struct ClickedField: @unchecked Sendable {
    var ref: AXUIElement
    /// What had the focus before the click.
    var before: AXUIElement?
    /// It got the focus without a click.
    var direct = false
    /// Until when typing and keys wait for the focus.
    var until = CACurrentMediaTime() + 0.5

    /// Whether the focus is in the field or in a field inside it. When the time is up, another field or a list item
    /// that got the focus after the click counts too, such as those of a list that opened. Not with `only`.
    func has(_ focus: AXUIElement?, role: (AXUIElement) -> String, only: Bool = false) -> Bool {
        guard let focus else { return false }
        if CFEqual(focus, ref) { return true }
        if only { return climbs(from: focus, to: ref) }
        let role = role(focus), text = editableRoles.contains(role)
        if text, let inner = frameOf(focus), frameOf(ref)?.contains(CGPoint(x: inner.midX, y: inner.midY)) == true { return true }
        return CACurrentMediaTime() >= until && before.map { !CFEqual($0, focus) } ?? true
            && (text || listRoles.contains(role))
    }
}

extension Session {
    /// Whether a press through AX of the text field `clicked` at `p` did nothing, as some web views ignore it: 200 ms
    /// later the focus is still not in the field, and nothing opened. `shown` are the elements before the press.
    func ignoredPress(_ clicked: ClickedField, at p: CGPoint, shown: Set<BackgroundClickElement>, revision: Int, _ token: Int) -> Bool {
        // Without a reported focus there is no telling whether the press worked.
        guard let before = clicked.before, !["", "AXApplication", "AXWindow"].contains(role(before)) else { return false }
        let end = CACurrentMediaTime() + 0.2
        while true {
            let focus = focused()
            if clicked.has(focus, role: role) { return false }
            guard CACurrentMediaTime() < end else {
                guard let focus, CFEqual(focus, before) || role(focus) == "AXWebArea" else { return false }
                break
            }
            guard hold(until: CACurrentMediaTime() + 0.01, token), inputQuiet.withLock({ $0.revision }) == revision else { return false }
        }
        ax.flush()
        let now = ax.elements()
        return now.contains { CFEqual($0.1, clicked.ref) && $0.0.frame.contains(p) } && !now.contains { node, ref in
            !shown.contains(BackgroundClickElement(value: ref)) && (node.role != "AXStaticText"
                || attr(ref, kAXParentAttribute).map { listRoles.contains(role($0 as! AXUIElement)) } ?? false)
        }
    }
}

/// Controls that only choose something, so that the form stays as it is.
let choosingRoles: Set<String> = ["AXPopUpButton", "AXMenuButton", "AXCheckBox", "AXRadioButton", "AXSwitch"]

/// A field that a step filled, until Claude types into it again, the task ends or its page is gone.
struct FilledField: @unchecked Sendable {
    var ref: AXUIElement
    var role, name: String
    /// Nil when it got its text from a list, by a key or after another text: then it only must not be empty.
    var text: String?
    /// What it held when Claude was told that this is not `text`.
    var told: String?
    /// What appeared after its text while it had the focus, such as a list to pick from, which closes when the field is left.
    var showed: [String] = []
}

/// Whether a field that shows `value` holds `text`. A number can be divided or not: '98765 43210' is '9876543210' and
/// '1,000' is '1000', but '11-1-2026' is not '1-11-2026'.
func fieldHolds(_ value: String, _ text: String) -> Bool {
    let sides = [value, text].map { $0.replacingOccurrences(of: "\u{a0}", with: " ").trimmingCharacters(in: .whitespacesAndNewlines) }
    if sides[0] == sides[1] { return true }
    guard sides.allSatisfy({ s in s.contains(where: \.isNumber) && !s.contains(where: \.isLetter) }) else { return false }
    let dashes = "-\u{2010}\u{2011}\u{2013}\u{2212}"
    let minus = sides.map { dashes.contains($0.first!) || $0.first == "(" && $0.last == ")" }  // "(100)" is -100 in accounts
    guard minus[0] == minus[1] else { return false }
    // "1.250" can be a weight.
    let thousands = sides.map { $0.range(of: #"^-?\d{1,3}((,\d{3})+|(\.\d{3}){2,})$"#, options: .regularExpression) != nil }
    let plain = sides.map { $0.allSatisfy(\.isNumber) || $0.dropFirst().allSatisfy(\.isNumber) }
    let groups = sides.indices.map { i in
        sides[i].split { c in (dashes + " ()[]").contains(c) || thousands[i] && plain[1 - i] && ",.".contains(c) }
    }
    return groups[0] == groups[1] || groups.contains { $0.count == 1 } && groups[0].joined() == groups[1].joined()
}

/// Whether `value` is what a password field shows instead of its text.
func isDots(_ value: String) -> Bool { !value.isEmpty && value.allSatisfy { "\u{2022}\u{25cf}\u{2219}*".contains($0) } }

/// Whether `text` is the whole new value of `field`, of which the app has selected only a part, such as a file name without
/// its ending: `text` brings along what would stay, or another ending of a kind that macOS knows.
func isWholeValue(_ text: String, for field: TypingField) -> Bool {
    let value = field.value as NSString, part = field.selection, text = text.trimmingCharacters(in: .newlines.union(["\t"]))
    guard part.length > 0, part.length < value.length else { return false }
    let before = value.substring(to: part.location).lowercased(), after = value.substring(from: NSMaxRange(part)).lowercased(), new = text.lowercased()
    if new.count >= before.count + after.count, new.hasPrefix(before), new.hasSuffix(after) { return true }
    return before.isEmpty && after == "." + value.pathExtension.lowercased() && hasFileEnding(text)
}

/// Selects all text of the field that has the focus. Whether it is selected.
func selectAllText(_ field: AXUIElement) -> Bool {
    guard let value = axValue(field) else { return false }
    let all = NSRange(location: 0, length: value.utf16.count)
    var range = CFRange(location: 0, length: all.length)
    axSet(field, kAXSelectedTextRangeAttribute, AXValueCreate(.cfRange, &range)!)
    for _ in 0..<30 {
        if let now = typingField(field), now.value == value, now.selection == all { return true }
        usleep(10_000)
    }
    return false
}

/// The checks of the fields that one step fills. On `q`.
extension Session {
    func isPassword(_ field: AXUIElement) -> Bool {
        [kAXRoleAttribute, kAXSubroleAttribute].contains { attr(field, $0) as? String == "AXSecureTextField" }
            || (valueReader ?? axValue)(field).map(isDots) == true
    }

    /// Before a click on a text field: what is there already when a form begins.
    func beforeField() {
        forgetGone()
        if filled.allSatisfy(isGone) { known = ax.q.sync { Set(ax.state.order) } }
    }

    private func isGone(_ f: FilledField) -> Bool { (valueReader ?? axValue)(f.ref) == nil }
    private func holdsNothing(_ field: AXUIElement) -> Bool { (valueReader ?? axValue)(field)?.allSatisfy(\.isWhitespace) == true }

    /// Notes a text without an id for `field`, which has the focus: one more field when a form is being filled in this window.
    func noteText(_ text: String, in field: AXUIElement) {
        let shown = ax.elements().map(\.1)
        let form = filled.contains { f in shown.contains { CFEqual($0, f.ref) } && !isGone(f) }
        guard form, textInputRoles.contains(role(field)), !text.contains(where: { "\n\t".contains($0) }) else {
            return filled.removeAll { CFEqual($0.ref, field) }
        }
        willFill(field, holdsNothing(field) ? text : nil)
    }

    /// A press that passed the check can have turned the page. A field that is there again under its name was built anew,
    /// maybe empty, and stays to be told. A single field that is empty now, such as a message box, was sent.
    private func forgetGone() {
        if turned {
            if filled.count == 1, holdsNothing(filled[0].ref) { filled = [] }
            let shown = ax.elements().map(\.0)
            filled.removeAll { f in isGone(f) && !shown.contains { $0.role == f.role && $0.name == f.name } }
        }
        turned = false
    }

    /// Notes that `field` is to hold `text`. Returns what it holds now.
    @discardableResult func willFill(_ field: AXUIElement, _ text: String?) -> String? {
        let at = ax.q.sync { ax.state.keys.first { CFEqual($0.value, field) }.map { (id: $0.key, node: ax.state.nodes[$0.key]!) } }
        let role = at?.node.role ?? self.role(field), name = at?.node.name ?? ""
        filled.removeAll { CFEqual($0.ref, field) || $0.role == role && $0.name == name && isGone($0) }
        filled.append(FilledField(ref: field, role: role, name: name, text: text))
        if let at { known.insert(at.id) }
        beforeOpening = ax.q.sync { Set(ax.state.order) }
        return (valueReader ?? axValue)(field)
    }

    /// After a change of the elements: notes what appeared since the last field got its text, what has that text first.
    func noteShowed() {
        guard let f = filled.last, let text = f.text, let old = beforeOpening else { return }
        let new = ax.q.sync { ax.state.order.filter { !old.contains($0) }.map { ax.state.nodes[$0]! } }.filter { !$0.name.isEmpty && !textInputRoles.contains($0.role) }
        guard !new.isEmpty, focused().map({ CFEqual($0, f.ref) }) == true else { return }
        let has = { (n: AXNode) in n.name.localizedCaseInsensitiveContains(text) }
        filled[filled.count - 1].showed = (new.filter(has) + new.filter { !has($0) }).prefix(8).map { "\($0.role) \"\($0.name.prefix(80))\"" }
    }

    /// What Claude has to know about the form and was not told: a field without its text or, with `new`, an input that was
    /// not there. A field that is gone is told once.
    func wrongFields(new looks: Bool) -> String? {
        guard !filled.isEmpty else { return nil }
        var wrong: [String] = []
        filled = filled.compactMap { f in
            var f = f
            let password = isPassword(f.ref), what = password ? "the password field" : "\"\(f.name)\""
            guard let now = (valueReader ?? axValue)(f.ref) else {
                wrong.append(what + " is gone or cannot be read")
                return nil
            }
            // Some fields write in capitals.
            if f.text.map({ isDots(now) ? now.count == $0.count : fieldHolds(now.lowercased(), $0.lowercased()) }) ?? now.contains(where: { !$0.isWhitespace }) {
                f.told = nil
            } else if f.told != now {
                f.told = now
                wrong.append(password ? "the password field does not hold what was typed" : what + (f.text.map { " holds \"\(now.prefix(200))\" instead of \"\($0)\"" } ?? " is empty"))
                if !password, f.text != nil, now.allSatisfy(\.isWhitespace) {
                    wrong[wrong.count - 1] += f.showed.isEmpty ? " (if it takes only an entry of its list: type the text, end the plan there and pick one)"
                        : " (after the text this showed: \(f.showed.joined(separator: ", ")); if one has to be picked, type the text again and click it as the next step)"
                }
            }
            return f
        }
        let shown = ax.q.sync { ax.state.order.map { ($0, ax.state.nodes[$0]!, ax.state.keys[$0]!) } }
        // Another window has other inputs.
        if looks, filled.contains(where: { f in shown.contains { CFEqual($0.2, f.ref) } }) {
            let new = shown.filter { !known.contains($0.0) && textInputRoles.union(choosingRoles).contains($0.1.role) }
            if !new.isEmpty { wrong.append("new ones appeared: " + new.prefix(8).map { "\($0.0) \($0.1.role) \"\($0.1.name)\"" }.joined(separator: ", ")) }
            known.formUnion(new.map(\.0))
        }
        return wrong.isEmpty ? nil : "Nothing was pressed after the fields: " + wrong.joined(separator: "; ")
    }

    /// Right before `c` is posted, on an element of `role`: what Claude has to know about the form first. `picks`: a click
    /// on an item of a list that opened.
    func checkFields(before c: Command, on role: String?, picks: Bool) -> String? {
        let focus = focused(), at = focus.map(self.role), keys = Set((c.keys ?? []).map { $0.lowercased() })
        let enters = c.action == "type" ? c.text?.contains("\n") == true && at != "AXTextArea" : !keys.isDisjoint(with: ["return", "enter"])
        guard ["click", "key", "shortcut"].contains(c.action) && c.button != "right" || enters else { return nil }
        ax.flush()
        forgetGone()
        if let why = wrongFields(new: true) { return why }
        // Choosing from its list, or a key in it, gives a field another text on purpose.
        let edits = picks || c.action == "key" && keys.isDisjoint(with: ["tab", "escape", "esc"]) && !(enters && at != "AXComboBox")
        turned = c.action == "click" ? !(picks && listRoles.contains(role ?? "")) && !choosingRoles.contains(role ?? "") : enters || c.action == "shortcut"
        if edits {
            for i in filled.indices where focus.map({ CFEqual($0, filled[i].ref) }) ?? false { filled[i].text = nil }
        }
        return nil
    }

    /// Moves the focus from a field to the page around it, which presses and opens nothing. Whether it left the field.
    func leaveWebFields() -> Bool {
        guard let page = ax.q.sync(execute: { ax.web }), let field = focused(),
              axSet(page, kAXFocusedAttribute, kCFBooleanTrue) == .success else { return false }
        for _ in 0..<10 {
            if focused().map({ !CFEqual($0, field) }) ?? true { return true }
            usleep(10_000)
        }
        return false
    }

    /// Gives `field` the focus without a click. Whether it has it: a page can send the focus elsewhere, or take it only from a click.
    func focusDirectly(_ field: AXUIElement) -> Bool {
        guard axSet(field, kAXFocusedAttribute, kCFBooleanTrue) == .success else { return false }
        let end = CACurrentMediaTime() + 0.1
        repeat {
            if ClickedField(ref: field).has(focused(), role: role, only: true) { return true }
            usleep(2_000)
        } while CACurrentMediaTime() < end
        return false
    }

    /// Runs `then` when the screen has settled, or the run is over, which `then` finds out itself.
    func whenCalm(_ token: Int, _ then: @escaping @Sendable () -> Void) {
        if calm() || !runs(token) { return then() }
        q.asyncAfter(deadline: .now() + 0.01) { self.whenCalm(token, then) }
    }
}

func captureInputContext() -> InputContext? {
    guard let app = focusedApp(), app.pid > 0 else { return nil }
    let element = AXUIElementCreateApplication(app.pid)
    AXUIElementSetMessagingTimeout(element, 0.25)
    guard let window = attr(element, kAXFocusedWindowAttribute) else { return nil }
    let focus = focusedElement()
    let text = focus.flatMap { attr($0, kAXRoleAttribute) as? String }.map(editableRoles.contains) ?? false
    return InputContext(pid: app.pid, window: (window as! AXUIElement), focus: focus, text: text)
}

func restoreInputContext(_ context: InputContext, typing: Bool) -> Bool {
    guard let window = context.window else { return false }
    let app = AXUIElementCreateApplication(context.pid)
    AXUIElementSetMessagingTimeout(app, 0.25)
    let windows = attr(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
    guard windows.contains(where: { CFEqual($0, window) }) else { return false }
    if focusedApp()?.pid != context.pid {
        guard NSRunningApplication(processIdentifier: context.pid)?.activate() == true else { return false }
        for _ in 0..<50 where focusedApp()?.pid != context.pid { usleep(10_000) }
    }
    if !(attr(app, kAXFocusedWindowAttribute).map { CFEqual($0 as! AXUIElement, window) } ?? false) {
        axPerform(window, kAXRaiseAction)
        axSet(app, kAXFocusedWindowAttribute, window)
    }
    if typing, let focus = context.field,
       !(focusedElement().map { CFEqual($0, focus) } ?? false) {
        axSet(focus, kAXFocusedAttribute, kCFBooleanTrue)
    }
    return focusedApp()?.pid == context.pid
        && (attr(app, kAXFocusedWindowAttribute).map { CFEqual($0 as! AXUIElement, window) } ?? false)
        && (!typing || context.field.map { f in focusedElement().map { CFEqual($0, f) } ?? false } == true)
}
