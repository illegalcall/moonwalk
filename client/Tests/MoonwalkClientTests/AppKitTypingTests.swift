import AppKit
import Testing
@testable import MoonwalkClient

@MainActor private final class ChunkedTextView: NSTextView {
    var acceptedCharacters: Int?

    override func insertText(_ insertString: Any, replacementRange: NSRange) {
        let text = (insertString as? String) ?? (insertString as? NSAttributedString)?.string ?? ""
        super.insertText(acceptedCharacters.map { String(text.prefix($0)) } ?? text, replacementRange: replacementRange)
    }
}

@MainActor private func textView() -> ChunkedTextView {
    let view = ChunkedTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 300))
    view.isRichText = false
    view.setSelectedRange(NSRange(location: 0, length: 0))
    return view
}

@MainActor private func deliver(_ text: String, to view: NSTextView) -> Bool {
    guard let event = unicodeTextEvent(text), let native = NSEvent(cgEvent: event), let characters = native.characters else { return false }
    view.insertText(characters, replacementRange: view.selectedRange())
    return true
}

@MainActor @Test(arguments: [false, true]) func appKitTextViewConfirmsUnicodeWithoutFixedPauses(rich: Bool) {
    let view = textView()
    view.isRichText = rich
    let text = String(repeating: "é🙂 e\u{301} 中文 ", count: 100)
    var pauses = 0
    let ok = type(text, allowed: { true }, byKeyCode: false, sendUnicode: { deliver($0, to: view) },
                  pause: { pauses += 1 }, readField: { TypingField(value: view.string, selection: view.selectedRange()) })
    #expect(ok && view.string == text)
    #expect(pauses == 0)
}

@MainActor @Test(arguments: [1, 4]) func appKitFieldDroppingChunkSuffixRecoversWithoutDuplicatingText(accepted: Int) {
    let view = textView()
    view.acceptedCharacters = accepted
    let text = "prefix-é🙂-middle-e\u{301}-suffix"
    var confirmed = ""
    let ok = type(text, allowed: { true }, byKeyCode: false, sendUnicode: { deliver($0, to: view) }, pause: {},
                  readField: { TypingField(value: view.string, selection: view.selectedRange()) }, completed: { confirmed += $0 })
    #expect(ok && view.string == text && confirmed == text)
}

@MainActor @Test func appKitTextViewKeepsLongCombiningSequencesInOrder() {
    let view = textView()
    let text = "e" + String(repeating: "\u{301}", count: 60) + "🙂end"
    let ok = type(text, allowed: { true }, byKeyCode: false, sendUnicode: { deliver($0, to: view) }, pause: {},
                  readField: { TypingField(value: view.string, selection: view.selectedRange()) })
    #expect(ok && Array(view.string.unicodeScalars) == Array(text.unicodeScalars))
}

@MainActor @Test func appKitReplacementKeepsTextOutsideTheSelection() {
    let view = textView()
    view.string = "before:OLD:after"
    view.setSelectedRange(NSRange(location: 7, length: 3))
    view.acceptedCharacters = 3
    let text = "é🙂replacement"
    let ok = type(text, allowed: { true }, byKeyCode: false, sendUnicode: { deliver($0, to: view) }, pause: {},
                  readField: { TypingField(value: view.string, selection: view.selectedRange()) }, readbackWait: {})
    #expect(ok && view.string == "before:" + text + ":after")
}

@MainActor @Test func unchangedAppKitFieldNeverReplaysAnUnconfirmedChunk() {
    let view = textView()
    view.acceptedCharacters = 0
    var sent = 0
    var confirmed = ""
    let ok = type("never duplicate this", allowed: { true }, byKeyCode: false, sendUnicode: {
        sent += 1
        return deliver($0, to: view)
    }, pause: {}, readField: { TypingField(value: view.string, selection: view.selectedRange()) },
                  readbackWait: {}, completed: { confirmed += $0 })
    #expect(!ok && sent == 1 && confirmed.isEmpty && view.string.isEmpty)
}

@MainActor @Test func delayedAppKitChunkIsConfirmedWithoutResending() {
    let view = textView()
    let text = "a delayed Unicode chunk é🙂"
    var pending: String?, sent: [String] = [], reads = 0
    let ok = type(text, allowed: { true }, byKeyCode: false, sendUnicode: {
        sent.append($0)
        pending = $0
        reads = 0
        return true
    }, pause: {}, readField: {
        if let text = pending {
            reads += 1
            if reads == 3 { _ = deliver(text, to: view); pending = nil }
        }
        return TypingField(value: view.string, selection: view.selectedRange())
    }, readbackWait: {})
    #expect(ok && view.string == text && sent.joined() == text)
}

@MainActor @Test func aFieldThatShowsTheTextLateGetsASecondAndAStopEndsTheWait() {
    let view = textView()
    var due: CFTimeInterval?, sent = 0, stopped = false
    func typed(after delay: CFTimeInterval) -> (ok: Bool, seconds: CFTimeInterval) {
        let t = CACurrentMediaTime()
        let ok = type("late", allowed: { !stopped }, byKeyCode: false, sendUnicode: { _ in
            sent += 1
            due = CACurrentMediaTime() + delay
            return true
        }, pause: {}, readField: {
            if let d = due, CACurrentMediaTime() >= d { _ = deliver("late", to: view); due = nil }
            if sent == 2, CACurrentMediaTime() >= t + 0.2 { stopped = true }
            return TypingField(value: view.string, selection: view.selectedRange())
        })
        return (ok, CACurrentMediaTime() - t)
    }
    #expect(typed(after: 0.3).ok && sent == 1 && view.string == "late")
    let second = typed(after: 9)
    #expect(!second.ok && second.seconds < 0.6 && sent == 2 && view.string == "late", "\(second)")
}

@MainActor @Test func delayedSuffixArrivesBeforePartialChunkRecovery() {
    let view = textView()
    let text = "a delayed suffix"
    var suffix: String?, reads = 0, sent = 0
    let ok = type(text, allowed: { true }, byKeyCode: false, sendUnicode: {
        sent += 1
        _ = deliver(String($0.prefix(4)), to: view)
        suffix = String($0.dropFirst(4))
        return true
    }, pause: {}, readField: {
        if let text = suffix {
            reads += 1
            if reads == 5 { _ = deliver(text, to: view); suffix = nil }
        }
        return TypingField(value: view.string, selection: view.selectedRange())
    }, readbackWait: {})
    #expect(ok && sent == 1 && view.string == text)
}

@MainActor @Test func appKitUserEditStopsTypingWithoutRemovingOrRepeatingText() {
    let view = textView()
    let text = String(repeating: "a", count: 25)
    var sent = 0
    let ok = type(text, allowed: { true }, byKeyCode: false, sendUnicode: {
        sent += 1
        _ = deliver($0, to: view)
        view.insertText("USER", replacementRange: view.selectedRange())
        return true
    }, pause: {}, readField: { TypingField(value: view.string, selection: view.selectedRange()) }, readbackWait: {})
    #expect(!ok && sent == 1 && view.string == String(text.prefix(20)) + "USER")
}

@MainActor @Test func appKitNewlinesAndInputChecksKeepTheirOrder() {
    let view = textView()
    let text = "firsté🙂\nsecond"
    var checks = 0, completed = ""
    let ok = type(text, allowed: { checks += 1; return true }, byKeyCode: false, sendKey: { _, _ in
        view.insertText("\n", replacementRange: view.selectedRange())
    }, sendUnicode: { deliver($0, to: view) }, pause: {},
                  readField: { TypingField(value: view.string, selection: view.selectedRange()) }, completed: { completed += $0 })
    #expect(ok && checks == 3 && completed == text && view.string == text)
}

@MainActor @Test func appKitFieldEditorAcceptsUnicodeChunks() {
    let view = textView()
    view.isFieldEditor = true
    let text = "a field editor accepts é🙂 and e\u{301}"
    let ok = type(text, allowed: { true }, byKeyCode: false, sendUnicode: { deliver($0, to: view) }, pause: {},
                  readField: { TypingField(value: view.string, selection: view.selectedRange()) })
    #expect(ok && view.string == text)
}

@MainActor @Test func transientValueAndCaretMismatchIsNotRetyped() {
    let view = textView()
    let original = String(repeating: "z", count: 40)
    view.string = original
    view.setSelectedRange(NSRange(location: 0, length: 0))
    let text = "one transient snapshot"
    var sent = 0, stale = true
    let ok = type(text, allowed: { true }, byKeyCode: false, sendUnicode: {
        sent += 1
        return deliver($0, to: view)
    }, pause: {}, readField: {
        if sent == 1, stale {
            stale = false
            return TypingField(value: original, selection: view.selectedRange())
        }
        return TypingField(value: view.string, selection: view.selectedRange())
    }, readbackWait: {})
    #expect(ok && sent == 2 && view.string == text + original)
}

@Test(arguments: [("hh:mm:ss", "12:34:56"), ("hh:mm:ss", "123456"), ("(___) ___", "555123")]) func aFieldThatFillsItsPatternGetsTheWholeText(pattern: String, text: String) {
    var typed = "", sent = 0
    func field() -> TypingField {
        var left = typed[...], caret = 0
        let value = String(pattern.enumerated().map { i, c in
            guard c.isLetter || c == "_", let digit = left.popFirst() else { return c }
            caret = i + 1
            return digit
        })
        return TypingField(value: value, selection: NSRange(location: caret, length: 0))
    }
    let ok = type(text, allowed: { true }, byKeyCode: false, sendUnicode: { typed += $0.filter(\.isNumber); sent += 1; return true }, pause: {},
                  readField: { field() }, readbackWait: {})
    #expect(ok && sent == 1 && typed == text.filter(\.isNumber))
}
