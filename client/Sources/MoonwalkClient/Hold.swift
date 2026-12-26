import AppKit
import CoreGraphics
import QuartzCore
import Synchronization

/// Keys, or a mouse button at a point, that stay down for `ms`.
public struct Hold: Equatable, Sendable {
    static let longest = 10_000
    var keys: [CGKeyCode] = []
    var flags: CGEventFlags = []
    var point: CGPoint?
    var button = MouseButton.left
    var ms: Int

    /// The key that repeats is a letter, not a shortcut.
    var letter: Bool {
        guard flags.isDisjoint(with: [.maskCommand, .maskControl]), let k = keys.last, let name = keyNames[Int(k)] else { return false }
        return name.count == 1 && name.first!.isLetter
    }
}

/// The keys and mouse buttons that are down now. They can be released from any thread.
final class HeldInput: @unchecked Sendable {
    /// The modifiers that are really down, which later keys and clicks carry as with a keyboard.
    static let modifiers = Mutex<CGEventFlags>([])

    private struct Down {
        var hold: Hold, end: CFTimeInterval
        /// A page holds it, not a plan.
        var page: Bool
        var nextRepeat: CFTimeInterval
        /// Another key went down after it, so it does not repeat any more.
        var ended = false
    }

    private let downs = Mutex<[Down]>([])
    private let closed = Atomic(false)
    /// Test hook for the events.
    var sent: (@Sendable (CGEvent) -> Void)?
    /// The user's keyboard settings.
    var repeatDelay = NSEvent.keyRepeatDelay, repeatInterval = NSEvent.keyRepeatInterval

    var active: Bool { downs.withLock { !$0.isEmpty } }
    func holds(page: Bool) -> Bool { downs.withLock { $0.contains { $0.page == page } } }

    /// Whether `d` holds a key or button that `action` presses.
    private static func same(_ action: Action, _ d: Down) -> Bool {
        switch action {
        case .key(let code, _): d.hold.keys.contains(code)
        case .hold(let h): d.hold.keys.contains(where: h.keys.contains) || d.hold.point != nil && h.point != nil && d.hold.button == h.button
        case .click(_, let button, _): d.hold.point != nil && d.hold.button == button
        case .drag, .drawPath, .dropFiles: d.hold.point != nil
        default: false
        }
    }

    /// Whether a plan holds a key or button that `action` presses.
    func planHolds(_ action: Action) -> Bool { downs.withLock { $0.contains { !$0.page && Self.same(action, $0) } } }
    var flags: CGEventFlags { downs.withLock { Self.flags($0) } }

    private static func flags(_ all: [Down]) -> CGEventFlags { all.reduce(into: []) { $0.formUnion($1.hold.flags) } }

    /// Presses what `hold` names. False when `allowed` says no, which is asked while nothing can be released.
    func begin(_ hold: Hold, page: Bool = false, allowed: () -> Bool = { true }) -> Bool {
        downs.withLock { all in
            guard allowed(), !closed.load(ordering: .sequentiallyConsistent) else { return false }
            lift(&all) { Self.same(.hold(hold), $0) }
            stopRepeat(&all)
            var flags = Self.flags(all)
            for m in modifierKeys(hold.flags.subtracting(flags)) {
                flags.insert(m.mask)
                send(keyEvent(m.code, true, flags, modifier: true))
            }
            for k in hold.keys { send(keyEvent(k, true, flags)) }
            if let p = hold.point {
                send(mouseEvent(.mouseMoved, p, flags: flags))
                send(mouseEvent(hold.button.events.down, p, hold.button.events.button, flags: flags))
            }
            let now = CACurrentMediaTime()
            all.append(Down(hold: hold, end: now + Double(hold.ms) / 1000, page: page, nextRepeat: hold.keys.isEmpty || hold.letter ? .infinity : now + repeatDelay))
            note(all)
            return true
        }
    }

    /// Releases what is over at `now` and repeats the last key pressed. Returns when to call it next, nil when nothing
    /// is down.
    func advance(to now: CFTimeInterval) -> CFTimeInterval? {
        downs.withLock { all in
            lift(&all) { $0.end <= now }
            for i in all.indices where all[i].nextRepeat <= now {
                send(keyEvent(all[i].hold.keys.last!, true, Self.flags(all), again: true))
                all[i].nextRepeat = max(all[i].nextRepeat + repeatInterval, now)
            }
            return all.map { min($0.end, $0.nextRepeat) }.min()
        }
    }

    /// Moves the pointer with the button that is down, which starts its longest time again, unless a page moves what a plan
    /// holds. False when none is down. Without `p` it stays in its place and only the movement `by` is sent.
    func drag(to p: CGPoint?, by: CGPoint = .zero, page: Bool = false) -> Bool {
        downs.withLock { all in
            guard let i = all.firstIndex(where: { $0.hold.point != nil }) else { return false }
            let p = p ?? all[i].hold.point!
            for j in all.indices where all[j].hold.point != nil {
                all[j].hold.point = p
                if all[j].page || !page { all[j].end = CACurrentMediaTime() + Double(all[j].hold.ms) / 1000 }
            }
            let b = all[i].hold.button
            send(mouseEvent(b == .left ? .leftMouseDragged : b == .right ? .rightMouseDragged : .otherMouseDragged, p, b.events.button, delta: by, flags: Self.flags(all)))
            return true
        }
    }

    /// Sends the movement `by` with the pointer staying at `p`, or where the button that is down is.
    func turn(by: CGPoint, at p: CGPoint, page: Bool = false) {
        if !drag(to: nil, by: by, page: page) { send(mouseEvent(.mouseMoved, p, delta: by, flags: flags)) }
    }

    func releaseButton(page: Bool) { downs.withLock { lift(&$0) { $0.page == page && $0.hold.point != nil } } }

    func release(page: Bool) { downs.withLock { lift(&$0) { $0.page == page } } }

    func release() { downs.withLock { lift(&$0) { _ in true } } }

    /// Releases everything and presses nothing from now on.
    func close() {
        closed.store(true, ordering: .sequentiallyConsistent)
        release()
    }

    /// Before another key or click: that ends the repeat, as on a keyboard, and a hold of the same key or button.
    func makeWay(for action: Action) {
        downs.withLock { all in
            lift(&all) { Self.same(action, $0) }
            if case .key = action { stopRepeat(&all) }
        }
    }

    /// The user let go of a key or button that is held here too, so the app saw it go up: presses it again.
    func pressAgain(_ input: LocalInput) {
        guard let control = input.control else { return }
        downs.withLock { all in
            let flags = Self.flags(all)
            for d in all {
                if let p = d.hold.point, input.release, control == 1000 + Int64(d.hold.button.events.button.rawValue) {
                    send(mouseEvent(d.hold.button.events.down, p, d.hold.button.events.button, flags: flags))
                } else if input.release, d.hold.keys.contains(where: { Int64($0) == control }) {
                    send(keyEvent(CGKeyCode(control), true, flags))
                }
            }
            if let mask = modifierMask(control), let m = modifierKeys(flags.intersection(mask)).first {
                send(keyEvent(m.code, true, flags, modifier: true))
            }
        }
    }

    private func lift(_ all: inout [Down], where over: (Down) -> Bool) {
        for d in all.reversed() where over(d) {
            var flags = Self.flags(all)
            for k in d.hold.keys.reversed() { send(keyEvent(k, false, flags)) }
            if let p = d.hold.point { send(mouseEvent(d.hold.button.events.up, p, d.hold.button.events.button, flags: flags)) }
            all.removeAll { $0.hold == d.hold && $0.end == d.end }
            for m in modifierKeys(flags.subtracting(Self.flags(all))).reversed() {
                flags.remove(m.mask)
                send(keyEvent(m.code, false, flags, modifier: true))
            }
        }
        note(all)
    }

    /// Starts the repeats of a letter, unless something else went down after it, also when that is up again.
    func startRepeat(_ hold: Hold, since pressed: CFTimeInterval) {
        downs.withLock { all in
            if let i = all.indices.last, all[i].hold == hold, !all[i].ended { all[i].nextRepeat = pressed + repeatDelay }
        }
    }

    private func stopRepeat(_ all: inout [Down]) {
        for i in all.indices { (all[i].nextRepeat, all[i].ended) = (.infinity, true) }
    }

    private func send(_ e: CGEvent?) {
        guard let e else { return }
        if let sent { sent(e) } else { post(e) }
    }

    private func note(_ all: [Down]) {
        if sent == nil { Self.modifiers.withLock { $0 = Self.flags(all) } }
    }
}

extension Session {
    /// Moves by a distance in pieces a mouse could send, on `execQ`. False when it was stopped.
    func turn(_ dx: Int, _ dy: Int, _ token: Int, page: Bool) -> Bool {
        guard let p = pointerLocation() else { return false }
        let n = (max(abs(dx), abs(dy)) + 39) / 40, start = CACurrentMediaTime()
        for i in 0..<n {
            sleep(until: start + Double(i) * 0.008)
            guard liveRun.load(ordering: .acquiring) == token || q.sync(execute: { runs(page ? planRuns : token) }) else { return false }
            held.turn(by: CGPoint(x: dx * (i + 1) / n - dx * i / n, y: dy * (i + 1) / n - dy * i / n), at: p, page: page)
        }
        return true
    }

    /// Presses what `hold` names, on `execQ`. Steps with a time and `when` steps go on during it, all others after it.
    /// `page`: the `pageRuns` in which a page asked for it.
    func press(_ hold: Hold, _ token: Int, page: Int?, done: @escaping @Sendable (Outcome) -> Void) {
        // A command without a plan has no `liveRun`. The question is not asked inside `begin`: `q` may be releasing then.
        let alone = page == nil && liveRun.load(ordering: .acquiring) != token && q.sync { plan == nil && runs(token) }
        let front = heldFront()
        let ours = hold.point.flatMap { p in perform != nil ? nil : DispatchQueue.main.sync { MainActor.assumeIsolated { letClicksThrough([p]) } } }
        if ours?.waits == true { usleep(20_000) }
        let down = held.begin(hold, page: page != nil) { page.map { $0 == pageRuns.load(ordering: .sequentiallyConsistent) } ?? (alone || liveRun.load(ordering: .acquiring) == token) }
        if down, hold.letter {
            // In a text field the first repeat opens the menu of accents. The app can be slow to say what has the focus.
            let pressed = CACurrentMediaTime()
            DispatchQueue.global(qos: .userInitiated).async { if !self.textFocused() { self.held.startRepeat(hold, since: pressed) } }
        }
        q.async {
            if let restore = ours?.restore {
                self.whenReleased(page: page != nil) { _ in DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { MainActor.assumeIsolated { restore() } } }
            }
            if down, self.plan == nil, page != nil || self.runs(token) {
                self.whenReleased(page: page != nil) { why in done(why.map(Outcome.failed) ?? .ok(delivery: "foreground")) }
            } else {
                done(down ? .ok(delivery: "foreground") : .nack(reason: "user_takeover", detail: nil))
            }
            // A press can bring the app it lands in to the front.
            self.followHold(token, page: page != nil, front: front, mayChange: hold.point != nil)
        }
    }

    /// What a page holds outlives the plan beside it.
    private func followHold(_ token: Int, page: Bool, front: pid_t, mayChange: Bool) {
        var (front, mayChange) = (front, mayChange), why: String?
        let token = page ? planRuns : token
        if !runs(token) { held.release(page: page) }
        let now = CACurrentMediaTime(), pid = held.holds(page: page) ? heldFront() : front
        if pid != front, !mayChange {
            held.release(page: page)
            why = "another app came to the front, so the held keys were released"
            log(why!)
            if !page, let p = plan, p.run == token, p.next > 0 {
                nack(p.steps[p.next - 1].command.id, "window_changed", why)
                plan = nil
                planRuns += 1
            }
        } else if pid != front { (front, mayChange) = (pid, false) }
        if let next = held.advance(to: now), held.holds(page: page) {
            return wake(at: min(next, now + 0.05), token) { [front, mayChange] in self.followHold(token, page: page, front: front, mayChange: mayChange) }
        }
        let waiters = releaseWaiters.filter { $0.page == page }
        guard !waiters.isEmpty else { return }
        if !page {
            actedAt = now
            plan?.actedAt = now
        }
        releaseWaiters.removeAll { $0.page == page }
        waiters.forEach { $0.body(why) }
    }

    /// Calls `body` on `q` once a page, or a plan, holds nothing any more, with the reason when that was too soon.
    func whenReleased(page: Bool = false, _ body: @escaping @Sendable (String?) -> Void) { releaseWaiters.append((page, body)) }

    /// Releases what the page holds, from any thread. Its steps that are still under way press nothing any more.
    func releasePage(all: Bool = true) {
        pageRuns.add(1, ordering: .sequentiallyConsistent)
        if all { held.release(page: true) } else { held.releaseButton(page: true) }
    }

    /// Whether a plan does more than wait, look or hold keys or a button.
    var planActs: Bool {
        guard let p = plan, let step = p.running ?? p.following, !noInputActions.contains(step.command.action) else { return false }
        return !(p.next > 0 && step.command.hold_ms != nil && p.actedAt >= p.startedAt && held.holds(page: false))
    }
}
