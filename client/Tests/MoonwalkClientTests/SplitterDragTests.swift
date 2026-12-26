import CoreGraphics
import Foundation
import Testing
@testable import MoonwalkClient

@Test func splittersAndResizeHandlesAreReported() {
    for role in ["AXSplitter", "AXHandle", "AXGrowArea"] { #expect(interactiveRoles.contains(role), "\(role)") }
}

@Test func dragFromATargetGoesFromItsCenterToTheGivenPoint() throws {
    let json = #"{"id":"c1","action":"drag","target":"e42","to_x":1600,"to_y":700}"#
    let c = try JSONDecoder().decode(Command.self, from: Data(json.utf8))
    let screen = CGSize(width: 2560, height: 1440)
    #expect(throws: CommandError.invalid("drag needs x and y")) { try c.parse(screen: screen) }
    // A 1 pt wide sidebar divider.
    let splitter = CGRect(x: 800, y: 100, width: 1, height: 600)
    #expect(try c.aimed(at: splitter).parse(screen: screen) == .drag(from: CGPoint(x: 800.5, y: 400), to: CGPoint(x: 1600, y: 700)))
}

@Test func standardDragsSettleLongEnoughForWebResizeHandles() {
    #expect(DragProfile.standard.settle == 60)
}

@Test func fastStrokesWaitOverAChromeFrameAtEachStep() {
    let f = DragProfile.fastStroke
    #expect(f == DragProfile(settle: 25, press: 45, liftStep: 10, travelStep: 8, session: 0, hoverStep: 0, hover: 0, releaseWait: 25))
    let frame = 1000.0 / 60
    for ms in [f.settle, f.press, f.releaseWait] { #expect(Double(ms) > frame * 1.4) }
}

@Test func oneStrokeUsesOneSourceAndEventNumber() {
    let stroke = MouseStroke(), a = CGPoint(x: 100, y: 200), b = CGPoint(x: 140, y: 230)
    let events = [stroke.event(.mouseMoved, a), stroke.event(.leftMouseDown, a),
                  stroke.event(.leftMouseDragged, b, delta: CGPoint(x: 40, y: 30)), stroke.event(.leftMouseUp, b)].map { $0! }
    #expect(events.map(\.type) == [.mouseMoved, .leftMouseDown, .leftMouseDragged, .leftMouseUp])
    let state = events[0].getIntegerValueField(.eventSourceStateID)
    for e in events {
        #expect(e.getIntegerValueField(.eventSourceStateID) == state)
        #expect(e.getIntegerValueField(.mouseEventNumber) == stroke.number)
        #expect(e.getIntegerValueField(.mouseEventClickState) == 1 && e.flags.isEmpty)
        #expect(e.getIntegerValueField(.mouseEventButtonNumber) == 0)
    }
    #expect(events[2].location == b && events[2].getIntegerValueField(.mouseEventDeltaX) == 40
            && events[2].getIntegerValueField(.mouseEventDeltaY) == 30)
    // The next stroke gets its own source and a higher number.
    let next = MouseStroke(), e = next.event(.leftMouseDown, a)!
    #expect(next.number > stroke.number && e.getIntegerValueField(.mouseEventNumber) == next.number)
    #expect(e.getIntegerValueField(.eventSourceStateID) != state)
}

@Test func everyMoveCarriesHowFarItWent() throws {
    let cursor = CGPoint(x: 100, y: 200), posted = CGPoint(x: 130, y: 165), to = CGPoint(x: 140, y: 170)
    let at = { (type: CGEventType, delta: CGPoint, posted: CGPoint?) in
        let e = try #require(mouseEvent(type, to, delta: delta, flags: []))
        addMovement(e, cursor: cursor, posted: posted)
        return [.mouseEventDeltaX, .mouseEventDeltaY, .eventUnacceleratedPointerMovementX, .eventUnacceleratedPointerMovementY].map { e.getDoubleValueField($0) }
    }
    for type in [CGEventType.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged] {
        #expect(try at(type, .zero, nil) == [40, -30, 40, -30])
        #expect(try at(type, CGPoint(x: 7, y: 5), posted) == [7, 5, 7, 5])
    }
    // In an app that holds the cursor still, each step of a drag is one step long.
    #expect(try at(.leftMouseDragged, .zero, posted) == [10, 5, 10, 5])
    #expect(try at(.mouseMoved, .zero, posted) == [40, -30, 40, -30])
    #expect(try at(.leftMouseDown, .zero, posted) == [0, 0, 0, 0])
}
