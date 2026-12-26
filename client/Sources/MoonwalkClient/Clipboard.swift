import AppKit
import Synchronization

/// Puts moonwalk's text on the clipboard and gives the user's content back afterwards.
final class Clipboard: @unchecked Sendable {
    typealias Item = [(type: NSPasteboard.PasteboardType, data: Data)]
    static let general = Clipboard(.general)
    /// Clipboard history apps leave out content marked with this (nspasteboard.org).
    static let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")

    private let board: NSPasteboard
    /// How long the front app has to take the text, and how long a step that needs the user's content waits for that.
    private let after: Double, atLeast: Double
    /// How long reading the user's content may hold up a step, and how long when none of it is there by then.
    private let readFor: Double, atMost: Double
    /// moonwalk's text is on the clipboard while its change count is `count`. `user`: what was there before, nil when
    /// it could not be read.
    private let ours = Mutex<(count: Int, user: [Item]?, at: ContinuousClock.Instant)?>(nil)

    init(_ board: NSPasteboard, after: Double = 2, atLeast: Double = 1, readFor: Double = 0.1, atMost: Double = 1) {
        (self.board, self.after, self.atLeast, self.readFor, self.atMost) = (board, after, atLeast, readFor, atMost)
    }

    /// Puts `text` on the clipboard. After an earlier `put` it keeps what the user had before that one.
    func put(_ text: String) -> Bool {
        ours.withLock { ours in
            let user = ours.flatMap { $0.count == board.changeCount ? $0 : nil }.map(\.user) ?? read()
            let item = NSPasteboardItem()
            item.setString(text, forType: .string)
            item.setString("", forType: Self.transient)
            board.clearContents()
            guard board.writeObjects([item]) else { ours = nil; return false }
            ours = (board.changeCount, user, .now)
            return true
        }
    }

    /// Gives the user's content back in a while, without holding up the step.
    func restoreLater() {
        guard let count = ours.withLock({ $0?.count }) else { return }
        DispatchQueue.global().asyncAfter(deadline: .now() + after) { self.restore(count) }
    }

    /// Before a step that reads or writes the clipboard: gives the user's content back now, once the text had `atLeast`.
    func settle() {
        guard let at = ours.withLock({ $0?.at }) else { return }
        let left = .seconds(atLeast) - at.duration(to: .now)
        if left > .zero { usleep(useconds_t(left / .microseconds(1))) }
        restore()
    }

    /// Gives the user's content back, unless someone wrote to the clipboard since. `count`: only for that text.
    func restore(_ count: Int? = nil) {
        ours.withLock { ours in
            guard let text = ours, count == nil || count == text.count else { return }
            guard board.changeCount == text.count else { return ours = nil }
            guard let user = text.user else { return }
            ours = nil
            board.clearContents()
            guard !user.isEmpty else { return }
            board.writeObjects(user.map { types in
                let item = NSPasteboardItem()
                for t in types { item.setData(t.data, forType: t.type) }
                return item
            })
        }
    }

    /// Every item with its types, nil when an item could not be read in time or macOS would ask the user first. Another
    /// app may have to make the data only now, so text and files come first and slow types of an item are left out.
    private func read() -> [Item]? {
        guard board.accessBehavior == .alwaysAllow else { return nil }
        let found = Found(), done = DispatchSemaphore(value: 0)
        Thread.detachNewThread { [self] in
            let items = board.pasteboardItems ?? []
            found.items.withLock { $0 = (items.map(\.types), items.map { _ in [:] }) }
            let quick: Set<NSPasteboard.PasteboardType> = [.string, .fileURL, .URL]
            for first in [true, false] {
                for (i, item) in items.enumerated() {
                    for type in item.types where quick.contains(type) == first {
                        if let data = item.data(forType: type) { found.items.withLock { $0!.data[i][type] = data } }
                    }
                }
            }
            done.signal()
        }
        let start = DispatchTime.now()
        var all = done.wait(timeout: start + readFor) == .success
        // An item without any data could not be given back.
        let lost = { found.items.withLock { $0?.data.contains(where: \.isEmpty) ?? true } }
        if !all, lost() { all = done.wait(timeout: start + atMost) == .success }
        if !all { log("clipboard: not all of it could be read in time") }
        guard let (types, data) = found.items.withLock({ $0 }), all || !lost() else { return nil }
        return zip(types, data).map { types, data in types.compactMap { t in data[t].map { (t, $0) } } }.filter { !$0.isEmpty }
    }

    private final class Found: Sendable {
        let items = Mutex<(types: [[NSPasteboard.PasteboardType]], data: [[NSPasteboard.PasteboardType: Data]])?>(nil)
    }
}
