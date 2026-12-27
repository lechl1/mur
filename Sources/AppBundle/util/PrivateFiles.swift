import Common
import Darwin
import Foundation

/// mur — its state files are private to the user.
///
/// `~/.config/mur` holds every window and browser-tab title, terminal cwds
/// and Claude session ids. `~/.config` is usually 0755 and the home
/// directory traversable, so files written with the default umask (0644)
/// were readable by every other account on the Mac. Every write under it
/// goes through `writePrivately`: the directory is 0700, the file 0600.

/// The directory mur keeps its state in. Under the tests a directory of
/// their own: a test that runs the restore saves the window memory, and
/// read the user's own one, and wrote it, while that pointed at
/// `~/.config/mur`.
let murStateDirectory: URL = isUnitTest
    ? FileManager.default.temporaryDirectory
        .appendingPathComponent("mur-tests-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true)
    : FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/mur", isDirectory: true)

/// Write `data` to `url` atomically, readable by the owner only.
///
/// A missing parent directory is created 0700. The data goes to a temp file
/// beside `url`, created 0600 (`O_EXCL`, so never through someone else's
/// file or symlink) and renamed over `url`: there is no moment where the
/// file exists with wider permissions.
func writePrivately(_ data: Data, to url: URL) throws {
    let fm = FileManager.default
    let dir = url.deletingLastPathComponent()
    if !fm.fileExists(atPath: dir.path) {
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    let tmp = dir.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
    let fd = unsafe open(tmp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    do {
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
    } catch {
        try? fm.removeItem(at: tmp)
        throw error
    }
    guard unsafe rename(tmp.path, url.path) == 0 else {
        let code = POSIXErrorCode(rawValue: errno) ?? .EIO
        try? fm.removeItem(at: tmp)
        throw POSIXError(code)
    }
}

/// `writePrivately` for text.
func writePrivately(_ text: String, to url: URL) throws {
    try writePrivately(Data(text.utf8), to: url)
}

/// Tighten a state directory written before `writePrivately`: the directory
/// and the ones in it to 0700, its files to 0600. Symlinks are left alone.
/// Cheap (a handful of files), run once at startup.
func tightenPrivateDirectory(_ dir: URL = murStateDirectory) {
    let fm = FileManager.default
    var isDir: ObjCBool = false
    guard unsafe fm.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else { return }
    tighten(dir.path, to: 0o700)
    guard let walker = fm.enumerator(atPath: dir.path) else { return }
    for case let rel as String in walker {
        let path = dir.appendingPathComponent(rel).path
        var st = stat()
        guard unsafe lstat(path, &st) == 0 else { continue }
        switch st.st_mode & S_IFMT {
            case S_IFDIR: tighten(path, to: 0o700)
            case S_IFREG: tighten(path, to: 0o600)
            default: continue
        }
    }
}

private func tighten(_ path: String, to mode: mode_t) {
    var st = stat()
    guard unsafe lstat(path, &st) == 0, st.st_mode & 0o777 != mode else { return }
    _ = unsafe chmod(path, mode)
}
