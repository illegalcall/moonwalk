import AppKit
import ApplicationServices
import Testing
@testable import MoonwalkClient

/// A window far outside the screen with a web page of `texts` lines and then `fields`, and what the page answers when it is
/// asked for its text fields. nil: it does not know the question.
@MainActor private final class LongPage {
    final class Part: NSAccessibilityElement {
        nonisolated(unsafe) var valueReads = 0
        override func accessibilityValue() -> Any? {
            valueReads += 1
            return super.accessibilityValue()
        }
    }
    final class Page: NSAccessibilityElement {
        nonisolated(unsafe) var answer: [NSAccessibilityElement]?
        nonisolated(unsafe) var asked: [[String: Any]] = []
        nonisolated(unsafe) var slow = false
        override func accessibilityParameterizedAttributeNames() -> [NSAccessibility.ParameterizedAttribute] {
            answer == nil ? [] : [.init(rawValue: "AXUIElementsForSearchPredicate")]
        }
        override func accessibilityAttributeValue(_ attribute: NSAccessibility.ParameterizedAttribute, forParameter parameter: Any?) -> Any? {
            asked.append(parameter as? [String: Any] ?? [:])
            if slow { usleep(120_000) }
            return answer
        }
    }

    /// macOS answers about the windows of an app only once it has finished launching.
    static let launched: Void = {
        NSApplication.shared.setActivationPolicy(.accessory)
        NSApplication.shared.finishLaunching()
    }()

    let window = NSWindow(contentRect: CGRect(x: -20000, y: 0, width: 800, height: 600), styleMask: .borderless, backing: .buffered, defer: false)
    let page = Page()

    init(texts: Int, fields: [Part]) {
        _ = Self.launched
        window.isReleasedWhenClosed = false
        let view = window.contentView!
        place(page, .init(rawValue: "AXWebArea"), "", CGRect(x: 0, y: 0, width: 800, height: 600), in: view)
        let lines = (0..<texts).map { i in
            let line = Part()
            place(line, .button, "Line \(i)", CGRect(x: 0, y: 500, width: 100, height: 20), in: page)
            return line
        }
        for f in fields { f.setAccessibilityParent(page) }
        page.setAccessibilityChildren(lines + fields)
        view.setAccessibilityElement(true)
        view.setAccessibilityChildren([page])
        window.orderBack(nil)
    }

    private func place(_ e: NSAccessibilityElement, _ role: NSAccessibility.Role, _ name: String, _ frame: CGRect, in parent: Any) {
        e.setAccessibilityRole(role)
        e.setAccessibilityLabel(name)
        e.setAccessibilityParent(parent)
        e.setAccessibilityFrame(frame.offsetBy(dx: window.frame.minX, dy: window.frame.minY))
    }

    func field(_ name: String, y: CGFloat = 20, role: NSAccessibility.Role = .textArea) -> Part {
        let e = Part()
        place(e, role, name, CGRect(x: 10, y: y, width: 700, height: 60), in: page)
        return e
    }

    /// A frame in the page with one image.
    func frame(_ url: String, image: String) -> Part {
        let e = Part(), picture = Part()
        place(e, .init(rawValue: "AXWebArea"), "", CGRect(x: 0, y: 100, width: 700, height: 200), in: page)
        e.setAccessibilityURL(URL(string: url))
        place(picture, .image, image, CGRect(x: 0, y: 100, width: 700, height: 200), in: e)
        e.setAccessibilityChildren([picture])
        return e
    }

    func add(_ fields: [Part]) { page.setAccessibilityChildren((page.accessibilityChildren() ?? []) + fields) }

    func read() throws -> [(AXUIElement, AXNode)] {
        let windows = try #require(attr(AXUIElementCreateApplication(getpid()), kAXWindowsAttribute) as? [AXUIElement])
        let own = try #require(windows.first { frameOf($0)?.minX == -20000 })
        return walk(own).elements
    }
}

@MainActor @Suite(.serialized) struct PageFieldsTests {
    private func page(_ texts: Int, _ make: (LongPage) -> (tree: [LongPage.Part], answer: [LongPage.Part]?)) -> LongPage {
        let p = LongPage(texts: texts, fields: []), (tree, answer) = make(p)
        p.add(tree)
        p.page.answer = answer
        return p
    }

    @Test func theMessageBoxUnderALongPageIsListed() throws {
        let p = page(400) { p in let box = p.field("Message"); return ([box], [box]) }
        defer { p.window.close() }
        let all = try p.read()
        #expect(all.count == walkLimit + 1)
        #expect(all.last?.1.role == "AXTextArea" && all.last?.1.name == "Message")
        #expect(p.page.asked.count == 1 && p.page.asked[0]["AXVisibleOnly"] as? Bool == true)
    }

    @Test func whatIsInAFrameOfAnotherSiteIsMarked() throws {
        let p = page(1) { p in
            p.page.setAccessibilityURL(URL(string: "https://game.test/aim"))
            return ([p.frame("https://ads.test/banner", image: "Click Here"), p.frame("about:blank", image: "Editor"), p.frame("about:srcdoc", image: "Preview"),
                     p.frame("https://maps.game.test/map", image: "Map")], nil)
        }
        defer { p.window.close() }
        let all = try p.read()
        #expect(all.filter(\.1.foreign).map(\.1.name) == ["Click Here"])
        #expect(all.count == 5)
    }

    @Test func aShortPageIsNotAsked() throws {
        let p = page(200) { p in let box = p.field("Message"); return ([box], [box]) }
        defer { p.window.close() }
        #expect(try p.read().count == 201 && p.page.asked.isEmpty)
    }

    @Test func anAppThatDoesNotKnowTheQuestionHasTheListAsBefore() throws {
        let p = page(400) { p in ([p.field("Message")], nil) }
        defer { p.window.close() }
        #expect(try p.read().count == walkLimit)
    }

    @Test func aPageThatAnswersSlowlyIsNotAskedAtEveryRead() throws {
        let p = page(400) { p in let box = p.field("Message"); return ([box], [box]) }
        defer { p.window.close() }
        p.page.slow = true
        for _ in 0..<3 { _ = try p.read() }
        #expect(p.page.asked.count == 1)
    }

    @Test func theFieldsStayListedWhenThePageIsSlowOnce() throws {
        let p = page(400) { p in let box = p.field("Message"), other = p.field("Closed later"); return ([box, other], [box, other]) }
        defer { p.window.close() }
        #expect(try p.read().count == walkLimit + 2)
        (p.page.slow, p.page.answer) = (true, nil)
        #expect(try p.read().count == walkLimit + 2)
        (p.page.slow, p.page.answer) = (false, nil)
        (p.page.accessibilityChildren()?.last as? LongPage.Part)?.setAccessibilityFrame(.zero)
        let all = try p.read()
        #expect(all.count == walkLimit + 1 && all.last?.1.name == "Message" && p.page.asked.count == 2)
    }

    @Test func aFieldIsListedOnceAlthoughItIsFoundAgain() throws {
        let p = page(0) { p in let first = p.field("Search", y: 560), box = p.field("Message"); return ([first], [first, box, box]) }
        defer { p.window.close() }
        p.add((0..<400).map { p.field("Line \($0)", y: 300, role: .button) })
        let all = try p.read()
        #expect(all.filter { $0.1.name == "Search" }.count == 1 && all.filter { $0.1.name == "Message" }.count == 1)
        #expect(all.count == walkLimit + 1)
    }

    @Test func aFieldOutsideTheWindowOrOfAnotherKindIsNotListed() throws {
        let p = page(400) { p in let below = p.field("Below", y: -900), button = p.field("Button", role: .button); return ([below, button], [below, button]) }
        defer { p.window.close() }
        #expect(try p.read().count == walkLimit)
    }

    @Test func aPasswordFoundThisWayIsTreatedLikeAListedOne() throws {
        func read(after lines: Int) throws -> (AXNode?, reads: Int) {
            var secret: LongPage.Part!
            let p = page(lines) { p in
                secret = p.field("Password", role: .textField)
                secret.setAccessibilitySubrole(.secureTextField)
                secret.setAccessibilityValue("hunter2")
                return ([secret], [secret])
            }
            defer { p.window.close() }
            return (try p.read().last?.1, secret.valueReads)
        }
        let listed = try read(after: 10), found = try read(after: 400)
        #expect(found.0?.name == "Password" && found.0?.password == true && found.0 == listed.0)
        #expect(found.reads == 0 && listed.reads == 0)
    }

    @Test func itsIdStaysWhenThePageGrowsAndWhenThePageDoesNotAnswerOnce() throws {
        let p = page(400) { p in let box = p.field("Message"); return ([box], [box]) }
        defer { p.window.close() }
        var s = AXState<AXUIElement>()
        _ = s.update(try p.read())
        let id = try #require(s.order.last), first = s.order.first
        p.add([p.field("One more", role: .button)])
        #expect(s.update(try p.read()).added.isEmpty && s.order.last == id && s.order.first == first)
        let answer = p.page.answer
        p.page.answer = nil
        #expect(s.update(try p.read()).removed == [id])
        p.page.answer = answer
        #expect(s.update(try p.read()).added == [id])
    }
}
