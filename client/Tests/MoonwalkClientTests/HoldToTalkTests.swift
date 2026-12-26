import Foundation
import Testing
@preconcurrency import WebRTC
@testable import MoonwalkClient

@Test func holdingRightOptionTalksUntilRelease() {
    var m = HoldToTalk()
    #expect(m.option(down: true, at: 0, otherModifiers: false) == [])
    #expect(m.tick(at: 100) == [])  // a tap so far
    #expect(m.tick(at: 185) == [.pttStart])
    #expect(m.tick(at: 300) == [])
    #expect(m.option(down: false, at: 2000, otherModifiers: false) == [.pttEnd])
    // A release after talking is not a tap.
    #expect(m.option(down: true, at: 2100, otherModifiers: false) == [])
    #expect(m.option(down: false, at: 2150, otherModifiers: false) == [])
}

@Test func twoQuickTapsToggleHandsFree() {
    var m = HoldToTalk()
    _ = m.option(down: true, at: 0, otherModifiers: false)
    #expect(m.option(down: false, at: 90, otherModifiers: false) == [])
    _ = m.option(down: true, at: 300, otherModifiers: false)
    #expect(m.tick(at: 300) == [])
    #expect(m.option(down: false, at: 380, otherModifiers: false) == [.handsFreeToggle])
    // A third tap starts a new pair.
    _ = m.option(down: true, at: 500, otherModifiers: false)
    #expect(m.option(down: false, at: 560, otherModifiers: false) == [])
    // Taps too far apart do nothing.
    var slow = HoldToTalk()
    _ = slow.option(down: true, at: 0, otherModifiers: false)
    _ = slow.option(down: false, at: 100, otherModifiers: false)
    _ = slow.option(down: true, at: 500, otherModifiers: false)
    #expect(slow.option(down: false, at: 580, otherModifiers: false) == [])
}

@Test func optionShortcutsNeverOpenTheMicrophone() {
    // Option+Left: a key during the press.
    var m = HoldToTalk()
    _ = m.option(down: true, at: 0, otherModifiers: false)
    #expect(m.otherInput() == [])
    #expect(m.tick(at: 200) == [])
    #expect(m.option(down: false, at: 400, otherModifiers: false) == [])
    // Cmd held with Right Option.
    _ = m.option(down: true, at: 1000, otherModifiers: true)
    #expect(m.tick(at: 1200) == [])
    #expect(m.option(down: false, at: 1050, otherModifiers: false) == [])
    // A key after talking started ends the talk.
    _ = m.option(down: true, at: 2000, otherModifiers: false)
    #expect(m.tick(at: 2200) == [.pttStart])
    #expect(m.otherInput() == [.pttEnd])
    #expect(m.option(down: false, at: 2500, otherModifiers: false) == [])
    // A shortcut between two taps is not a double tap.
    _ = m.option(down: true, at: 3000, otherModifiers: false)
    _ = m.option(down: false, at: 3080, otherModifiers: false)
    _ = m.otherInput()
    _ = m.option(down: true, at: 3200, otherModifiers: false)
    #expect(m.option(down: false, at: 3260, otherModifiers: false) == [])
}

@Test func otherRecordersExcludeThisAppAndAppleBackgroundListeners() {
    let own = getpid()
    let list = [AudioProcess(pid: own, bundleID: "moonwalk", recording: true),
                AudioProcess(pid: 10, bundleID: "com.apple.corespeechd", recording: true),
                AudioProcess(pid: 11, bundleID: "us.zoom.xos", recording: false),
                AudioProcess(pid: 12, bundleID: "", recording: true),
                AudioProcess(pid: 13, bundleID: "com.electron.murmur-desk", recording: true)]
    #expect(otherRecorder(list, own: own)?.pid == 13)
    #expect(otherRecorder(Array(list.prefix(4)), own: own) == nil)
    #expect(otherRecorder([AudioProcess(pid: 20, bundleID: "com.apple.FaceTime", recording: true)], own: own)?.pid == 20)
    // The live check reads no sound and never reports this process.
    #expect(otherProcessUsingAudioInput()?.pid != own)
}

@Test func pushToTalkTellsTheServerAndAQuickRepressKeepsTheMicrophone() async throws {
    let s = testSession()
    s.q.sync { s.micCapture = MicCapture { _ in }; s.state.mic = true }
    s.setMic(true, ptt: true)
    s.endPTT()
    s.setMic(true, ptt: true)  // pressed again within 220 ms
    try await Task.sleep(for: .milliseconds(350))
    #expect(s.q.sync { s.micCapture != nil })
    #expect(sent(s).filter { $0["type"] as? String == "voice.ptt" }.map { $0["active"] as? Bool } == [true, false, true])
    s.endPTT()
    try await Task.sleep(for: .milliseconds(350))
    #expect(s.q.sync { s.micCapture == nil })
}

@Test func anotherRecordingAppTakesTheMicrophone() {
    let s = testSession()
    s.q.sync {
        #expect(!s.handOffMic(to: (42, "Murmur Desk")))  // nothing open
        s.micCapture = MicCapture { _ in }
        #expect(!s.handOffMic(to: nil))
        #expect(s.handOffMic(to: (42, "Murmur Desk")))
        #expect(s.micCapture == nil && !s.state.mic && s.state.handoffNotice == "Mic paused for Murmur Desk" && s.state.reply.isEmpty)
    }
    #expect(!processUsesAudioInput(getpid()))
}

@Test func talkControlsNeverTriggerTakeover() {
    let keys = TalkControlKeys(hotkey: "ctrl+space")
    for _ in 0..<2 {
        #expect(keys.ignores(type: .flagsChanged, code: 61, flags: .maskAlternate))
        #expect(keys.ignores(type: .flagsChanged, code: 61, flags: []))
    }
    #expect(keys.ignores(type: .flagsChanged, code: 59, flags: .maskControl))
    #expect(keys.ignores(type: .keyDown, code: 49, flags: .maskControl))
    #expect(keys.ignores(type: .keyUp, code: 49, flags: []))
    #expect(keys.ignores(type: .flagsChanged, code: 59, flags: []))
}

@Test func otherInputStillTriggersTakeoverAndFallbackHotkeyIsExact() {
    let keys = TalkControlKeys(hotkey: "ctrl+shift+space")
    #expect(keys.ignores(type: .flagsChanged, code: 56, flags: .maskShift))
    #expect(keys.ignores(type: .keyDown, code: 49, flags: [.maskControl, .maskShift]))
    #expect(!keys.ignores(type: .keyDown, code: 49, flags: .maskControl))
    #expect(!keys.ignores(type: .keyDown, code: 53, flags: []))
    #expect(!keys.ignores(type: .keyDown, code: 0, flags: .maskAlternate))
    #expect(!keys.ignores(type: .flagsChanged, code: 55, flags: .maskCommand))
    #expect(!keys.ignores(type: .leftMouseDown, code: 0, flags: []))
    #expect(!keys.ignores(type: .mouseMoved, code: 0, flags: []))
    #expect(!TalkControlKeys().ignores(type: .flagsChanged, code: 61, flags: .maskAlternate))
}


@Test func openingPTTDoesNotAnnounceListeningBeforeCapturedPCM() {
    let s = testSession()
    s.q.sync { s.micCapture = MicCapture { _ in } }
    s.setMic(true, ptt: true)
    s.q.sync {}
    #expect(!s.q.sync { s.state.mic })
    #expect(!sent(s).contains { ["voice.ptt", "voice.listening"].contains($0["type"] as? String ?? "") })
    s.q.sync { s.closeMic() }
}

@Test func micToggleCanCancelAnOpeningCapture() {
    let s = testSession()
    s.q.sync { s.micCapture = MicCapture { _ in } }
    s.toggleMic()
    s.q.sync {}
    s.q.sync {}
    #expect(s.q.sync { s.micCapture == nil && !s.state.mic })
}
