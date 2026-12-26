import AppKit
import SwiftUI

/// What a key press in the composer does.
enum ComposerKey: Equatable { case submit, newline, escape }

/// Return submits, Shift+Return adds a line, Cmd+Return submits, Escape escapes; nil leaves the key to the text view.
func composerKey(keyCode: UInt16, modifiers: NSEvent.ModifierFlags) -> ComposerKey? {
    let mods = modifiers.intersection([.shift, .command, .option, .control])
    switch keyCode {
    case 36, 76: // Return, keypad Enter
        if mods == .shift || mods == .option { return .newline }
        return mods.isEmpty || mods == .command ? .submit : nil
    case 53: return mods.isEmpty ? .escape : nil
    default: return nil
    }
}

/// Plain-text editor with a fixed height that scrolls inside itself, so typing never resizes the window around it.
final class ComposerNSTextView: NSTextView {
    var onSubmit: () -> Void = {}
    var onEscape: (() -> Void)?
    var onFocus: (Bool) -> Void = { _ in }
    /// Focus asked for before the view was in a window.
    var focusPending = false

    override func keyDown(with event: NSEvent) {
        // While an input method composes (Japanese, Chinese), Return confirms the composition.
        if !hasMarkedText(), let key = composerKey(keyCode: event.keyCode, modifiers: event.modifierFlags), handle(key) { return }
        super.keyDown(with: event)
    }

    /// Edit shortcuts without relying on the menu bar, which belongs to another app while the island has focus.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        if !hasMarkedText(), let key = composerKey(keyCode: event.keyCode, modifiers: event.modifierFlags), key == .submit,
           event.modifierFlags.contains(.command) {
            return handle(key)
        }
        let mods = event.modifierFlags.intersection([.shift, .command, .option, .control])
        switch (event.charactersIgnoringModifiers?.lowercased(), mods) {
        case ("a", .command): selectAll(nil)
        case ("c", .command): copy(nil)
        case ("x", .command): cut(nil)
        case ("v", .command): pasteAsPlainText(nil)
        case ("z", .command): undoManager?.undo()
        case ("z", [.command, .shift]): undoManager?.redo()
        default: return super.performKeyEquivalent(with: event)
        }
        return true
    }

    @discardableResult func handle(_ key: ComposerKey) -> Bool {
        switch key {
        case .submit: onSubmit()
        case .newline: insertNewlineIgnoringFieldEditor(nil)
        case .escape:
            guard let onEscape else { return false }
            onEscape()
        }
        return true
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { onFocus(true) }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { onFocus(false) }
        return ok
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if focusPending, let window {
            focusPending = false
            window.makeFirstResponder(self)
        }
    }
}

struct ComposerTextView: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var font: NSFont = .systemFont(ofSize: NSFont.systemFontSize)
    /// Changing it moves keyboard focus to the editor.
    var focus = 0
    var onSubmit: () -> Void
    var onEscape: (() -> Void)?
    var onFocus: (Bool) -> Void = { _ in }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ComposerTextView
        var focus: Int?
        init(_ parent: ComposerTextView) { self.parent = parent }

        func textDidChange(_ note: Notification) {
            guard let tv = note.object as? NSTextView else { return }
            parent.text = tv.string
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        let tv = ComposerNSTextView()
        tv.delegate = context.coordinator
        tv.isRichText = false
        tv.importsGraphics = false
        tv.allowsUndo = true
        tv.drawsBackground = false
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.textContainerInset = .zero
        tv.textContainer?.lineFragmentPadding = 0
        tv.textContainer?.widthTracksTextView = true
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        tv.setAccessibilityLabel(placeholder)
        scroll.documentView = tv
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let tv = scroll.documentView as? ComposerNSTextView else { return }
        (tv.onSubmit, tv.onEscape, tv.onFocus) = (onSubmit, onEscape, onFocus)
        if tv.font != font { tv.font = font }
        tv.textColor = .labelColor
        tv.insertionPointColor = .labelColor
        if tv.string != text { tv.string = text }
        if context.coordinator.focus != focus {
            context.coordinator.focus = focus
            if let window = tv.window { window.makeFirstResponder(tv) } else { tv.focusPending = true }
        }
    }
}

/// The editor with its placeholder.
struct ComposerField: View {
    @Binding var text: String
    var placeholder: String
    var font: NSFont = .systemFont(ofSize: NSFont.systemFontSize)
    var height: CGFloat
    var focus = 0
    var onSubmit: () -> Void
    var onEscape: (() -> Void)?
    var onFocus: (Bool) -> Void = { _ in }

    var body: some View {
        ZStack(alignment: .topLeading) {
            ComposerTextView(text: $text, placeholder: placeholder, font: font, focus: focus,
                             onSubmit: onSubmit, onEscape: onEscape, onFocus: onFocus)
            if text.isEmpty {
                Text(placeholder)
                    .font(Font(font))
                    .opacity(0.7)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .frame(maxWidth: .infinity, minHeight: height, maxHeight: height, alignment: .topLeading)
    }
}
