import CoreFoundation
import Foundation

/// Pure edits of Dock's `persistent-apps` array. Callers persist the result;
/// nothing here reads or writes `~/Library/Preferences/com.apple.dock.plist`
/// or deletes an application bundle.
enum DockPersistentAppRemoval {
    struct Target: Equatable, Sendable {
        var guid: Int64?
        var bundleIdentifier: String?
        var fileURLs: [URL]

        init(guid: Int64? = nil, bundleIdentifier: String? = nil, fileURLs: [URL] = []) {
            self.guid = guid
            self.bundleIdentifier = bundleIdentifier
            self.fileURLs = fileURLs
        }
    }

    /// Drops at most one row. Every other row is returned in its original order,
    /// with its dictionary contents unchanged.
    static func removingMatch(
        from rows: [[String: Any]],
        target: Target
    ) -> (rows: [[String: Any]], removedIndex: Int?) {
        guard let index = matchingIndex(in: rows, target: target) else {
            return (rows, nil)
        }
        var updated = rows
        updated.remove(at: index)
        return (updated, index)
    }

    /// Replaces only `persistent-apps`. `recent-apps`, `persistent-others`, and
    /// every other key are copied through.
    static func replacingPersistentApps(
        in preferences: [String: Any],
        with rows: [[String: Any]]
    ) -> [String: Any] {
        var updated = preferences
        updated["persistent-apps"] = rows
        return updated
    }

    static func matchingIndex(in rows: [[String: Any]], target: Target) -> Int? {
        let parsed = rows.enumerated().map { (offset, row) in
            (offset, Parsed(row))
        }
        if let guid = target.guid {
            let hits = parsed.filter { $0.1.guid == guid }
            if hits.count == 1 { return hits[0].0 }
            if hits.count > 1 { return nil }
        }

        let wantedBundle = nonEmpty(target.bundleIdentifier)
        let wantedPaths = Set(target.fileURLs.map(canonicalPath))

        func bundleMatches(_ item: Parsed) -> Bool {
            guard let wantedBundle, let actual = item.bundleIdentifier else { return false }
            return actual.caseInsensitiveCompare(wantedBundle) == .orderedSame
        }
        func urlMatches(_ item: Parsed) -> Bool {
            guard let path = item.filePath, !wantedPaths.isEmpty else { return false }
            return wantedPaths.contains(path)
        }

        let both = parsed.filter { bundleMatches($0.1) && urlMatches($0.1) }
        if both.count == 1 { return both[0].0 }
        if both.count > 1 { return nil }

        let urlHits = parsed.filter { urlMatches($0.1) }
        if urlHits.count == 1 { return urlHits[0].0 }
        if urlHits.count > 1 { return nil }

        let bundleHits = parsed.filter { bundleMatches($0.1) }
        if bundleHits.count == 1 { return bundleHits[0].0 }
        return nil
    }

    private struct Parsed {
        let guid: Int64?
        let bundleIdentifier: String?
        let filePath: String?

        init(_ row: [String: Any]) {
            guid = DockPreferencesReader.persistentGUID(in: row)
            let tile = row["tile-data"] as? [String: Any]
            bundleIdentifier = nonEmpty(tile?["bundle-identifier"] as? String)
            if let url = DockPreferencesReader.parseFileURL(from: tile?["file-data"]) {
                filePath = canonicalPath(url)
            } else {
                filePath = nil
            }
        }
    }

    private static func canonicalPath(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

protocol DockPinnedApplicationRemoving: AnyObject {
    func removePinnedApplication(_ target: DockPersistentAppRemoval.Target) -> Bool
}

/// Writes only `persistent-apps` and asks Dock to reread it. The application
/// bundle on disk is never deleted.
final class SystemDockPinnedApplicationRemover: DockPinnedApplicationRemoving {
    private static let domain = "com.apple.dock" as CFString
    private static let persistentAppsKey = "persistent-apps" as CFString

    func removePinnedApplication(_ target: DockPersistentAppRemoval.Target) -> Bool {
        CFPreferencesSynchronize(Self.domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
        guard let value = CFPreferencesCopyValue(
            Self.persistentAppsKey,
            Self.domain,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        ), let rows = value as? [[String: Any]] else {
            return false
        }
        let updated = DockPersistentAppRemoval.removingMatch(from: rows, target: target)
        guard updated.removedIndex != nil, updated.rows.count == rows.count - 1 else {
            return false
        }
        CFPreferencesSetValue(
            Self.persistentAppsKey,
            updated.rows as NSArray,
            Self.domain,
            kCFPreferencesCurrentUser,
            kCFPreferencesAnyHost
        )
        guard CFPreferencesSynchronize(Self.domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) else {
            return false
        }
        notifyDock()
        return true
    }

    private func notifyDock() {
        DistributedNotificationCenter.default().postNotificationName(
            Notification.Name("com.apple.dock.prefchanged"),
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
        // Dock applies persistent-apps when it relaunches. The notification
        // refreshes observers; it does not reload this array by itself.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
        process.arguments = ["Dock"]
        try? process.run()
    }
}
