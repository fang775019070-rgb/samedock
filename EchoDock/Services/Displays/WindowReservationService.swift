import AppKit
import ApplicationServices
import os

enum WindowReservationConfiguration {
    /// A forced-visible companion still needs its bottom gap. Leftover
    /// `autoHide` must not turn reservation off in that mode. When the mode
    /// is off, auto-hide keeps the existing behavior and disables reservation.
    static func isActive(
        reserveSpace: Bool,
        dockEnabled: Bool,
        autoHide: Bool,
        companionStaysVisible: Bool
    ) -> Bool {
        guard reserveSpace, dockEnabled else { return false }
        if companionStaysVisible { return true }
        return !autoHide
    }
}

struct WindowReservationInput: Equatable {
    var revision: UInt64 = 0
    var isConfigured = false
    var geometries: [WindowReservationDisplayGeometry] = []
    var allDisplayFrames: [CGRect] = []
    var snapRegions: [WindowEdgeSnapRegion] = []
}

/// A value snapshot is the only shared state between AppKit and the AX thread.
final class WindowReservationContext {
    private let lock = NSLock()
    private var value = WindowReservationInput()

    var current: WindowReservationInput {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func update(_ next: WindowReservationInput) {
        lock.lock()
        defer { lock.unlock() }
        var next = next
        next.revision = value.revision
        guard next != value else { return }
        next.revision &+= 1
        value = next
    }
}

@MainActor
final class WindowReservationService {
    typealias DisplayEnabledProvider = (DisplayIdentity) -> Bool
    typealias ReservationHeightProvider = (DisplayDescriptor) -> CGFloat
    typealias SnapRegionsProvider = () -> [WindowEdgeSnapRegion]

    private let topologyProvider: DisplayTopologyProvider
    private let workspace: NSWorkspace
    private let permissionService: AccessibilityPermissionService
    private let currentProcessIdentifier: pid_t
    private let isReservationEnabled: () -> Bool
    private let isDockEnabled: () -> Bool
    private let isAutoHide: () -> Bool
    private let companionStaysVisible: () -> Bool
    private let isDisplayEnabled: DisplayEnabledProvider
    private let reservationHeightProvider: ReservationHeightProvider
    private let snapRegionsProvider: SnapRegionsProvider
    private let dockPositionProvider: () -> DockPosition
    private static let reservationLog = Logger(subsystem: "app.docklune.mac", category: "window-reservation")
    private let context = WindowReservationContext()
    private var lastGeometrySummary = ""
    private var worker: WindowReservationWorker?
    private var executor: AccessibilityRunLoop?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []

    convenience init(
        preferences: PreferencesStore,
        topologyProvider: DisplayTopologyProvider = DisplayTopologyProvider(),
        workspace: NSWorkspace = .shared,
        permissionService: AccessibilityPermissionService = AccessibilityPermissionService(),
        snapRegionsProvider: @escaping SnapRegionsProvider = { [] }
    ) {
        self.init(
            topologyProvider: topologyProvider,
            workspace: workspace,
            permissionService: permissionService,
            isReservationEnabled: { preferences.reserveSpaceForWindows },
            isDockEnabled: { preferences.isEnabled },
            isAutoHide: { preferences.autoHide },
            companionStaysVisible: { preferences.showCompanionOnNativeDockScreen },
            isDisplayEnabled: { preferences.isDisplayEnabled($0) },
            reservationHeightProvider: {
                _ in WindowReservationMetrics.reservedHeight(iconSize: preferences.iconSize)
            },
            snapRegionsProvider: snapRegionsProvider,
            dockPositionProvider: { preferences.dockPosition }
        )
    }

    init(
        topologyProvider: DisplayTopologyProvider = DisplayTopologyProvider(),
        workspace: NSWorkspace = .shared,
        permissionService: AccessibilityPermissionService = AccessibilityPermissionService(),
        currentProcessIdentifier: pid_t = ProcessInfo.processInfo.processIdentifier,
        isReservationEnabled: @escaping () -> Bool,
        isDockEnabled: @escaping () -> Bool,
        isAutoHide: @escaping () -> Bool,
        companionStaysVisible: @escaping () -> Bool = { false },
        isDisplayEnabled: @escaping DisplayEnabledProvider,
        reservationHeightProvider: @escaping ReservationHeightProvider,
        snapRegionsProvider: @escaping SnapRegionsProvider = { [] },
        dockPositionProvider: @escaping () -> DockPosition = { .bottom }
    ) {
        self.topologyProvider = topologyProvider
        self.workspace = workspace
        self.permissionService = permissionService
        self.currentProcessIdentifier = currentProcessIdentifier
        self.isReservationEnabled = isReservationEnabled
        self.isDockEnabled = isDockEnabled
        self.isAutoHide = isAutoHide
        self.companionStaysVisible = companionStaysVisible
        self.isDisplayEnabled = isDisplayEnabled
        self.reservationHeightProvider = reservationHeightProvider
        self.snapRegionsProvider = snapRegionsProvider
        self.dockPositionProvider = dockPositionProvider
    }

    func start() {
        guard worker == nil else { return }
        refreshInput()
        let executor = AccessibilityRunLoop()
        let worker = WindowReservationWorker(context: context, executor: executor, workspace: workspace,
                                             permissionService: permissionService, currentProcessIdentifier: currentProcessIdentifier)
        self.executor = executor
        self.worker = worker
        let center = NotificationCenter.default
        for name in [Notification.Name.echoDockPreferencesDidChange, .echoDockDisplayAssignmentsDidChange,
                     .echoDockDisplayTopologyDidChange, .echoDockWindowSnapRegionsDidChange,
                     NSApplication.didChangeScreenParametersNotification] {
            observe(center: center, name: name)
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification,
                     NSWorkspace.screensDidWakeNotification, NSWorkspace.didActivateApplicationNotification] {
            observe(center: workspace.notificationCenter, name: name)
        }
        executor.perform { worker.start() }
    }

    func stop(completion: (() -> Void)? = nil) {
        observers.forEach { $0.0.removeObserver($0.1) }
        observers.removeAll()
        guard let worker, let executor else {
            if let completion { ApplicationTerminationDelivery.schedule(completion) }
            return
        }
        self.worker = nil
        self.executor = nil
        var disabled = context.current
        disabled.isConfigured = false
        context.update(disabled)
        executor.finish {
            worker.stop()
            if let completion { ApplicationTerminationDelivery.schedule(completion) }
        }
    }

    func reconcile(refreshAllWindows: Bool = false) {
        refreshInput()
        guard let worker else { return }
        executor?.perform { worker.reconcile(refreshAllWindows: refreshAllWindows) }
    }

    private func observe(center: NotificationCenter, name: Notification.Name) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.reconcile() }
        }
        observers.append((center, token))
    }

    private func refreshInput() {
        let displays = topologyProvider.currentDisplays()
        let snapRegions = snapRegionsProvider()
        context.update(WindowReservationInput(
            isConfigured: WindowReservationConfiguration.isActive(
                reserveSpace: isReservationEnabled(),
                dockEnabled: isDockEnabled(),
                autoHide: isAutoHide(),
                companionStaysVisible: companionStaysVisible()
            ),
            geometries: currentDisplayGeometries(visibleRegions: snapRegions),
            allDisplayFrames: displays.filter { !$0.isMirrorSecondary }.map { CGDisplayBounds($0.displayID) },
            snapRegions: snapRegions
        ))
    }

    private func currentDisplayGeometries(visibleRegions: [WindowEdgeSnapRegion]) -> [WindowReservationDisplayGeometry] {
        var notes: [String] = []
        let geometries = topologyProvider.currentDisplays().compactMap { descriptor -> WindowReservationDisplayGeometry? in
            let id = descriptor.identity.rawValue
            if descriptor.isMirrorSecondary {
                notes.append("\(id):mirror")
                return nil
            }
            guard isDisplayEnabled(descriptor.identity) else {
                notes.append("\(id):disabled")
                return nil
            }
            guard let screen = screen(displayID: descriptor.displayID) else {
                notes.append("\(id):no-screen")
                return nil
            }

            let accessibilityDisplayFrame = CGDisplayBounds(descriptor.displayID)
            let visibleFrame = accessibilityVisibleFrame(
                screen.visibleFrame,
                cocoaDisplayFrame: descriptor.frame,
                accessibilityDisplayFrame: accessibilityDisplayFrame
            )
            let position = dockPositionProvider()
            let baseHeight = reservationHeightProvider(descriptor)
                + (position == .top ? max(screen.safeAreaInsets.top, screen.frame.maxY - screen.visibleFrame.maxY) : 0)
            let geometry = WindowReservationDisplayGeometry(
                identity: descriptor.identity,
                frame: accessibilityDisplayFrame,
                visibleFrame: visibleFrame,
                reservedHeight: CompanionEdgeClearance.reservationHeight(
                    baseHeight,
                    frame: descriptor.frame,
                    visibleFrame: screen.visibleFrame,
                    position: position
                ),
                position: position
            )
            // A display is reserved only when a visible companion published a
            // region inside it. The native Dock screen is included once that
            // companion is showing; it is not dropped here.
            guard let reserved = WindowReservationGeometryPolicy.visibleCompanionGeometry(
                geometry, regions: visibleRegions) else {
                notes.append("\(id):no-companion")
                return nil
            }
            notes.append("\(id):included:h=\(Int(reserved.reservedHeight.rounded()))")
            return reserved
        }
        let summary = notes.isEmpty ? "none" : notes.joined(separator: " ")
        if summary != lastGeometrySummary {
            lastGeometrySummary = summary
            Self.reservationLog.info("reservation geometries \(summary, privacy: .public)")
        }
        return geometries
    }

    private func screen(displayID: CGDirectDisplayID) -> NSScreen? {
        NSScreen.screens.first { screen in
            guard let number = screen.deviceDescription[
                NSDeviceDescriptionKey("NSScreenNumber")
            ] as? NSNumber else {
                return false
            }
            return CGDirectDisplayID(number.uint32Value) == displayID
        }
    }

    private func accessibilityVisibleFrame(
        _ cocoaVisibleFrame: CGRect,
        cocoaDisplayFrame: CGRect,
        accessibilityDisplayFrame: CGRect
    ) -> CGRect {
        let leftInset = max(0, cocoaVisibleFrame.minX - cocoaDisplayFrame.minX)
        let rightInset = max(0, cocoaDisplayFrame.maxX - cocoaVisibleFrame.maxX)
        let topInset = max(0, cocoaDisplayFrame.maxY - cocoaVisibleFrame.maxY)
        let bottomInset = max(0, cocoaVisibleFrame.minY - cocoaDisplayFrame.minY)
        return CGRect(
            x: accessibilityDisplayFrame.minX + leftInset,
            y: accessibilityDisplayFrame.minY + topInset,
            width: max(0, accessibilityDisplayFrame.width - leftInset - rightInset),
            height: max(0, accessibilityDisplayFrame.height - topInset - bottomInset)
        )
    }

}
