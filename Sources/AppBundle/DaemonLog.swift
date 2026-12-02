import Darwin
import Foundation

/// mur — where the daemon's stderr (and stdout) goes when nobody is reading it.
///
/// At login, from Finder or from depot, macOS hands the app `/dev/null`, and
/// every diagnostic line (why a window opened where it did, which window
/// took a tile) was lost: the reports that needed them came from exactly
/// those sessions. Then stderr goes to `~/Library/Logs/mur.log`, appended,
/// and the file is rotated to `mur.log.1` once it passes `daemonLogLimit` at
/// startup. `just start` hands mur `/dev/null` too, so every launch logs to
/// the same file. The log holds window titles and cwds: it is created 0600
/// (an older, wider one is narrowed), never in the shared `/tmp`.
let daemonLogLimit = 5 * 1024 * 1024

func redirectStderrIfDiscarded(to url: URL = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Logs/mur.log"))
{
    var err = stat()
    var null = stat()
    guard unsafe fstat(STDERR_FILENO, &err) == 0, unsafe stat("/dev/null", &null) == 0,
          isDiscarded(err, null: null) else { return }
    rotateLogIfLarge(url, limit: daemonLogLimit)
    guard let fd = openPrivateLog(url) else { return }
    dup2(fd, STDERR_FILENO)
    var out = stat()
    if unsafe fstat(STDOUT_FILENO, &out) == 0, isDiscarded(out, null: null) {
        dup2(fd, STDOUT_FILENO)
    }
    close(fd)
}

/// Open `url` for appending, owner-only: created 0600, an existing file
/// narrowed to 0600, and never through a symlink.
func openPrivateLog(_ url: URL) -> Int32? {
    let fd = unsafe open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { return nil }
    if fchmod(fd, 0o600) != 0 {
        close(fd)
        return nil
    }
    return fd
}

/// stderr is `/dev/null` (or closed into it): the same device.
func isDiscarded(_ fd: stat, null: stat) -> Bool {
    (fd.st_mode & S_IFMT) == S_IFCHR && fd.st_rdev == null.st_rdev
}

/// Move `url` to `<url>.1` (replacing an older one) when it holds more than
/// `limit` bytes.
func rotateLogIfLarge(_ url: URL, limit: Int) {
    let fm = FileManager.default
    guard let size = (try? fm.attributesOfItem(atPath: url.path))?[.size] as? Int, size > limit else { return }
    let old = url.appendingPathExtension("1")
    try? fm.removeItem(at: old)
    try? fm.moveItem(at: url, to: old)
}
