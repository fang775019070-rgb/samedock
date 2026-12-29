import AppKit
import ApplicationServices
import CoreGraphics
import os

private func windowReservationObserverCallback(
    _ observer: AXObserver,
    _ element: AXUIElement,
    _ notification: CFString,
    _ refcon: UnsafeMutableRawPointer?
) {
    guard let refcon else { return }
    let service = Unmanaged<WindowReservationWorker>
        .fromOpaque(refcon)
        .takeUnretainedValue()
    let notificationName = notification as String
    service.enqueueAccessibilityNotification(observer: observer, element: element, name: notificationName)
}

private enum WindowReservationEvaluationReason: Hashable {
    case passiveRefresh
    case moved
    case resized
    /// A reservation write did not clear the Dock, or the app put the overlap back.
    case reservationRetry
    /// A visible-frame zoom that still overlaps after the short retries.
    case reservationFollowUp
}

private let reservationLog = Logger(subsystem: "app.docklune.mac", category: "window-reservation")

private struct PendingClearance {
    let element: AXUIElement
    let processIdentifier: pid_t
    var followUpAttempts: Int
}

private extension Set where Element == WindowReservationEvaluationReason {
    var edgeSnapInteraction: WindowEdgeSnapInteraction? {
        if contains(.resized) { return .resize }
        if contains(.moved) { return .move }
        return nil
    }
}

final class WindowReservationWorker {
    private let context: WindowReservationContext
    private let executor: AccessibilityRunLoop
    private var input: WindowReservationInput
    private var budget = AccessibilityOperationBudget()

    private static let messagingTimeout: Float = 0.2
    private static let evaluationDelay: TimeInterval = 0.05
    private static let mutationSuppressionDuration: TimeInterval = 0.8
    private static let startupRefreshDelay: TimeInterval = 1.0
    private static let workspaceRecoveryDelays: [TimeInterval] = [1.0, 3.0, 6.0]
    private static let workspaceRecoveryRetryDelay: TimeInterval = 10.0
    private static let displayRefreshDelay: TimeInterval = 0.25

    private let workspace: NSWorkspace
    private let permissionService: AccessibilityPermissionService
    private let currentProcessIdentifier: pid_t

    private var workspaceObservers: [NSObjectProtocol] = []
    private var applicationObservers: [NSObjectProtocol] = []
    private var observedApplications: [pid_t: ObservedApplication] = [:]
    private var managedWindows: [ManagedWindow] = []
    private var pendingEvaluations: [PendingEvaluation] = []
    private var mutationSuppressions: [MutationSuppression] = []
    /// Windows not yet evaluated since they were created, first seen, or swept
    /// when reservation started; each gets one clearance check.
    private var firstEvaluationWindows: [AXUIElement] = []
    /// Last time a frame change of the window was seen with a mouse button down.
    private var userInteractions: [(element: AXUIElement, at: Date)] = []
    /// Windows the user last moved or resized themselves; not swept again.
    private var userPlacedWindows: [AXUIElement] = []
    private var clearanceAdjustments: [(element: AXUIElement, at: Date)] = []
    /// Retries already scheduled after a reservation write failed or was undone.
    private var failedReservationAttempts: [(element: AXUIElement, count: Int)] = []
    /// Visible-frame zooms that still overlap after the short retry burst.
    private var pendingClearances: [PendingClearance] = []
    private var displayGeometries: [WindowReservationDisplayGeometry] = []
    private var lifecycleGeneration: UInt64 = 0
    private var evaluationRevision: UInt64 = 0
    private var startupRefreshWorkItem: DispatchWorkItem?
    private var workspaceRecoveryWorkItems: [DispatchWorkItem] = []
    private var workspaceRecoveryRevision: UInt64 = 0
    private var isWorkspaceRecoveryScheduled = false
    private var displayRefreshWorkItem: DispatchWorkItem?
    private var isStarted = false

    init(context: WindowReservationContext, executor: AccessibilityRunLoop, workspace: NSWorkspace,
         permissionService: AccessibilityPermissionService, currentProcessIdentifier: pid_t) {
        self.context = context
        self.executor = executor
        self.workspace = workspace
        self.permissionService = permissionService
        self.currentProcessIdentifier = currentProcessIdentifier
        input = context.current
    }

    private func beginOperation(duration: TimeInterval) {
        input = context.current
        let revision = input.revision
        let context = context
        budget.begin(duration: duration, isCurrent: { context.current.revision == revision })
    }

    func start() {
        guard !isStarted else { return }
        isStarted = true
        lifecycleGeneration &+= 1
        observeWorkspace()
        observeApplicationState()
        reconcile(refreshAllWindows: true)
        scheduleStartupRefresh()
    }

    func stop() {
        guard isStarted else { return }
        lifecycleGeneration &+= 1
        startupRefreshWorkItem?.cancel()
        startupRefreshWorkItem = nil
        cancelWorkspaceRecovery()
        displayRefreshWorkItem?.cancel()
        displayRefreshWorkItem = nil
        pendingEvaluations.removeAll()
        beginOperation(duration: 3)
        restoreManagedWindows()
        removeAllAccessibilityObservers()

        let workspaceCenter = workspace.notificationCenter
        workspaceObservers.forEach(workspaceCenter.removeObserver)
        workspaceObservers.removeAll()
        applicationObservers.forEach(NotificationCenter.default.removeObserver)
        applicationObservers.removeAll()
        mutationSuppressions.removeAll()
        firstEvaluationWindows.removeAll()
        userInteractions.removeAll()
        userPlacedWindows.removeAll()
        clearanceAdjustments.removeAll()
        failedReservationAttempts.removeAll()
        pendingClearances.removeAll()
        displayGeometries.removeAll()
        isStarted = false
    }

    private func scheduleStartupRefresh() {
        startupRefreshWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, self.isStarted else { return }
            // Retry once after login services and AX window lists have settled.
            // Later applications and windows are covered by workspace/AX events.
            self.reconcile(refreshAllWindows: true)
        }
        startupRefreshWorkItem = workItem
        executor.asyncAfter(
            deadline: .now() + Self.startupRefreshDelay,
            execute: workItem
        )
    }

    /// Re-evaluates preference, display and running-application state. This is
    /// also the integration point for callers that already coalesce topology changes.
    func reconcile(refreshAllWindows: Bool = false) {
        guard isStarted else { return }
        beginOperation(duration: 2)
        let shouldBeActive = reservationShouldBeActive
        let nextDisplayGeometries = shouldBeActive
            ? currentDisplayGeometries()
            : []
        if !refreshAllWindows {
            if shouldBeActive,
               !nextDisplayGeometries.isEmpty,
               nextDisplayGeometries == displayGeometries {
                return
            }
            if !shouldBeActive,
               displayGeometries.isEmpty,
               managedWindows.isEmpty,
               observedApplications.isEmpty {
                return
            }
            if shouldBeActive,
               nextDisplayGeometries.isEmpty,
               displayGeometries.isEmpty,
               managedWindows.isEmpty,
               observedApplications.isEmpty {
                return
            }
        }

        lifecycleGeneration &+= 1
        pendingEvaluations.removeAll()

        guard shouldBeActive else {
            if isWorkspaceRecoveryScheduled, reservationIsConfigured {
                return
            }
            restoreManagedWindows()
            removeUnusedAccessibilityObservers()
            displayGeometries.removeAll()
            return
        }

        let previousDisplayGeometries = displayGeometries
        guard !nextDisplayGeometries.isEmpty else {
            if isWorkspaceRecoveryScheduled {
                return
            }
            reservationLog.info("reservation geometries empty")
            restoreManagedWindows()
            removeAllAccessibilityObservers()
            displayGeometries.removeAll()
            return
        }

        let gainedDisplay = !Set(nextDisplayGeometries.map(\.identity))
            .subtracting(previousDisplayGeometries.map(\.identity))
            .isEmpty
        let shouldRefreshApplications = refreshAllWindows
            || previousDisplayGeometries.isEmpty
            || gainedDisplay
        if previousDisplayGeometries != nextDisplayGeometries {
            logReservationGeometries(nextDisplayGeometries)
        }
        displayGeometries = nextDisplayGeometries
        if previousDisplayGeometries != nextDisplayGeometries {
            reconcileManagedWindows()
        }
        guard shouldRefreshApplications else { return }

        let sweepNewReservation = previousDisplayGeometries.isEmpty || gainedDisplay
        let applications = workspace.runningApplications.filter(isEligibleApplication)
        let runningProcessIdentifiers = Set(applications.map(\.processIdentifier))
        for processIdentifier in observedApplications.keys
            where !runningProcessIdentifiers.contains(processIdentifier) {
            removeAccessibilityObserver(processIdentifier: processIdentifier)
            if !isWorkspaceRecoveryScheduled {
                managedWindows.removeAll { $0.processIdentifier == processIdentifier }
            }
        }
        applications.forEach(ensureAccessibilityObserver)
        // When reservation starts, or a screen begins reserving, sweep existing windows once.
        applications.forEach { refreshWindows(processIdentifier: $0.processIdentifier, sweep: sweepNewReservation) }
    }

    fileprivate func enqueueAccessibilityNotification(observer: AXObserver, element: AXUIElement, name: String) {
        executor.perform { [weak self] in
            self?.receiveAccessibilityNotification(observer: observer, element: element, name: name)
        }
    }

    private func receiveAccessibilityNotification(
        observer: AXObserver,
        element: AXUIElement,
        name: String
    ) {
        guard isStarted else { return }
        beginOperation(duration: 0.6)
        var processIdentifier: pid_t = 0
        guard AXUIElementGetPid(element, &processIdentifier) == .success,
              processIdentifier != currentProcessIdentifier,
              let currentObservation = observedApplications[processIdentifier],
              CFEqual(currentObservation.observer, observer) else {
            return
        }

        switch name {
        case kAXWindowCreatedNotification,
             kAXFocusedWindowChangedNotification:
            refreshWindows(processIdentifier: processIdentifier)
        case kAXMovedNotification:
            guard let frame = accessibilityFrame(of: element),
                  !consumeSuppressedMutation(for: element, currentFrame: frame) else {
                return
            }
            recordUserInteractionIfMouseIsDown(element)
            scheduleEvaluation(
                of: element,
                processIdentifier: processIdentifier,
                reason: .moved
            )
        case kAXResizedNotification:
            guard let frame = accessibilityFrame(of: element),
                  !consumeSuppressedMutation(for: element, currentFrame: frame) else {
                return
            }
            recordUserInteractionIfMouseIsDown(element)
            scheduleEvaluation(
                of: element,
                processIdentifier: processIdentifier,
                reason: .resized
            )
        case kAXWindowMiniaturizedNotification,
             kAXWindowDeminiaturizedNotification:
            guard let frame = accessibilityFrame(of: element),
                  !consumeSuppressedMutation(for: element, currentFrame: frame) else {
                return
            }
            scheduleEvaluation(of: element, processIdentifier: processIdentifier)
        case kAXUIElementDestroyedNotification:
            removeTrackedWindow(element, processIdentifier: processIdentifier)
        default:
            break
        }
    }

    private var reservationShouldBeActive: Bool {
        reservationIsConfigured
            && permissionService.isGranted
    }

    private var reservationIsConfigured: Bool {
        input.isConfigured
    }

    private func observeWorkspace() {
        let center = workspace.notificationCenter
        workspaceObservers = [
            center.addObserver(
                forName: NSWorkspace.didLaunchApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                self?.executor.perform { [weak self] in
                    self?.handleApplicationLaunch(notification)
                }
            },
            center.addObserver(
                forName: NSWorkspace.didTerminateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                self?.executor.perform { [weak self] in
                    self?.handleApplicationTermination(notification)
                }
            },
            center.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                self?.executor.perform { [weak self] in
                    self?.handleApplicationActivation(notification)
                }
            },
            center.addObserver(
                forName: NSWorkspace.didWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.executor.perform { [weak self] in
                    self?.scheduleWorkspaceRecovery()
                }
            },
            center.addObserver(
                forName: NSWorkspace.screensDidWakeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.executor.perform { [weak self] in
                    self?.scheduleWorkspaceRecovery()
                }
            },
            center.addObserver(
                forName: NSWorkspace.sessionDidBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.executor.perform { [weak self] in
                    self?.scheduleWorkspaceRecovery()
                }
            },
            center.addObserver(
                forName: NSWorkspace.activeSpaceDidChangeNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.executor.perform { [weak self] in
                    self?.scheduleDisplayRefresh()
                }
            }
        ]
    }

    private func scheduleWorkspaceRecovery() {
        guard isStarted else { return }
        cancelWorkspaceRecovery()
        startupRefreshWorkItem?.cancel()
        startupRefreshWorkItem = nil
        displayRefreshWorkItem?.cancel()
        displayRefreshWorkItem = nil

        workspaceRecoveryRevision &+= 1
        let revision = workspaceRecoveryRevision
        isWorkspaceRecoveryScheduled = true

        lifecycleGeneration &+= 1
        pendingEvaluations.removeAll()
        mutationSuppressions.removeAll()
        removeAllAccessibilityObservers()

        for (index, delay) in Self.workspaceRecoveryDelays.enumerated() {
            let isFinalRefresh = index == Self.workspaceRecoveryDelays.count - 1
            let workItem = DispatchWorkItem { [weak self] in
                guard let self,
                      self.isStarted,
                      self.workspaceRecoveryRevision == revision else {
                    return
                }
                let recovered = self.rearmAccessibilityObserversAfterWorkspaceResume()
                if isFinalRefresh {
                    self.workspaceRecoveryWorkItems.removeAll()
                    if recovered {
                        self.isWorkspaceRecoveryScheduled = false
                    } else {
                        self.scheduleWorkspaceRecoveryRetry(revision: revision)
                    }
                }
            }
            workspaceRecoveryWorkItems.append(workItem)
            executor.asyncAfter(
                deadline: .now() + delay,
                execute: workItem
            )
        }
    }

    private func rearmAccessibilityObserversAfterWorkspaceResume() -> Bool {
        beginOperation(duration: 2)
        lifecycleGeneration &+= 1
        pendingEvaluations.removeAll()
        mutationSuppressions.removeAll()
        removeAllAccessibilityObservers()

        guard reservationIsConfigured else {
            reconcile(refreshAllWindows: true)
            return true
        }
        guard permissionService.isGranted,
              !currentDisplayGeometries().isEmpty else {
            return false
        }

        reconcile(refreshAllWindows: true)
        let applications = workspace.runningApplications.filter(isEligibleApplication)
        let expectedProcessIdentifiers = Set(applications.map(\.processIdentifier))
        let observedProcessIdentifiers = Set(observedApplications.keys)
        return !displayGeometries.isEmpty
            && expectedProcessIdentifiers.isSubset(of: observedProcessIdentifiers)
    }

    private func scheduleWorkspaceRecoveryRetry(revision: UInt64) {
        guard isStarted,
              isWorkspaceRecoveryScheduled,
              workspaceRecoveryRevision == revision else {
            return
        }

        let workItem = DispatchWorkItem { [weak self] in
            guard let self,
                  self.isStarted,
                  self.isWorkspaceRecoveryScheduled,
                  self.workspaceRecoveryRevision == revision else {
                return
            }
            self.workspaceRecoveryWorkItems.removeAll()
            if self.rearmAccessibilityObserversAfterWorkspaceResume() {
                self.isWorkspaceRecoveryScheduled = false
            } else {
                self.scheduleWorkspaceRecoveryRetry(revision: revision)
            }
        }
        workspaceRecoveryWorkItems = [workItem]
        executor.asyncAfter(
            deadline: .now() + Self.workspaceRecoveryRetryDelay,
            execute: workItem
        )
    }

    private func cancelWorkspaceRecovery() {
        workspaceRecoveryRevision &+= 1
        workspaceRecoveryWorkItems.forEach { $0.cancel() }
        workspaceRecoveryWorkItems.removeAll()
        isWorkspaceRecoveryScheduled = false
    }

    private func scheduleDisplayRefresh() {
        guard isStarted, !isWorkspaceRecoveryScheduled else { return }
        displayRefreshWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self,
                  self.isStarted,
                  !self.isWorkspaceRecoveryScheduled else {
                return
            }
            self.displayRefreshWorkItem = nil
            if self.reservationShouldBeActive,
               self.currentDisplayGeometries().isEmpty {
                self.scheduleWorkspaceRecovery()
            } else {
                self.reconcile(refreshAllWindows: true)
            }
        }
        displayRefreshWorkItem = workItem
        executor.asyncAfter(
            deadline: .now() + Self.displayRefreshDelay,
            execute: workItem
        )
    }

    private func observeApplicationState() {
        let center = NotificationCenter.default
        applicationObservers = [
            center.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.executor.perform { [weak self] in self?.reconcile() }
            },
            center.addObserver(
                forName: .echoDockPreferencesDidChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.executor.perform { [weak self] in self?.reconcile() }
            },
            center.addObserver(
                forName: .echoDockDisplayAssignmentsDidChange,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.executor.perform { [weak self] in
                    self?.scheduleDisplayRefresh()
                }
            },
            center.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                self?.executor.perform { [weak self] in
                    self?.scheduleDisplayRefresh()
                }
            }
        ]
    }

    private func handleApplicationLaunch(_ notification: Notification) {
        beginOperation(duration: 0.6)
        refreshReservationActivationIfNeeded()
        guard reservationShouldBeActive,
              let application = runningApplication(from: notification),
              isEligibleApplication(application) else {
            return
        }
        ensureAccessibilityObserver(for: application)
        refreshWindows(processIdentifier: application.processIdentifier)
    }

    private func handleApplicationActivation(_ notification: Notification) {
        beginOperation(duration: 0.6)
        refreshReservationActivationIfNeeded()
        guard reservationShouldBeActive,
              let application = runningApplication(from: notification),
              isEligibleApplication(application) else {
            return
        }
        ensureAccessibilityObserver(for: application)
        refreshWindows(processIdentifier: application.processIdentifier)
        retryPendingClearances(for: application.processIdentifier)
    }

    private func refreshReservationActivationIfNeeded() {
        if reservationIsConfigured,
           permissionService.isGranted,
           displayGeometries.isEmpty {
            reconcile()
        } else if !reservationShouldBeActive, !managedWindows.isEmpty {
            reconcile()
        }
    }

    private func handleApplicationTermination(_ notification: Notification) {
        beginOperation(duration: 0.6)
        guard let application = runningApplication(from: notification) else { return }
        let processIdentifier = application.processIdentifier
        removeAccessibilityObserver(processIdentifier: processIdentifier)
        managedWindows.removeAll { $0.processIdentifier == processIdentifier }
        pendingEvaluations.removeAll { $0.processIdentifier == processIdentifier }
        pendingClearances.removeAll { $0.processIdentifier == processIdentifier }
        mutationSuppressions.removeAll {
            processIdentifierOfElement($0.element) == processIdentifier
        }
    }

    private func runningApplication(from notification: Notification) -> NSRunningApplication? {
        notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
    }

    private func isEligibleApplication(_ application: NSRunningApplication) -> Bool {
        !application.isTerminated
            && application.activationPolicy == .regular
            && application.processIdentifier != currentProcessIdentifier
    }

    private func ensureAccessibilityObserver(for application: NSRunningApplication) {
        let processIdentifier = application.processIdentifier
        guard processIdentifier != currentProcessIdentifier else {
            return
        }
        if let observation = observedApplications[processIdentifier] {
            registerApplicationNotifications(observation)
            return
        }

        let applicationElement = AXUIElementCreateApplication(processIdentifier)
        _ = AXUIElementSetMessagingTimeout(applicationElement, Self.messagingTimeout)
        var observer: AXObserver?
        guard AXObserverCreate(
            processIdentifier,
            windowReservationObserverCallback,
            &observer
        ) == .success,
        let observer else {
            return
        }

        let observation = ObservedApplication(
            processIdentifier: processIdentifier,
            applicationElement: applicationElement,
            observer: observer
        )
        CFRunLoopAddSource(
            CFRunLoopGetCurrent(),
            AXObserverGetRunLoopSource(observer),
            .commonModes
        )
        observedApplications[processIdentifier] = observation
        registerApplicationNotifications(observation)
    }

    private func registerApplicationNotifications(
        _ observation: ObservedApplication
    ) {
        [
            kAXWindowCreatedNotification as String,
            kAXFocusedWindowChangedNotification as String
        ].forEach { name in
            guard !observation.applicationNotifications.contains(name),
                  addNotification(
                    name,
                    element: observation.applicationElement,
                    observation: observation
                  ) else {
                return
            }
            observation.applicationNotifications.insert(name)
        }
    }

    private func refreshWindows(processIdentifier: pid_t, sweep: Bool = false) {
        guard let observation = observedApplications[processIdentifier] else { return }
        let windows = accessibilityElements(
            of: observation.applicationElement,
            attribute: kAXWindowsAttribute as String
        )
        for window in windows {
            registerWindowIfNeeded(window, observation: observation)
            if sweep { markForFirstEvaluation(window) }
            scheduleEvaluation(of: window, processIdentifier: processIdentifier)
        }
    }

    private func registerWindowIfNeeded(
        _ window: AXUIElement,
        observation: ObservedApplication
    ) {
        guard !observation.windows.contains(where: { elementsAreEqual($0, window) }) else {
            return
        }
        _ = AXUIElementSetMessagingTimeout(window, Self.messagingTimeout)
        let observesMovement = addNotification(
            kAXMovedNotification as String,
            element: window,
            observation: observation
        )
        let observesResize = addNotification(
            kAXResizedNotification as String,
            element: window,
            observation: observation
        )
        guard observesMovement && observesResize else { return }

        observation.windows.append(window)
        markForFirstEvaluation(window)
        [
            kAXWindowMiniaturizedNotification as String,
            kAXWindowDeminiaturizedNotification as String,
            kAXUIElementDestroyedNotification as String
        ].forEach {
            _ = addNotification($0, element: window, observation: observation)
        }
    }

    private func addNotification(
        _ name: String,
        element: AXUIElement,
        observation: ObservedApplication
    ) -> Bool {
        guard budget.canContinue, context.current.revision == input.revision else { return false }
        _ = AXUIElementSetMessagingTimeout(element, Float(max(0.001, min(0.1, budget.remaining))))
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let error = AXObserverAddNotification(
            observation.observer,
            element,
            name as CFString,
            refcon
        )
        return error == .success || error == .notificationAlreadyRegistered
    }

    private func removeAccessibilityObserver(processIdentifier: pid_t) {
        guard let observation = observedApplications.removeValue(
            forKey: processIdentifier
        ) else {
            return
        }
        CFRunLoopRemoveSource(
            CFRunLoopGetCurrent(),
            AXObserverGetRunLoopSource(observation.observer),
            .commonModes
        )
    }

    private func removeAllAccessibilityObservers() {
        Array(observedApplications.keys).forEach {
            removeAccessibilityObserver(processIdentifier: $0)
        }
    }

    private func removeUnusedAccessibilityObservers() {
        let retainedProcessIdentifiers = Set(managedWindows.map(\.processIdentifier))
        for processIdentifier in observedApplications.keys
            where !retainedProcessIdentifiers.contains(processIdentifier) {
            removeAccessibilityObserver(processIdentifier: processIdentifier)
        }
    }

    private func scheduleEvaluation(
        of window: AXUIElement,
        processIdentifier: pid_t,
        reason: WindowReservationEvaluationReason = .passiveRefresh
    ) {
        scheduleEvaluation(
            of: window,
            processIdentifier: processIdentifier,
            reason: reason,
            after: Self.evaluationDelay
        )
    }

    private func scheduleEvaluation(
        of window: AXUIElement,
        processIdentifier: pid_t,
        reason: WindowReservationEvaluationReason,
        after delay: TimeInterval
    ) {
        evaluationRevision &+= 1
        let revision = evaluationRevision
        let generation = lifecycleGeneration
        if let existing = pendingEvaluations.first(where: {
            elementsAreEqual($0.element, window)
        }) {
            existing.revision = revision
            existing.reasons.insert(reason)
        } else {
            pendingEvaluations.append(PendingEvaluation(
                element: window,
                processIdentifier: processIdentifier,
                revision: revision,
                reasons: [reason]
            ))
        }

        executor.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.finishScheduledEvaluation(
                of: window,
                processIdentifier: processIdentifier,
                revision: revision,
                generation: generation
            )
        }
    }

    private func finishScheduledEvaluation(
        of window: AXUIElement,
        processIdentifier: pid_t,
        revision: UInt64,
        generation: UInt64
    ) {
        guard isStarted,
              lifecycleGeneration == generation,
              let request = pendingEvaluations.first(where: {
                elementsAreEqual($0.element, window)
              }),
              request.revision == revision else {
            return
        }
        let mouseIsDown = Self.pressedMouseButtons != 0
        let waitsForClearance = request.reasons.contains(.reservationRetry)
            || request.reasons.contains(.reservationFollowUp)
        let retryWaitsForMouse = waitsForClearance
            && request.reasons.edgeSnapInteraction == nil
            && mouseIsDown
        if retryWaitsForMouse || WindowEdgeSnapInteractionPolicy.shouldDeferUntilMouseRelease(
            interaction: request.reasons.edgeSnapInteraction,
            pressedMouseButtons: Self.pressedMouseButtons
        ) {
            // Still dragging: a move or resize belongs to the user. A pending
            // reservation retry just waits; the click itself is not a placement.
            if !retryWaitsForMouse {
                recordUserInteractionIfMouseIsDown(window)
            }
            executor.asyncAfter(deadline: .now() + Self.evaluationDelay) { [weak self] in
                self?.finishScheduledEvaluation(
                    of: window,
                    processIdentifier: processIdentifier,
                    revision: revision,
                    generation: generation
                )
            }
            return
        }

        beginOperation(duration: 0.6)
        pendingEvaluations.removeAll { elementsAreEqual($0.element, window) }
        evaluate(
            window: window,
            processIdentifier: processIdentifier,
            reasons: request.reasons
        )
    }

    private func evaluate(
        window: AXUIElement,
        processIdentifier: pid_t,
        reasons: Set<WindowReservationEvaluationReason>
    ) {
        guard observedApplications[processIdentifier] != nil,
              let currentFrame = accessibilityFrame(of: window) else {
            return
        }
        guard !isProtectedFullScreen(window, frame: currentFrame) else {
            if overlapsReservedDock(currentFrame) {
                logReservationSkip("fullscreen", pid: processIdentifier, frame: currentFrame)
            }
            return
        }

        guard reservationShouldBeActive else {
            evaluateManagedWindowWhileInactive(window, currentFrame: currentFrame)
            return
        }

        if let index = managedWindowIndex(for: window) {
            let managed = managedWindows[index]
            if WindowReservationGeometryPolicy.framesApproximatelyEqual(
                currentFrame,
                managed.reservedFrame
            ) {
                clearPendingClearance(window)
                return
            }
            // A user-initiated move or resize takes ownership of the new frame.
            // Do not later restore the stale pre-reservation geometry.
            managedWindows.remove(at: index)
        }

        guard isOrdinaryResizableWindow(window) else {
            if overlapsReservedDock(currentFrame) {
                logReservationSkip("not-writable", pid: processIdentifier, frame: currentFrame)
            }
            return
        }
        let isFirstEvaluation = consumeFirstEvaluation(of: window)
        let frameChanged = reasons.contains(.moved) || reasons.contains(.resized)
        let isReservationRetry = reasons.contains(.reservationRetry) || reasons.contains(.reservationFollowUp)
        let now = Date()
        let lastUserInteraction = userInteractions.last { elementsAreEqual($0.element, window) }?.at
        let mouseDriven = frameChanged && WindowClearanceTriggerPolicy.isUserDriven(
            lastUserInteraction: lastUserInteraction,
            now: now
        )
        let zoomedToVisibleFrame = WindowReservationPlacementPolicy.isVisibleFrameZoom(
            currentFrame,
            displays: displayGeometries
        )
        if zoomedToVisibleFrame {
            // Activation, or Office writing the system visible frame back, is not a drag.
            userPlacedWindows.removeAll { elementsAreEqual($0, window) }
        } else if WindowReservationPlacementPolicy.shouldRecordUserPlacement(
            frameChanged: frameChanged,
            mouseDriven: mouseDriven,
            isVisibleFrameZoom: false
        ), !userPlacedWindows.contains(where: { elementsAreEqual($0, window) }) {
            userPlacedWindows.append(window)
        }
        let userPlaced = userPlacedWindows.contains { elementsAreEqual($0, window) }
        let retryBlocked = userPlaced || (mouseDriven && !zoomedToVisibleFrame)

        func rememberReservation(_ adjustment: WindowReservationAdjustment, appliedFrame: CGRect) {
            managedWindows.append(ManagedWindow(
                element: window,
                processIdentifier: processIdentifier,
                originalFrame: currentFrame,
                reservedFrame: appliedFrame,
                displayIdentity: adjustment.displayIdentity
            ))
            scheduleReservationVerification(of: window, processIdentifier: processIdentifier)
        }

        clearanceAdjustments.removeAll { now.timeIntervalSince($0.at) > WindowClearanceTriggerPolicy.burstInterval }
        let clearanceTrigger = WindowClearanceTriggerPolicy.trigger(
            isFirstEvaluation: isFirstEvaluation,
            frameChanged: frameChanged,
            lastUserInteraction: lastUserInteraction,
            isUserPlaced: userPlacedWindows.contains { elementsAreEqual($0, window) },
            recentAdjustmentCount: clearanceAdjustments.filter { elementsAreEqual($0.element, window) }.count,
            isReservationRetry: isReservationRetry,
            now: now
        )
        let appearingAdjustment = clearanceTrigger == nil ? nil : WindowReservationGeometryPolicy.appearingWindowAdjustment(
            for: currentFrame,
            displays: displayGeometries,
            regions: input.snapRegions
        )

        if let adjustment = WindowReservationGeometryPolicy.adjustment(
            for: currentFrame,
            displays: displayGeometries
        ) {
            if let appliedFrame = appliedReservationFrame(
                adjustment,
                of: window,
                processIdentifier: processIdentifier
            ) {
                rememberReservation(adjustment, appliedFrame: appliedFrame)
                return
            }
            if let adjustment = appearingAdjustment,
               let appliedFrame = appliedReservationFrame(
                adjustment,
                of: window,
                processIdentifier: processIdentifier
               ) {
                clearanceAdjustments.append((window, now))
                userPlacedWindows.removeAll { elementsAreEqual($0, window) }
                rememberReservation(adjustment, appliedFrame: appliedFrame)
                return
            }
            scheduleFailedReservationRetry(
                of: window,
                processIdentifier: processIdentifier,
                retryBlocked: retryBlocked,
                isVisibleFrameZoom: zoomedToVisibleFrame
            )
            return
        }

        if let adjustment = appearingAdjustment {
            if let appliedFrame = appliedReservationFrame(
                adjustment,
                of: window,
                processIdentifier: processIdentifier
            ) {
                clearanceAdjustments.append((window, now))
                userPlacedWindows.removeAll { elementsAreEqual($0, window) }
                rememberReservation(adjustment, appliedFrame: appliedFrame)
            } else {
                scheduleFailedReservationRetry(
                    of: window,
                    processIdentifier: processIdentifier,
                    retryBlocked: retryBlocked,
                    isVisibleFrameZoom: zoomedToVisibleFrame
                )
            }
            return
        }

        if pendingClearances.contains(where: { elementsAreEqual($0.element, window) }) {
            let reason = alreadyCleared(currentFrame) ? "already-clear" : "no-adjustment"
            logReservationSkip(reason, pid: processIdentifier, frame: currentFrame)
            clearPendingClearance(window)
        }

        guard let interaction = reasons.edgeSnapInteraction,
              let display = WindowReservationGeometryPolicy.bestDisplay(
                for: currentFrame,
                displays: displayGeometries
              ),
              !WindowReservationGeometryPolicy.isLikelyFullScreen(
                currentFrame,
                in: display
              ),
              let snapAdjustment = WindowEdgeSnapGeometryPolicy.adjustment(
                for: currentFrame,
                interaction: interaction,
                regions: input.snapRegions.filter {
                    $0.displayIdentity == display.identity
                }
              ),
              let appliedFrame = setAccessibilityFrame(
                snapAdjustment.targetFrame,
                of: window
              ),
              WindowReservationGeometryPolicy.framesApproximatelyEqual(
                appliedFrame,
                snapAdjustment.targetFrame
              ) else {
            return
        }
    }

    private func evaluateManagedWindowWhileInactive(
        _ window: AXUIElement,
        currentFrame: CGRect
    ) {
        guard let index = managedWindowIndex(for: window) else { return }
        let managed = managedWindows[index]
        if WindowReservationGeometryPolicy.framesApproximatelyEqual(
            currentFrame,
            managed.reservedFrame
        ) {
            if restore(managed) {
                managedWindows.remove(at: index)
                removeUnusedAccessibilityObservers()
            }
        } else if !isProtectedFullScreen(window, frame: currentFrame) {
            // The user changed this window after the feature was disabled.
            managedWindows.remove(at: index)
            removeUnusedAccessibilityObservers()
        }
    }

    private func reconcileManagedWindows() {
        var retained: [ManagedWindow] = []
        for managed in managedWindows {
            guard let currentFrame = accessibilityFrame(of: managed.element) else {
                if isWorkspaceRecoveryScheduled {
                    retained.append(managed)
                }
                continue
            }
            guard WindowReservationGeometryPolicy.framesApproximatelyEqual(
                currentFrame,
                managed.reservedFrame
            ) else {
                if isProtectedFullScreen(managed.element, frame: currentFrame) {
                    retained.append(managed)
                } else {
                    scheduleEvaluation(
                        of: managed.element,
                        processIdentifier: managed.processIdentifier
                    )
                }
                continue
            }

            if let adjustment = WindowReservationGeometryPolicy.adjustment(
                for: managed.originalFrame,
                displays: displayGeometries
            ) {
                if WindowReservationGeometryPolicy.framesApproximatelyEqual(
                    adjustment.targetFrame,
                    managed.reservedFrame
                ) {
                    retained.append(managed)
                    continue
                }
                if let appliedFrame = setAccessibilityFrame(
                    adjustment.targetFrame,
                    of: managed.element
                ) {
                    managed.reservedFrame = appliedFrame
                    managed.displayIdentity = adjustment.displayIdentity
                    retained.append(managed)
                }
            } else if !restore(managed) {
                retained.append(managed)
            }
        }
        managedWindows = retained
    }

    private func restoreManagedWindows() {
        guard permissionService.isGranted else { return }
        var retained: [ManagedWindow] = []
        for managed in managedWindows {
            guard let currentFrame = accessibilityFrame(of: managed.element) else {
                continue
            }
            guard WindowReservationGeometryPolicy.framesApproximatelyEqual(
                currentFrame,
                managed.reservedFrame
            ) else {
                if isProtectedFullScreen(managed.element, frame: currentFrame) {
                    retained.append(managed)
                }
                continue
            }
            if !restore(managed) {
                retained.append(managed)
            }
        }
        managedWindows = retained
    }

    private func isProtectedFullScreen(_ window: AXUIElement, frame: CGRect) -> Bool {
        WindowReservationGeometryPolicy.isProtectedFullScreen(
            nativeFullScreen: accessibilityBool(of: window, attribute: "AXFullScreen"),
            frame: frame, displayFrames: input.allDisplayFrames)
    }

    private func restore(_ managed: ManagedWindow) -> Bool {
        guard let restoredFrame = setAccessibilityFrame(
            managed.originalFrame,
            of: managed.element
        ) else {
            return false
        }
        return WindowReservationGeometryPolicy.framesApproximatelyEqual(
            restoredFrame,
            managed.originalFrame
        )
    }

    private func removeTrackedWindow(
        _ window: AXUIElement,
        processIdentifier: pid_t
    ) {
        observedApplications[processIdentifier]?.windows.removeAll {
            elementsAreEqual($0, window)
        }
        managedWindows.removeAll { elementsAreEqual($0.element, window) }
        pendingEvaluations.removeAll { elementsAreEqual($0.element, window) }
        mutationSuppressions.removeAll { elementsAreEqual($0.element, window) }
        firstEvaluationWindows.removeAll { elementsAreEqual($0, window) }
        userInteractions.removeAll { elementsAreEqual($0.element, window) }
        userPlacedWindows.removeAll { elementsAreEqual($0, window) }
        clearanceAdjustments.removeAll { elementsAreEqual($0.element, window) }
        failedReservationAttempts.removeAll { elementsAreEqual($0.element, window) }
        pendingClearances.removeAll { elementsAreEqual($0.element, window) }
    }

    private func markForFirstEvaluation(_ window: AXUIElement) {
        guard !firstEvaluationWindows.contains(where: { elementsAreEqual($0, window) }) else { return }
        firstEvaluationWindows.append(window)
    }

    private func consumeFirstEvaluation(of window: AXUIElement) -> Bool {
        guard let index = firstEvaluationWindows.firstIndex(where: { elementsAreEqual($0, window) }) else {
            return false
        }
        firstEvaluationWindows.remove(at: index)
        return true
    }

    private func recordUserInteractionIfMouseIsDown(_ window: AXUIElement) {
        guard Self.pressedMouseButtons != 0 else { return }
        let now = Date()
        userInteractions.removeAll {
            elementsAreEqual($0.element, window)
                || now.timeIntervalSince($0.at) > WindowClearanceTriggerPolicy.burstInterval
        }
        userInteractions.append((window, now))
    }

    /// Applies a reservation once. When the primary AX order leaves maxY
    /// uncleared (Office on a visible-frame zoom), try alternate orders in the
    /// same pass before counting the attempt as failed. Chrome clearing on the
    /// first write is not rewritten.
    private func appliedReservationFrame(
        _ adjustment: WindowReservationAdjustment,
        of window: AXUIElement,
        processIdentifier: pid_t
    ) -> CGRect? {
        let current = accessibilityFrame(of: window)
        var strategies = WindowReservationFrameApplyPolicy.strategiesForApply(
            current: current,
            target: adjustment.targetFrame
        )
        var attempted: Set<WindowReservationApplyStrategy> = []
        while let strategy = strategies.first {
            strategies.removeFirst()
            guard attempted.insert(strategy).inserted else { continue }
            let applied = setAccessibilityFrame(
                adjustment.targetFrame,
                of: window,
                strategy: strategy
            )
            let cleared = applied.map {
                WindowReservationRetryPolicy.writeClearedDock(
                    appliedMaxY: $0.maxY,
                    targetMaxY: adjustment.targetFrame.maxY
                )
            } ?? false
            logReservationWrite(
                pid: processIdentifier,
                targetMaxY: adjustment.targetFrame.maxY,
                appliedMaxY: applied?.maxY,
                cleared: cleared,
                strategy: strategy,
                window: window
            )
            if cleared, let applied {
                return applied
            }
            let next = WindowReservationFrameApplyPolicy.alternates(
                after: strategy,
                writeClearedDock: false
            ).filter { !attempted.contains($0) }
            strategies.append(contentsOf: next)
        }
        return nil
    }

    private func scheduleFailedReservationRetry(
        of window: AXUIElement,
        processIdentifier: pid_t,
        retryBlocked: Bool,
        isVisibleFrameZoom: Bool
    ) {
        let previous = failedReservationAttemptCount(for: window)
        if WindowReservationRetryPolicy.shouldRetry(
            writeClearedDock: false,
            userDriven: retryBlocked,
            previousAttempts: previous
        ) {
            recordFailedReservationAttempt(for: window)
            let attempt = failedReservationAttemptCount(for: window)
            reservationLog.info("reservation short-retry pid=\(String(processIdentifier), privacy: .public) attempt=\(attempt, privacy: .public)")
            scheduleEvaluation(
                of: window,
                processIdentifier: processIdentifier,
                reason: .reservationRetry,
                after: WindowReservationRetryPolicy.retryDelay
            )
            return
        }

        let userPlaced = userPlacedWindows.contains { elementsAreEqual($0, window) }
        let followUps = followUpAttemptCount(for: window)
        let shortAttemptsExhausted = previous >= WindowReservationRetryPolicy.maximumAttempts
        guard WindowReservationRetryPolicy.shouldScheduleFollowUp(
            writeClearedDock: false,
            userPlaced: userPlaced,
            isVisibleFrameZoom: isVisibleFrameZoom,
            shortAttemptsExhausted: shortAttemptsExhausted,
            followUpAttempts: followUps
        ) else {
            let reason = userPlaced ? "user-placed" : (shortAttemptsExhausted ? "given-up" : "not-zoom")
            logReservationSkip(reason, pid: processIdentifier, frame: accessibilityFrame(of: window))
            if shortAttemptsExhausted || userPlaced {
                clearPendingClearance(window)
            }
            return
        }
        let attempt = recordFollowUpAttempt(for: window, processIdentifier: processIdentifier)
        reservationLog.info("reservation follow-up pid=\(String(processIdentifier), privacy: .public) attempt=\(attempt, privacy: .public)")
        scheduleEvaluation(
            of: window,
            processIdentifier: processIdentifier,
            reason: .reservationFollowUp,
            after: WindowReservationRetryPolicy.followUpDelay
        )
    }

    private func scheduleReservationVerification(of window: AXUIElement, processIdentifier: pid_t) {
        let generation = lifecycleGeneration
        executor.asyncAfter(deadline: .now() + WindowReservationRetryPolicy.followUpDelay) { [weak self] in
            self?.verifyReservation(of: window, processIdentifier: processIdentifier, generation: generation)
        }
    }

    private func verifyReservation(
        of window: AXUIElement,
        processIdentifier: pid_t,
        generation: UInt64
    ) {
        guard isStarted, lifecycleGeneration == generation,
              let index = managedWindowIndex(for: window),
              let frame = accessibilityFrame(of: window) else { return }
        let reserved = managedWindows[index].reservedFrame
        if WindowReservationRetryPolicy.writeClearedDock(
            appliedMaxY: frame.maxY,
            targetMaxY: reserved.maxY
        ) {
            clearFailedReservationAttempts(for: window)
            clearPendingClearance(window)
            let maxY = String(format: "%.1f", frame.maxY)
            reservationLog.info("reservation kept pid=\(String(processIdentifier), privacy: .public) maxY=\(maxY, privacy: .public)")
            return
        }
        let zoomed = WindowReservationPlacementPolicy.isVisibleFrameZoom(frame, displays: displayGeometries)
        if zoomed {
            userPlacedWindows.removeAll { elementsAreEqual($0, window) }
        }
        let now = Date()
        let lastUserInteraction = userInteractions.last { elementsAreEqual($0.element, window) }?.at
        let mouseDriven = WindowClearanceTriggerPolicy.isUserDriven(
            lastUserInteraction: lastUserInteraction,
            now: now
        )
        let userPlaced = userPlacedWindows.contains { elementsAreEqual($0, window) }
        scheduleFailedReservationRetry(
            of: window,
            processIdentifier: processIdentifier,
            retryBlocked: userPlaced || (mouseDriven && !zoomed),
            isVisibleFrameZoom: zoomed
        )
    }

    private func retryPendingClearances(for processIdentifier: pid_t) {
        for pending in pendingClearances where pending.processIdentifier == processIdentifier {
            let placed = userPlacedWindows.contains { elementsAreEqual($0, pending.element) }
            guard WindowReservationRetryPolicy.shouldRetryOnActivation(
                userPlaced: placed,
                isVisibleFrameZoom: true,
                followUpAttempts: pending.followUpAttempts,
                alreadyCleared: false
            ) else {
                logReservationSkip(
                    placed ? "user-placed" : "given-up",
                    pid: processIdentifier,
                    frame: accessibilityFrame(of: pending.element)
                )
                continue
            }
            reservationLog.info("reservation activation-retry pid=\(String(processIdentifier), privacy: .public) followUp=\(pending.followUpAttempts, privacy: .public)")
            scheduleEvaluation(
                of: pending.element,
                processIdentifier: processIdentifier,
                reason: .reservationFollowUp,
                after: Self.evaluationDelay
            )
        }
    }

    private func followUpAttemptCount(for window: AXUIElement) -> Int {
        pendingClearances.first { elementsAreEqual($0.element, window) }?.followUpAttempts ?? 0
    }

    private func recordFollowUpAttempt(for window: AXUIElement, processIdentifier: pid_t) -> Int {
        if let index = pendingClearances.firstIndex(where: { elementsAreEqual($0.element, window) }) {
            pendingClearances[index].followUpAttempts += 1
            return pendingClearances[index].followUpAttempts
        }
        pendingClearances.append(PendingClearance(
            element: window,
            processIdentifier: processIdentifier,
            followUpAttempts: 1
        ))
        return 1
    }

    private func clearPendingClearance(_ window: AXUIElement) {
        pendingClearances.removeAll { elementsAreEqual($0.element, window) }
    }

    private func overlapsReservedDock(_ frame: CGRect) -> Bool {
        guard let display = WindowReservationGeometryPolicy.bestDisplay(for: frame, displays: displayGeometries),
              !display.availableFrame.isNull else {
            return false
        }
        return frame.maxY > display.availableFrame.maxY + WindowReservationGeometryPolicy.defaultFrameTolerance
            && frame.minY < display.availableFrame.maxY
    }

    private func alreadyCleared(_ frame: CGRect) -> Bool {
        guard let display = WindowReservationGeometryPolicy.bestDisplay(for: frame, displays: displayGeometries),
              !display.availableFrame.isNull else {
            return false
        }
        return WindowReservationRetryPolicy.writeClearedDock(
            appliedMaxY: frame.maxY,
            targetMaxY: display.availableFrame.maxY
        )
    }

    private func logReservationGeometries(_ geometries: [WindowReservationDisplayGeometry]) {
        let summary = geometries.map { geometry in
            let available = geometry.availableFrame.isNull ? -1 : geometry.availableFrame.maxY
            return "\(geometry.identity.rawValue):h=\(Int(geometry.reservedHeight.rounded())):maxY=\(Int(available.rounded()))"
        }.joined(separator: " ")
        reservationLog.info("reservation geometries \(summary, privacy: .public)")
    }

    private func logReservationSkip(_ reason: String, pid: pid_t, frame: CGRect?) {
        let maxY = frame.map { String(format: "%.1f", $0.maxY) } ?? "-"
        reservationLog.info("reservation skip pid=\(String(pid), privacy: .public) reason=\(reason, privacy: .public) maxY=\(maxY, privacy: .public)")
    }

    private func logReservationWrite(
        pid: pid_t,
        targetMaxY: CGFloat,
        appliedMaxY: CGFloat?,
        cleared: Bool,
        strategy: WindowReservationApplyStrategy,
        window: AXUIElement
    ) {
        let applied = appliedMaxY.map { String(format: "%.1f", $0) } ?? "-"
        let target = String(format: "%.1f", targetMaxY)
        let clearedText = cleared ? "1" : "0"
        let short = failedReservationAttemptCount(for: window)
        let follow = followUpAttemptCount(for: window)
        let strategyText = strategy.rawValue
        reservationLog.info("reservation write pid=\(String(pid), privacy: .public) targetMaxY=\(target, privacy: .public) appliedMaxY=\(applied, privacy: .public) cleared=\(clearedText, privacy: .public) short=\(short, privacy: .public) followUp=\(follow, privacy: .public) strategy=\(strategyText, privacy: .public)")
    }

    private func failedReservationAttemptCount(for window: AXUIElement) -> Int {
        failedReservationAttempts.first { elementsAreEqual($0.element, window) }?.count ?? 0
    }

    private func recordFailedReservationAttempt(for window: AXUIElement) {
        if let index = failedReservationAttempts.firstIndex(where: { elementsAreEqual($0.element, window) }) {
            failedReservationAttempts[index].count += 1
        } else {
            failedReservationAttempts.append((window, 1))
        }
    }

    private func clearFailedReservationAttempts(for window: AXUIElement) {
        failedReservationAttempts.removeAll { elementsAreEqual($0.element, window) }
    }

    private func managedWindowIndex(for window: AXUIElement) -> Int? {
        managedWindows.firstIndex { elementsAreEqual($0.element, window) }
    }

    private func consumeSuppressedMutation(
        for window: AXUIElement,
        currentFrame: CGRect
    ) -> Bool {
        let now = Date()
        mutationSuppressions.removeAll { $0.expiration <= now }
        guard let index = mutationSuppressions.firstIndex(where: {
            elementsAreEqual($0.element, window)
        }) else {
            return false
        }
        if WindowReservationGeometryPolicy.framesApproximatelyEqual(
            currentFrame,
            mutationSuppressions[index].expectedFrame
        ) {
            return true
        }
        mutationSuppressions.remove(at: index)
        return false
    }

    private func suppressMutations(
        for window: AXUIElement,
        expectedFrame: CGRect
    ) {
        mutationSuppressions.removeAll { elementsAreEqual($0.element, window) }
        mutationSuppressions.append(MutationSuppression(
            element: window,
            expectedFrame: expectedFrame,
            expiration: Date().addingTimeInterval(Self.mutationSuppressionDuration)
        ))
    }

    private func isOrdinaryResizableWindow(_ window: AXUIElement) -> Bool {
        guard accessibilityString(of: window, attribute: kAXRoleAttribute as String)
                == kAXWindowRole as String,
              accessibilityBool(of: window, attribute: kAXMinimizedAttribute as String) != true,
              accessibilityBool(of: window, attribute: kAXModalAttribute as String) != true,
              isAccessibilityAttributeSettable(
                kAXPositionAttribute as String,
                of: window
              ),
              isAccessibilityAttributeSettable(
                kAXSizeAttribute as String,
                of: window
              ) else {
            return false
        }

        let subrole = accessibilityString(
            of: window,
            attribute: kAXSubroleAttribute as String
        )
        return subrole == nil || subrole == kAXStandardWindowSubrole as String
    }

    private func currentDisplayGeometries() -> [WindowReservationDisplayGeometry] { input.geometries }

    private static var pressedMouseButtons: Int {
        [CGMouseButton.left, .right, .center].reduce(0) { buttons, button in
            CGEventSource.buttonState(.combinedSessionState, button: button)
                ? buttons | (1 << Int(button.rawValue)) : buttons
        }
    }

    private func setAccessibilityAttributeValue(_ element: AXUIElement, _ attribute: CFString, _ value: CFTypeRef) -> AXError {
        guard budget.canContinue else { return .cannotComplete }
        _ = AXUIElementSetMessagingTimeout(element, Float(max(0.001, min(0.1, budget.remaining))))
        return AXUIElementSetAttributeValue(element, attribute, value)
    }

    private func accessibilityFrame(of element: AXUIElement) -> CGRect? {
        guard let position = accessibilityPoint(
            of: element,
            attribute: kAXPositionAttribute as String
        ),
        let size = accessibilitySize(
            of: element,
            attribute: kAXSizeAttribute as String
        ),
        size.width > 0,
        size.height > 0 else {
            return nil
        }
        return CGRect(origin: position, size: size)
    }

    private func setAccessibilityFrame(
        _ frame: CGRect,
        of element: AXUIElement,
        strategy: WindowReservationApplyStrategy? = nil
    ) -> CGRect? {
        guard frame.width > 0, frame.height > 0,
              budget.canContinue, context.current.revision == input.revision,
              accessibilityBool(of: element, attribute: "AXFullScreen") != true else { return nil }
        // Once a multi-attribute frame change begins, finish its bounded
        // transaction so the following reconcile can track or restore it.
        let previousBudget = budget
        budget = AccessibilityOperationBudget()
        budget.begin(duration: 0.8, isCurrent: { true })
        defer { budget = previousBudget }
        _ = AXUIElementSetMessagingTimeout(element, Float(min(0.1, budget.remaining)))
        suppressMutations(for: element, expectedFrame: frame)

        var point = frame.origin
        var size = frame.size
        guard let pointValue = AXValueCreate(.cgPoint, &point),
              let sizeValue = AXValueCreate(.cgSize, &size) else {
            return nil
        }

        let currentFrame = accessibilityFrame(of: element)
        let resolved = strategy ?? WindowReservationFrameApplyPolicy.primary(
            current: currentFrame,
            target: frame
        )
        switch resolved {
        case .heightOnlyKeepTop:
            // Office visible-frame zooms often revert when position is written.
            // Shrinking height alone keeps the top and lowers maxY.
            _ = setAccessibilityAttributeValue(
                element,
                kAXSizeAttribute as CFString,
                sizeValue
            )
        case .sizeThenPosition:
            _ = setAccessibilityAttributeValue(
                element,
                kAXSizeAttribute as CFString,
                sizeValue
            )
            _ = setAccessibilityAttributeValue(
                element,
                kAXPositionAttribute as CFString,
                pointValue
            )
            // A few apps constrain size relative to their current origin. Reapply
            // position after sizing so the top edge remains anchored.
            _ = setAccessibilityAttributeValue(
                element,
                kAXPositionAttribute as CFString,
                pointValue
            )
        case .positionThenSize:
            _ = setAccessibilityAttributeValue(
                element,
                kAXPositionAttribute as CFString,
                pointValue
            )
            _ = setAccessibilityAttributeValue(
                element,
                kAXSizeAttribute as CFString,
                sizeValue
            )
            _ = setAccessibilityAttributeValue(
                element,
                kAXPositionAttribute as CFString,
                pointValue
            )
        }

        guard let appliedFrame = accessibilityFrame(of: element) else { return nil }
        suppressMutations(for: element, expectedFrame: appliedFrame)
        return appliedFrame
    }

    private func accessibilityElements(
        of element: AXUIElement,
        attribute: String
    ) -> [AXUIElement] {
        accessibilityValue(of: element, attribute: attribute) as? [AXUIElement] ?? []
    }

    private func accessibilityString(
        of element: AXUIElement,
        attribute: String
    ) -> String? {
        accessibilityValue(of: element, attribute: attribute) as? String
    }

    private func accessibilityBool(
        of element: AXUIElement,
        attribute: String
    ) -> Bool? {
        accessibilityValue(of: element, attribute: attribute) as? Bool
    }

    private func accessibilityPoint(
        of element: AXUIElement,
        attribute: String
    ) -> CGPoint? {
        guard let value = accessibilityValue(of: element, attribute: attribute),
              CFGetTypeID(value) == AXValueGetTypeID() else {
            return nil
        }
        let accessibilityValue = value as! AXValue
        guard AXValueGetType(accessibilityValue) == .cgPoint else { return nil }
        var point = CGPoint.zero
        return AXValueGetValue(accessibilityValue, .cgPoint, &point) ? point : nil
    }

    private func accessibilitySize(
        of element: AXUIElement,
        attribute: String
    ) -> CGSize? {
        guard let value = accessibilityValue(of: element, attribute: attribute),
              CFGetTypeID(value) == AXValueGetTypeID() else {
            return nil
        }
        let accessibilityValue = value as! AXValue
        guard AXValueGetType(accessibilityValue) == .cgSize else { return nil }
        var size = CGSize.zero
        return AXValueGetValue(accessibilityValue, .cgSize, &size) ? size : nil
    }

    private func accessibilityValue(
        of element: AXUIElement,
        attribute: String
    ) -> CFTypeRef? {
        guard budget.canContinue else { return nil }
        _ = AXUIElementSetMessagingTimeout(element, Float(max(0.001, min(0.1, budget.remaining))))
        var value: CFTypeRef?
        var error = AXUIElementCopyAttributeValue(
            element,
            attribute as CFString,
            &value
        )
        if error == .cannotComplete, budget.canContinue {
            value = nil
            error = AXUIElementCopyAttributeValue(
                element,
                attribute as CFString,
                &value
            )
        }
        return error == .success ? value : nil
    }

    private func isAccessibilityAttributeSettable(
        _ attribute: String,
        of element: AXUIElement
    ) -> Bool {
        guard budget.canContinue else { return false }
        _ = AXUIElementSetMessagingTimeout(element, Float(max(0.001, min(0.1, budget.remaining))))
        var settable = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(
            element,
            attribute as CFString,
            &settable
        ) == .success && settable.boolValue
    }

    private func elementsAreEqual(_ lhs: AXUIElement, _ rhs: AXUIElement) -> Bool {
        CFEqual(lhs, rhs)
    }

    private func processIdentifierOfElement(_ element: AXUIElement) -> pid_t? {
        beginOperation(duration: 0.6)
        var processIdentifier: pid_t = 0
        guard AXUIElementGetPid(element, &processIdentifier) == .success else {
            return nil
        }
        return processIdentifier
    }
}

private final class ObservedApplication {
    let processIdentifier: pid_t
    let applicationElement: AXUIElement
    let observer: AXObserver
    var applicationNotifications: Set<String> = []
    var windows: [AXUIElement] = []

    init(
        processIdentifier: pid_t,
        applicationElement: AXUIElement,
        observer: AXObserver
    ) {
        self.processIdentifier = processIdentifier
        self.applicationElement = applicationElement
        self.observer = observer
    }
}

private final class ManagedWindow {
    let element: AXUIElement
    let processIdentifier: pid_t
    let originalFrame: CGRect
    var reservedFrame: CGRect
    var displayIdentity: DisplayIdentity

    init(
        element: AXUIElement,
        processIdentifier: pid_t,
        originalFrame: CGRect,
        reservedFrame: CGRect,
        displayIdentity: DisplayIdentity
    ) {
        self.element = element
        self.processIdentifier = processIdentifier
        self.originalFrame = originalFrame
        self.reservedFrame = reservedFrame
        self.displayIdentity = displayIdentity
    }
}

private final class PendingEvaluation {
    let element: AXUIElement
    let processIdentifier: pid_t
    var revision: UInt64
    var reasons: Set<WindowReservationEvaluationReason>

    init(
        element: AXUIElement,
        processIdentifier: pid_t,
        revision: UInt64,
        reasons: Set<WindowReservationEvaluationReason>
    ) {
        self.element = element
        self.processIdentifier = processIdentifier
        self.revision = revision
        self.reasons = reasons
    }
}

private struct MutationSuppression {
    let element: AXUIElement
    let expectedFrame: CGRect
    let expiration: Date
}
