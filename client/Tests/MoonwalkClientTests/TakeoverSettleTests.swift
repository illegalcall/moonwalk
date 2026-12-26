import Foundation
import Testing
@testable import MoonwalkClient

/// A session that just clicked at (780, 1385), past the move grace.
private func clicked() -> Session {
    let s = testSession()
    s.pointer = PostedPointer()
    s.pointer.point.withLock { $0 = CGPoint(x: 780, y: 1385) }
    s.q.sync { s.armed = true }
    return s
}

@Test func theSystemSettlingThePointerIsNoTakeover() {
    let s = clicked()
    s.q.sync { s.localInput(LocalInput(why: "type 5 at (780, 1384)", move: true, point: CGPoint(x: 780, y: 1384))) }
    s.q.sync { s.localInput(LocalInput(why: "move", move: true, point: CGPoint(x: 784, y: 1389))) }  // 5.7 pt
    #expect(sent(s).isEmpty)
    s.q.sync { s.localInput(LocalInput(why: "move", move: true, point: CGPoint(x: 790, y: 1385))) }
    #expect(types(s).isEmpty)
}

@Test func clicksAndKeysNearThePostedPointDoNotCancel() {
    let click = clicked()
    click.q.sync { click.localInput(LocalInput(why: "click", down: true, point: CGPoint(x: 780, y: 1385))) }
    #expect(types(click).isEmpty)
    let key = clicked()
    key.q.sync { key.localInput(LocalInput(why: "key", key: true)) }
    #expect(types(key).isEmpty)
}

@Test func helperProcessesGetTheirAppsName() {
    #expect(appName(executable: "/Applications/Murmur Desk.app/Contents/Frameworks/Murmur Desk Helper.app/Contents/MacOS/Murmur Desk Helper")
        == "Murmur Desk")
    #expect(appName(executable: "/Applications/zoom.us.app/Contents/MacOS/zoom.us") == "zoom.us")
    #expect(appName(executable: "/usr/libexec/coreaudiod") == nil && appName(executable: "") == nil)
    #expect(displayName(bundleID: "com.electron.murmur-desk.helper") == "Murmur Desk")
    #expect(displayName(bundleID: "us.zoom.xos") == "Xos" && displayName(bundleID: "com.quietnote.app") == "Quietnote")
    #expect(displayName(bundleID: "com.hnc.Discord.helper.Renderer") == "Discord")
    #expect(displayName(bundleID: "helper") == "helper")
}
