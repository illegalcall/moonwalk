import CoreVideo
import Foundation
import Testing
@testable import MoonwalkClient

@Test func idleSleepsAfterTenSecondsAndWakeResetsDeadline() {
    var idle = SessionIdle()
    idle.wake(at: 100)
    idle.update(at: 110, active: false)
    #expect(!idle.sleeping)
    idle.update(at: 110.01, active: false)
    #expect(idle.sleeping)
    idle.wake(at: 120)
    #expect(!idle.sleeping && idle.lastActivityAt == 120)
    idle.update(at: 130, active: false)
    #expect(!idle.sleeping)
    idle.update(at: 140, active: true)
    #expect(!idle.sleeping && idle.lastActivityAt == 140)
}

@Test func idleSessionPausesSnapshotsAndDropsVideo() {
    let s = testSession()
    s.q.sync {
        s.now = { 100 }
        s.idle.wake(at: 80)
        s.updateIdle()
        #expect(s.idle.sleeping && s.snapshotsSuppressed && s.ax.isPaused)
        s.emit(testIdlePixelBuffer(), display: 1, fresh: true)
        #expect(s.frames == 0 && s.lastFrame == nil)
        s.wakeNow()
        #expect(!s.idle.sleeping && !s.ax.isPaused && s.awaitingWakeFrame)
        s.closed = true
    }
}

@Test func micTaskConfirmAndComposerPreventIdleSleep() {
    for activity in 0..<4 {
        let s = testSession()
        s.q.sync {
            s.now = { 100 }
            s.idle.wake(at: 80)
            switch activity {
            case 0: s.state.mic = true
            case 1: s.state.status = .thinking
            case 2: s.state.confirm = "Allow?"
            default: s.composerOpen = true
            }
            s.updateIdle()
            #expect(!s.idle.sleeping && s.idle.lastActivityAt == 100)
        }
    }
}

private func testIdlePixelBuffer() -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA, nil, &buffer)
    return buffer!
}


@Test func finishingActivityStartsAFullIdlePeriod() {
    let s = testSession()
    s.q.sync {
        s.now = { 100 }
        s.state.status = .thinking
        s.now = { 109 }
        s.state.status = .connected
        #expect(s.idle.lastActivityAt == 109)
        s.now = { 119 }
        s.updateIdle()
        #expect(!s.idle.sleeping)
        s.now = { 120 }
        s.updateIdle()
        #expect(s.idle.sleeping)
    }
}

@Test func readTextCannotResumeIdleOrPausedSnapshots() {
    let session = testSession()
    session.q.sync {
        session.idle.wake(at: 0)
        session.idle.update(at: 20, active: false)
        let command = try! JSONDecoder().decode(Command.self, from: Data(#"{"id":"read","action":"read_text"}"#.utf8))
        session.run(command) { result in
            guard case .nack(let reason, _) = result else { Issue.record("Idle text read was allowed"); return }
            #expect(reason == "safety")
        }
        #expect(session.idle.sleeping)
    }
}
