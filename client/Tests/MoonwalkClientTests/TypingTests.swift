import ApplicationServices
import Foundation
import Testing
@testable import MoonwalkClient

@Test func lateAXInsertionNeverFallsBack() {
    var reads = 0, writes = 0, waits = 0
    let result = insertThroughAX("~/Documents", secure: false, read: {
        reads += 1
        return reads < 4 ? "" : "~/Documents"
    }, write: { writes += 1; return .success }, wait: { waits += 1 })
    #expect(result == .applied && writes == 1 && waits == 2)
}

@Test func acceptedAXInsertionThatNeverLandsIsUnverified() {
    var writes = 0, waits = 0
    let result = insertThroughAX("text", secure: false, read: { "" }, write: { writes += 1; return .success }, wait: { waits += 1 })
    #expect(result == .unverified && writes == 1 && waits == 12)
}

@Test func aFieldThatHoldsExactlyTheTextHasIt() {
    var empty = true
    #expect(insertThroughAX("text", secure: false, read: { empty ? nil : "text" }, write: { empty = false; return .success }, wait: {}) == .applied)
    #expect(insertThroughAX("text", secure: false, replaces: true, read: { "text" }, write: { .success }, wait: { Issue.record("waited") }) == .applied)
    #expect(insertThroughAX("text", secure: false, replaces: true, read: { "text" }, write: { .attributeUnsupported }, wait: {}) == .refused)
    #expect(insertThroughAX("ha", secure: false, read: { "ha" }, write: { .success }, wait: {}) == .unverified)
}

@Test func transformedAXInsertionIsUnverifiedWithoutRetry() {
    var reads = 0, writes = 0
    let result = insertThroughAX("hello", secure: false, read: { reads += 1; return reads == 1 ? "" : "HELLO" },
                                 write: { writes += 1; return .success }, wait: {})
    #expect(result == .unverified && writes == 1)
}

@Test func secureAXInsertionNeverReadsOrWrites() {
    var reads = 0, writes = 0
    let result = insertThroughAX("secret", secure: true, read: { reads += 1; return "secret" },
                                 write: { writes += 1; return .success }, wait: {})
    #expect(result == .refused && reads == 0 && writes == 0)
}

@Test func ordinaryAXInsertionAddsNoWait() {
    var reads = 0, waits = 0
    let result = insertThroughAX("hi", secure: false, read: { reads += 1; return reads == 1 ? "" : "hi" },
                                 write: { .success }, wait: { waits += 1 })
    #expect(result == .applied && reads == 2 && waits == 0)
}

@Test func uncertainAXFailureNeverFallsBack() {
    #expect(insertThroughAX("text", secure: false, read: { nil }, write: { .cannotComplete }, wait: {}) == .unverified)
    #expect(insertThroughAX("text", secure: false, read: { "" }, write: { .attributeUnsupported }, wait: {}) == .refused)
}

@Test func charactersWithoutPhysicalKeysUseUnicode() {
    var keys: [CGKeyCode] = [], unicode: [String] = []
    let ok = type("~é🙂", allowed: { true }, byKeyCode: true, sendKey: { code, _ in keys.append(code) },
                  sendUnicode: { unicode.append($0); return true }, pause: {})
    #expect(ok && keys == [asciiKey("~")!.code] && unicode == ["é", "🙂"])
    #expect(!type("é", allowed: { true }, byKeyCode: true, sendKey: { _, _ in Issue.record("Unexpected key") },
                  sendUnicode: { _ in false }, pause: {}))
}

@Test func refusedWriteIsRecheckedBeforeFallback() {
    var reads = 0, waits = 0
    let result = insertThroughAX("text", secure: false, read: { reads += 1; return reads < 4 ? "" : "text" },
                                 write: { .attributeUnsupported }, wait: { waits += 1 })
    #expect(result == .applied && waits == 2)
    var checks = 0
    #expect(insertThroughAX("text", secure: false, read: { "" }, write: { .attributeUnsupported },
                            wait: { checks += 1 }) == .refused)
    #expect(checks == 12)
}

@Test func unreadableAXStateCannotTriggerFallback() {
    var reads = 0, waits = 0
    #expect(insertThroughAX("text", secure: false, read: { reads += 1; return nil }, write: { .attributeUnsupported },
                            wait: { waits += 1 }) == .unverified)
    #expect(reads == 14 && waits == 12)
}

@Test func typingChunksPreserveUnicodeAndNewlinesAtTheirBoundaries() {
    let text = "123456789012345🙂\nx"
    var chunks: [String] = [], rest = text[...]
    while !rest.isEmpty {
        chunks.append(typingChunk(rest, limit: 16))
        rest = rest.dropFirst(chunks.last!.count)
    }
    #expect(chunks == ["123456789012345", "🙂", "\n", "x"])
    #expect(chunks.joined() == text && chunks.allSatisfy { $0.utf16.count <= 16 })
}
