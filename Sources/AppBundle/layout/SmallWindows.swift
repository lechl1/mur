import AppKit

/// mur — a window too small to be one anyone works in never gets a tile.
/// A browser shows the URL of a hovered link in a bubble that is a window of
/// its own, a few dozen points tall; tiled, it took a column and was
/// stretched to fill it. Size is the only test: a window narrower or
/// shorter than this stays a popup, and becomes a tile again
/// (`validateStillPopups`) once it has grown.
let minTileableSide: CGFloat = 64

/// Too small on either side to tile. Smaller than any real window, which
/// has at least a title bar and some content under it.
func isTooSmallToTile(_ size: CGSize) -> Bool {
    size.width < minTileableSide || size.height < minTileableSide
}

/// The window's size, from Accessibility, else from the window server.
/// An unknown size never counts as small.
@MainActor
func isTooSmallToTile(_ windowId: UInt32, _ macApp: MacApp) async throws -> Bool {
    let size = try await macApp.getAxRect(windowId)?.size ?? windowServerSize(windowId)
    return size.map(isTooSmallToTile) ?? false
}

private func windowServerSize(_ windowId: UInt32) -> CGSize? {
    guard let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowId) as? [[String: Any]],
          let bounds = list.first?[kCGWindowBounds as String] as? NSDictionary
    else { return nil }
    return CGRect(dictionaryRepresentation: bounds as CFDictionary)?.size
}
