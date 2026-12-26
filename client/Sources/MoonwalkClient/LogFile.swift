import Foundation
import Synchronization

let appLog = Mutex<LogFile?>(nil)

/// Keeps the log of the installed app in ~/Library/Logs/moonwalk. A copy or a test with folders of its own writes none.
public func startAppLog(_ env: [String: String] = ProcessInfo.processInfo.environment) {
    guard let dir = appLogFolder(env) else { return }
    appLog.withLock { $0 = LogFile(dir) }
    log("[moonwalk] build \(Bundle.main.infoDictionary?["CFBundleVersion"] ?? "?"), macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
}

func appLogFolder(_ env: [String: String]) -> URL? {
    env["MOONWALK_HOME"] == nil && env["MOONWALK_SUPPORT_DIR"] == nil ? .libraryDirectory.appending(path: "Logs/moonwalk") : nil
}

/// A new file at each start and after `limit` bytes; the last `keep` stay. The caller's thread writes each line at once:
/// a line in a queue would be lost in a crash.
final class LogFile: Sendable {
    private let dir: URL, limit: Int, keep: Int
    private let file = Mutex((fd: Int32(-1), bytes: 0))

    init(_ dir: URL, limit: Int = 20_000_000, keep: Int = 5) {
        (self.dir, self.limit, self.keep) = (dir, limit, keep)
        file.withLock { open(&$0) }
    }

    deinit { file.withLock { _ = close($0.fd) } }

    func write(_ line: String) {
        var t = timeval(), day = tm()
        gettimeofday(&t, nil)
        localtime_r(&t.tv_sec, &day)
        let two = { (n: Int32) in n < 10 ? "0\(n)" : "\(n)" }
        var text = "\(two(day.tm_hour)):\(two(day.tm_min)):\(two(day.tm_sec)).\(String(t.tv_usec / 1000 + 1000).dropFirst()) \(line)\n"
        file.withLock { f in
            if f.bytes > 0, f.bytes + text.utf8.count > limit { open(&f) }
            f.bytes += text.withUTF8 { max(0, Darwin.write(f.fd, $0.baseAddress, $0.count)) }
        }
    }

    /// Deletes all files of the log and goes on in a new one.
    func clear() {
        file.withLock { f in
            for name in old() { try? FileManager.default.removeItem(at: dir.appending(path: name)) }
            open(&f)
        }
    }

    private func old() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).filter { $0.hasPrefix("client-") && $0.hasSuffix(".log") }.sorted()
    }

    private func open(_ f: inout (fd: Int32, bytes: Int)) {
        if f.fd >= 0 { close(f.fd) }
        let files = FileManager.default
        try? files.createDirectory(at: dir, withIntermediateDirectories: true)
        for name in old().dropLast(keep - 1) { try? files.removeItem(at: dir.appending(path: name)) }
        let now = Date().formatted(.verbatim("\(year: .defaultDigits)-\(month: .twoDigits)-\(day: .twoDigits)-\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased))\(minute: .twoDigits)\(second: .twoDigits).\(secondFraction: .fractional(3))",
                                             timeZone: .current, calendar: Calendar(identifier: .gregorian)))
        f = (Darwin.open(dir.appending(path: "client-\(now).log").path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0o600), 0)
    }
}
