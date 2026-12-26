import AVFoundation
import Synchronization
import Testing
@testable import MoonwalkClient

/// Making a voice processing unit interrupts the sound of every other program.
private var mayMakeAUnit: Bool {
    func values(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> [UInt32]? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr else { return nil }
        var values = [UInt32](repeating: 0, count: Int(size) / 4)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &values) == noErr ? values : nil
    }
    guard MicCapture.authorized,
          let processes = values(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyProcessObjectList) else { return false }
    return !processes.contains { process in
        values(process, kAudioProcessPropertyPID) != [UInt32(getpid())]
            && [kAudioProcessPropertyIsRunningOutput, kAudioProcessPropertyIsRunningInput].contains { values(process, $0) == [1] }
    }
}

/// The app crashed when a freed I/O unit got a device change CoreAudio was still reporting. No engine is started
/// here, so no microphone opens.
@Suite(.serialized) struct AudioEnginesTests {
    @Test func aRetiredEngineIsTakenAgainInsteadOfANewOne() {
        let first = AudioEngines.take(voiceProcessing: true)
        AudioEngines.park(first.engine)
        let again = AudioEngines.take(voiceProcessing: true)
        #expect(again.reused && again.engine === first.engine)
        AudioEngines.park(again.engine)
    }

    @Test func anEngineWhoseVoiceProcessingFailedIsOnlyReusedWithout() {
        let failed = AudioEngines.take(voiceProcessing: true).engine
        AudioEngines.voiceProcessingFailed(failed)
        AudioEngines.park(failed)
        let other = AudioEngines.take(voiceProcessing: true).engine
        #expect(other !== failed)
        let without = AudioEngines.take(voiceProcessing: false)
        #expect(without.reused && without.engine === failed)
        [other, failed].forEach(AudioEngines.park)
    }

    @Test func enginesStayAsFewAsWereInUseAtOnce() {
        let before = AudioEngines.idleCount
        for _ in 0..<50 {
            let pair = [AudioEngines.take(voiceProcessing: true).engine, AudioEngines.take(voiceProcessing: true).engine]
            pair.forEach(AudioEngines.park)
        }
        #expect(AudioEngines.idleCount <= before + 2)
    }

    @Test(.enabled("no other program plays or records") { mayMakeAUnit }) func aDeviceChangeKeepsTheIOUnitAndTakesTheFormatOfTheDevice() throws {
        let capture = MicCapture { _ in }
        try capture.prepare()
        let engine = try #require(capture.engine), input = engine.inputNode
        guard input.isVoiceProcessingEnabled, let unit = input.audioUnit else { return }
        let format = input.outputFormat(forBus: 0)
        for reported in [true, false] {
            engine.stop()
            var old = AudioStreamBasicDescription(), size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &old, &size)
            old.mSampleRate = 16_000  // what the engine is left with when the new device has another rate
            #expect(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1, &old, size) == noErr)
            if reported { NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: engine) }
            try capture.prepare()
            #expect(capture.engine === engine && input.isVoiceProcessingEnabled && input.audioUnit == unit)
            #expect(input.outputFormat(forBus: 0) == format)
        }
        AudioEngines.retire(engine)
        #expect(input.isVoiceProcessingEnabled && input.audioUnit == unit)
        #expect(AudioEngines.take(voiceProcessing: true).engine === engine)
        #expect(!processUsesAudioInput(getpid()))
    }

    @Test(.enabled("no other program plays or records") { mayMakeAUnit }) func otherSoundIsSetToFullWhenAUnitIsMadeStartedAndStopped() throws {
        #expect(AudioEngines.keepOtherSoundFull() == noErr)
        let capture = MicCapture { _ in }
        let log = Mutex<[String]>([])
        capture.startEngine = { _ in log.withLock { $0.append("start") } }  // so no microphone opens
        capture.keepOtherSoundFull = { log.withLock { $0.append("full") } }
        capture.prepareEngine = { engine in  // other sound is set to full again and again until the unit is ready
            let end = Date() + 5
            while log.withLock({ $0.count }) < 3, Date() < end { usleep(1000) }
            #expect(log.withLock { $0.count } >= 3)
            return AudioEngines.prepare(engine)
        }
        for _ in 0..<2 {  // the second time with the kept unit
            log.withLock { $0 = [] }
            try capture.start()
            let input = try #require(capture.engine).inputNode
            let started = log.withLock { $0 }
            #expect(started.contains("start") && started.first == "full" && started.last == "full")
            if input.isVoiceProcessingEnabled {
                let ducking = input.voiceProcessingOtherAudioDuckingConfiguration
                #expect(ducking.duckingLevel == .min && !ducking.enableAdvancedDucking.boolValue)
            }
            log.withLock { $0 = [] }
            capture.stop()
            #expect(log.withLock { $0.last } == "full")
        }
    }

    @Test(.enabled("no other program plays or records") { mayMakeAUnit }) func aBrokenEngineIsReplacedOnceAndOnlyWhenThereIsAMicrophone() throws {
        var others: [AVAudioEngine] = []  // from the tests before
        for voiceProcessing in [true, false] {
            while case let (engine, true) = AudioEngines.take(voiceProcessing: voiceProcessing) { others.append(engine) }
        }
        defer { others.forEach(AudioEngines.park) }
        let capture = MicCapture { _ in }
        capture.hasInput = { false }
        try capture.prepare()
        let broken = try #require(capture.engine)
        capture.prepareEngine = { $0 !== broken && AudioEngines.prepare($0) }
        for _ in 0..<3 {
            NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: broken)
            #expect(throws: URLError.self) { try capture.prepare() }
            #expect(capture.engine == nil && AudioEngines.idleCount == 1)
        }
        capture.hasInput = { true }
        try capture.prepare()
        let new = try #require(capture.engine)
        #expect(new !== broken && AudioEngines.idleCount == 0)
        capture.prepareEngine = { _ in false }
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: new)
        #expect(throws: URLError.self) { try capture.prepare() }
        #expect(AudioEngines.idleCount == 1)
    }
}
