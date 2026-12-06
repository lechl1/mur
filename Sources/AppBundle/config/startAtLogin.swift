import AppKit
import Common
import ServiceManagement

@MainActor
func syncStartAtLogin() {
    cleanupPlistFromPrevVersions()
    let service = SMAppService.mainApp
    // mur — the installed /Applications/Mur.app is a debug build (`just
    // install`) and the only bundle, so a debug build registers too. Only a
    // bare executable (`run-debug.sh`) can't be a login item. AeroSpace
    // skipped every debug build, which had its own bundle; for mur that left
    // nothing starting it at login once the launchd agent was gone.
    switch true {
        case !config.startAtLogin: _ = try? service.unregister()
        case Bundle.main.bundleURL.pathExtension != "app": print("'start-at-login = true' needs mur run from its app bundle")
        default:
            do { try service.register() } catch { print("start-at-login: \(error)") }
    }
}

private func cleanupPlistFromPrevVersions() { // todo Drop after a couple of versions
    let launchAgentsDir = FileManager.default.homeDirectoryForCurrentUser.appending(component: "Library/LaunchAgents/")
    Result { try FileManager.default.createDirectory(at: launchAgentsDir, withIntermediateDirectories: true) }.getOrDie()
    let url: URL = launchAgentsDir.appending(path: "bobko.aerospace.plist")
    try? FileManager.default.removeItem(at: url)
}
