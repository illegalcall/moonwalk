import AppKit

/// Right Option as a talk key: holding it talks until it is released, and two quick taps toggle hands-free listening.
/// A press with another modifier, or with a key or click during it, is a shortcut and does neither.
struct HoldToTalk {
    enum Output: Equatable { case pttStart, pttEnd, handsFreeToggle }

    /// Holding longer than this starts talking; a shorter press is a tap.
    static let holdMs = 180.0
    /// Longest gap between the first tap's release and the second tap's press.
    static let doubleTapMs = 350.0

    private var downAt: Double?
    private var talking = false
    private var spoiled = false
    private var lastTapUp: Double?

    /// Right Option went down or up at `t` ms. `otherModifiers`: another modifier is held with it.
    mutating func option(down: Bool, at t: Double, otherModifiers: Bool) -> [Output] {
        if down {
            (downAt, talking, spoiled) = (t, false, otherModifiers)
            return []
        }
        guard let d = downAt else { return [] }
        downAt = nil
        if talking { return [.pttEnd] }
        guard !spoiled, t - d < Self.holdMs else { return [] }
        if let up = lastTapUp, d - up <= Self.doubleTapMs {
            lastTapUp = nil
            return [.handsFreeToggle]
        }
        lastTapUp = t
        return []
    }

    /// A key, another modifier or a mouse button went down: while Right Option is held this is a shortcut.
    mutating func otherInput() -> [Output] {
        lastTapUp = nil
        guard downAt != nil else { return [] }
        spoiled = true
        if talking {
            talking = false
            return [.pttEnd]
        }
        return []
    }

    /// Called `holdMs` after a press; starts talking if the key is still held alone.
    mutating func tick(at t: Double) -> [Output] {
        guard let d = downAt, !talking, !spoiled, t - d >= Self.holdMs else { return [] }
        talking = true
        return [.pttStart]
    }
}

/// Feeds Right Option and other input from every app to `HoldToTalk` and reports its outputs on the main thread.
@MainActor final class HoldToTalkMonitor {
    var onOutput: ((HoldToTalk.Output) -> Void)?
    private var machine = HoldToTalk()
    private var monitors: [Any] = []

    func start() {
        let mask: NSEvent.EventTypeMask = [.flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        let handle: (NSEvent) -> Void = { [weak self] e in MainActor.assumeIsolated { self?.handle(e) } }
        if let g = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: handle) { monitors.append(g) }
        if let l = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { handle($0); return $0 }) { monitors.append(l) }
    }

    private func handle(_ e: NSEvent) {
        // Keys this app posts for the agent are not the user's.
        if e.cgEvent?.getIntegerValueField(.eventSourceUserData) == postedMarker { return }
        let t = e.timestamp * 1000
        if e.type == .flagsChanged, e.keyCode == 61 {
            let down = e.modifierFlags.rawValue & 0x40 != 0  // NX_DEVICERALTKEYMASK: the right Option key
            let others = !e.modifierFlags.intersection([.command, .shift, .control, .function]).isEmpty
                || e.modifierFlags.rawValue & 0x20 != 0  // left Option too
            emit(machine.option(down: down, at: t, otherModifiers: others))
            if down {
                DispatchQueue.main.asyncAfter(deadline: .now() + HoldToTalk.holdMs / 1000 + 0.005) { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        self.emit(self.machine.tick(at: ProcessInfo.processInfo.systemUptime * 1000))
                    }
                }
            }
        } else {
            emit(machine.otherInput())
        }
    }

    private func emit(_ outputs: [HoldToTalk.Output]) {
        for o in outputs { onOutput?(o) }
    }
}

struct TalkControlKeys: Sendable {
    private var enabled = false
    private var code: CGKeyCode?
    private var required: CGEventFlags = []

    init() {}
    init(hotkey: String?) {
        enabled = true
        if let hotkey, let parsed = parseHotkey(hotkey) {
            code = CGKeyCode(parsed.code)
            for name in carbonModifiers(Int(parsed.modifiers)) {
                switch name {
                case "ctrl": required.insert(.maskControl)
                case "alt": required.insert(.maskAlternate)
                case "shift": required.insert(.maskShift)
                case "cmd": required.insert(.maskCommand)
                default: break
                }
            }
        }
    }

    func ignores(type: CGEventType, code: CGKeyCode, flags: CGEventFlags) -> Bool {
        guard enabled else { return false }
        let modifiers = flags.intersection([.maskControl, .maskAlternate, .maskShift, .maskCommand, .maskSecondaryFn])
        if type == .flagsChanged, code == 61, modifiers.subtracting(.maskAlternate).isEmpty,
           flags.rawValue & 0x20 == 0 { return true }
        if type == .keyDown { return code == self.code && modifiers == required }
        if type == .keyUp { return code == self.code }
        guard type == .flagsChanged, modifiers.subtracting(required).isEmpty else { return false }
        let modifier: CGEventFlags
        switch code {
        case 59, 62: modifier = .maskControl
        case 58, 61: modifier = .maskAlternate
        case 56, 60: modifier = .maskShift
        case 54, 55: modifier = .maskCommand
        default: return false
        }
        return required.contains(modifier)
    }
}
