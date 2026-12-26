import AppKit
import ApplicationServices
import Foundation
import Synchronization

/// Whether `app` may be inspected and reported when `--allow-apps` is configured.
func appAllowed(_ app: String?, allowedApps: Set<String>?) -> Bool {
    guard let allowedApps else { return true }
    guard let app, !app.isEmpty else { return false }
    return allowedApps.contains(app)
}

/// Concise stateful value of an AX control for `ax.snapshot` and `ax.diff`.
public enum AXStateValue: Equatable, Sendable {
    case bool(Bool)
    case number(Double)
    case string(String)

    var jsonValue: Any {
        switch self {
        case .bool(let b): b
        case .number(let n): n.rounded() == n && abs(n) < 1e15 ? Int(n) : n
        case .string(let s): s
        }
    }
}

/// One element of `ax.snapshot` and `ax.diff`.
public struct AXNode: Equatable, Sendable {
    public var role: String
    public var name: String
    public var frame: CGRect
    public var enabled: Bool
    /// Optional control value (never read for `AXSecureTextField`).
    public var value: AXStateValue? = nil
    /// Optional selection state for stateful controls (e.g. radios, tabs).
    public var selected: Bool? = nil
    public var focused: Bool? = nil
    /// A web page's password field has the role of any text field.
    public var password = false
    /// In a frame of another site in a web page, such as an ad.
    public var foreign = false
    /// Filled in only for apps under `scopeGuard`.
    var tags = ScopeTags()

    func json(_ id: String) -> [String: Any] {
        let f = frame.integral
        var d: [String: Any] = ["id": id, "role": role, "name": name, "enabled": enabled,
                                "frame": [Int(f.minX), Int(f.minY), Int(f.width), Int(f.height)]]
        if let value { d["value"] = value.jsonValue }
        if let selected { d["selected"] = selected }
        if let focused { d["focused"] = focused }
        if password { d["password"] = true }
        if foreign { d["foreign"] = true }
        return d
    }
}

/// `target` of a command: an element id, or a role and name to match.
public enum Target: Decodable, Equatable, Sendable {
    case id(String)
    case match(role: String?, name: String?)

    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let s = try? c.decode(String.self) { self = .id(s); return }
        struct M: Decodable { var role, name: String? }
        let m = try c.decode(M.self)
        guard m.role != nil || m.name != nil else {
            throw DecodingError.dataCorruptedError(in: c, debugDescription: "target needs role or name")
        }
        self = .match(role: m.role, name: m.name)
    }
}

func withoutNumbers(_ name: String) -> String {
    name.lowercased().replacingOccurrences(of: #"\d+"#, with: "#", options: .regularExpression)
}

func sameElementMeaning(_ old: AXNode, _ current: AXNode) -> Bool {
    guard old.role == current.role else { return false }
    if old.name == current.name { return true }
    if editableRoles.contains(old.role), old.value == .string(old.name) || current.value == .string(current.name) { return true }
    func name(_ value: String) -> String {
        let normalized = value.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let base = normalized.replacingOccurrences(of: #"\s*\([\d,]+\)$"#, with: "", options: .regularExpression)
        return base.isEmpty ? normalized : base
    }
    return name(old.name) == name(current.name)
}

func currentAXNode(_ ref: AXUIElement) -> AXNode? {
    guard let role = attr(ref, kAXRoleAttribute) as? String, let frame = frameOf(ref) else { return nil }
    let name = elementName(role: role, title: attr(ref, kAXTitleAttribute) as? String,
                           description: attr(ref, kAXDescriptionAttribute) as? String) { attr(ref, $0) as? String }
    var node = AXNode(role: role, name: String(name.prefix(200)), frame: frame, enabled: attr(ref, kAXEnabledAttribute) as? Bool ?? true)
    if editableRoles.contains(role), role != "AXTextArea", let value = attr(ref, kAXValueAttribute) as? String {
        node.value = .string(String(value.suffix(200)))
    }
    return node
}

/// Current elements keyed by AX identity. A removed id comes back only with its element or,
/// except for text fields, the one built in its place.
struct AXState<Key: Hashable> {
    var ids: [Key: String] = [:]
    var keys: [String: Key] = [:]
    var nodes: [String: AXNode] = [:]
    var order: [String] = []
    var nextID = 1
    /// Texts of the last minute whose words were nowhere before, whatever their numbers, and when they came.
    private(set) var news: [(t: CFTimeInterval, node: AXNode)] = []

    /// An element that was removed. `place` is nil if another one there had the same role and name.
    private struct Gone { var t: CFTimeInterval, key: Key, node: AXNode, place: [Key]? }
    /// What was removed in the last minute, by id.
    private var gone: [String: Gone] = [:]
    /// The window and web area that `nodes` were read in.
    private var place: [Key]?

    /// Gives elements of `walk` without an id that of a removed one: the same element again, or the only one with its
    /// role and name, then and now, in the same place.
    private mutating func takeBack(_ given: inout [String?], _ walk: [(Key, AXNode)], in place: [Key]?) {
        func label(_ n: AXNode) -> String { n.role + " " + n.name }
        func single(_ all: some Sequence<AXNode>) -> Set<String> {
            Set(Dictionary(all.map { (label($0), $0.name.isEmpty ? 2 : 1) }, uniquingKeysWith: +).filter { $0.value == 1 }.keys)
        }
        let now = CACurrentMediaTime(), staying = Set(given.compactMap { $0 }), left = order.filter { !staying.contains($0) }
        gone = gone.filter { now - $0.value.t < 60 }
        let alone = left.isEmpty ? [] : single(nodes.values)
        for id in left {
            gone[id] = Gone(t: now, key: keys[id]!, node: nodes[id]!, place: alone.contains(label(nodes[id]!)) ? self.place : nil)
        }
        self.place = place
        let new = given.indices.filter { given[$0] == nil }
        guard !new.isEmpty, !gone.isEmpty else { return }
        let byKey = Dictionary(grouping: gone) { $0.value.key }
        for i in new {
            guard let old = byKey[walk[i].0]?.first(where: { sameElementMeaning($0.value.node, walk[i].1) }) else { continue }
            (given[i], gone[old.key]) = (old.key, nil)
        }
        guard let place else { return }
        let nowAlone = single(walk.map(\.1)), byLabel = Dictionary(grouping: gone.filter { $0.value.place == place }) { label($0.value.node) }
        // A text field with the same name can be for something else, such as the name of another person.
        for i in new where given[i] == nil && !textInputRoles.contains(walk[i].1.role) && nowAlone.contains(label(walk[i].1)) {
            guard let old = byLabel[label(walk[i].1)], old.count == 1 else { continue }
            (given[i], gone[old[0].key]) = (old[0].key, nil)
        }
    }

    /// Replaces the elements with `walk` (in tree order), read in `place`. Returns the ids added, changed and removed.
    mutating func update(_ walk: [(Key, AXNode)], in place: [Key]? = nil) -> (added: [String], changed: [String], removed: [String]) {
        var seen: Set<Key> = []
        let walk = walk.filter { seen.insert($0.0).inserted }
        var given = walk.map { key, node in ids[key].flatMap { id in nodes[id].flatMap { sameElementMeaning($0, node) ? id : nil } } }
        takeBack(&given, walk, in: place)
        var added: [String] = [], changed: [String] = []
        var newIDs: [Key: String] = [:], newKeys: [String: Key] = [:], newNodes: [String: AXNode] = [:], newOrder: [String] = []
        for ((key, node), old) in zip(walk, given) {
            let id: String
            if let old {
                id = old
                if nodes[old] == nil { added.append(id) } else if nodes[old] != node { changed.append(id) }
            } else {
                id = "e\(nextID)"
                nextID += 1
                added.append(id)
            }
            newIDs[key] = id; newKeys[id] = key; newNodes[id] = node; newOrder.append(id)
        }
        let removed = order.filter { newNodes[$0] == nil }
        note((added + changed).map { newNodes[$0]! }.filter { ["AXStaticText", "AXHeading"].contains($0.role) })
        (ids, keys, nodes, order) = (newIDs, newKeys, newNodes, newOrder)
        return (added, changed, removed)
    }

    private mutating func note(_ texts: [AXNode]) {
        guard !texts.isEmpty else { return }
        func words(_ n: AXNode) -> [String] {
            if case .string(let s)? = n.value { return [n.name, s] }
            return [n.name]
        }
        let known = Set(nodes.values.flatMap(words)), now = CACurrentMediaTime()
        var new = texts.filter { !known.contains($0.name) }
        if !new.isEmpty {
            let known = Set(known.map(withoutNumbers))
            new.removeAll { known.contains(withoutNumbers($0.name)) }
        }
        news = news.filter { now - $0.t < 60 } + new.map { (now, $0) }
    }

    mutating func remove(_ id: String) {
        if let key = keys.removeValue(forKey: id) { ids.removeValue(forKey: key) }
        nodes.removeValue(forKey: id)
        order.removeAll { $0 == id }
    }

    enum Found: Equatable { case id(String), notFound, ambiguous }

    /// Element for `target`. A role and name match like a check selector; an element whose whole name matches
    /// wins over substring matches, and more than one match is ambiguous.
    func find(_ target: Target) -> Found {
        switch target {
        case .id(let id):
            return nodes[id] == nil ? .notFound : .id(id)
        case .match(let role, let name):
            let sel = Selector(role: role, name: name)
            let hits = order.filter { sel.matches(nodes[$0]!) }
            let whole = name.map { n in hits.filter { nodes[$0]!.name.caseInsensitiveCompare(n) == .orderedSame } } ?? []
            let pick = whole.isEmpty ? hits : whole
            return pick.count == 1 ? .id(pick[0]) : pick.isEmpty ? .notFound : .ambiguous
        }
    }
}

let interactiveRoles: Set<String> = [
    "AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXTextField", "AXTextArea",
    "AXSecureTextField", "AXComboBox", "AXSlider", "AXLink", "AXMenuItem", "AXDisclosureTriangle", "AXIncrementor",
    "AXColorWell", "AXSwitch", "AXTabButton", "AXSegmentedControl",
    // Dividers and resize handles, which a drag moves; web pages expose ARIA separators as AXSplitter.
    "AXSplitter", "AXHandle", "AXGrowArea",
]
/// Stateful controls whose concise `value` / `selected` state is reported in `ax.snapshot` and `ax.diff`.
let statefulRoles: Set<String> = [
    "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXSlider", "AXSwitch",
    "AXTabButton", "AXSegmentedControl", "AXMenuButton",
]
/// Kept only when they have a name.
let textRoles: Set<String> = ["AXStaticText", "AXHeading", "AXImage", "AXCell"]

/// Converts a raw AXValue object for a stateful control into a concise `AXStateValue`.
func parseAXStateValue(_ raw: AnyObject, role: String) -> AXStateValue? {
    if CFGetTypeID(raw) == CFBooleanGetTypeID(), let b = raw as? Bool {
        return .bool(b)
    }
    if let s = raw as? String {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : .string(String(trimmed.prefix(80)))
    }
    if let n = raw as? NSNumber {
        let d = n.doubleValue
        guard d.isFinite else { return nil }
        if ["AXCheckBox", "AXSwitch", "AXRadioButton", "AXTabButton"].contains(role) {
            if d == 0 { return .bool(false) }
            if d == 1 { return .bool(true) }
            if d == 2 { return .string("mixed") }
        }
        return .number((d * 100).rounded() / 100)
    }
    return nil
}

func editableAttributes(role: String, fetch: (String) -> AnyObject?) -> (focused: Bool?, value: AXStateValue?) {
    guard editableRoles.contains(role) else { return (nil, nil) }
    let focused = fetch(kAXFocusedAttribute) as? Bool
    guard focused == true, role != "AXTextArea", let value = fetch(kAXValueAttribute) as? String else {
        return (focused, nil)
    }
    return (focused, .string(String(value.suffix(200))))
}

/// Extracts concise `value` and `selected` attributes for stateful controls.
/// Never reads `kAXValueAttribute` or `kAXSelectedAttribute` for `AXSecureTextField` or non-stateful roles.
func statefulAttributes(role: String, fetch: (String) -> AnyObject?) -> (value: AXStateValue?, selected: Bool?) {
    guard role != "AXSecureTextField", statefulRoles.contains(role) else { return (nil, nil) }
    let stateValue = fetch(kAXValueAttribute).flatMap { parseAXStateValue($0, role: role) }
    var selected: Bool?
    if let rawSel = fetch(kAXSelectedAttribute) {
        if CFGetTypeID(rawSel) == CFBooleanGetTypeID(), let b = rawSel as? Bool {
            selected = b
        } else if let n = rawSel as? NSNumber {
            selected = n.boolValue
        }
    }
    if selected == nil, ["AXRadioButton", "AXTabButton"].contains(role) {
        if case .bool(let b) = stateValue { selected = b }
        else if case .number(let n) = stateValue, n == 0 || n == 1 { selected = (n == 1) }
    }
    return (stateValue, selected)
}

/// Accessible name of an element. `fetch` reads one more attribute; it is never asked for the value of an
/// AXSecureTextField, so password text is not read. AXTextArea values are skipped because they can be whole documents.
func elementName(role: String, title: String?, description: String?, fetch: (String) -> String?) -> String {
    for s in [title, description] { if let s, !s.isEmpty { return s } }
    if ["AXStaticText", "AXTextField", "AXComboBox"].contains(role), let v = fetch(kAXValueAttribute), !v.isEmpty { return v }
    if ["AXTextField", "AXTextArea", "AXSecureTextField", "AXComboBox"].contains(role),
       let p = fetch(kAXPlaceholderValueAttribute), !p.isEmpty { return p }
    return ""
}

nonisolated(unsafe) private let walkAttrs = [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXPositionAttribute,
                         kAXSizeAttribute, kAXEnabledAttribute, kAXChildrenAttribute, kAXElementBusyAttribute, kAXSubroleAttribute] as CFArray
nonisolated(unsafe) private let scopeAttrs = [kAXRoleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXPositionAttribute,
                         kAXSizeAttribute, kAXEnabledAttribute, kAXChildrenAttribute, kAXElementBusyAttribute, kAXSubroleAttribute, kAXIdentifierAttribute, kAXURLAttribute] as CFArray

private func point(_ o: AnyObject?) -> CGPoint? {
    var r = CGPoint.zero
    guard let o, CFGetTypeID(o) == AXValueGetTypeID(), AXValueGetValue(o as! AXValue, .cgPoint, &r) else { return nil }
    return r
}

private func size(_ o: AnyObject?) -> CGSize? {
    var r = CGSize.zero
    guard let o, CFGetTypeID(o) == AXValueGetTypeID(), AXValueGetValue(o as! AXValue, .cgSize, &r) else { return nil }
    return r
}

/// Whether `e` is one of this app's own elements. AppKit answers AX queries about them on the calling thread, and
/// SwiftUI's accessibility works only on the main thread, so they are read there (`onMain`).
func isOwn(_ e: AXUIElement) -> Bool {
    var p: pid_t = 0
    return AXUIElementGetPid(e, &p) == .success && p == getpid()
}

/// Runs `work` on the main thread and returns what it returned, nil when the main thread does not get to it within
/// `timeout` seconds, so a busy main thread never holds the caller up for long.
func onMain<T>(timeout: Double = 0.25, _ work: @escaping () -> T) -> T? {
    if Thread.isMainThread { return work() }
    nonisolated(unsafe) let work = work
    let result = Mutex<UnsafeTransfer<T>?>(nil), done = DispatchSemaphore(value: 0)
    DispatchQueue.main.async {
        result.withLock { $0 = UnsafeTransfer(work()) }
        done.signal()
    }
    return done.wait(timeout: .now() + timeout) == .success ? result.withLock { $0?.value } : nil
}

/// Carries a value that is only read after the thread that made it is done with it.
struct UnsafeTransfer<T>: @unchecked Sendable { let value: T; init(_ v: T) { value = v } }

func attr(_ e: AXUIElement, _ name: String) -> AnyObject? {
    var v: CFTypeRef?
    return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
}

/// AXUIElementSetAttributeValue, on the main thread for this app's own elements.
@discardableResult func axSet(_ e: AXUIElement, _ name: String, _ value: CFTypeRef) -> AXError {
    if !Thread.isMainThread, isOwn(e) { return onMain { axSet(e, name, value) } ?? .cannotComplete }
    return AXUIElementSetAttributeValue(e, name as CFString, value)
}

/// Whether `name` of `e` can be set, on the main thread for this app's own elements.
func isSettable(_ e: AXUIElement, _ name: String) -> Bool {
    if !Thread.isMainThread, isOwn(e) { return onMain { isSettable(e, name) } ?? false }
    var settable: DarwinBoolean = false
    return AXUIElementIsAttributeSettable(e, name as CFString, &settable) == .success && settable.boolValue
}

/// AXUIElementPerformAction, on the main thread for this app's own elements.
@discardableResult func axPerform(_ e: AXUIElement, _ action: String) -> AXError {
    if !Thread.isMainThread, isOwn(e) { return onMain { axPerform(e, action) } ?? .cannotComplete }
    return AXUIElementPerformAction(e, action as CFString)
}

func frameOf(_ e: AXUIElement) -> CGRect? {
    guard let p = point(attr(e, kAXPositionAttribute)), let s = size(attr(e, kAXSizeAttribute)) else { return nil }
    return CGRect(origin: p, size: s)
}

/// What the front window says about loading.
struct PageState: Equatable, @unchecked Sendable {
    /// The web page's element; a new page gets a new one. nil without a page.
    var area: AXUIElement?
    var url = ""
    /// nil when the app does not say.
    var loaded: Bool?
    /// Spinners, and elements marked busy.
    var busy = 0
}

/// The elements of a window that Claude and the checks get.
let walkLimit = 300

/// What the page asked last by `pageFields` told, and until when it is not asked again.
private struct PageAnswer: @unchecked Sendable {
    var page: CFHashCode = 0, fields: [AXUIElement] = [], restsUntil = 0.0
}
private let pageAnswer = Mutex(PageAnswer())

/// The visible text fields of the web page `page`, which it tells in one answer. Empty when the app does not know the
/// question. A page that takes longer than 0.1 s works on after that and holds up every read, so it is not asked again for
/// 30 s: the fields it told before stand.
func pageFields(_ page: AXUIElement) -> [AXUIElement] {
    let hash = CFHash(page), began = CACurrentMediaTime()
    let last = pageAnswer.withLock { $0.page == hash ? $0 : PageAnswer() }
    guard began > last.restsUntil else { return last.fields }
    let question: [String: Any] = ["AXSearchKey": "AXTextFieldSearchKey", "AXDirection": "AXDirectionNext", "AXVisibleOnly": true,
                                   "AXImmediateDescendantsOnly": false, "AXResultsLimit": 20]
    AXUIElementSetMessagingTimeout(page, 0.1)
    defer { AXUIElementSetMessagingTimeout(page, 0) }
    var found: CFTypeRef?
    let result = AXUIElementCopyParameterizedAttributeValue(page, "AXUIElementsForSearchPredicate" as CFString, question as CFDictionary, &found)
    let now = CACurrentMediaTime(), slow = now - began > 0.09
    let told = (found as? [AnyObject] ?? []).filter { CFGetTypeID($0) == AXUIElementGetTypeID() } as! [AXUIElement]
    let fields = result == .success ? told : slow ? last.fields : []
    pageAnswer.withLock { $0 = PageAnswer(page: hash, fields: fields, restsUntil: slow ? now + 30 : 0) }
    return fields
}

/// Interactive and named text elements of `window` in tree order, at most `limit`, and after them the text fields of the
/// page that it did not get to, such as the message box under a long chat. Subtrees outside the window
/// or the enclosing scroll area are skipped. `keep` gets tagged elements and drops the ones it refuses.
/// `web` is the largest web page, `busy` counts as in `PageState`. With `until` it walks from the end of the window, leaves
/// out text fields and what is in them, and ends when that is true for an element.
func walk(_ window: AXUIElement, limit: Int = walkLimit, keep: ((AXNode) -> Bool)? = nil, until: ((AXNode) -> Bool)? = nil)
    -> (elements: [(AXUIElement, AXNode)], visited: Int, web: AXUIElement?, busy: Int) {
    // This app's own window is read on the main thread in one go (see isOwn).
    if !Thread.isMainThread, isOwn(window) { return onMain(timeout: 0.5) { walk(window, limit: limit, keep: keep, until: until) } ?? ([], 0, nil, 0) }
    var web: (element: AXUIElement, size: CGFloat, shown: CGRect)?, busy = 0
    var out: [(AXUIElement, AXNode)] = []
    var stack: [(AXUIElement, CGRect, ScopeTags, (name: [Substring], foreign: Bool)?)] = [(window, frameOf(window) ?? .infinite, ScopeTags(), nil)]
    var visited = 0
    /// The element with the attributes `v`, nil when it is not one to list.
    func listed(_ e: AXUIElement, _ v: [AnyObject], _ f: CGRect, _ tags: ScopeTags) -> AXNode? {
        let role = v[0] as? String ?? ""
        guard f.width > 0, f.height > 0, interactiveRoles.contains(role) || textRoles.contains(role) else { return nil }
        let name = elementName(role: role, title: v[1] as? String, description: v[2] as? String) { attr(e, $0) as? String }
        guard interactiveRoles.contains(role) || !name.isEmpty else { return nil }
        var node = AXNode(role: role, name: String(name.prefix(200)), frame: f, enabled: v[5] as? Bool ?? true, tags: tags)
        node.password = [role, v[8] as? String].contains("AXSecureTextField")
        guard keep?(node) ?? true else { return nil }
        let edit = editableAttributes(role: role) { attr(e, $0) }
        (node.focused, node.value) = (edit.focused, edit.value)
        if statefulRoles.contains(role) {
            let st = statefulAttributes(role: role) { attr(e, $0) }
            (node.value, node.selected) = (st.value, st.selected)
        }
        // Named by a description: the text itself is the value.
        if role == "AXStaticText", [v[1], v[2]].contains(where: { ($0 as? String)?.isEmpty == false }),
           let text = attr(e, kAXValueAttribute) as? String, !text.isEmpty, text != name {
            node.value = .string(String(text.prefix(200)))
        }
        return node
    }
    func values(_ e: AXUIElement) -> [AnyObject]? {
        var raw: CFArray?
        return AXUIElementCopyMultipleAttributeValues(e, keep == nil ? walkAttrs : scopeAttrs, [], &raw) == .success ? raw as? [AnyObject] : nil
    }
    // ponytail: hard cap on visited nodes bounds the walk on huge web pages; elements past it are not reported.
    while out.count < limit, visited < (until == nil ? 5000 : 1500), let (e, clip, outer, around) = stack.popLast() {
        visited += 1
        guard let v = values(e) else { continue }
        let role = v[0] as? String ?? ""
        if until != nil, editableRoles.contains(role) { continue }
        var inner = clip
        var site = around  // of the web page around it
        if role == "AXWebArea" {
            // ponytail: a site is the last two parts of its host, so a.co.uk and b.co.uk count as one; a public suffix list tells them apart.
            // Empty for about:blank and srcdoc, which belong to the page around them.
            let name = ((attr(e, kAXURLAttribute) as? URL)?.host() ?? "").split(separator: ".").suffix(2).map { $0 }
            site = around.map { ($0.name, $0.foreign || !name.isEmpty && name != $0.name) } ?? (name, false)
        }
        var tags = outer  // the page and note an element belongs to come from its ancestors
        if keep != nil {
            (tags.ident, tags.url) = (v[9] as? String ?? "", v[10] as? URL)
            if role == "AXWebArea" { tags.page = tags.url }
            if let n = noteID(tags.ident) { tags.note = n }
        }
        if let p = point(v[3]), let s = size(v[4]) {
            let f = CGRect(origin: p, size: s)
            if s.width > 0, s.height > 0, !f.intersects(clip) { continue }
            if role == "AXScrollArea" || role == "AXWebArea" { inner = clip.intersection(f) }
            if role == "AXWebArea" {
                if s.width * s.height > web?.size ?? 0 { web = (e, s.width * s.height, inner) }
            } else if role == "AXBusyIndicator" || v[7] as? Bool == true {
                busy += 1
            }
            if var node = listed(e, v, f, tags) {
                node.foreign = site?.foreign == true
                out.append((e, node))
                if until?(node) == true { return (out, visited, web?.element, busy) }
            }
        }
        let children = (v[6] as? [AnyObject] ?? []).filter { CFGetTypeID($0) == AXUIElementGetTypeID() } as! [AXUIElement]
        for c in until == nil ? children.reversed() : children { stack.append((c, inner, tags, site)) }
    }
    if until == nil, !stack.isEmpty, let web {
        for e in pageFields(web.element) where !out.contains(where: { CFEqual($0.0, e) }) {
            guard let v = values(e), textInputRoles.contains(v[0] as? String ?? ""), let p = point(v[3]), let s = size(v[4]),
                  CGRect(origin: p, size: s).intersects(web.shown) else { continue }
            var tags = ScopeTags()
            if keep != nil { (tags.ident, tags.url, tags.page) = (v[9] as? String ?? "", v[10] as? URL, pageAround(e)) }
            if let node = listed(e, v, CGRect(origin: p, size: s), tags) { out.append((e, node)) }
        }
    }
    return (out, visited, web?.element, busy)
}

let readableTextLimit = 8000
let readableTextTruncation = "\n[text truncated]"

struct ReadableText {
    private(set) var text = ""
    private var seen: Set<String> = []
    private(set) var truncated = false
    var remaining: Int { max(0, readableTextLimit - text.count - readableTextTruncation.count) }

    mutating func append(role: String, subrole: String = "", fetch: () -> String?) {
        guard role != "AXSecureTextField", subrole != "AXSecureTextField", remaining > 0 else { return }
        guard let value = fetch()?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty,
              seen.insert(value).inserted else { return }
        let separator = text.isEmpty ? "" : "\n"
        let count = max(0, remaining - separator.count)
        text += separator + value.prefix(count)
        truncated = truncated || value.count > count
    }

    var value: String { text + (truncated ? readableTextTruncation : "") }
}

struct AXReadableState<Key: Equatable> {
    private var window: Key?
    private var text: String?

    mutating func update(window: Key, text: String) -> String? {
        guard self.window != window || self.text != text else { return nil }
        self.window = window
        self.text = text
        return text
    }
}

func readableText(_ window: AXUIElement, elements: [AXUIElement]? = nil) -> String {
    var result = ReadableText()
    var stack = elements.map { Array($0.reversed()) } ?? [window]
    var visited = 0
    while result.remaining > 0, visited < 5000, let element = stack.popLast() {
        visited += 1
        let role = attr(element, kAXRoleAttribute) as? String ?? ""
        let subrole = attr(element, kAXSubroleAttribute) as? String ?? ""
        if role == "AXSecureTextField" || subrole == "AXSecureTextField" { continue }
        if ["AXTextArea", "AXTextField", "AXStaticText", "AXHeading"].contains(role) {
            let limit = result.remaining + 1
            result.append(role: role, subrole: subrole) {
                var range = CFRange(location: 0, length: limit)
                let count = attr(element, kAXNumberOfCharactersAttribute) as? Int
                if count == nil, let raw = attr(element, kAXVisibleCharacterRangeAttribute), CFGetTypeID(raw) == AXValueGetTypeID() {
                    var visible = CFRange()
                    if AXValueGetValue(raw as! AXValue, .cfRange, &visible), visible.location >= 0, visible.length > 0 {
                        range = CFRange(location: visible.location, length: min(visible.length, range.length))
                    }
                }
                if let count {
                    range.length = min(range.length, max(0, count - range.location))
                }
                var raw: CFTypeRef?
                if range.length > 0, let value = AXValueCreate(.cfRange, &range),
                   AXUIElementCopyParameterizedAttributeValue(element, kAXStringForRangeParameterizedAttribute as CFString,
                                                              value, &raw) == .success, let text = raw as? String { return text }
                return attr(element, kAXValueAttribute) as? String ?? attr(element, kAXDescriptionAttribute) as? String
            }
        }
        if elements == nil {
            let children = attr(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
            stack.append(contentsOf: children.reversed())
        }
    }
    if !stack.isEmpty && !result.value.hasSuffix(readableTextTruncation) {
        return String(result.value.prefix(readableTextLimit - readableTextTruncation.count)) + readableTextTruncation
    }
    return result.value
}

/// Element a command target resolved to, with its frame read again just now.
struct Resolved: @unchecked Sendable {
    var id: String
    var node: AXNode
    var ref: AXUIElement
    /// AX action names the element supports.
    var actions: [String]
}

/// Result of reading the focused window of an app, injectable for unit tests.
struct AXWindowSnapshot: @unchecked Sendable {
    var window: AXUIElement?
    var title: String
    var elements: [(AXUIElement, AXNode)]
}

/// Reports the focused window of `app` (the frontmost app by default) as `ax.snapshot` and `ax.diff`, and
/// resolves command targets.
final class AXTracker: @unchecked Sendable {
    let q = DispatchQueue(label: "moonwalk.ax")
    let app: @Sendable () -> FocusedApp?
    /// `--allow-apps`: when set, snapshots, diffs and activity are read and sent only for these apps.
    let allowedApps: Set<String>?
    /// Test hook replacing live AX window/tree reads. Nil uses ApplicationServices.
    let reader: (@Sendable (FocusedApp, ((AXNode) -> Bool)?) -> AXWindowSnapshot)?
    let elementReader: @Sendable (AXUIElement) -> AXNode?
    let onMessage: @Sendable (String) -> Void
    /// Called for every AX notification of the frontmost app, also those that change nothing the server is told about.
    let onActivity: @Sendable () -> Void
    var state = AXState<AXUIElement>()
    var pid: pid_t = -1
    var window: AXUIElement?
    var title = ""
    var shownTitle = ""
    var appName = ""
    var observer: AXObserver?
    var web: AXUIElement?
    var busy = 0
    var dirty = false
    var lastWalk: CFTimeInterval = 0
    var now: @Sendable () -> CFTimeInterval = CACurrentMediaTime
    var focused: @Sendable (Set<String>?) -> Focused? = { focusedInfo(allowedApps: $0) }
    var actions: @Sendable (AXUIElement) -> [String] = actionNames
    var started = false
    var stopped = false
    private let _paused = Atomic(false)
    private let views = Atomic(0)

    /// Next `view` token for `ax.snapshot` and `state_snapshot`: one number per captured snapshot, always increasing.
    func nextView() -> Int { views.add(1, ordering: .relaxed).newValue }

    var isPaused: Bool { _paused.load(ordering: .sequentiallyConsistent) }
    var isStarted: Bool { q.sync { started && !stopped } }

    init(app: @escaping @Sendable () -> FocusedApp? = focusedApp,
         allowedApps: Set<String>? = nil,
         reader: (@Sendable (FocusedApp, ((AXNode) -> Bool)?) -> AXWindowSnapshot)? = nil,
         elementReader: @escaping @Sendable (AXUIElement) -> AXNode? = currentAXNode,
         onActivity: @escaping @Sendable () -> Void = {},
         onMessage: @escaping @Sendable (String) -> Void) {
        self.app = app
        self.allowedApps = allowedApps
        self.reader = reader
        self.elementReader = elementReader
        self.onActivity = onActivity
        self.onMessage = onMessage
    }

    func start() {
        q.async {
            guard !self.started else { return }
            self.started = true
            self.tick()
        }
    }

    func stop() {
        _paused.store(true, ordering: .sequentiallyConsistent)
        q.async {
            self.stopped = true
            self.clearTracking()
        }
    }

    /// Suppresses or resumes AX observation and snapshot/diff reporting.
    func setPaused(_ paused: Bool, sync: Bool = false) {
        _paused.store(paused, ordering: .sequentiallyConsistent)
        let work: @Sendable () -> Void = {
            if paused {
                self.clearTracking()
            } else if self.started, !self.stopped, !self.isPaused {
                self.update()
            }
        }
        if sync { q.sync(execute: work) } else { q.async(execute: work) }
    }

    private func clearTracking() {
        if observer != nil { observe(0, AXUIElementCreateApplication(0)) }
        (pid, window, title, shownTitle, appName) = (-1, nil, "", "", "")
        _ = state.update([])  // the same elements get their ids back
        readableState = AXReadableState()
        (web, busy) = (nil, 0)
        dirty = false
    }

    func tick() {
        guard !stopped else { return clearTracking() }
        if !isPaused { update() }
        q.asyncAfter(deadline: .now() + 0.1) { self.tick() }
    }

    /// Every 100 ms: a new snapshot if the frontmost app, window or title changed, else a diff when the tree
    /// changed (AX notification) or 1 s has passed, since not every app posts notifications for every change.
    /// `force` walks the tree now.
    private func update(force: Bool = false, snapshot: Bool = false) {
        guard !isPaused, !stopped else {
            if pid != -1 || observer != nil || !state.nodes.isEmpty { clearTracking() }
            return
        }
        let app = app()
        guard appAllowed(app?.name, allowedApps: allowedApps) else {
            if pid != -1 || observer != nil || !state.nodes.isEmpty { clearTracking() }
            return
        }
        let p = app?.pid ?? 0
        let appEl = AXUIElementCreateApplication(p)
        if reader == nil { AXUIElementSetMessagingTimeout(appEl, 0.5) }
        let keep: ((AXNode) -> Bool)? = scopeGuard.flatMap { g in
            let name = app?.name ?? ""
            return Scope.apps.contains(name) ? { g.mayReport($0, app: name, pid: p) } : nil
        }
        let win: AXUIElement?
        let t: String
        var prefetched: [(AXUIElement, AXNode)]?
        if let reader, let app {
            let snap = reader(app, keep)
            (win, t, prefetched) = (snap.window, snap.title, snap.elements)
        } else {
            win = p > 0 ? attr(appEl, kAXFocusedWindowAttribute).map { $0 as! AXUIElement } : nil
            t = win.flatMap { attr($0, kAXTitleAttribute) as? String } ?? ""
        }
        // Under a test scope the title stays hidden until the page's address is known, which can come after the title.
        let titleHidden = scopeGuard != nil && shownTitle.isEmpty && !t.isEmpty && win == window
        if snapshot || p != pid || win != window || t != title || titleHidden && !shown(t, app: app, window: win).isEmpty {
            // This app's own changes are found by the walk each second: an observer of it would run off the main thread.
            if p != pid { observe(reader == nil && p != getpid() ? p : 0, appEl) }
            if p != pid || win != window || t != title { readableState = AXReadableState() }
            (pid, window, title, appName) = (p, win, t, app?.name ?? "")
            shownTitle = shown(t, app: app, window: win)
            _ = refresh(prefetched: prefetched)
            let els = state.order.map { state.nodes[$0]!.json($0) }
            guard !isPaused, !stopped else { return clearTracking() }
            onMessage(message("ax.snapshot", ["app": app?.name ?? "", "window": shownTitle, "elements": els, "view": nextView()]))
        } else if force || dirty || now() - lastWalk >= 1 {
            let d = refresh(prefetched: prefetched)
            guard !isPaused, !stopped else { return clearTracking() }
            if !(d.added.isEmpty && d.changed.isEmpty && d.removed.isEmpty) {
                onMessage(message("ax.diff", ["added": d.added.map { state.nodes[$0]!.json($0) },
                                              "changed": d.changed.map { state.nodes[$0]!.json($0) },
                                              "removed": d.removed]))
            }
        }
    }

    private func shown(_ title: String, app: FocusedApp?, window: AXUIElement?) -> String {
        guard reader == nil, let g = scopeGuard, let app, let window, Scope.apps.contains(app.name) else { return title }
        return g.title(title, app: app, page: pageURL(window))
    }

    private var readableState = AXReadableState<AXUIElement>()

    func readText() -> Bool {
        q.sync {
            guard !isPaused, !stopped, let front = app(), front.pid == pid,
                  appAllowed(front.name, allowedApps: allowedApps), let window else { return false }
            var elements: [AXUIElement]?
            if let guardScope = scopeGuard, Scope.apps.contains(front.name) {
                elements = walk(window, keep: { guardScope.mayReport($0, app: front.name, pid: front.pid) }).elements.map { $0.0 }
            }
            let text = readableText(window, elements: elements)
            guard !isPaused, !stopped, app()?.pid == front.pid,
                  attr(AXUIElementCreateApplication(front.pid), kAXFocusedWindowAttribute).map({ CFEqual($0, window) }) == true else { return false }
            if let changed = readableState.update(window: window, text: text) {
                onMessage(message("ax.text", ["text": changed]))
            }
            return true
        }
    }

    /// Walks the tree now and sends any snapshot or diff through `onMessage` before returning.
    func flush() {
        q.sync { update(force: true) }
    }

    /// Walks the tree now and sends it as a full `ax.snapshot` before returning, unless paused or not allowed.
    func snapshotNow() {
        q.sync { update(force: true, snapshot: true) }
    }

    /// Proactively walks and sends a fresh snapshot/diff if the last walk is older than `maxAge` seconds.
    /// Respects paused/stopped and `--allow-apps` privacy guards.
    func refreshIfStale(maxAge: CFTimeInterval = 0.4, sync: Bool = false) {
        guard !isPaused else { return }
        let work: @Sendable () -> Void = {
            guard !self.isPaused, !self.stopped else { return }
            if self.lastWalk == 0 || self.now() - self.lastWalk >= maxAge {
                self.update(force: true)
            }
        }
        if sync { q.sync(execute: work) } else { q.async(execute: work) }
    }

    /// Latest walk for check evaluation.
    func screen() -> Screen {
        q.sync {
            guard !isPaused, !stopped, appAllowed(appName.isEmpty ? nil : appName, allowedApps: allowedApps) else {
                return Screen(app: "", window: "", elements: [], value: { _ in nil }, focused: { nil })
            }
            let refs = state.order.map { state.keys[$0]! }, elements = state.order.map { state.nodes[$0]! }
            return Screen(app: appName, window: shownTitle, elements: elements,
                          value: { axValue(refs[$0]) },
                          enabled: { i in
                              guard let now = self.elementReader(refs[i])?.enabled, now != elements[i].enabled else { return elements[i].enabled }
                              self.flush()  // its name and place can have changed too
                              return now
                          },
                          focused: { self.focused(self.allowedApps) })
        }
    }

    /// Whether the front window is loading, read now.
    func page() -> PageState {
        q.sync {
            guard !isPaused, !stopped, appAllowed(appName.isEmpty ? nil : appName, allowedApps: allowedApps) else { return PageState() }
            // The element of a replaced page no longer answers.
            if let web, attr(web, kAXRoleAttribute) == nil { update(force: true) }
            guard let web else { return PageState(busy: busy) }
            return PageState(area: web, url: (attr(web, kAXURLAttribute) as? URL)?.absoluteString ?? "",
                             loaded: attr(web, "AXLoaded") as? Bool, busy: busy)
        }
    }

    /// The elements of the latest walk.
    func elements() -> [(AXNode, AXUIElement)] { q.sync { state.order.map { (state.nodes[$0]!, state.keys[$0]!) } } }

    /// Address of a link target, nil for any other element.
    func link(_ target: Target) -> URL? {
        q.sync {
            guard case .id(let id) = state.find(target), state.nodes[id]?.role == "AXLink", let ref = state.keys[id] else { return nil }
            return attr(ref, kAXURLAttribute) as? URL
        }
    }

    /// Whether the window has more elements than the walk lists.
    var isFull: Bool { q.sync { state.order.count >= walkLimit } }

    /// Those of `texts` that such a window shows outside its text fields. It reads from the end, where a new message or line
    /// comes, for up to about 0.2 s. Not for use on a queue that a stop waits for.
    func unlisted(_ texts: [Selector]) -> [Selector] {
        let (w, keep) = q.sync {
            let ok = state.order.count >= walkLimit && !isPaused && !stopped && appAllowed(appName.isEmpty ? nil : appName, allowedApps: allowedApps)
            return (ok ? window : nil, scopeFilter)
        }
        guard let w else { return [] }
        var left = texts
        _ = walk(w, limit: .max, keep: keep) { n in
            left.removeAll { $0.shown(by: n) }
            return left.isEmpty
        }
        return texts.filter { !left.contains($0) }
    }

    private var scopeFilter: ((AXNode) -> Bool)? {
        scopeGuard.flatMap { [appName, pid] g in Scope.apps.contains(appName) ? { g.mayReport($0, app: appName, pid: pid) } : nil }
    }

    private func refresh(prefetched: [(AXUIElement, AXNode)]? = nil) -> (added: [String], changed: [String], removed: [String]) {
        dirty = false
        lastWalk = now()
        if let prefetched { return state.update(prefetched, in: window.map { [$0] }) }
        let keep = scopeFilter
        let edited = keep == nil ? nil : scopeGuard?.editedField(FocusedApp(pid: pid, name: appName))
        let walked = window.map { walk($0, keep: keep) }
        (web, busy) = (walked?.web, walked?.busy ?? 0)
        var elements = walked?.elements ?? []
        if let edited, !elements.contains(where: { CFEqual($0.0, edited.0) }) { elements.append(edited) }
        return state.update(elements, in: window.map { [$0] + (web.map { [$0] } ?? []) })
    }

    private func observe(_ p: pid_t, _ appEl: AXUIElement) {
        if let o = observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(o), .defaultMode) }
        observer = nil
        var o: AXObserver?
        guard p > 0, AXObserverCreate(p, { _, _, name, info in
            let t = Unmanaged<AXTracker>.fromOpaque(info!).takeUnretainedValue()
            guard !t.isPaused else { return }
            t.onActivity()
            // A moved caret or selection changes no element.
            if name as String != kAXSelectedTextChangedNotification { t.q.async { t.dirty = true } }
        }, &o) == .success, let o else { return }
        let me = Unmanaged.passUnretained(self).toOpaque()
        for n in [kAXCreatedNotification, kAXUIElementDestroyedNotification, kAXValueChangedNotification,
                  kAXTitleChangedNotification, kAXLayoutChangedNotification, kAXFocusedUIElementChangedNotification,
                  kAXSelectedChildrenChangedNotification, kAXRowCountChangedNotification, kAXWindowResizedNotification,
                  kAXWindowMovedNotification, kAXSelectedTextChangedNotification, "AXLoadComplete", kAXElementBusyChangedNotification] {
            AXObserverAddNotification(o, appEl, n as CFString, me)
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(o), .defaultMode)
        observer = o
    }

    enum Resolution { case found(Resolved), notFound, ambiguous }
    /// The element of the last click as it was then, and the ids and labels it has had since. On `q`.
    private var lastClicked: (element: Resolved, known: Set<String>)?

    /// Element for `target` from the latest snapshot and diffs; notFound if it is unknown or no longer exists.
    func resolve(_ target: Target) -> Resolution {
        let found = resolveNamed(target)
        if case .notFound = found, let r = q.sync(execute: { clickedAgain(target) }) { return .found(r) }
        return found
    }

    /// Notes the element of a click, so that the next click finds it when only a count in its label changed.
    func clicked(_ r: Resolved) {
        q.sync {
            if let c = lastClicked, CFEqual(c.element.ref, r.ref), withoutNumbers(c.element.node.name) == withoutNumbers(r.node.name) {
                lastClicked!.known.formUnion([r.id, r.node.name.lowercased()])
            } else {
                lastClicked = (r, [r.id, r.node.name.lowercased()])
            }
        }
    }

    /// The last clicked element when `target` is what it was called then, and it is still there under the same label
    /// except for numbers. A row or button that was not clicked never counts: its number can mean another thing.
    private func clickedAgain(_ target: Target) -> Resolved? {
        guard let (old, known) = lastClicked else { return nil }
        switch target {
        case .id(let id): guard known.contains(id) else { return nil }
        case .match(let role, let name):
            guard let name, known.contains(name.lowercased()), role.map({ $0.caseInsensitiveCompare(old.node.role) == .orderedSame }) ?? true
            else { return nil }
        }
        guard let live = elementReader(old.ref), live.role == old.node.role,
              withoutNumbers(live.name) == withoutNumbers(old.node.name),
              old.node.frame.contains(CGPoint(x: live.frame.midX, y: live.frame.midY)) else { return nil }
        return Resolved(id: state.ids[old.ref] ?? old.id, node: live, ref: old.ref, actions: old.actions)
    }

    /// `r` as it is now. Its name may have changed when it was switched on (Finder's Edit Tags becomes Add Tags), but not to
    /// one without a word in common: that could be another thing to press.
    func again(_ r: Resolved) -> Resolved? {
        func words(_ s: String) -> Set<Substring> { Set(s.lowercased().split { !$0.isLetter && !$0.isNumber }) }
        guard let live = elementReader(r.ref), live.role == r.node.role,
              live.name == r.node.name || !words(live.name).isDisjoint(with: words(r.node.name)) else { return nil }
        return Resolved(id: r.id, node: live, ref: r.ref, actions: r.actions)
    }

    private func resolveNamed(_ target: Target) -> Resolution {
        q.sync {
            let id: String
            switch state.find(target) {
            case .id(let i): id = i
            case .notFound: return .notFound
            case .ambiguous: return .ambiguous
            }
            guard let ref = state.keys[id], var node = state.nodes[id], let live = elementReader(ref) else { return .notFound }
            guard sameElementMeaning(node, live) else {
                state.remove(id)
                dirty = true
                onMessage(message("ax.diff", ["added": [], "changed": [], "removed": [id]]))
                return .notFound
            }
            (node.frame, node.name, node.enabled) = (live.frame, live.name, live.enabled)
            let actions = isOwn(ref) ? onMain { actionNames(ref) } ?? [] : actions(ref)
            return .found(Resolved(id: id, node: node, ref: ref, actions: actions))
        }
    }
}

func actionNames(_ e: AXUIElement) -> [String] {
    var names: CFArray?
    return AXUIElementCopyActionNames(e, &names) == .success ? names as? [String] ?? [] : []
}

func focusedElement() -> AXUIElement? {
    guard !islandFocused.load(ordering: .sequentiallyConsistent) else { return nil }
    // A window of this app has focus: ask the app itself, since the system-wide query would wait for this process.
    let owner = launcherFocused.load(ordering: .sequentiallyConsistent) ? AXUIElementCreateApplication(getpid()) : AXUIElementCreateSystemWide()
    return attr(owner, kAXFocusedUIElementAttribute).flatMap {
        CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil
    }
}

/// AXValue as text, nil when there is none or `e` is a secure text field.
func axValue(_ e: AXUIElement) -> String? {
    guard attr(e, kAXRoleAttribute) as? String != "AXSecureTextField", let v = attr(e, kAXValueAttribute) else { return nil }
    return v as? String ?? (v as? NSNumber)?.stringValue
}

/// Address of the page `window` shows.
func pageURL(_ window: AXUIElement) -> URL? {
    var stack = [window], visited = 0
    while visited < 400, let e = stack.popLast() {
        visited += 1
        if attr(e, kAXRoleAttribute) as? String == "AXWebArea" { return attr(e, kAXURLAttribute) as? URL }
        stack += ((attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []).reversed()
    }
    return nil
}

/// False when the focused element's text is the user's and must not reach the planner.
func mayReadFocus(allowedApps: Set<String>? = nil, frontmost: FocusedApp? = focusedApp()) -> Bool {
    guard appAllowed(frontmost?.name, allowedApps: allowedApps) else { return false }
    guard let g = scopeGuard, let app = frontmost, Scope.apps.contains(app.name) else { return true }
    return g.mayReadFocus(app)
}

func focusedInfo(allowedApps: Set<String>? = nil) -> Focused? {
    guard let e = focusedElement() else { return nil }
    let app = focusedApp()
    guard appAllowed(app?.name, allowedApps: allowedApps) else { return nil }
    guard mayReadFocus(allowedApps: allowedApps, frontmost: app) else { return Focused(role: attr(e, kAXRoleAttribute) as? String ?? "") }
    let role = attr(e, kAXRoleAttribute) as? String ?? ""
    let name = elementName(role: role, title: attr(e, kAXTitleAttribute) as? String,
                           description: attr(e, kAXDescriptionAttribute) as? String) { attr(e, $0) as? String }
    return Focused(role: role, name: name, value: axValue(e).map { String($0.suffix(200)) } ?? "")
}

/// Times `runs` snapshots and diffs of the focused window of the running app named `appName`.
public func axBench(appName: String, runs: Int = 50) -> String {
    let all = NSWorkspace.shared.runningApplications, front = NSWorkspace.shared.frontmostApplication
    guard let app = front.flatMap({ $0.localizedName == appName ? $0 : nil }) ?? all.first(where: { $0.localizedName == appName }) else {
        return "\(appName) is not running"
    }
    let appEl = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(appEl, 0.5)
    guard let w = (attr(appEl, kAXFocusedWindowAttribute) ?? attr(appEl, kAXMainWindowAttribute)
                   ?? (attr(appEl, kAXWindowsAttribute) as? [AnyObject])?.first).map({ $0 as! AXUIElement }) else {
        return "\(appName) has no window"
    }
    let title = attr(w, kAXTitleAttribute) as? String ?? ""
    func ms(_ f: () -> Void) -> Double { let t = CACurrentMediaTime(); f(); return (CACurrentMediaTime() - t) * 1000 }
    var snap: [Double] = [], diff: [Double] = [], count = 0, visited = 0, bytes = 0
    var state = AXState<AXUIElement>()
    for _ in 0..<runs {
        snap.append(ms {
            state = AXState()
            let r = walk(w)
            (count, visited) = (r.elements.count, r.visited)
            bytes = message("ax.snapshot", ["app": appName, "window": title,
                                            "elements": state.update(r.elements).added.map { state.nodes[$0]!.json($0) }]).utf8.count
        })
        diff.append(ms {
            let d = state.update(walk(w).elements)
            _ = message("ax.diff", ["added": d.added.map { state.nodes[$0]!.json($0) },
                                    "changed": d.changed.map { state.nodes[$0]!.json($0) }, "removed": d.removed])
        })
    }
    func pct(_ v: [Double], _ p: Double) -> String { String(format: "%.1f", v.sorted()[min(v.count - 1, Int(Double(v.count) * p))]) }
    return "\(appName) \"\(title)\": \(count) elements (\(visited) visited, \(bytes) bytes); "
        + "snapshot median \(pct(snap, 0.5)) ms p95 \(pct(snap, 0.95)) ms; diff median \(pct(diff, 0.5)) ms p95 \(pct(diff, 0.95)) ms"
}

/// Whether `b` is `a` or one of the elements around it.
func climbs(from a: AXUIElement, to b: AXUIElement) -> Bool {
    var up: AXUIElement? = a
    for _ in 0..<12 {
        guard let u = up else { return false }
        if CFEqual(u, b) { return true }
        up = attr(u, kAXParentAttribute).flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? ($0 as! AXUIElement) : nil }
    }
    return false
}

/// What keeps a click at `p` from reaching `target`. Nil when it does: the element there is the target, inside it, or a
/// wrapper around it no larger than twice its area.
func covering(_ target: AXUIElement, at p: CGPoint) -> String? {
    var top: AXUIElement?
    if inWebArea(target) {
        // Chromium answers from its cache and asks the page in the background, so the second answer is the current one.
        AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &top)
        usleep(40_000)
    }
    guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(p.x), Float(p.y), &top) == .success, let top else { return "something unknown" }
    // Clicks go through this app's own windows, and an app can know no more than the window at a point.
    if isOwn(top) || climbs(from: top, to: target) || attr(top, kAXRoleAttribute) as? String == "AXWindow" { return nil }
    if climbs(from: target, to: top), let t = frameOf(target), let w = frameOf(top), w.width * w.height <= 2 * t.width * t.height { return nil }
    let node = currentAXNode(top)
    return "\(node?.role ?? "something unknown") \"\(node?.name ?? "")\""
}

/// Window metadata included in `state_snapshot` (strictly gated by `--allow-apps`, pause/takeover, and `--test-scope`).
struct WindowContext: Equatable, Sendable {
    var title: String = ""
    var frame: [Int]? = nil
    var tabs: [String] = []
}

/// Normalizes, deduplicates, and caps tab or window titles for `state_snapshot`.
func sanitizeTabs(_ raw: [String], limit: Int = 12) -> [String] {
    var seen: Set<String> = []
    var out: [String] = []
    for title in raw {
        let t = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(100))
        guard !t.isEmpty, seen.insert(t).inserted else { continue }
        out.append(t)
        if out.count >= limit { break }
    }
    return out
}

/// Converts a positive-area CGRect to `[x, y, w, h]` integer display points, or nil when empty.
func rectArray(_ r: CGRect?) -> [Int]? {
    guard let r else { return nil }
    let f = r.integral
    guard f.width > 0, f.height > 0 else { return nil }
    return [Int(f.minX), Int(f.minY), Int(f.width), Int(f.height)]
}

private func tabTitle(_ e: AXUIElement) -> String? {
    for a in [kAXTitleAttribute, kAXDescriptionAttribute] {
        if let s = attr(e, a) as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return s }
    }
    return nil
}

/// Reads visible open tab titles from a browser window's AX tab group (skipping web content subtrees).
func extractBrowserTabs(_ window: AXUIElement, limit: Int = 12) -> [String] {
    var titles: [String] = []
    var stack: [AXUIElement] = [window]
    var visited = 0
    while visited < 400, titles.count < limit * 2, let e = stack.popLast() {
        visited += 1
        let role = attr(e, kAXRoleAttribute) as? String ?? ""
        if role == "AXWebArea" || role == "AXScrollArea" { continue }
        if role == "AXTabGroup", let tabs = attr(e, kAXTabsAttribute) as? [AXUIElement], !tabs.isEmpty {
            for tab in tabs {
                if let name = tabTitle(tab) { titles.append(name) }
            }
            if !titles.isEmpty { break }
        }
        let subrole = attr(e, kAXSubroleAttribute) as? String ?? ""
        if role == "AXTabButton" || (role == "AXRadioButton" && subrole == "AXTabButton") {
            if let name = tabTitle(e) { titles.append(name) }
            continue
        }
        let children = (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? []
        for c in children.reversed() { stack.append(c) }
    }
    return sanitizeTabs(titles, limit: limit)
}

/// Reads unique non-empty window titles of an application (fallback when not in a browser tab group).
func extractWindowTitles(_ appEl: AXUIElement, limit: Int = 12) -> [String] {
    let wins = (attr(appEl, kAXWindowsAttribute) as? [AXUIElement]) ?? []
    let titles = wins.prefix(limit * 2).compactMap { attr($0, kAXTitleAttribute) as? String }
    return sanitizeTabs(titles, limit: limit)
}

/// Reads `window_title`, `window_frame`, and `tabs` for the frontmost allowed app, respecting `--test-scope`.
func liveWindowContext(_ frontName: String?) -> WindowContext {
    guard let frontName, !frontName.isEmpty, !islandFocused.load(ordering: .sequentiallyConsistent) else { return WindowContext() }
    guard let app = focusedApp(), app.name == frontName, app.pid > 0 else { return WindowContext() }
    let appEl = AXUIElementCreateApplication(app.pid)
    AXUIElementSetMessagingTimeout(appEl, 0.5)
    let win = attr(appEl, kAXFocusedWindowAttribute).map { $0 as! AXUIElement }
    let rawTitle = win.flatMap { attr($0, kAXTitleAttribute) as? String } ?? ""
    let frame = rectArray(win.flatMap(frameOf))
    if let g = scopeGuard, Scope.apps.contains(app.name) {
        let shown = win.map { g.title(rawTitle, app: app, page: pageURL($0)) } ?? ""
        return WindowContext(title: String(shown.prefix(200)), frame: shown.isEmpty ? nil : frame, tabs: [])
    }
    let title = String(rawTitle.prefix(200))
    let tabs: [String]
    if let bid = bundleID(app.pid), browsers.contains(bid) {
        let found = win.map { extractBrowserTabs($0, limit: 12) } ?? []
        tabs = found.isEmpty ? extractWindowTitles(appEl, limit: 12) : found
    } else {
        tabs = extractWindowTitles(appEl, limit: 12)
    }
    return WindowContext(title: title, frame: frame, tabs: tabs)
}

let systemAlertOwners: Set<String> = ["SecurityAgent", "UserNotificationCenter", "CoreServicesUIAgent"]

/// The front window, its sheets and dialogs, and system alerts, for the pre-action guard.
func liveWindowGuardState() -> WindowGuardState {
    var s = WindowGuardState()
    let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    s.systemAlerts = windows.filter { systemAlertOwners.contains($0[kCGWindowOwnerName as String] as? String ?? "") }.count
    guard let app = focusedApp(), app.pid > 0 else { return s }
    s.pid = app.pid
    let appEl = AXUIElementCreateApplication(app.pid)
    AXUIElementSetMessagingTimeout(appEl, 0.25)
    s.windowFrame = attr(appEl, kAXFocusedWindowAttribute).flatMap { frameOf($0 as! AXUIElement) }
    for w in attr(appEl, kAXWindowsAttribute) as? [AXUIElement] ?? [] {
        if ["AXDialog", "AXSystemDialog"].contains(attr(w, kAXSubroleAttribute) as? String ?? ""), let f = frameOf(w) { s.modals.append(f) }
        for c in attr(w, kAXChildrenAttribute) as? [AXUIElement] ?? [] where attr(c, kAXRoleAttribute) as? String == "AXSheet" {
            if let f = frameOf(c) { s.modals.append(f) }
        }
    }
    s.focus = focusedElement().flatMap(frameOf).map { CGPoint(x: $0.midX, y: $0.midY) }
    return s
}
