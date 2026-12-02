@testable import AppBundle
import Darwin
import Foundation
import Testing

@Suite("DaemonLog")
struct DaemonLogTest {
    @Test func devNullIsDiscardedAFileIsNot() throws {
        var null = stat()
        let nullStat = unsafe stat("/dev/null", &null)
        #expect(nullStat == 0)
        #expect(isDiscarded(null, null: null))
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mur-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("x".utf8).write(to: url)
        var file = stat()
        let fileStat = unsafe stat(url.path, &file)
        #expect(fileStat == 0)
        #expect(!isDiscarded(file, null: null))
    }

    @Test func aLargeLogIsRotatedASmallOneKept() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("mur-log-\(UUID().uuidString)")
        let old = url.appendingPathExtension("1")
        defer {
            try? FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: old)
        }
        try Data(count: 10).write(to: url)
        rotateLogIfLarge(url, limit: 100)
        #expect(FileManager.default.fileExists(atPath: url.path))
        rotateLogIfLarge(url, limit: 5)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(FileManager.default.fileExists(atPath: old.path))
    }
}
