import Foundation
import Testing
@testable import MoonwalkClient

private func folder() -> URL { FileManager.default.temporaryDirectory.appending(path: "log-\(UUID().uuidString)") }
private func names(_ dir: URL) throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted() }
private func texts(_ dir: URL) throws -> [String] { try names(dir).map { try String(contentsOf: dir.appending(path: $0), encoding: .utf8) } }

@Test func aLineIsInTheFileAsSoonAsItIsWritten() throws {
    let dir = folder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let log = LogFile(dir)
    log.write("first")
    log.write("zweite Zeile, ü")
    let lines = try #require(try texts(dir).first).split(separator: "\n")
    #expect(lines.map { String($0.dropFirst(13)) } == ["first", "zweite Zeile, ü"])
    #expect(lines[0].prefixMatch(of: #/\d\d:\d\d:\d\d\.\d\d\d /#) != nil)
}

@Test func eachStartHasAFileOfItsOwnAndTheLastFiveStay() throws {
    let dir = folder()
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    try Data().write(to: dir.appending(path: "notes.txt"))
    for i in 1...7 {
        LogFile(dir).write("start \(i)")
        usleep(2_000)  // the names have milliseconds
    }
    #expect(try names(dir).count == 6 && names(dir).contains("notes.txt"))
    #expect(try texts(dir).compactMap { $0.split(separator: " ").last.map { Int($0.dropLast()) } } == [3, 4, 5, 6, 7])
}

@Test func aFullFileIsFollowedByANewOneWithoutLosingALine() throws {
    let dir = folder()
    defer { try? FileManager.default.removeItem(at: dir) }
    let log = LogFile(dir, limit: 100)
    for i in 1...6 {
        log.write("line \(i) " + String(repeating: "x", count: 30))  // 51 bytes with the time
        usleep(2_000)
    }
    let all = try texts(dir)
    #expect(all.count == 5 && all.allSatisfy { $0.utf8.count <= 100 && $0.hasSuffix("\n") })
    #expect(all.last?.contains("line 6 ") == true)
}

@Test func clearingDeletesEveryFileAndGoesOnInANewOne() throws {
    let dir = folder()
    defer { try? FileManager.default.removeItem(at: dir) }
    LogFile(dir).write("last start")
    usleep(2_000)
    try Data().write(to: dir.appending(path: "notes.txt"))
    let log = LogFile(dir)
    log.write("old words")
    usleep(2_000)
    log.clear()
    log.write("new")
    #expect(try names(dir).count == 2 && names(dir).contains("notes.txt"))
    #expect(try texts(dir).joined().hasSuffix(" new\n") && !texts(dir).joined().contains("old words"))
}

@Test func onlyTheInstalledAppWritesToTheUsersLogs() {
    #expect(appLogFolder([:])?.path.hasSuffix("/Library/Logs/moonwalk") == true)
    #expect(appLogFolder(["MOONWALK_HOME": "/tmp/x"]) == nil)
    #expect(appLogFolder(["MOONWALK_SUPPORT_DIR": "/tmp/x"]) == nil)
    #expect(appLog.withLock { $0 } == nil)
}
