import AVFAudio
import Foundation
import Synchronization
import Testing
@testable import MoonwalkClient

@Test func pcmFramesPreserveSamplesAndRemainders() throws {
    let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: true)!
    let received = Mutex<[Data]>([])
    let frames = try PCMFrames(format: format) { frame in received.withLock { $0.append(frame) } }
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 300)!
    buffer.frameLength = 300
    for i in 0..<300 { buffer.int16ChannelData![0][i] = 0x1234 }
    frames.append(buffer)
    #expect(received.withLock { $0.isEmpty })
    frames.append(buffer)
    #expect(received.withLock { $0.count == 1 && $0[0].count == 1024 && $0[0].prefix(4) == Data([0x34, 0x12, 0x34, 0x12]) })
    frames.append(buffer)
    frames.append(buffer)
    #expect(received.withLock { $0.count == 2 })
    frames.stop()
    frames.append(buffer)
    #expect(received.withLock { $0.count == 2 })
}

@Test func pcmConverterResamplesStereoFloatAudio() throws {
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)!
    let received = Mutex<[Data]>([])
    let frames = try PCMFrames(format: format) { frame in received.withLock { $0.append(frame) } }
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1536)!
    buffer.frameLength = 1536
    for channel in 0..<2 {
        for i in 0..<1536 { buffer.floatChannelData![channel][i] = 0.25 }
    }
    for _ in 0..<32 { frames.append(buffer) }
    let output = received.withLock { $0 }
    #expect((30...32).contains(output.count))
    #expect(output.allSatisfy { $0.count == 1024 })
    let samples = output.last!.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
    #expect(samples.allSatisfy { abs(Int(Int16(littleEndian: $0)) - 8192) <= 2 })
}

@Test func pcmConverterSelectsFirstDiscreteChannel() throws {
    let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 9)!
    let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, interleaved: false, channelLayout: layout)
    let received = Mutex<[Data]>([])
    let frames = try PCMFrames(format: format) { frame in received.withLock { $0.append(frame) } }
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4800)!
    buffer.frameLength = 4800
    for channel in 0..<9 {
        for i in 0..<4800 {
            buffer.floatChannelData![channel][i] = channel == 0 ? 0.3 * sin(Float(i) * 2 * .pi * 440 / 48_000) : 0
        }
    }
    frames.append(buffer)
    let output = received.withLock { $0 }
    #expect(!output.isEmpty)
    #expect(output.allSatisfy { $0.count == 1024 })
    let peak = output.flatMap { data in
        data.withUnsafeBytes { $0.bindMemory(to: Int16.self).map { abs(Int(Int16(littleEndian: $0))) } }
    }.max() ?? 0
    #expect(peak > 8000)
}

@Test func micTimingWaitsForCapturedPCMAndReportsOnce() {
    var timing = MicOpeningTiming(openedAt: 10)
    #expect(timing.firstPCM == nil && timing.line() == nil)
    let first = timing.buffer(at: 10.1, nonSilent: false)
    let second = timing.buffer(at: 10.2, nonSilent: true)
    #expect(first && !second)
    #expect(timing.line() == nil)
    timing.engineStartMs = 20
    let line = timing.line()
    #expect(line?.contains("first_pcm_ms=100.0") == true)
    #expect(line?.contains("first_non_silent_pcm_ms=200.0") == true)
    #expect(timing.line() == nil && timing.line(finishing: true) == nil)
}

@Test func micTimingReportsSilentOrCancelledOpeningOnStop() {
    var timing = MicOpeningTiming(openedAt: 10)
    #expect(timing.line(finishing: true)?.contains("first_non_silent_pcm_ms=none") == true)
    #expect(timing.line(finishing: true) == nil)
    var unused = MicOpeningTiming()
    #expect(unused.line(finishing: true) == nil)
}

@Test func micTimingIdentifiesAnAlreadyPreparedEngine() {
    var timing = MicOpeningTiming(openedAt: 10, inputNodeMs: 0, voiceProcessingMs: 0, engineStartMs: 20, aec: true, prepared: true)
    _ = timing.buffer(at: 10.1, nonSilent: true)
    let line = timing.line()
    #expect(line?.contains("input_node_ms=0.0 voice_processing_ms=0.0") == true)
    #expect(line?.contains("aec=true prepared=true") == true)
}

@Test func micReadinessWaitsForTheFirstNonSilentPCM() {
    var readiness = MicReadiness()
    let run = readiness.begin(at: 10)
    let silent = readiness.buffer(run: run, at: 10.01, nonSilent: false)
    #expect(!silent && readiness.lastPCMAt == 10.01)
    let audible = readiness.buffer(run: run, at: 10.1, nonSilent: true)
    let repeated = readiness.buffer(run: run, at: 10.2, nonSilent: true)
    let fallback = readiness.fallback(run: run, at: 10.5)
    #expect(audible && !repeated && !fallback)
}

@Test func micReadinessFallsBackAfter400Milliseconds() {
    var readiness = MicReadiness()
    let run = readiness.begin(at: 10)
    let silent = readiness.buffer(run: run, at: 10.1, nonSilent: false)
    let early = readiness.fallback(run: run, at: 10.399)
    let fallback = readiness.fallback(run: run, at: 10.4)
    let audible = readiness.buffer(run: run, at: 10.5, nonSilent: true)
    let repeated = readiness.fallback(run: run, at: 10.5)
    #expect(!silent && !early && fallback && !audible && !repeated)
}

@Test func stoppingMicCancelsReadinessAndAnOldFallbackCannotAffectTheNextStart() {
    var readiness = MicReadiness()
    let old = readiness.begin(at: 10)
    readiness.stop()
    let stopped = readiness.fallback(run: old, at: 10.5)
    let next = readiness.begin(at: 11)
    let oldBuffer = readiness.buffer(run: old, at: 11.1, nonSilent: true)
    let oldFallback = readiness.fallback(run: old, at: 11.5)
    let audible = readiness.buffer(run: next, at: 11.6, nonSilent: true)
    #expect(!stopped && !oldBuffer && !oldFallback && audible)
}
