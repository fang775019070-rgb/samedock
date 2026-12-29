import AppKit
import Testing
@testable import EchoDock

@MainActor
struct NativeDockPinnedProjectionTests {
    @Test func movedPinKeepsTheResolvedURLWhenAccessibilityStillReportsTheOldPath() {
        let stale = URL(fileURLWithPath: "/Users/test/Applications/小红书.app")
        let moved = URL(fileURLWithPath: "/Users/test/Desktop/小红书.app")
        let pinned = application(
            name: "RED",
            url: moved,
            section: .pinned,
            bundleIdentifier: "com.example.xiaohongshu",
            preferenceURL: stale,
            guid: 42
        )
        let decoy = application(
            name: "小红书",
            url: URL(fileURLWithPath: "/Users/test/Applications/Other.app"),
            section: .pinned,
            bundleIdentifier: "com.example.other",
            preferenceURL: URL(fileURLWithPath: "/Users/test/Applications/Other.app")
        )
        let notesURL = URL(fileURLWithPath: "/Applications/Notes.app")
        let notes = application(
            name: "Notes",
            url: notesURL,
            section: .pinned,
            bundleIdentifier: "com.apple.Notes"
        )
        let items = NativeDockContentSync.project(
            fallback: [pinned, decoy, notes],
            entries: [
                entry("red", "小红书", url: stale),
                entry("notes", "Notes", url: notesURL, running: true)
            ],
            trashFull: false,
            imageRevision: 0,
            fileExists: { $0.standardizedFileURL.path != stale.standardizedFileURL.path },
            bundleIdentifierAt: { _ in nil }
        )
        let apps = items.filter(\.kind.isApplication)
        #expect(apps.map(\.displayName) == ["RED", "Notes"])
        #expect(apps[0].section == .pinned)
        #expect(apps[0].applicationURL == moved)
        #expect(apps[0].dockPreferenceFileURL == stale)
        #expect(apps[0].persistentGUID == Int64(42))
        #expect(apps[0].bundleIdentifier == "com.example.xiaohongshu")
        #expect(!apps[0].isRunning)
        #expect(apps[1].section == .pinned)
        #expect(apps[1].applicationURL == notesURL)
    }

    @Test func bundleIdentifierMatchesAMovedPinWhenTheNamesAndPathsDiffer() {
        let stale = URL(fileURLWithPath: "/Users/test/Applications/OldName.app")
        let moved = URL(fileURLWithPath: "/Users/test/Desktop/小红书.app")
        let pinned = application(
            name: "RED",
            url: moved,
            section: .pinned,
            bundleIdentifier: "com.example.xiaohongshu"
        )
        let items = NativeDockContentSync.project(
            fallback: [pinned],
            entries: [entry("red", "Something Else", url: stale, bundleIdentifier: "COM.EXAMPLE.XIAOHONGSHU")],
            trashFull: false,
            imageRevision: 0,
            fileExists: { _ in false },
            bundleIdentifierAt: { _ in nil }
        )
        #expect(items.count == 1)
        #expect(items[0].section == .pinned)
        #expect(items[0].applicationURL == moved)
        #expect(items[0].displayName == "RED")
    }

    @Test func uniqueFileNameMatchesAMovedPinWithoutAPreferenceURL() {
        let stale = URL(fileURLWithPath: "/Users/test/Applications/小红书.app")
        let moved = URL(fileURLWithPath: "/Users/test/Desktop/小红书.app")
        let pinned = application(name: "Localized", url: moved, section: .pinned)
        let items = NativeDockContentSync.project(
            fallback: [pinned],
            entries: [entry("red", "Different Title", url: stale)],
            trashFull: false,
            imageRevision: 0,
            fileExists: { _ in false },
            bundleIdentifierAt: { _ in nil }
        )
        #expect(items.count == 1)
        #expect(items[0].section == .pinned)
        #expect(items[0].applicationURL == moved)
    }

    @Test func deletedDockTileStaysPinnedBesideARealRunningApplication() {
        let calculatorURL = URL(fileURLWithPath: "/Applications/Calculator.app")
        let calculator = application(
            name: "Calculator",
            url: calculatorURL,
            section: .running,
            bundleIdentifier: "com.apple.calculator",
            running: true
        )
        let gone = URL(fileURLWithPath: "/Users/test/Applications/Gone.app")
        let items = NativeDockContentSync.project(
            fallback: [calculator],
            entries: [
                entry("calc", "Calculator", url: calculatorURL, running: true),
                entry("gone", "Gone", url: gone, running: true)
            ],
            trashFull: false,
            imageRevision: 0,
            fileExists: { $0.standardizedFileURL.path == calculatorURL.standardizedFileURL.path },
            bundleIdentifierAt: { _ in nil }
        )
        #expect(items.map(\.displayName) == ["Calculator", "Gone"])
        #expect(items[0].section == .running)
        #expect(items[0].isRunning)
        #expect(items[1].section == .pinned)
        #expect(!items[1].isRunning)
        #expect(items[1].applicationURL == gone)
        #expect(items[1].dockPreferenceFileURL == gone)
    }

    @Test func cachedMissingPinIsNotReclassifiedAsRunning() {
        let gone = URL(fileURLWithPath: "/Users/test/Applications/Gone.app")
        let cached = application(name: "Gone", url: gone, section: .pinned, bundleIdentifier: "com.example.gone")
        let items = NativeDockContentSync.project(
            fallback: [cached],
            entries: [entry("gone", "Gone", url: gone, running: true)],
            trashFull: false,
            imageRevision: 0,
            fileExists: { _ in false },
            bundleIdentifierAt: { _ in nil }
        )
        #expect(items.count == 1)
        #expect(items[0].section == .pinned)
        #expect(items[0].applicationURL == gone)
        #expect(!items[0].isRunning)
    }

    @Test func ambiguousNamesDoNotInventARunningTile() {
        let stale = URL(fileURLWithPath: "/Users/test/Applications/Twin.app")
        let first = application(
            name: "Twin",
            url: URL(fileURLWithPath: "/Users/test/Desktop/Twin.app"),
            section: .pinned,
            bundleIdentifier: "com.example.one"
        )
        let second = application(
            name: "Twin",
            url: URL(fileURLWithPath: "/Users/test/Documents/Twin.app"),
            section: .pinned,
            bundleIdentifier: "com.example.two"
        )
        let items = NativeDockContentSync.project(
            fallback: [first, second],
            entries: [entry("twin", "Twin", url: stale, running: true)],
            trashFull: false,
            imageRevision: 0,
            fileExists: { _ in false },
            bundleIdentifierAt: { _ in nil }
        )
        #expect(items.count == 1)
        #expect(items[0].section == .pinned)
        #expect(!items[0].isRunning)
        #expect(items[0].applicationURL == stale)
    }

    @Test func anUnpinnedApplicationThatExistsStaysInTheRunningSection() {
        let notes = URL(fileURLWithPath: "/Applications/Notes.app")
        let items = NativeDockContentSync.project(
            fallback: [],
            entries: [entry("notes", "Notes", url: notes, running: true)],
            trashFull: false,
            imageRevision: 0,
            fileExists: { _ in true },
            bundleIdentifierAt: { _ in "com.apple.Notes" }
        )
        #expect(items.count == 1)
        #expect(items[0].section == .running)
        #expect(items[0].isRunning)
        #expect(items[0].bundleIdentifier == "com.apple.Notes")
    }

    @Test func removingAPersistentAppDropsOnlyThatRow() {
        let safari = dockRow(guid: 1, bundle: "com.apple.Safari", url: "file:///Applications/Safari.app/", label: "Safari", marker: "keep-safari")
        let moved = dockRow(
            guid: 2,
            bundle: "com.example.xiaohongshu",
            url: "file:///Users/test/Applications/%E5%B0%8F%E7%BA%A2%E4%B9%A6.app/",
            label: "小红书",
            marker: "remove-me"
        )
        let mail = dockRow(guid: 3, bundle: "com.apple.mail", url: "file:///Applications/Mail.app/", label: "Mail", marker: "keep-mail")
        let rows = [safari, moved, mail]
        let updated = DockPersistentAppRemoval.removingMatch(
            from: rows,
            target: DockPersistentAppRemoval.Target(
                bundleIdentifier: "com.example.xiaohongshu",
                fileURLs: [
                    URL(fileURLWithPath: "/Users/test/Desktop/小红书.app"),
                    URL(fileURLWithPath: "/Users/test/Applications/小红书.app")
                ]
            )
        )
        #expect(updated.removedIndex == 1)
        #expect(signature(updated.rows) == [signature([safari])[0], signature([mail])[0]])
    }

    @Test func guidRemovesOneTileWithoutLookingAtAnotherBundle() {
        let safari = dockRow(guid: 11, bundle: "com.apple.Safari", url: "file:///Applications/Safari.app/", label: "Safari", marker: "safari")
        let mail = dockRow(guid: 12, bundle: "com.apple.mail", url: "file:///Applications/Mail.app/", label: "Mail", marker: "mail")
        let updated = DockPersistentAppRemoval.removingMatch(
            from: [safari, mail],
            target: DockPersistentAppRemoval.Target(guid: 12, bundleIdentifier: "com.apple.Safari")
        )
        #expect(updated.removedIndex == 1)
        #expect(signature(updated.rows) == signature([safari]))
    }

    @Test func urlAndBundleMatchesDoNotRemoveADifferentTile() {
        let mail = dockRow(guid: 21, bundle: "com.apple.mail", url: "file:///Applications/Mail.app/", label: "Mail", marker: "mail")
        let backup = dockRow(guid: 22, bundle: "com.apple.mail.backup", url: "file:///Applications/Mail.app.bak/", label: "Backup", marker: "backup")
        let home = ("~/Applications/Notes.app" as NSString).expandingTildeInPath
        let notes = dockRow(guid: 23, bundle: "com.apple.Notes", url: "~/Applications/Notes.app", label: "Notes", marker: "notes")
        let rows = [mail, backup, notes]
        let byURL = DockPersistentAppRemoval.removingMatch(
            from: rows,
            target: DockPersistentAppRemoval.Target(fileURLs: [URL(fileURLWithPath: "/Applications/Mail.app")])
        )
        #expect(signature(byURL.rows) == signature([backup, notes]))
        let byTilde = DockPersistentAppRemoval.removingMatch(
            from: rows,
            target: DockPersistentAppRemoval.Target(fileURLs: [URL(fileURLWithPath: home)])
        )
        #expect(signature(byTilde.rows) == signature([mail, backup]))
        let ambiguous = DockPersistentAppRemoval.removingMatch(
            from: [
                dockRow(guid: 1, bundle: "com.example.dup", url: "file:///Applications/One.app/", label: "One", marker: "one"),
                dockRow(guid: 2, bundle: "com.example.dup", url: "file:///Applications/Two.app/", label: "Two", marker: "two")
            ],
            target: DockPersistentAppRemoval.Target(bundleIdentifier: "com.example.dup")
        )
        #expect(ambiguous.removedIndex == nil)
        #expect(ambiguous.rows.count == 2)
    }

    @Test func replacementTouchesOnlyPersistentApps() {
        let rows = [dockRow(guid: 1, bundle: "com.apple.Safari", url: "file:///Applications/Safari.app/", label: "Safari", marker: "safari")]
        let root: [String: Any] = [
            "persistent-apps": rows,
            "recent-apps": [["tile-type": "file-tile", "label": "Recent"]],
            "persistent-others": [["tile-type": "directory-tile", "label": "Downloads"]],
            "trash-full": false
        ]
        let removed = DockPersistentAppRemoval.removingMatch(
            from: rows,
            target: DockPersistentAppRemoval.Target(guid: 1)
        ).rows
        let updated = DockPersistentAppRemoval.replacingPersistentApps(in: root, with: removed)
        #expect((updated["recent-apps"] as? [[String: Any]])?.count == 1)
        #expect((updated["recent-apps"] as? NSArray) == (root["recent-apps"] as? NSArray))
        #expect((updated["persistent-others"] as? [[String: Any]])?.count == 1)
        #expect((updated["persistent-others"] as? NSArray) == (root["persistent-others"] as? NSArray))
        #expect((updated["trash-full"] as? Bool) == false)
        #expect((updated["persistent-apps"] as? [[String: Any]])?.isEmpty == true)
    }

    @Test func pinnedApplicationsCanBeRemovedFromTheOptionsMenu() {
        let running = application(
            name: "Notes",
            url: URL(fileURLWithPath: "/Applications/Notes.app"),
            section: .pinned,
            bundleIdentifier: "com.apple.Notes",
            running: true
        )
        let runningMenu = DockItemContextMenuBuilder.make(
            for: running,
            state: DockItemContextMenuState(canCloseWindow: true)
        )
        #expect(runningMenu.options.map(\.action) == [.removeFromDock, .revealInFinder])
        #expect(runningMenu.options[0].title == L10n.text("dock.menu.removeFromDock"))
        #expect(runningMenu.options[0].isEnabled)
        #expect(runningMenu.commands.map(\.action) == [.showAllWindows, .closeWindow, .hide, .quit])

        let stopped = application(
            name: "Gone",
            url: URL(fileURLWithPath: "/Users/test/Applications/Gone.app"),
            section: .pinned
        )
        let stoppedMenu = DockItemContextMenuBuilder.make(for: stopped)
        #expect(stoppedMenu.options.map(\.action) == [.removeFromDock, .revealInFinder])
        #expect(stoppedMenu.commands.map(\.action) == [.open])
    }

    @Test func unpinnedAppsFinderAndShortcutsDoNotGainRemoveFromDock() {
        let running = application(
            name: "Notes",
            url: URL(fileURLWithPath: "/Applications/Notes.app"),
            section: .running,
            bundleIdentifier: "com.apple.Notes",
            running: true
        )
        #expect(DockItemContextMenuBuilder.make(for: running).options.map(\.action) == [.revealInFinder])

        let finder = application(
            name: "Finder",
            url: URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app"),
            section: .pinned,
            bundleIdentifier: "com.apple.finder",
            running: true
        )
        let finderMenu = DockItemContextMenuBuilder.make(for: finder)
        #expect(!finderMenu.options.map(\.action).contains(.removeFromDock))
        #expect(!finderMenu.commands.map(\.action).contains(.quit))

        let shortcut = DockItem(
            identity: ApplicationIdentity(rawValue: "file:shortcut"),
            bundleIdentifier: nil,
            applicationURL: URL(fileURLWithPath: "/tmp/note.pdf"),
            displayName: "note.pdf",
            section: .files,
            kind: .fileShortcut(id: UUID(), isDirectory: false, isAvailable: true),
            isRunning: false,
            isActive: false,
            isHidden: false,
            transientState: .normal
        )
        let shortcutMenu = DockItemContextMenuBuilder.make(for: shortcut)
        #expect(shortcutMenu.commands.map(\.action).contains(.removeShortcut))
        #expect(!shortcutMenu.options.map(\.action).contains(.removeFromDock))
        #expect(!shortcutMenu.commands.map(\.action).contains(.removeFromDock))
    }

    @Test func removeFromDockIsLocalizedInEnglishAndChinese() throws {
        let repo = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let data = try Data(contentsOf: repo.appendingPathComponent("EchoDock/Resources/Localizable.xcstrings"))
        let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try #require(root["strings"] as? [String: [String: Any]])
        func value(_ key: String, _ language: String) throws -> String {
            let entry = try #require(strings[key])
            let localizations = try #require(entry["localizations"] as? [String: [String: Any]])
            let unit = try #require(localizations[language]?["stringUnit"] as? [String: String])
            return try #require(unit["value"])
        }
        let english = try value("dock.menu.removeFromDock", "en")
        let chinese = try value("dock.menu.removeFromDock", "zh-Hans")
        let englishError = try value("dock.error.unableRemoveFromDock", "en")
        let chineseError = try value("dock.error.unableRemoveFromDock", "zh-Hans")
        #expect(english == "Remove from Dock")
        #expect(chinese == "从程序坞中移除")
        #expect(!englishError.isEmpty)
        #expect(!chineseError.isEmpty)
    }

    private func application(
        name: String,
        url: URL,
        section: DockItemSection,
        bundleIdentifier: String? = nil,
        preferenceURL: URL? = nil,
        guid: Int64? = nil,
        running: Bool = false
    ) -> DockItem {
        var item = DockItem(
            identity: ApplicationIdentity(bundleIdentifier: bundleIdentifier, applicationURL: url),
            bundleIdentifier: bundleIdentifier,
            applicationURL: url,
            displayName: name,
            section: section,
            isRunning: running,
            isActive: false,
            isHidden: false,
            transientState: .normal
        )
        item.dockPreferenceFileURL = preferenceURL
        item.persistentGUID = guid
        return item
    }

    private func entry(
        _ id: String,
        _ title: String,
        url: URL,
        running: Bool = false,
        bundleIdentifier: String? = nil
    ) -> NativeDockEntry {
        NativeDockEntry(
            id: id,
            title: title,
            subrole: "AXApplicationDockItem",
            url: url,
            badge: nil,
            running: running,
            frame: CGRect(x: 0, y: 0, width: 48, height: 48),
            bundleIdentifier: bundleIdentifier
        )
    }

    private func dockRow(guid: Int, bundle: String, url: String, label: String, marker: String) -> [String: Any] {
        [
            "GUID": NSNumber(value: guid),
            "marker": marker,
            "tile-type": "file-tile",
            "tile-data": [
                "bundle-identifier": bundle,
                "file-label": label,
                "file-data": [
                    "_CFURLString": url,
                    "_CFURLStringType": 15
                ] as [String: Any]
            ] as [String: Any]
        ]
    }

    private func signature(_ rows: [[String: Any]]) -> [String] {
        rows.map { row in
            let guid = (row["GUID"] as? NSNumber)?.stringValue ?? ""
            let marker = row["marker"] as? String ?? ""
            let tile = row["tile-data"] as? [String: Any]
            let bundle = tile?["bundle-identifier"] as? String ?? ""
            let label = tile?["file-label"] as? String ?? ""
            let file = ((tile?["file-data"] as? [String: Any])?["_CFURLString"] as? String) ?? ""
            return [marker, guid, bundle, label, file].joined(separator: "|")
        }
    }
}
