import Dispatch
import Foundation
import QuartzCore
import Synchronization
import Testing
@testable import MoonwalkClient

/// For tests with real times. All tests of the normal run start at once and hold each other up for up to seconds, so these
/// run a few at once in a command of their own, see README.
struct InTime: TestTrait, TestScoping {
    @TaskLocal private static var began = Double.infinity
    /// How late a timer or a key event was at most during this test, in ms, for the upper limits: the app cannot be faster
    /// than the Mac.
    static var lateMs: Double { Meter.shared.late(since: began) * 1000 }

    /// Makes a key event every 10 ms.
    private final class Meter: Sendable {
        static let shared = Meter()
        private let ticks = Mutex<[(at: Double, late: Double)]>([])
        private let queue = DispatchQueue(label: "meter")
        init() { tick() }
        private func tick() {
            let due = CACurrentMediaTime() + 0.01
            queue.asyncAfter(deadline: .now() + 0.01) { [self] in
                _ = keyEvent(0, true, [])
                let now = CACurrentMediaTime()
                ticks.withLock { $0.append((now, now - due)) }
                tick()
            }
        }
        func late(since t: Double) -> Double { ticks.withLock { $0.reversed().prefix { $0.at >= t }.map(\.late).max() ?? 0 } }
    }

    func prepare(for test: Test) async throws {
        let alone: ConditionTrait = .enabled(if: ProcessInfo.processInfo.environment["MOONWALK_REAL_TIMES"] == "1", "real times, see README")
        try await alone.prepare(for: test)
        _ = Meter.shared
    }

    func provideScope(for test: Test, testCase: Test.Case?, performing function: @Sendable () async throws -> Void) async throws {
        try await Self.$began.withValue(CACurrentMediaTime()) { try await function() }
    }
}

extension Trait where Self == InTime {
    static var inTime: Self { InTime() }
}
