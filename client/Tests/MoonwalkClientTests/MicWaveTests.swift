import AppKit
import SwiftUI
import Testing
@testable import MoonwalkClient

/// 32 ms of sound at `level`, 0 to 1 on the scale of the wave.
func micFrame(_ level: Double) -> Data {
    let value = level <= 0 ? 0 : Int16(32767 * min(1, pow(10, (level * 43 - 55) / 20)))
    return [Int16](repeating: value, count: 512).withUnsafeBytes { Data($0) }
}

/// Levels as a microphone would leave them, the last one now.
func micLevels(_ values: [Double]) -> MicLevels {
    let levels = MicLevels(), start = CACurrentMediaTime() - Double(values.count * 2) * 0.032
    for i in 0..<(values.count * 2) { levels.add(micFrame(values[i / 2]), at: start + Double(i + 1) * 0.032) }
    return levels
}

@Test func theLevelOfAFrameIsOnTheScaleOfTheWave() {
    #expect(MicLevels.level(micFrame(0)) == 0 && MicLevels.level(micFrame(1.2)) == 1)
    #expect(abs(MicLevels.level(micFrame(0.5)) - 0.5) < 0.01)
}

@MainActor @Test func theWaveGlidesOnThroughAPause() throws {
    let levels = MicLevels(), view = MicWaveView(levels: levels, bars: 21), start = 1000.0
    // Half a second of sound, half a second of silence, half a second of sound; three frames at a time, as the microphone gives them.
    for burst in 0..<16 {
        let at = start + Double(burst + 1) * 0.096
        for _ in 0..<3 { levels.add(micFrame((6..<11).contains(burst) ? 0 : 0.7), at: at) }
    }
    let first = Int(start / MicLevels.slot) - 30, last = first + 90
    func visible(_ time: Double) -> [Int: (x: Double, height: Double, opacity: Double)] {
        Dictionary(uniqueKeysWithValues: (first...last).compactMap { slot in view.bar(slot, at: time).map { (slot, $0) } })
    }
    var before = visible(start)
    for step in 1...90 {  // every 1/60 s
        let now = visible(start + Double(step) / 60)
        #expect((21...23).contains(now.count))
        for (slot, bar) in now { if let old = before[slot] { #expect(abs(old.x - bar.x - 6 / 0.064 / 60) < 0.001) } }
        before = now
    }
    // The pause is in the middle of the wave as low bars, with the sound on both sides.
    let bars = visible(start + 1.62).values.sorted { $0.x < $1.x }.filter { $0.opacity > 0.4 }
    let low = try #require(bars.firstIndex { $0.height < 6 })
    #expect(bars[..<low].contains { $0.height > 15 } && bars[low...].contains { $0.height > 15 })
}

@MainActor @Test func theWaveRunsOnlyInAWindowAndMovesByAnimation() throws {
    let view = MicWaveView(levels: micLevels(Array(repeating: 0.6, count: 21)), bars: 21)
    let bars = try #require(view.layer?.sublayers)
    #expect(bars.allSatisfy { $0.animation(forKey: "glide") == nil })
    let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: true)
    window.isReleasedWhenClosed = false
    window.contentView?.addSubview(view)
    #expect(bars.filter { $0.animation(forKey: "glide") != nil }.count >= 21)
    view.still = true
    #expect(bars.allSatisfy { $0.animation(forKey: "glide") == nil } && bars.filter { $0.opacity > 0 }.count == 21)
    view.removeFromSuperview()
    #expect(bars.allSatisfy { $0.opacity == 0 })
    #expect(view.hitTest(.zero) == nil)
}

@MainActor @Test func theWaveIsInTheMiddleOfTheListeningBar() throws {
    let model = IslandModel()
    model.micBlocked = false
    model.state.status = .connected
    model.state.mic = true
    model.levels = micLevels([0.6, 0.6])
    let host = NSHostingView(rootView: ListeningContent(model: model, actions: IslandActions()))
    func wave(_ view: NSView) -> MicWaveView? { view as? MicWaveView ?? view.subviews.lazy.compactMap(wave).first }
    for size in [CGSize(width: 196, height: 44), .zero, CGSize(width: 480, height: 150), CGSize(width: 196, height: 44)] {
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
    }
    let view = try #require(wave(host)), place = view.convert(view.bounds, to: host)
    #expect(place.height == 30 && abs(place.midY - 22) < 1)
    // A layout without room does not change the size it asks for.
    view.frame.size = .zero
    #expect(view.intrinsicContentSize == NSSize(width: 123, height: 30))
}
