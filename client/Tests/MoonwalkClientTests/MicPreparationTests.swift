import Foundation
import Synchronization
import Testing
@testable import MoonwalkClient

private func preparingSession() -> Session {
    let session = Session(url: URL(string: "http://127.0.0.1:1/session")!, live: true, mic: false, micTrack: true)
    session.micAuthorized = { true }
    session.prepareMicrophone = { _ in }
    return session
}

private func finishPreparation(_ session: Session) {
    session.micPreparation.sync {}
    session.q.sync {}
}

@Test func micPreparationRequiresAuthorizationAndNeverAnnouncesListening() {
    let session = preparingSession()
    defer { session.q.sync { session.stopWork() } }
    session.micAuthorized = { false }
    session.q.sync { session.prepareMic() }
    finishPreparation(session)
    #expect(session.q.sync { session.preparedMicCapture == nil && session.preparingMicCapture == nil })
    session.micAuthorized = { true }
    session.q.sync { session.prepareMic() }
    finishPreparation(session)
    #expect(session.q.sync { session.preparedMicCapture != nil && session.micCapture == nil && !session.state.mic && !session.state.micStarting })
    #expect(!types(session).contains("voice.listening") && !types(session).contains("voice.ptt"))
    #expect(!processUsesAudioInput(getpid()))
}

@Test func closingMicReturnsTheSameCaptureForPreparation() throws {
    let session = preparingSession(), prepared = Mutex<[UUID]>([])
    defer { session.q.sync { session.stopWork() } }
    session.prepareMicrophone = { capture in prepared.withLock { $0.append(capture.id) } }
    session.q.sync { session.prepareMic() }
    finishPreparation(session)
    let capture = try #require(session.q.sync { session.preparedMicCapture })
    session.q.sync {
        session.preparedMicCapture = nil
        session.micCapture = capture
        session.state.mic = true
        session.closeMic()
    }
    finishPreparation(session)
    #expect(prepared.withLock { $0 == [capture.id, capture.id] })
    #expect(session.q.sync { session.preparedMicCapture === capture && session.micCapture == nil && !session.state.mic })
}

@Test func micConfigurationChangePreparesTheCachedCaptureAgain() throws {
    let session = preparingSession(), prepared = Mutex<[UUID]>([])
    defer { session.q.sync { session.stopWork() } }
    session.prepareMicrophone = { capture in prepared.withLock { $0.append(capture.id) } }
    session.q.sync { session.prepareMic() }
    finishPreparation(session)
    let capture = try #require(session.q.sync { session.preparedMicCapture })
    session.q.sync { session.micConfigurationChanged(capture.id) }
    finishPreparation(session)
    #expect(prepared.withLock { $0 == [capture.id, capture.id] })
    #expect(session.q.sync { session.preparedMicCapture === capture })
    session.q.sync { session.micConfigurationChanged(UUID()) }
    finishPreparation(session)
    #expect(prepared.withLock { $0.count == 2 })
}

@Test func micConfigurationChangeDuringPreparationDiscardsTheOldResult() throws {
    let session = preparingSession(), started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
    let count = Mutex(0)
    defer { session.q.sync { session.stopWork() } }
    session.prepareMicrophone = { _ in
        let first = count.withLock { $0 += 1; return $0 == 1 }
        if first { started.signal(); release.wait() }
    }
    session.q.sync { session.prepareMic() }
    #expect(started.wait(timeout: .now() + 2) == .success)
    let capture = try #require(session.q.sync { session.preparingMicCapture })
    session.q.sync { session.micConfigurationChanged(capture.id) }
    release.signal()
    finishPreparation(session)
    #expect(count.withLock { $0 == 2 })
    #expect(session.q.sync { session.preparedMicCapture === capture && session.preparingMicCapture == nil })
}

@Test func closingSessionDiscardsPendingMicPreparation() {
    let session = preparingSession(), started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
    session.prepareMicrophone = { _ in started.signal(); release.wait() }
    session.q.sync { session.prepareMic() }
    #expect(started.wait(timeout: .now() + 2) == .success)
    session.q.sync { session.stopWork() }
    release.signal()
    finishPreparation(session)
    #expect(session.q.sync { session.closed && session.preparedMicCapture == nil && session.preparingMicCapture == nil && session.micCapture == nil })
    #expect(!types(session).contains("voice.listening"))
}

@Test func failedMicPreparationLeavesTheMicClosedAndAllowsRetry() {
    let session = preparingSession()
    defer { session.q.sync { session.stopWork() } }
    session.prepareMicrophone = { _ in throw URLError(.resourceUnavailable) }
    session.q.sync { session.prepareMic() }
    finishPreparation(session)
    #expect(session.q.sync { session.preparedMicCapture == nil && session.preparingMicCapture == nil && !session.state.mic })
    session.prepareMicrophone = { _ in }
    session.q.sync { session.prepareMic() }
    finishPreparation(session)
    #expect(session.q.sync { session.preparedMicCapture != nil })
}

@Test func micAuthorizationRemovedDuringPreparationDiscardsTheResult() {
    let session = preparingSession(), authorized = Mutex(true)
    let started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
    defer { session.q.sync { session.stopWork() } }
    session.micAuthorized = { authorized.withLock { $0 } }
    session.prepareMicrophone = { _ in started.signal(); release.wait() }
    session.q.sync { session.prepareMic() }
    #expect(started.wait(timeout: .now() + 2) == .success)
    authorized.withLock { $0 = false }
    release.signal()
    finishPreparation(session)
    #expect(session.q.sync { session.preparedMicCapture == nil && session.preparingMicCapture == nil && session.micCapture == nil })
}
