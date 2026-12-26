import AppKit
import SwiftUI
import Synchronization

/// How loud the microphone was, for each bar of the wave. The audio thread writes it, the wave reads it.
public final class MicLevels: Sendable {
    /// Seconds of sound in one bar.
    static let slot = 0.064
    private struct State {
        var level = 0.0, end = 0.0
        var slots: [Int: Double] = [:]
    }
    private let state = Mutex(State())

    /// A frame of 16-bit mono sound at 16 kHz. Frames arrive several at a time, so each one starts where the last ended.
    func add(_ frame: Data, at now: Double = CACurrentMediaTime()) {
        let raw = Self.level(frame), length = Double(frame.count / 2) / 16_000
        state.withLock {
            let start = $0.end > now + 0.25 ? now - length : max($0.end, now - length)
            $0.end = start + length
            $0.level = max(raw, 0.6 * $0.level)  // rises at once, falls within about 300 ms
            let slot = Int(start / Self.slot)
            $0.slots[slot] = max($0.slots[slot] ?? 0, $0.level)
            if $0.slots.count > 80 { $0.slots = $0.slots.filter { $0.key > slot - 40 } }
        }
    }

    func level(_ slot: Int) -> Double { state.withLock { $0.slots[slot] ?? 0 } }

    /// -55 dBFS and below is 0, -12 dBFS and above is 1.
    static func level(_ frame: Data) -> Double {
        let power = frame.withUnsafeBytes { $0.bindMemory(to: Int16.self).reduce(0.0) { $0 + Double($1) * Double($1) } }
        let rms = (power / Double(max(1, frame.count / 2))).squareRoot() / 32768
        return min(1, max(0, (20 * log10(max(rms, 1e-9)) + 55) / 43))
    }
}

/// The wave of the microphone: bars that glide from right to left at a steady pace, low ones in a pause.
struct MicWave: NSViewRepresentable {
    let levels: MicLevels
    var bars = 21
    /// Lower bars, for a voice that does not count.
    var low = false
    @Environment(\.glassTone) private var tone
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeNSView(context: Context) -> MicWaveView { MicWaveView(levels: levels, bars: bars) }
    func updateNSView(_ view: MicWaveView, context: Context) {
        view.ink = NSColor(tone.ink).cgColor
        view.still = reduceMotion
        view.low = low
    }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MicWaveView, context: Context) -> CGSize? { nsView.intrinsicContentSize }
}

/// Core Animation moves the bars, so they glide on while the main thread is busy, and a new level lays nothing out.
final class MicWaveView: NSView {
    private static let pitch = 6.0, thickness = 3.0
    /// A bar appears this long after its sound, so that a late frame or a short wait of the main thread does not show.
    static let delay = 0.12
    let levels: MicLevels, bars: Int
    private let size: NSSize
    private var layers: [CALayer] = []
    private var next = 0
    private var timer: Timer?
    var ink: CGColor = .white { didSet { layers.forEach { $0.backgroundColor = ink } } }
    var still = false { didSet { if still != oldValue { restart() } } }
    var low = false {
        didSet {
            let scale = low ? 0.45 : 1
            layer?.sublayerTransform = CATransform3DTranslate(CATransform3DMakeScale(1, scale, 1), 0, 15 / scale - 15, 0)
        }
    }
    /// The time a bar takes from edge to edge.
    var travel: Double { Double(bars + 1) * MicLevels.slot }

    init(levels: MicLevels, bars: Int) {
        (self.levels, self.bars) = (levels, bars)
        size = NSSize(width: Double(bars) * Self.pitch - Self.pitch + Self.thickness, height: 30)
        super.init(frame: NSRect(origin: .zero, size: size))
        wantsLayer = true
        for _ in 0..<(bars + 8) {
            let bar = CALayer()
            bar.cornerRadius = Self.thickness / 2
            bar.actions = ["backgroundColor": NSNull(), "bounds": NSNull(), "position": NSNull(), "opacity": NSNull()]
            layers.append(bar)
            layer?.addSublayer(bar)
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    override var intrinsicContentSize: NSSize { size }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        restart()
    }

    private func restart() {
        timer?.invalidate()
        timer = nil
        layers.forEach { $0.removeAllAnimations(); $0.opacity = 0 }
        guard window != nil else { return }
        next = 0
        show(at: CACurrentMediaTime())
        let timer = Timer(timeInterval: 0.033, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.show(at: CACurrentMediaTime()) }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Where the bar of `slot` is at `time`; nil before it appears and after it left. Used by the tests.
    func bar(_ slot: Int, at time: Double) -> (x: Double, height: Double, opacity: Double)? {
        let age = (time - appears(slot)) / travel
        guard age >= 0, age < 1 else { return nil }
        return shape(place: Double(bars) - age * Double(bars + 1), level: levels.level(slot))
    }

    private func appears(_ slot: Int) -> Double { Double(slot + 1) * MicLevels.slot + Self.delay }

    private func shape(place: Double, level: Double) -> (x: Double, height: Double, opacity: Double) {
        let envelope = 0.45 + 0.55 * sin(min(1, max(0, (place + 0.5) / Double(bars))) * .pi)
        let edge = min(1, max(0, min(place + 1, Double(bars) - place)))
        return (place * Self.pitch + Self.thickness / 2, 4 + 24 * min(1, level * 1.6) * envelope, envelope * edge)
    }

    /// Starts the bars whose sound is complete.
    func show(at now: Double) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        let last = Int((now - 0.032) / MicLevels.slot) - 1
        if still { return showStill(levels.level(last)) }
        next = max(next, last - bars - 3)
        while next <= last {
            let slot = next, level = levels.level(slot), bar = layers[slot % layers.count]
            next += 1
            let steps = 16, shapes = (0...steps).map { shape(place: Double(bars) - Double($0 * (bars + 1)) / Double(steps), level: level) }
            bar.bounds = CGRect(x: 0, y: 0, width: Self.thickness, height: 4)
            bar.position.y = 15
            bar.opacity = 0
            func path(_ key: String, _ values: [Double]) -> CAAnimation {
                let animation = CAKeyframeAnimation(keyPath: key)
                animation.values = values
                return animation
            }
            let group = CAAnimationGroup()
            group.animations = [path("position.x", shapes.map(\.x)), path("bounds.size.height", shapes.map(\.height)), path("opacity", shapes.map(\.opacity))]
            group.duration = travel
            group.beginTime = bar.convertTime(appears(slot), from: nil)
            group.fillMode = .backwards
            group.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
            bar.add(group, forKey: "glide")
        }
    }

    /// With Reduce Motion the bars stay in place and only their height follows the sound.
    private func showStill(_ level: Double) {
        for (i, bar) in layers.prefix(bars).enumerated() {
            let shape = shape(place: Double(i), level: level)
            bar.bounds = CGRect(x: 0, y: 0, width: Self.thickness, height: shape.height)
            bar.position = CGPoint(x: shape.x, y: 15)
            bar.opacity = Float(shape.opacity)
        }
    }
}
