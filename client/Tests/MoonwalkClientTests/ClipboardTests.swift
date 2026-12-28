import AppKit
import Synchronization
import Testing
@testable import MoonwalkClient

/// A clipboard of the test's own: these tests never touch the user's.
private func privateBoard(_ items: [[NSPasteboard.PasteboardType: String]]) -> NSPasteboard {
    let b = NSPasteboard(name: .init("moonwalk-test-\(UUID())"))
    b.clearContents()
    b.writeObjects(items.map { types in
        let item = NSPasteboardItem()
        for (type, text) in types { item.setString(text, forType: type) }
        return item
    })
    return b
}

private func content(_ b: NSPasteboard) -> [[NSPasteboard.PasteboardType: String]] {
    (b.pasteboardItems ?? []).map { i in Dictionary(uniqueKeysWithValues: i.types.map { ($0, i.string(forType: $0) ?? "") }) }
}

private func soon(_ done: () -> Bool) -> Bool {
    for _ in 0..<250 where !done() { usleep(20_000) }
    return done()
}

private let users: [[NSPasteboard.PasteboardType: String]] = [[.string: "one", .html: "<b>one</b>", .init("com.example.own"): "x"], [.fileURL: "file:///tmp/a.txt"]]

/// Promises a type and is slow to make it.
private final class SlowOwner: NSObject, NSPasteboardItemDataProvider {
    func pasteboard(_ b: NSPasteboard?, item: NSPasteboardItem, provideDataForType t: NSPasteboard.PasteboardType) {
        Thread.sleep(forTimeInterval: 0.6)
        item.setString("late", forType: t)
    }
}

/// A queue of their own: these tests block their thread, and other tests need the shared threads in time.
@globalActor actor OwnQueue {
    static let shared = OwnQueue()
    private let queue = DispatchSerialQueue(label: "clipboard tests")
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }
}

@OwnQueue @Suite(.serialized) struct ClipboardTests {
    @Test func aPasteGivesTheClipboardBackWithEveryItemAndType() {
        let b = privateBoard(users), c = Clipboard(b, after: 0.4)
        var pasted: String?, types: [NSPasteboard.PasteboardType] = []
        let start = ContinuousClock.now
        #expect(paste("ours", clipboard: c) { pasted = b.string(forType: .string); types = b.types ?? [] } == .ok("pasted 4 chars"))
        #expect(pasted == "ours" && types.contains(Clipboard.transient))
        #expect(b.string(forType: .string) == "ours", "the step ends before the text is taken away")
        #expect(start.duration(to: .now) < .milliseconds(350))
        #expect(soon { content(b) == users })
    }

    @Test func aPasteEndsWhenTheFieldShowsTheText() {
        let c = Clipboard(privateBoard(users), after: 0.4)
        var reads = 0
        _ = paste("ours", clipboard: c, press: {}, shown: { reads += 1; return reads > 2 ? "all ours" : "all" }, within: 5)
        #expect(reads == 3)
        reads = 0
        // The text was in the field before, so seeing it proves nothing.
        _ = paste("ours", clipboard: c, press: {}, shown: { reads += 1; return "ours" }, within: 0.5)
        #expect(reads > 3, "it waited the whole time")
    }

    @Test func aPasteStoppedBeforeTheKeyPressesNothing() {
        let b = privateBoard(users), c = Clipboard(b, after: 0.2)
        var pressed = false
        #expect(paste("ours", clipboard: c, press: { pressed = true }, stopped: { true }) == .failed("the paste was stopped"))
        #expect(!pressed && soon { content(b) == users })
    }

    @Test func twoPastesGiveTheFirstContentBack() {
        let b = privateBoard(users), c = Clipboard(b, after: 0.4)
        _ = paste("first", clipboard: c) {}
        usleep(150_000)
        _ = paste("second", clipboard: c) {}
        usleep(200_000)  // the first paste's time is over, the second's is not
        #expect(b.string(forType: .string) == "second")
        #expect(soon { content(b) == users })
    }

    @Test func whatSomeoneCopiedSinceStays() {
        let b = privateBoard(users), c = Clipboard(b, after: 0.2)
        _ = paste("ours", clipboard: c) {}
        b.clearContents()
        b.setString("newer", forType: .string)
        usleep(400_000)
        #expect(content(b) == [[.string: "newer"]])
        // The next paste keeps the newer content.
        _ = paste("ours", clipboard: c) {}
        #expect(soon { content(b) == [[.string: "newer"]] })
    }

    @Test func aStepThatUsesTheClipboardFindsTheUsersContent() {
        let b = privateBoard(users), c = Clipboard(b, after: 60)
        c.settle()
        #expect(content(b) == users)
        // A page that is busy takes the text late.
        let late = DispatchSemaphore(value: 0), taken = Mutex<String?>(nil)
        _ = paste("ours", clipboard: c) {
            Thread.detachNewThread {
                usleep(500_000)
                taken.withLock { $0 = b.string(forType: .string) }
                late.signal()
            }
        }
        c.settle()
        late.wait()
        #expect(taken.withLock { $0 } == "ours")
        #expect(content(b) == users)
        let count = b.changeCount
        c.settle()
        c.restore()
        #expect(b.changeCount == count)

        let v = CGKeyCode(keyCodes["v"]!)
        for a in [Action.shortcut(.copy), .shortcut(.paste), .key(v, .maskCommand), .key(v, [.maskCommand, .maskShift]), .key(v, .maskControl)] { #expect(a.usesClipboard) }
        for a in [Action.shortcut(.save), .key(v, []), .key(CGKeyCode(keyCodes["a"]!), .maskCommand), .clipboardPaste("x"), .type("v")] { #expect(!a.usesClipboard) }
    }

    @Test func anEmptyClipboardIsEmptyAgain() {
        let b = privateBoard([]), c = Clipboard(b, after: 60, atLeast: 0)
        _ = paste("ours", clipboard: c) {}
        c.settle()
        #expect(content(b).isEmpty)
    }

    @Test func aSlowPromiseHoldsUpTheStepOnlyWhenAllWouldBeLost() {
        typealias Items = [[NSPasteboard.PasteboardType: String]]
        let cases: [(ready: Items.Element, atMost: Double, back: Items, step: ClosedRange<Double>)] = [
            ([.string: "one"], 1, [[.string: "one"]], 0...0.45),
            ([:], 1, [[.pdf: "late"]], 0.6...1),
            ([:], 0.3, [[.string: "ours", Clipboard.transient: ""]], 0.3...0.59),  // given up: our text stays
        ]
        for (ready, atMost, back, step) in cases {
            let b = privateBoard([]), c = Clipboard(b, after: 60, atLeast: 0, atMost: atMost), owner = SlowOwner(), item = NSPasteboardItem()
            item.setDataProvider(owner, forTypes: [.pdf])
            for (type, text) in ready { item.setString(text, forType: type) }
            b.writeObjects([item])
            let start = ContinuousClock.now
            _ = paste("ours", clipboard: c) {}
            let took = start.duration(to: .now) / .seconds(1)
            #expect(step.contains(took), "\(took) s")
            c.settle()
            #expect(content(b) == back)
            withExtendedLifetime(owner) {}
        }
    }
}
