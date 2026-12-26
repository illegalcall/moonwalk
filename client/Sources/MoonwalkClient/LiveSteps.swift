import CoreGraphics
import Foundation

/// Checks each step that a page asks for, before the session applies the refusals it has for every step.
struct LiveSteps {
    enum Verdict: Equatable {
        case run(Command)
        case release
        case refused(String)
    }
    static let kinds: Set<String> = ["click", "move", "scroll", "drag", "press"]
    /// Steps a second: of the pointer and the wheel, of keys, and of everything else.
    static let smooth = 120, keys = 100, others = 60

    let allowed: Set<String>
    /// The page's width and height, and the part of the screen it covers.
    let page: CGSize, screen: CGRect
    private var smoothAt: [Double] = [], keysAt: [Double] = [], othersAt: [Double] = [], count = 0
    private var userUntil = 0.0
    /// Hands and followed things in view, with when each was last seen.
    private var seen: [String: Double] = [:]
    /// What was in view when the button went down; nil while it is up.
    private var gripped: Set<String>?
    private var lost = false
    static let gap = 0.25

    var holding: Bool { gripped != nil }

    init(_ names: [String], page: CGSize, screen: CGRect) {
        allowed = Set(names.compactMap(Self.name))
        (self.page, self.screen) = (page, screen)
    }

    /// `click`, or `key:cmd+z` with its keys in one order. Nil for what no page may do.
    static func name(_ s: String) -> String? {
        guard s.hasPrefix("key:") else { return kinds.contains(s) ? s : nil }
        return key(s.dropFirst(4).split(separator: "+").map(String.init))
    }

    private static func key(_ keys: [String]) -> String? {
        keys.isEmpty ? nil : "key:" + keys.map { $0.lowercased() }.sorted().joined(separator: "+")
    }

    /// Keys named one by one may go down together, but cmd, ctrl, option and fn only as they were named.
    private func together(_ keys: [String]) -> Bool {
        keys.allSatisfy { k in
            Self.key([k]).map(allowed.contains) == true && modifierFlags[k.lowercased()].map { $0 == .maskShift } ?? true
        }
    }

    mutating func check(_ step: [String: Any], at now: Double) -> Verdict {
        guard let action = step["action"] as? String else { return .refused("a step without an action") }
        if action == "release" {
            guard holding else { return .refused("nothing is held") }
            gripped = nil
            return .release
        }
        // Pages write ["left", "up"], "left" or "left+up".
        let keys = (step["keys"] as? [String] ?? [step["keys"] as? String ?? ""]).flatMap { $0.split(separator: "+").map(String.init) }
        guard let name = action == "key" ? Self.key(keys) : action, allowed.contains(name) || action == "key" && together(keys) else {
            return .refused("\(action == "key" ? "key:" + keys.joined(separator: "+") : String(action.prefix(20))) was not named in steps")
        }
        guard now >= userUntil else { return .refused("the user uses the mouse or keyboard") }
        guard !lost else { return .refused("what held the button is out of view") }
        func number(_ key: String) -> Double? { (step[key] as? Double).flatMap { $0.isFinite ? $0 : nil } }
        func x(_ key: String) -> Double? { number(key).map { screen.minX + $0 * screen.width / page.width } }
        func y(_ key: String) -> Double? { number(key).map { screen.minY + $0 * screen.height / page.height } }
        let turns = action == "move" && step["x"] == nil && step["y"] == nil
        if action != "key", !turns {
            guard let x = x("x"), let y = y("y"), screen.contains(CGPoint(x: x, y: y)) else { return .refused("\(action) needs x and y on the page") }
        }
        func full(_ times: inout [Double], _ most: Int) -> Bool {
            times.removeAll { now - $0 >= 1 }
            guard times.count < most else { return true }
            times.append(now)
            return false
        }
        let (isFull, most) = switch action {
        case "move", "scroll": (full(&smoothAt, Self.smooth), Self.smooth)
        case "key": (full(&keysAt, Self.keys), Self.keys)
        default: (full(&othersAt, Self.others), Self.others)
        }
        guard !isFull else { return .refused("more than \(most) steps a second") }
        count += 1
        var c = Command(id: "live\(count)", action: action == "press" ? "click" : action)
        if action == "key" {
            (c.keys, c.hold_ms) = (keys, number("hold_ms").map { Int(min(max($0, 0), Double(Hold.longest))) })
        } else {
            (c.x, c.y, c.button) = (x("x"), y("y"), step["button"] as? String)
        }
        switch action {
        case "press":
            c.hold_ms = Hold.longest
            gripped = Set(seen.keys)
        case "click": c.count = number("count").map { Int(min(max($0, 1), 3)) }
        case "scroll": (c.dx, c.dy) = (number("dx") ?? 0, number("dy") ?? 0)
        case "drag": (c.to_x, c.to_y) = (x("to_x"), y("to_y"))
        case "move" where turns:
            (c.dx, c.dy) = (number("dx").map { $0 * screen.width / page.width }, number("dy").map { $0 * screen.height / page.height })
        default: break
        }
        return .run(c)
    }

    /// The hands or followed things of input `kind` that are in view now.
    mutating func see(_ kind: String, _ ids: [Int], at now: Double) {
        for id in ids { seen["\(kind)\(id)"] = now }
        if lost, !ids.isEmpty { lost = false }
    }

    /// Something the page held on to is out of view. True when a button that is down must go up now.
    mutating func lostGrip(at now: Double) -> Bool {
        let gone = seen.filter { now - $0.value > Self.gap }.map(\.key)
        gone.forEach { seen[$0] = nil }
        guard let gripped, !gripped.isDisjoint(with: gone) else { return false }
        (self.gripped, lost) = (nil, true)
        return true
    }

    /// The user's own mouse or keyboard goes first. True when a button that is down must go up now.
    mutating func userActed(at now: Double) -> Bool {
        userUntil = now + inputQuietSeconds
        return letGo()
    }

    /// True when a button was down.
    mutating func letGo() -> Bool {
        defer { gripped = nil }
        return holding
    }
}
