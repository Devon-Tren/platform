import Foundation

/// Where Platform leaves the Dock icon it painted in the theme's colours (`AppIconPainter`), for its Dock tile
/// plug-in to show while Platform is closed. In Platform's own caches folder, which no sandbox Platform runs agent
/// code in may write, so nothing an AI wrote can put a picture of its own in front of the Dock.
enum DockIcon {
    /// `hostID`: the app's bundle identifier; the debug build keeps its own picture.
    static func url(hostID: String) -> URL {
        URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent("Library/Caches/Platform/dock", isDirectory: true)
            .appendingPathComponent(hostID + ".png")
    }

    /// Posted to every process (the Dock's plug-in listens) when the picture changes.
    static func changed(hostID: String) -> Notification.Name { Notification.Name(hostID + ".dockIconChanged") }

    /// The user's home folder, also inside the Dock's process.
    private static var home: String {
        if let entry = getpwuid(getuid()), let directory = entry.pointee.pw_dir { return String(cString: directory) }
        return NSHomeDirectory()
    }
}
