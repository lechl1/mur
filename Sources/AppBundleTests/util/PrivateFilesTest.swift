@testable import AppBundle
import Darwin
import Foundation
import Testing

@Suite("PrivateFiles")
struct PrivateFilesTest {
    private func tempDir() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("mur-private-\(UUID().uuidString)", isDirectory: true)
    }

    private func mode(_ url: URL) -> mode_t {
        var st = stat()
        #expect(unsafe lstat(url.path, &st) == 0)
        return st.st_mode & 0o777
    }

    @Test func writesTheFile0600AndCreatesTheDirectory0700() throws {
        let root = tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let dir = root.appendingPathComponent("a/b", isDirectory: true)
        let url = dir.appendingPathComponent("state.json")
        try writePrivately(Data("one".utf8), to: url)
        #expect(try Data(contentsOf: url) == Data("one".utf8))
        #expect(mode(url) == 0o600)
        #expect(mode(dir) == 0o700)
        #expect(mode(root.appendingPathComponent("a")) == 0o700)
    }

    @Test func replacingAWideFileLeavesIt0600AndNoTempBehind() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("state.json")
        try Data("old".utf8).write(to: url)
        #expect(unsafe chmod(url.path, 0o644) == 0)
        try writePrivately("new", to: url)
        #expect(try String(contentsOf: url, encoding: .utf8) == "new")
        #expect(mode(url) == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path) == ["state.json"])
    }

    @Test func tighteningNarrowsTheDirectoryAndItsFiles() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let sub = dir.appendingPathComponent("layouts", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("window-memory.json")
        let nested = sub.appendingPathComponent("dev.toml")
        try Data("x".utf8).write(to: file)
        try Data("y".utf8).write(to: nested)
        for (url, perm) in [(dir, 0o755), (sub, 0o755), (file, 0o644), (nested, 0o644)] as [(URL, mode_t)] {
            #expect(unsafe chmod(url.path, perm) == 0)
        }
        tightenPrivateDirectory(dir)
        #expect(mode(dir) == 0o700)
        #expect(mode(sub) == 0o700)
        #expect(mode(file) == 0o600)
        #expect(mode(nested) == 0o600)
    }

    @Test func theLogIsOpened0600AndNarrowed() throws {
        let dir = tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fresh = dir.appendingPathComponent("fresh.log")
        let fd = try #require(openPrivateLog(fresh))
        close(fd)
        #expect(mode(fresh) == 0o600)
        let old = dir.appendingPathComponent("old.log")
        try Data("x".utf8).write(to: old)
        #expect(unsafe chmod(old.path, 0o644) == 0)
        let fd2 = try #require(openPrivateLog(old))
        close(fd2)
        #expect(mode(old) == 0o600)
        let link = dir.appendingPathComponent("link.log")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: old)
        #expect(openPrivateLog(link) == nil)
    }
}
