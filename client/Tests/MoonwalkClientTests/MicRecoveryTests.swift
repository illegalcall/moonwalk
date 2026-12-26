import Foundation
import QuartzCore
import Synchronization
import Testing
@testable import MoonwalkClient

private final class RecoveryFixture: Sendable {
    let session = testSession()
    let callbacks = Mutex<[MicCaptureCallbacks]>([])
    let frames = Mutex<[Data]>([])

    init() {
        session.prepareMicrophone = { _ in }
        session.startMicrophone = { [weak self] _, callback in
            guard let self else { return }
            let count = self.callbacks.withLock { $0.append(callback); return $0.count }
            callback.ready()
            callback.pcm(Data(repeating: UInt8(count), count: 1024))
        }
        session.sendPCM = { [weak self] _, frame in self?.frames.withLock { $0.append(frame) } }
        session.q.sync { session.sessionID = "test" }
        session.setMic(true, ptt: true)
        flush()
    }

    func flush() {
        session.q.sync {}
        session.q.sync {}
    }

    func finishRestart() {
        session.micPreparation.sync {}
        flush()
    }

    func change() {
        session.q.sync { session.micConfigurationChanged(session.micCapture!.id) }
    }

    func clean() {
        session.q.sync { session.closeMic() }
        finishRestart()
    }
}

@Test func runningMicConfigurationChangeKeepsListeningAndPCM() {
    let f = RecoveryFixture()
    defer { f.clean() }
    f.session.microphoneHealth = { _ in MicCaptureHealth(running: true, lastPCMAt: CACurrentMediaTime()) }
    f.change()
    f.callbacks.withLock { $0[0] }.pcm(Data(repeating: 7, count: 1024))
    f.flush()
    #expect(f.callbacks.withLock { $0.count == 1 })
    #expect(f.frames.withLock { $0.count == 2 && $0.last?.first == 7 })
    #expect(f.session.q.sync { f.session.state.mic && f.session.pttActive && f.session.micRestart == nil })
    #expect(sent(f.session).filter { $0["type"] as? String == "voice.listening" }.map { $0["on"] as? Bool } == [true])
    #expect(sent(f.session).filter { $0["type"] as? String == "voice.ptt" }.map { $0["active"] as? Bool } == [true])
}

@Test func stoppedMicConfigurationRestartsWithoutEndingPTTAndDropsOldPCM() {
    let f = RecoveryFixture()
    defer { f.clean() }
    f.session.microphoneHealth = { _ in MicCaptureHealth(running: false) }
    f.change()
    f.finishRestart()
    #expect(f.callbacks.withLock { $0.count == 2 })
    #expect(f.frames.withLock { $0.map { $0.first! } == [1, 2] })
    f.callbacks.withLock { $0[0] }.pcm(Data(repeating: 8, count: 1024))
    f.callbacks.withLock { $0[1] }.pcm(Data(repeating: 9, count: 1024))
    f.flush()
    #expect(f.frames.withLock { $0.map { $0.first! } == [1, 2, 9] })
    #expect(f.session.q.sync { f.session.state.mic && f.session.pttActive && f.session.micRestart == nil })
    #expect(sent(f.session).filter { $0["type"] as? String == "voice.listening" }.map { $0["on"] as? Bool } == [true])
    #expect(sent(f.session).filter { $0["type"] as? String == "voice.ptt" }.map { $0["active"] as? Bool } == [true])
}

@Test func pttReleaseDuringMicRestartCancelsTheLateStart() {
    let f = RecoveryFixture(), started = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
    defer { f.clean() }
    f.session.microphoneHealth = { _ in MicCaptureHealth(running: false) }
    f.session.prepareMicrophone = { _ in started.signal(); release.wait() }
    f.change()
    #expect(started.wait(timeout: .now() + 2) == .success)
    f.session.endPTT()
    f.flush()
    #expect(f.session.q.sync { f.session.micCapture == nil && !f.session.state.mic && !f.session.pttActive })
    release.signal()
    f.finishRestart()
    f.callbacks.withLock { $0[0] }.ready()
    f.callbacks.withLock { $0[0] }.pcm(Data(repeating: 9, count: 1024))
    f.flush()
    #expect(f.callbacks.withLock { $0.count == 1 })
    #expect(f.frames.withLock { $0.count == 1 })
    #expect(f.session.q.sync { f.session.micCapture == nil && !f.session.state.mic })
    #expect(sent(f.session).filter { $0["type"] as? String == "voice.listening" }.map { $0["on"] as? Bool } == [true, false])
    #expect(sent(f.session).filter { $0["type"] as? String == "voice.ptt" }.map { $0["active"] as? Bool } == [true, false])
}

@Test func failedMicRestartClosesCaptureAndReportsTheFailure() {
    let f = RecoveryFixture()
    defer { f.clean() }
    f.session.microphoneHealth = { _ in MicCaptureHealth(running: false) }
    f.session.prepareMicrophone = { _ in throw URLError(.resourceUnavailable) }
    f.change()
    f.finishRestart()
    #expect(f.session.q.sync { f.session.micCapture == nil && !f.session.state.mic && f.session.state.reply == "The microphone could not be reopened." })
}
