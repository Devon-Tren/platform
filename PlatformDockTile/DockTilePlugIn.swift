import AppKit

/// The Dock loads this while Platform is kept in the Dock, also while Platform is closed (`NSDockTilePlugIn` in the
/// app's Info.plist). It shows the icon Platform last painted in your theme's colours (`AppIconPainter`), so a closed
/// Platform keeps them instead of the icon it shipped with, or an older one the Dock still remembers. With no picture
/// yet (Platform hasn't run since it was installed) the Dock shows the app's own icon.
/// The Dock calls it on its main thread.
@objc(PlatformDockTilePlugIn) @MainActor
final class PlatformDockTilePlugIn: NSObject, @preconcurrency NSDockTilePlugIn {
    private var tile: NSDockTile?
    private var observer: (any NSObjectProtocol)?

    func setDockTile(_ dockTile: NSDockTile?) {
        if let observer { DistributedNotificationCenter.default().removeObserver(observer) }
        observer = nil
        tile = dockTile
        guard dockTile != nil, let hostID = Self.hostID else { return }
        observer = DistributedNotificationCenter.default().addObserver(
            forName: DockIcon.changed(hostID: hostID), object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.show() }
        }
        show()
    }

    /// The app this plug-in is in: …/Platform.app/Contents/PlugIns/PlatformDockTile.docktileplugin.
    nonisolated private static var hostID: String? {
        let app = Bundle(for: PlatformDockTilePlugIn.self).bundleURL
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return Bundle(url: app)?.bundleIdentifier
    }

    private func show() {
        guard let tile, let hostID = Self.hostID else { return }
        if let image = NSImage(contentsOf: DockIcon.url(hostID: hostID)) {
            let view = NSImageView(frame: NSRect(origin: .zero, size: tile.size))
            view.image = image
            view.imageScaling = .scaleProportionallyUpOrDown
            tile.contentView = view
        } else {
            tile.contentView = nil
        }
        tile.display()
    }
}
