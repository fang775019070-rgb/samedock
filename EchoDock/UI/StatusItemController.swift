import AppKit

enum StatusItemWindowTeleportMenu {
    static let titleKey = "statusItem.windowTeleport"

    static func isChecked(moveWindowsToCurrentScreen: Bool) -> Bool {
        moveWindowsToCurrentScreen
    }

    static func state(moveWindowsToCurrentScreen: Bool) -> NSControl.StateValue {
        isChecked(moveWindowsToCurrentScreen: moveWindowsToCurrentScreen) ? .on : .off
    }
}

@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {
    private let preferences: PreferencesStore
    private let onOpenSettings: () -> Void
    private let onRefresh: () -> Void
    private let fileUndoAction: FileUndoMenuAction
    private let statusItem = NSStatusBar.system.statusItem(
        withLength: max(1, NSStatusBar.system.thickness - 2)
    )
    private let menu = NSMenu()
    private var snapshot: DockSnapshot = .empty
    private var preferencesObserver: NSObjectProtocol?
    private var aboutWindowController: AboutWindowController?

    init(
        preferences: PreferencesStore,
        onOpenSettings: @escaping () -> Void,
        onRefresh: @escaping () -> Void,
        fileUndoAction: FileUndoMenuAction? = nil
    ) {
        self.preferences = preferences
        self.onOpenSettings = onOpenSettings
        self.onRefresh = onRefresh
        self.fileUndoAction = fileUndoAction ?? .unavailable
        super.init()
        configure()
        observePreferences()
    }

    deinit {
        if let preferencesObserver {
            NotificationCenter.default.removeObserver(preferencesObserver)
        }
    }

    func update(snapshot: DockSnapshot) {
        self.snapshot = snapshot
        updateStatusImage()
        rebuildMenu()
    }

    func menuWillOpen(_ menu: NSMenu) {
        rebuildMenu()
    }

    private func configure() {
        menu.autoenablesItems = false
        if let button = statusItem.button {
            button.image = statusImage()
            button.image?.isTemplate = true
            button.toolTip = "SameDock"
        }
        menu.delegate = self
        statusItem.menu = menu
        rebuildMenu()
    }

    private func observePreferences() {
        preferencesObserver = NotificationCenter.default.addObserver(
            forName: .echoDockPreferencesDidChange,
            object: preferences,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshPreferenceState()
            }
        }
    }

    private func refreshPreferenceState() {
        updateStatusImage()
        rebuildMenu()
    }

    private func rebuildMenu() {
        menu.removeAllItems()

        let teleportTitle = L10n.text(StatusItemWindowTeleportMenu.titleKey)
        let teleportItem = NSMenuItem(
            title: teleportTitle,
            action: #selector(toggleWindowTeleport),
            keyEquivalent: ""
        )
        teleportItem.target = self
        teleportItem.state = StatusItemWindowTeleportMenu.state(
            moveWindowsToCurrentScreen: preferences.moveWindowsToCurrentScreen
        )
        menu.addItem(teleportItem)
        menu.addItem(.separator())

        let enabledTitle = preferences.isEnabled
            ? L10n.text("statusItem.hideEchoDock")
            : L10n.text("statusItem.showEchoDock")
        let enabledItem = NSMenuItem(title: enabledTitle, action: #selector(toggleEnabled), keyEquivalent: "")
        enabledItem.target = self
        enabledItem.image = NSImage(
            systemSymbolName: preferences.isEnabled ? "eye.slash.fill" : "eye.fill",
            accessibilityDescription: enabledTitle
        )
        menu.addItem(enabledItem)

        let statusItem = NSMenuItem(title: syncStatusTitle, action: nil, keyEquivalent: "")
        statusItem.isEnabled = false
        statusItem.image = NSImage(
            systemSymbolName: syncStatusSymbol,
            accessibilityDescription: syncStatusTitle
        )
        menu.addItem(statusItem)

        menu.addItem(.separator())

        menu.addItem(fileUndoAction.makeMenuItem(target: self, action: #selector(undoFileOperation)))

        let refreshTitle = L10n.text("statusItem.refresh")
        let refreshItem = NSMenuItem(title: refreshTitle, action: #selector(refresh), keyEquivalent: "r")
        refreshItem.keyEquivalentModifierMask = [.command]
        refreshItem.target = self
        refreshItem.image = NSImage(
            systemSymbolName: "arrow.clockwise",
            accessibilityDescription: refreshTitle
        )
        menu.addItem(refreshItem)

        let thumbnailItem = NSMenuItem(title: L10n.text("privacy.menu"), action: #selector(enableWindowThumbnails), keyEquivalent: "")
        thumbnailItem.target = self
        menu.addItem(thumbnailItem)

        let settingsTitle = L10n.text("statusItem.settings")
        let settingsItem = NSMenuItem(
            title: settingsTitle,
            action: #selector(openSettings),
            keyEquivalent: ","
        )
        settingsItem.keyEquivalentModifierMask = [.command]
        settingsItem.target = self
        settingsItem.image = NSImage(
            systemSymbolName: "gearshape",
            accessibilityDescription: settingsTitle
        )
        menu.addItem(settingsItem)

        menu.addItem(.separator())

        let aboutItem = NSMenuItem(
            title: L10n.text("statusItem.about"),
            action: #selector(showAbout),
            keyEquivalent: ""
        )
        aboutItem.target = self
        menu.addItem(aboutItem)

        let quitItem = NSMenuItem(
            title: L10n.text("statusItem.quit"),
            action: #selector(quit),
            keyEquivalent: "q"
        )
        quitItem.keyEquivalentModifierMask = [.command]
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func enableWindowThumbnails() {
        NotificationCenter.default.post(name: .echoDockOpenPrivacyRequest, object: nil)
    }

    private var syncStatusTitle: String {
        switch snapshot.syncStatus {
        case .normal:
            let applicationCount = snapshot.items.filter { $0.kind.isApplication }.count
            return L10n.format("statusItem.syncCount", applicationCount)
        case .cached:
            return L10n.text("statusItem.cachedApps")
        case let .unavailable(message):
            return message
        }
    }

    private var syncStatusSymbol: String {
        switch snapshot.syncStatus {
        case .normal:
            return "checkmark.circle"
        case .cached:
            return "clock.arrow.circlepath"
        case .unavailable:
            return "exclamationmark.triangle"
        }
    }

    private func statusImage() -> NSImage? {
        NSImage(
            systemSymbolName: "dock.rectangle",
            accessibilityDescription: "SameDock"
        ) ?? NSImage(
            systemSymbolName: "rectangle.3.group",
            accessibilityDescription: "SameDock"
        )
    }

    private func updateStatusImage() {
        guard let button = statusItem.button else { return }
        let image = statusImage()
        image?.isTemplate = true
        button.image = image
        button.alphaValue = preferences.isEnabled ? 1 : 0.5
    }

    @objc private func toggleWindowTeleport() {
        TeleportSetup.setEnabled(!preferences.moveWindowsToCurrentScreen, store: preferences)
        refreshPreferenceState()
    }

    @objc private func toggleEnabled() {
        preferences.isEnabled.toggle()
        refreshPreferenceState()
    }

    @objc private func refresh() {
        onRefresh()
    }

    @objc private func undoFileOperation() {
        fileUndoAction.perform()
    }

    @objc private func openSettings() {
        onOpenSettings()
    }

    @objc private func showAbout() {
        showAboutWindow()
    }

    func showAboutWindow() {
        NSApp.activate(ignoringOtherApps: true)
        if aboutWindowController == nil {
            aboutWindowController = AboutWindowController()
        }
        aboutWindowController?.present()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}

@MainActor
final class TeleportSetup: NSObject {
    static func apply(store: PreferencesStore, screens: [DisplayDescriptor],
                      confirmed: Bool, autoHide: Bool) -> Bool {
        guard confirmed else { return false }
        if let panel = screens.first(where: { $0.isBuiltIn && !$0.isMirrorSecondary }) {
            guard autoHide else { return false }
            store.registerDisplays(screens)
            store.showCompanionOnNativeDockScreen = true
            store.setDisplayEnabled(true, identity: panel.identity)
        }
        store.moveWindowsToCurrentScreen = true
        return true
    }

    static func setEnabled(_ enabled: Bool, store: PreferencesStore) {
        guard enabled else { store.moveWindowsToCurrentScreen = false; return }
        let topology = DisplayTopologyProvider()
        let screens = topology.currentDisplays()
        guard screens.contains(where: { $0.isBuiltIn && !$0.isMirrorSecondary }) else {
            store.moveWindowsToCurrentScreen = true
            return
        }
        let helper = TeleportSetup()
        let alert = NSAlert()
        alert.messageText = L10n.text("statusItem.windowTeleport")
        let detail = L10n.text("teleport.setup")
        alert.informativeText = detail
        let button = NSButton(title: L10n.text("settings.displays.openDesktopDockSettings"),
                              target: helper, action: #selector(openSettings))
        button.sizeToFit()
        alert.accessoryView = button
        alert.addButton(withTitle: L10n.text("teleport.confirm"))
        alert.addButton(withTitle: L10n.text("common.cancel"))
        NSApp.activate(ignoringOtherApps: true)
        withExtendedLifetime(helper) {
            while alert.runModal() == .alertFirstButtonReturn {
                let domain = "com.apple.dock" as CFString
                CFPreferencesSynchronize(domain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
                let hidden = CFPreferencesCopyValue("autohide" as CFString, domain,
                    kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? Bool ?? false
                if apply(store: store, screens: topology.currentDisplays(), confirmed: true, autoHide: hidden) { break }
                alert.informativeText = L10n.text("teleport.retry") + "\n\n" + detail
            }
        }
    }

    @objc private func openSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Desktop-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }
}
