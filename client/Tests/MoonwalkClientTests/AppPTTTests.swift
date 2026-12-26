import AppKit
import Foundation
import Testing
@testable import MoonwalkClient

@MainActor private struct TalkFixture {
    let directory = FileManager.default.temporaryDirectory.appending(path: "mw-app-ptt-\(UUID().uuidString)")
    let app: AppController
    let session = testSession()

    init() throws {
        app = AppController(source: directory, defaults: TestDefaults(), environment: ["MOONWALK_SUPPORT_DIR": directory.path])
        app.model.voice = true
        app.session = session
        session.q.sync { session.micCapture = MicCapture { _ in } }
    }

    func observe(_ session: Session) {
        let state = session.q.sync { session.state }
        app.island.model.state = state
        app.stateChanged(state, state)
    }

    func press() -> Int {
        app.talkKey(.pttStart, authorized: true)
        session.q.sync {}
        let generation = session.q.sync { session.beginMicOpening() }
        observe(session)
        return generation
    }

    func clean() {
        session.q.sync { session.closeMic() }
        try? FileManager.default.removeItem(at: directory)
    }
}

@MainActor @Test func appPTTStartingReadyAndReleaseEndsRecording() async throws {
    let f = try TalkFixture()
    defer { f.clean() }
    let generation = f.press()
    #expect(f.app.pttOpen)
    f.session.q.sync { f.session.micReady(generation) }
    f.observe(f.session)
    f.app.talkKey(.pttEnd, authorized: true)
    f.session.q.sync {}
    #expect(sent(f.session).filter { $0["type"] as? String == "voice.ptt" }.map { $0["active"] as? Bool } == [true, false])
    try await Task.sleep(for: .milliseconds(300))
    #expect(f.session.q.sync { f.session.micCapture == nil && !f.session.state.mic })
}

@MainActor @Test func appPTTReleaseBeforeReadyCancelsOpening() throws {
    let f = try TalkFixture()
    defer { f.clean() }
    let generation = f.press()
    f.app.talkKey(.pttEnd, authorized: true)
    f.session.q.sync {}
    #expect(f.session.q.sync { f.session.micCapture == nil && !f.session.state.micStarting })
    f.session.q.sync { f.session.micReady(generation) }
    #expect(!sent(f.session).contains { $0["type"] as? String == "voice.ptt" && $0["active"] as? Bool == true })
    #expect(!f.session.q.sync { f.session.state.mic || f.session.state.micStarting })
}

@MainActor @Test func appHandoffMakesLateReleaseLeaveTheNextSessionAlone() throws {
    let f = try TalkFixture()
    defer { f.clean() }
    let generation = f.press()
    f.session.q.sync { f.session.micReady(generation) }
    f.observe(f.session)
    f.session.q.sync { #expect(f.session.handOffMic(to: (42, "Murmur Desk"))) }
    f.observe(f.session)
    let next = testSession()
    defer { next.q.sync { next.closeMic() } }
    next.q.sync { next.micCapture = MicCapture { _ in }; next.state.mic = true }
    f.app.session = next
    f.observe(next)
    f.app.talkKey(.pttEnd, authorized: true)
    next.q.sync {}
    #expect(next.q.sync { next.micCapture != nil && next.state.mic && !next.state.micStarting })
    #expect(!sent(next).contains { $0["type"] as? String == "voice.ptt" })
}

@MainActor @Test(arguments: [false, true]) func appTalkToggleCancelsOpening(doubleTap: Bool) throws {
    let f = try TalkFixture()
    defer { f.clean() }
    let generation = f.press()
    if doubleTap { f.app.talkKey(.handsFreeToggle, authorized: true) } else { f.app.talk() }
    f.session.q.sync {}
    #expect(f.session.q.sync { f.session.micCapture == nil && !f.session.state.micStarting })
    f.session.q.sync { f.session.micReady(generation) }
    #expect(!f.session.q.sync { f.session.state.mic || f.session.state.micStarting })
}
