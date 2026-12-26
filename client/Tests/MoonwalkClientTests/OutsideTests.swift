import ApplicationServices
import Testing
@testable import MoonwalkClient

private let reported: Void = { refusedOutside = { Issue.record("\($0)") } }()

/// Gives a session nothing of the apps on this Mac, and fails the run when a test still reaches one of them.
func stayInside(_ s: Session) {
    _ = reported
    s.focused = { nil }
    s.textFocused = { false }
    s.cover = { _, _ in nil }
    s.windowGuard = { WindowGuardState(pid: workspacePid()) }
}

@Test(.enabled(if: !screenTests)) func testsReachNoOtherApp() async {
    _ = reported
    #expect(!mayReachOutside, "the test runner has a new name")
    guard !mayReachOutside else { return }
    let other = AXUIElementCreateApplication(1)
    withKnownIssue { #expect(focusedElement() == nil) }
    withKnownIssue { #expect(axSet(other, kAXSelectedTextAttribute, "x" as CFString) == .cannotComplete) }
    withKnownIssue { #expect(axPerform(other, kAXPressAction) == .cannotComplete) }
    withKnownIssue { post(CGEvent(source: nil)) }
    // No app has this address or this path.
    let nothing = URL(string: "moonwalk-test-nothing:x")!
    withKnownIssue { #expect(!openOutside(nothing)) }
    withKnownIssue { #expect(open(nothing, in: nil) != nil) }
    withKnownIssue { #expect(launch(InstalledApp(url: URL(filePath: "/nothing.app"), bundleID: "none")) != nil) }
    await withKnownIssue { _ = try await screenContent() }
    #expect(await backdropLuminance(CGRect(x: 0, y: 0, width: 9, height: 9)) == nil)
    #expect(attr(other, kAXRoleAttribute) == nil)
}
