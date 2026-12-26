import ApplicationServices
import Foundation
import Testing
@testable import MoonwalkClient

@Test func timedOutPressNeverPostsASecondClick() {
    for ran in [false, true] {
        var state = BackgroundClicks<String>()
        var effects = 0, mouse = 0
        let result = state.deliver("button", action: kAXPressAction) {
            if ran { effects += 1 }
            return .cannotComplete
        }
        if result == .refused { mouse += 1 }
        #expect(result == .unverified && effects == (ran ? 1 : 0) && mouse == 0)
    }
}

@Test func unsupportedPressAllowsMouseFallback() {
    for error in [AXError.actionUnsupported, .invalidUIElement, .notImplemented] {
        var state = BackgroundClicks<String>()
        #expect(state.deliver("button", action: kAXPressAction) { error } == .refused)
    }
}

@Test func plannerRetryUsesMouseWithoutRepeatingAX() {
    var state = BackgroundClicks<String>()
    var calls = 0, mouse = 0
    #expect(state.deliver("button", action: kAXPressAction) { calls += 1; return .cannotComplete } == .unverified)
    for _ in 0..<2 {
        if state.deliver("button", action: kAXPressAction, perform: { calls += 1; return .cannotComplete }) == .refused {
            mouse += 1
        }
    }
    #expect(calls == 1 && mouse == 2)
    #expect(state.deliver("other", action: kAXPressAction) { calls += 1; return .success } == .applied)
    #expect(state.deliver("button", action: kAXShowMenuAction) { calls += 1; return .cannotComplete } == .unverified)
    #expect(state.deliver("button", action: kAXShowMenuAction) { calls += 1; return .success } == .refused)
    #expect(calls == 3)
}

@Test func unknownAXClickErrorsStayUnverified() {
    var state = BackgroundClicks<String>()
    #expect(state.deliver("button", action: kAXPressAction) { .failure } == .unverified)
}

@Test func unverifiedTypingIncludesCurrentValueAndClicksDoNotReadText() {
    let text = unverifiedDeliveryDetail(.type("hello")) { "HELLO" }
    #expect(text.contains("unverified") && text.contains("Current field value: \"HELLO\""))
    #expect(unverifiedDeliveryDetail(.type("hello")) { nil }.contains("unreadable"))
    let click = unverifiedDeliveryDetail(.click(.zero, .left, count: 1)) { Issue.record("Click read text"); return "secret" }
    #expect(click.contains("screen") && !click.contains("secret"))
}
