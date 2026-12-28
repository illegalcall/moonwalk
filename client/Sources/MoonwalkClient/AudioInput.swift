import AppKit
import AVFoundation
import CoreAudio
import Foundation
import Synchronization

private func read<T: BitwiseCopyable>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: inout T) -> Bool {
    var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                             mElement: kAudioObjectPropertyElementMain)
    var size = UInt32(MemoryLayout<T>.size)
    return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr
}

/// Whether CoreAudio reports `pid` as recording from any input device.
public func processUsesAudioInput(_ pid: pid_t) -> Bool {
    var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                             mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var pid = pid
    var object = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, UInt32(MemoryLayout<pid_t>.size), &pid,
                                     &size, &object) == noErr, object != kAudioObjectUnknown else { return false }
    var running = UInt32(0)
    return read(object, kAudioProcessPropertyIsRunningInput, &running) && running != 0
}

/// Whether there is a default input device that can record now.
func hasInputDevice() -> Bool {
    var device = AudioDeviceID(kAudioObjectUnknown), alive = UInt32(0), size = UInt32(0)
    guard read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, &device),
          device != kAudioObjectUnknown, read(device, kAudioDevicePropertyDeviceIsAlive, &alive), alive != 0 else { return false }
    var streams = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeInput,
                                             mElement: kAudioObjectPropertyElementMain)
    return AudioObjectGetPropertyDataSize(device, &streams, 0, nil, &size) == noErr && size > 0
}

func inputDeviceName() -> String? {
    var device = AudioDeviceID(kAudioObjectUnknown)
    var name: Unmanaged<CFString>?
    guard read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, &device),
          read(device, kAudioObjectPropertyName, &name) else { return nil }
    return name?.takeRetainedValue() as String?
}

/// A process CoreAudio lists: its pid, bundle id and whether it records from an input device.
struct AudioProcess: Equatable {
    var pid: pid_t
    var bundleID: String
    var recording: Bool
}

/// Apple apps that record because their user is talking to someone. Other `com.apple.` processes (Siri, dictation)
/// listen in the background all the time.
let appleRecorders: Set<String> = ["com.apple.FaceTime", "com.apple.avconferenced", "com.apple.VoiceMemos",
                                   "com.apple.QuickTimePlayerX", "com.apple.PhotoBooth", "com.apple.WebKit.GPU"]

/// The first process in `list` other than `own` that records for its user, such as Murmur Desk, Zoom or FaceTime.
func otherRecorder(_ list: [AudioProcess], own: pid_t) -> AudioProcess? {
    list.first { p in
        p.recording && p.pid != own && !p.bundleID.isEmpty && (!p.bundleID.hasPrefix("com.apple.") || appleRecorders.contains(p.bundleID))
    }
}

/// Another app recording from an input device, with its name. Reads no sound.
func otherProcessUsingAudioInput() -> (pid: pid_t, name: String)? {
    var list = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList, mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    let system = AudioObjectID(kAudioObjectSystemObject)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(system, &list, 0, nil, &size) == noErr, size > 0 else { return nil }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(system, &list, 0, nil, &size, &ids) == noErr else { return nil }
    let processes = ids.compactMap { id -> AudioProcess? in
        var running = UInt32(0), pid = pid_t(0)
        var bundle: Unmanaged<CFString>?
        guard read(id, kAudioProcessPropertyIsRunningInput, &running), read(id, kAudioProcessPropertyPID, &pid) else { return nil }
        guard running != 0 else { return AudioProcess(pid: pid, bundleID: "", recording: false) }
        _ = read(id, kAudioProcessPropertyBundleID, &bundle)
        return AudioProcess(pid: pid, bundleID: bundle?.takeRetainedValue() as String? ?? "", recording: true)
    }
    guard let p = otherRecorder(processes, own: getpid()) else { return nil }
    var path = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
    let exe = proc_pidpath(p.pid, &path, UInt32(path.count)) > 0 ? String(decoding: path.prefix { $0 != 0 }, as: UTF8.self) : ""
    let name = appName(executable: exe) ?? NSRunningApplication(processIdentifier: p.pid)?.localizedName ?? displayName(bundleID: p.bundleID)
    return (p.pid, name)
}

/// Name of the outermost app bundle around `executable`, so a helper inside an app reads as that app:
/// "/Applications/Murmur Desk.app/Contents/Frameworks/Murmur Desk Helper.app/..." is "Murmur Desk".
func appName(executable: String) -> String? {
    executable.split(separator: "/").first { $0.hasSuffix(".app") }.map { String($0.dropLast(4)) }
}

/// A readable name from a bundle id: the last part that is not a helper suffix or a reverse-DNS prefix, words split
/// on dashes and underscores. "com.electron.murmur-desk.helper" is "Murmur Desk".
func displayName(bundleID: String) -> String {
    let skip: Set<String> = ["helper", "renderer", "gpu", "plugin", "agent", "xpc", "com", "org", "net", "io", "app", "co", "dev",
                             "us", "electron"]
    guard let part = bundleID.split(separator: ".").last(where: { !skip.contains($0.lowercased()) }) else { return bundleID }
    return part.split(whereSeparator: { $0 == "-" || $0 == "_" }).map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
}


final class PCMFrames: @unchecked Sendable {
    private let lock = NSLock()
    private let converter: AVAudioConverter
    private var pending = Data()
    private var stopped = false
    private let onPCM: @Sendable (Data) -> Void

    init(format: AVAudioFormat, onPCM: @escaping @Sendable (Data) -> Void) throws {
        let output = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
        guard let converter = AVAudioConverter(from: format, to: output) else { throw URLError(.cannotDecodeRawData) }
        converter.channelMap = [0]
        self.converter = converter
        self.onPCM = onPCM
    }

    func append(_ input: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard !stopped else { return }
        let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * 16_000 / input.format.sampleRate)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity) else { return }
        var supplied = false
        while true {
            var error: NSError?
            let status = converter.convert(to: output, error: &error) { _, status in
                if supplied { status.pointee = .noDataNow; return nil }
                supplied = true
                status.pointee = .haveData
                return input
            }
            guard status != .error else { return }
            if let samples = output.int16ChannelData?.pointee {
                for i in 0..<Int(output.frameLength) {
                    var sample = samples[i].littleEndian
                    withUnsafeBytes(of: &sample) { pending.append(contentsOf: $0) }
                }
                while pending.count >= 1024 {
                    onPCM(Data(pending.prefix(1024)))
                    pending.removeFirst(1024)
                }
            }
            if status != .haveData { return }
        }
    }

    func stop() {
        lock.lock()
        defer { lock.unlock() }
        stopped = true
        pending.removeAll()
        converter.reset()
    }
}

struct MicOpeningTiming {
    var openedAt: Double?
    var inputNodeMs: Double?
    var voiceProcessingMs: Double?
    var engineStartMs: Double?
    var firstPCM: Double?
    var firstNonSilent: Double?
    var aec = false
    var prepared = false
    private(set) var reported = false

    mutating func buffer(at time: Double, nonSilent: Bool) -> Bool {
        guard let openedAt else { return false }
        let first = firstPCM == nil
        if first { firstPCM = (time - openedAt) * 1000 }
        if nonSilent, firstNonSilent == nil { firstNonSilent = (time - openedAt) * 1000 }
        return first
    }

    mutating func line(finishing: Bool = false) -> String? {
        guard openedAt != nil, !reported, finishing || (engineStartMs != nil && firstNonSilent != nil) else { return nil }
        reported = true
        func ms(_ value: Double?) -> String { value.map { String(format: "%.1f", $0) } ?? "none" }
        return "mic timing input_node_ms=\(ms(inputNodeMs)) voice_processing_ms=\(ms(voiceProcessingMs)) "
            + "engine_start_ms=\(ms(engineStartMs)) first_pcm_ms=\(ms(firstPCM)) "
            + "first_non_silent_pcm_ms=\(ms(firstNonSilent)) aec=\(aec) prepared=\(prepared)"
    }
}

struct MicReadiness {
    var run = 0
    var startedAt: Double?
    var lastPCMAt: Double?
    var ready = false

    mutating func begin(at time: Double) -> Int {
        run += 1
        startedAt = time
        lastPCMAt = nil
        ready = false
        return run
    }

    mutating func buffer(run: Int, at time: Double, nonSilent: Bool) -> Bool {
        guard self.run == run, startedAt != nil else { return false }
        lastPCMAt = time
        guard !ready, nonSilent else { return false }
        ready = true
        return true
    }

    mutating func fallback(run: Int, at time: Double) -> Bool {
        guard self.run == run, let startedAt, time - startedAt >= 0.4, !ready else { return false }
        ready = true
        return true
    }

    mutating func stop() {
        run += 1
        startedAt = nil
        lastPCMAt = nil
    }
}

struct MicCaptureHealth: Sendable {
    var running: Bool
    var lastPCMAt: Double?
}

struct MicCaptureCallbacks: Sendable {
    var ready: @Sendable () -> Void
    var pcm: @Sendable (Data) -> Void
}

/// AVAudioEngine's I/O unit hands CoreAudio's property changes to its own queue with a pointer the engine does not keep
/// alive, so a unit freed while a device change is being reported crashes the app. No engine is ever released, and voice
/// processing is never turned off, as that frees the unit too. An engine no longer needed is stopped and kept here, and
/// the next capture takes it before a new one is made, so there are never more engines than were in use at once.
enum AudioEngines {
    private struct Idle: @unchecked Sendable {
        var engines: [AVAudioEngine] = []
        var withoutVoiceProcessing: [AVAudioEngine] = []  // engines whose voice processing failed
        var broken: [AVAudioEngine] = []  // never used again, and not released either
    }
    private static let idle = Mutex(Idle())

    /// An idle engine that can try voice processing (or one where it failed, with `voiceProcessing` false), else a new one.
    static func take(voiceProcessing: Bool) -> (engine: AVAudioEngine, reused: Bool) {
        let engine = idle.withLock { state -> AVAudioEngine? in
            guard let i = state.engines.lastIndex(where: { engine in
                state.withoutVoiceProcessing.contains { $0 === engine } != voiceProcessing
            }) else { return nil }
            return state.engines.remove(at: i)
        }
        return engine.map { ($0, true) } ?? (AVAudioEngine(), false)
    }

    static func voiceProcessingFailed(_ engine: AVAudioEngine) {
        idle.withLock { $0.withoutVoiceProcessing.append(engine) }
    }

    /// Stops the engine and keeps it.
    static func retire(_ engine: AVAudioEngine) {
        clear(engine)
        park(engine)
    }

    private static func clear(_ engine: AVAudioEngine) {
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        engine.reset()
    }

    /// A voice processing unit moves to new default devices by itself, but the formats on the engine's side stay those of
    /// the old devices, and the engine does not always report it. True when they match; `set` makes them match.
    static func matchesDevices(_ engine: AVAudioEngine, set: Bool = false) -> Bool {
        guard engine.inputNode.isVoiceProcessingEnabled, let unit = engine.inputNode.audioUnit else { return true }
        let sides = [(kAudioUnitScope_Input, kAudioUnitScope_Output, AudioUnitElement(1)), (kAudioUnitScope_Output, kAudioUnitScope_Input, 0)]
        return sides.allSatisfy { device, client, element in
            var wanted = AudioStreamBasicDescription(), now = wanted, size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            guard AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, device, element, &wanted, &size) == noErr else { return false }
            if set { return AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, client, element, &wanted, size) == noErr }
            return AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, client, element, &now, &size) == noErr
                && now.mSampleRate == wanted.mSampleRate && now.mChannelsPerFrame == wanted.mChannelsPerFrame
        }
    }

    /// Prepares the engine for the devices of this moment; false without a usable input.
    static func prepare(_ engine: AVAudioEngine) -> Bool {
        clear(engine)
        guard matchesDevices(engine, set: true) else { return false }
        let format = engine.inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { return false }
        engine.prepare()
        return true
    }

    /// macOS lowers every other program by 30 dB from the moment a voice processing unit is made, also when it is stopped.
    /// This sets them back to full. The call is in no header; Chromium uses it for the same purpose.
    @discardableResult static func keepOtherSoundFull() -> OSStatus {
        typealias Duck = @convention(c) (AudioDeviceID, Float32, UnsafePointer<AudioTimeStamp>?, Float32) -> OSStatus
        var output = AudioDeviceID(kAudioObjectUnknown)
        guard read(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice, &output),
              let duck = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "AudioDeviceDuck") else { return kAudioHardwareUnspecifiedError }
        return unsafeBitCast(duck, to: Duck.self)(output, 1, nil, 0)
    }

    static func putAside(_ engine: AVAudioEngine) {
        clear(engine)
        idle.withLock { $0.broken.append(engine) }
    }

    static func park(_ engine: AVAudioEngine) { idle.withLock { $0.engines.append(engine) } }

    static var idleCount: Int { idle.withLock { $0.engines.count } }

    /// A reused engine without voice processing still has the input device it was made with.
    static func bindToDefaultInput(_ engine: AVAudioEngine) {
        var device = AudioDeviceID(0), size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultInputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
              let unit = engine.inputNode.audioUnit else { return }
        AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &device, size)
    }
}

final class MicCapture: @unchecked Sendable {
    let id: UUID
    static var authorized: Bool { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized }
    private(set) var engine: AVAudioEngine?
    private var frames: PCMFrames?
    private var aec = false
    private var configurationObserver: NSObjectProtocol?
    private let invalidated = Mutex(false)
    private let configurationQueue = DispatchQueue(label: "moonwalk.mic.configuration")
    private var deviceListeners: [(AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private let configurationChanged: @Sendable () -> Void
    private let timing = Mutex(MicOpeningTiming())
    private let readiness = Mutex(MicReadiness())
    private let onReady: @Sendable () -> Void
    let onPCM: @Sendable (Data) -> Void
    var prepareEngine: (AVAudioEngine) -> Bool = { AudioEngines.prepare($0) }
    var hasInput: () -> Bool = hasInputDevice
    var startEngine: (AVAudioEngine) throws -> Void = { try $0.start() }
    var keepOtherSoundFull: @Sendable () -> Void = { AudioEngines.keepOtherSoundFull() }

    init(id: UUID = UUID(), onConfigurationChange: @escaping @Sendable () -> Void = {},
         onReady: @escaping @Sendable () -> Void = {}, onPCM: @escaping @Sendable (Data) -> Void) {
        self.id = id
        configurationChanged = onConfigurationChange
        self.onReady = onReady
        self.onPCM = onPCM
    }

    func prepare() throws {
        defer { keepOtherSoundFull() }
        // Cleared first, so a change reported from here on prepares again.
        let changed = invalidated.withLock { let was = $0; $0 = false; return was }
        if let engine {
            if !changed, AudioEngines.matchesDevices(engine) { return }
            if aec, prepareEngine(engine) { return }
            dropEngine()
        }
        var (engine, reused) = AudioEngines.take(voiceProcessing: true)
        var t = CACurrentMediaTime()
        let input = engine.inputNode
        // Other sound drops out while the unit is made: for 0.6 s with one call at the end, for 0.1 s with one every 10 ms.
        let full = DispatchSource.makeTimerSource(queue: .global(qos: .userInteractive))
        full.setEventHandler(handler: keepOtherSoundFull)
        full.schedule(deadline: .now(), repeating: .milliseconds(10))
        full.resume()
        defer { full.cancel() }
        timing.withLock { $0.inputNodeMs = (CACurrentMediaTime() - t) * 1000 }
        t = CACurrentMediaTime()
        do {
            try input.setVoiceProcessingEnabled(true)
            // Without keepOtherSoundFull this lowers other sound least, by 8 dB; with advanced ducking it is 30.
            input.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
            aec = true
        } catch {
            timing.withLock { $0.voiceProcessingMs = (CACurrentMediaTime() - t) * 1000 }
            log("voice processing unavailable: \(error.localizedDescription)")
            AudioEngines.voiceProcessingFailed(engine)
            let failed = engine, fallbackAt = CACurrentMediaTime()
            let other = AudioEngines.take(voiceProcessing: false)
            AudioEngines.retire(failed)
            (engine, reused) = other
            if other.reused { AudioEngines.bindToDefaultInput(engine) }
            _ = engine.inputNode
            timing.withLock { $0.inputNodeMs = ($0.inputNodeMs ?? 0) + (CACurrentMediaTime() - fallbackAt) * 1000 }
        }
        timing.withLock {
            $0.aec = aec
            if $0.voiceProcessingMs == nil { $0.voiceProcessingMs = (CACurrentMediaTime() - t) * 1000 }
        }
        self.engine = engine
        configurationObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange,
                                                                        object: engine, queue: nil) { [weak self] _ in
            self?.configurationDidChange()
        }
        if deviceListeners.isEmpty {
            for selector in [kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDefaultOutputDevice] {
                var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                         mElement: kAudioObjectPropertyElementMain)
                let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.configurationDidChange() }
                if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, configurationQueue, block) == noErr {
                    deviceListeners.append((address, block))
                }
            }
        }
        // After the observers, so no change is missed.
        guard prepareEngine(engine) else {
            // Another engine is only tried when there is a microphone to open, so engines do not pile up without one.
            let broken = reused && hasInput()
            dropEngine(broken: broken)
            if broken { return try prepare() }
            throw URLError(.resourceUnavailable)
        }
    }

    private func dropEngine(broken: Bool = false) {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil
        if let engine { broken ? AudioEngines.putAside(engine) : AudioEngines.retire(engine) }
        engine = nil
        aec = false
    }

    private func configurationDidChange() {
        let changed = invalidated.withLock { invalidated in
            if invalidated { return false }
            invalidated = true
            return true
        }
        if changed { configurationChanged() }
    }

    var health: MicCaptureHealth {
        MicCaptureHealth(running: engine?.isRunning == true, lastPCMAt: readiness.withLock { $0.lastPCMAt })
    }

    func acceptConfigurationChange() { invalidated.withLock { $0 = false } }

    func start(onReady: (@Sendable () -> Void)? = nil, onPCM: (@Sendable (Data) -> Void)? = nil) throws {
        guard frames == nil else { return }
        let prepared = engine != nil && !invalidated.withLock { $0 }
        timing.withLock {
            $0 = MicOpeningTiming(openedAt: CACurrentMediaTime(), aec: aec, prepared: prepared)
            if prepared { $0.inputNodeMs = 0; $0.voiceProcessingMs = 0 }
        }
        try prepare()
        let engine = engine!
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        let onReady = onReady ?? self.onReady, onPCM = onPCM ?? self.onPCM
        let startedAt = CACurrentMediaTime()
        let run = readiness.withLock { $0.begin(at: startedAt) }
        let frames = try PCMFrames(format: format) { [weak self] frame in
            guard let self else { return }
            let at = CACurrentMediaTime(), nonSilent = frame.contains { $0 != 0 }
            _ = self.timing.withLock { $0.buffer(at: at, nonSilent: nonSilent) }
            if self.readiness.withLock({ $0.buffer(run: run, at: at, nonSilent: nonSilent) }) { onReady() }
            if let line = self.timing.withLock({ $0.line() }) { log(line) }
            onPCM(frame)
        }
        input.installTap(onBus: 0, bufferSize: 512, format: format) { buffer, _ in frames.append(buffer) }
        self.frames = frames
        let t = CACurrentMediaTime()
        do { try startEngine(engine) } catch { stop(); throw error }
        keepOtherSoundFull()
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + max(0, 0.4 - (CACurrentMediaTime() - startedAt))) { [weak self] in
            guard let self else { return }
            if self.readiness.withLock({ $0.fallback(run: run, at: CACurrentMediaTime()) }) { onReady() }
        }
        if let line = timing.withLock({ state in
            state.engineStartMs = (CACurrentMediaTime() - t) * 1000
            return state.line()
        }) { log(line) }
    }

    func stop() {
        readiness.withLock { $0.stop() }
        frames?.stop()
        engine?.stop()
        if frames != nil {
            engine?.inputNode.removeTap(onBus: 0)
            engine?.reset()
        }
        if engine != nil { keepOtherSoundFull() }
        frames = nil
        if let line = timing.withLock({ $0.line(finishing: true) }) { log(line) }
    }

    deinit {
        for (var address, block) in deviceListeners {
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, configurationQueue, block)
        }
        stop()
        dropEngine()
    }
}
