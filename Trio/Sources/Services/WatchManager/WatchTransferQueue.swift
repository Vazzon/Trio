import Foundation

/// Clears an overgrown WatchConnectivity queue before the session is activated.
///
/// Older versions queued every watch state with `transferUserInfo`. WatchConnectivity loads the whole queue into
/// memory after launch. With about 228,000 entries that got Trio killed at 3.4 GB every 25 minutes (2026-12-27),
/// and cancelling them through `outstandingUserInfoTransfers` needs the same memory. So the folder is moved away
/// unread. The queued states are outdated anyway; the next push sends the current one.
enum WatchTransferQueue {
    /// APFS reports 32 bytes per entry as the size of a folder, so this is about 1,000 entries. Reading the size
    /// does not list the folder. A normal queue holds a handful and stays.
    static let maxFolderSize = 32000
    static let discardedPrefix = "DiscardedWatchTransfers-"

    static var storage: URL {
        URL.applicationSupportDirectory.appendingPathComponent("com.apple.watchconnectivity", isDirectory: true)
    }

    /// Call before `WCSession.activate()`. Only renames, so it is safe on the main thread. Returns the number of
    /// queues moved to `trash` (one per paired watch).
    @discardableResult static func discardOvergrown(in storage: URL = storage, trash: URL) -> Int {
        let files = FileManager.default
        let watches = (try? files.contentsOfDirectory(at: storage, includingPropertiesForKeys: nil)) ?? []
        var discarded = 0
        for watch in watches {
            let queue = watch.appendingPathComponent("UserInfoTransfers", isDirectory: true)
            guard let size = (try? files.attributesOfItem(atPath: queue.path))?[.size] as? Int else { continue }
            guard size > maxFolderSize else {
                info(.watch, "Watch transfer queue kept, folder size \(size) bytes")
                continue
            }
            do {
                try files.moveItem(at: queue, to: trash.appendingPathComponent(discardedPrefix + UUID().uuidString))
                discarded += 1
                info(.watch, "Discarded an overgrown watch transfer queue, folder size \(size) bytes")
            } catch {
                warning(.watch, "Discarding the watch transfer queue failed", error: error)
            }
        }
        return discarded
    }

    /// Takes minutes for a large queue: call it off the main thread. What an ended app leaves goes at the next launch.
    static func deleteDiscarded(in trash: URL) {
        let files = FileManager.default
        for item in (try? files.contentsOfDirectory(at: trash, includingPropertiesForKeys: nil)) ?? []
            where item.lastPathComponent.hasPrefix(discardedPrefix)
        {
            do {
                try files.removeItem(at: item)
                info(.watch, "Deleted a discarded watch transfer queue")
            } catch {
                warning(.watch, "Deleting a discarded watch transfer queue failed", error: error)
            }
        }
    }
}
