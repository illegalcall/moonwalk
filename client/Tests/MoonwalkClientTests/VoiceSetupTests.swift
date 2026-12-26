import AppKit
import SwiftUI
import Testing
@testable import MoonwalkClient

/// A session whose microphone and connection are stand-ins.
private func micSession() -> Session {
    let s = testSession()
    s.prepareMicrophone = { _ in }
    s.startMicrophone = { _, callback in callback.ready() }
    s.sendPCM = { _, _ in }
    s.q.sync { s.sessionID = "test" }
    return s
}

private func settle(_ s: Session) { for _ in 0..<3 { s.q.sync {} } }

private func voiceTypes(_ s: Session) -> [String] { sent(s).compactMap { $0["type"] as? String }.filter { $0.hasPrefix("voice.") } }

private let first = #"{"type":"voice.id.setup","step":0,"sentence":"Play something quiet while I finish this page.","lit":3,"say":""}"#

@Test func voiceSetupOpensTheMicrophoneAndClosesItAgain() {
    let s = micSession()
    s.startVoiceSetup()
    settle(s)
    #expect(s.q.sync { s.state.mic && s.state.voiceSetup?.open == true })
    receive(s, first)
    #expect(s.q.sync { s.state.voiceSetup?.lit == 3 && s.state.transcript.isEmpty && s.state.goal == nil })
    receive(s, #"{"type":"voice.id.setup","done":true}"#)
    settle(s)
    #expect(s.q.sync { s.state.voiceSetup?.done == true && !s.state.mic && s.micCapture == nil })
    #expect(voiceTypes(s) == ["voice.id.start", "voice.listening", "voice.listening"])
}

@Test func closingTheVoiceSetupLeavesAnOpenMicrophoneOpen() {
    let s = micSession()
    defer { s.q.sync { s.closeMic() } }
    s.setMic(true)
    settle(s)
    s.startVoiceSetup()
    settle(s)
    s.q.sync { s.localInput(LocalInput(why: "test", escape: true, key: true, down: false, recorded: true)) }
    #expect(s.q.sync { s.state.voiceSetup == nil && s.state.mic })
    #expect(voiceTypes(s).last == "voice.id.cancel")
}

@Test func escapeDuringTheVoiceSetupDoesNotStopTheTask() {
    let s = micSession()
    s.q.sync { (s.state.status, s.armed) = (.acting, true) }
    s.startVoiceSetup()
    settle(s)
    s.q.sync { s.localInput(LocalInput(why: "test", escape: true, key: true, down: false, recorded: true)) }
    #expect(s.q.sync { s.state.voiceSetup == nil && s.state.status == .acting && !s.state.mic })
    #expect(!sent(s).contains { $0["type"] as? String == "user.takeover" })
}

@Test func aMicrophoneThatGoesAwayEndsTheVoiceSetupWithALine() {
    for lose in [{ (s: Session) in s.closeMic() }, { s in _ = s.handOffMic(to: (42, "Zoom")) }] {
        let s = micSession()
        s.startVoiceSetup()
        settle(s)
        s.q.sync { lose(s) }
        #expect(s.q.sync { s.state.voiceSetup?.failed?.isEmpty == false && !s.state.mic && s.micCapture == nil })
        #expect(voiceTypes(s).contains("voice.id.cancel"))
    }
    let s = micSession()
    s.startMicrophone = { _, _ in throw URLError(.cannotDecodeRawData) }
    s.startVoiceSetup()
    settle(s)
    #expect(s.q.sync { s.state.voiceSetup?.failed != nil })
    s.failVoiceSetup("moonwalk needs the microphone to hear you.")
    settle(s)
    #expect(s.q.sync { s.state.voiceSetup?.failed == "moonwalk needs the microphone to hear you." })
}

@Test func aNewMicrophoneKeepsTheVoiceSetupOpen() {
    let s = micSession()
    defer { s.closeVoiceSetup(); settle(s) }
    s.startVoiceSetup()
    settle(s)
    s.microphoneHealth = { _ in MicCaptureHealth(running: false) }
    s.q.sync { s.micConfigurationChanged(s.micCapture!.id) }
    s.micPreparation.sync {}
    settle(s)
    #expect(s.q.sync { s.state.voiceSetup?.open == true && s.state.mic })
}

@Test func voiceSetupMessages() {
    var s = LauncherState()
    s.received("voice.id.setup", ["step": 0, "sentence": "Play it"])
    #expect(s.voiceSetup == nil)  // the card was closed
    s.voiceSetup = VoiceSetup()
    s.received("voice.id.setup", ["loading": 0.4])
    #expect(s.voiceSetup == VoiceSetup(loading: 0.4))
    s.received("voice.id.setup", ["step": 1, "sentence": "Play it", "lit": 0, "say": "A little louder, please."])
    s.received("voice.id.setup", ["step": 1, "sentence": "Play it", "lit": 0, "say": ""])
    #expect(s.voiceSetup == VoiceSetup(step: 1, sentence: "Play it", say: "A little louder, please."))
    s.received("voice.id.setup", ["step": 1, "sentence": "Play it", "lit": 1, "say": ""])
    #expect(s.voiceSetup == VoiceSetup(step: 1, sentence: "Play it", lit: 1))
}

@Test func theWaveKnowsAnotherVoice() {
    var s = LauncherState()
    s.mic = true
    s.received("voice.other", ["on": true])
    #expect(s.otherVoice && s.transcript.isEmpty)
    s.received("voice.other", ["on": false])
    #expect(!s.otherVoice)
}

@MainActor @Test func theCardTakesThePlaceOfTheGlass() {
    let m = IslandModel()
    m.state.voiceSetup = VoiceSetup(step: 1, sentence: "Play it")
    #expect(m.glassState == .voiceSetup && m.statusText == "Learning your voice")
    m.state.voiceSetup = VoiceSetup(done: true)
    #expect(m.statusText == "I know your voice now")
}

@MainActor @Test func theCardHasACloseButton() {
    var closed = 0
    let m = IslandModel()
    let host = NSHostingView(rootView: VoiceSetupCard(setup: VoiceSetup(sentence: "Play it"), model: m, actions: IslandActions(closeVoiceSetup: { closed += 1 })))
    host.frame = CGRect(x: 0, y: 0, width: 400, height: 240)
    host.layoutSubtreeIfNeeded()
    let found = targets(host)
    #expect(found.map { $0.accessibilityLabel() } == ["Close"])
    #expect(found.first?.accessibilityPerformPress() == true && closed == 1)
}
