import AppKit
import ApplicationServices

final class MoveCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }
}

enum MoveToCurrentScreenOutcome: Equatable {
    case moved
    case alreadyOnScreen
    case noWindow
    case unbound
    case cancelled
    case screenUnavailable
    case timedOut
}

/// Moves windows with Accessibility on a private queue. It does not install a
/// mouse monitor, change Dock preferences, or prompt for a new permission.
final class MoveToCurrentScreenPerformer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.baikaihao.EchoDock.move-to-screen", qos: .userInitiated)

    func moveFrontWindow(
        processIdentifiers: [pid_t],
        targetDisplayID: CGDirectDisplayID,
        token: MoveCancellation,
        completion: @escaping (MoveToCurrentScreenOutcome) -> Void
    ) {
        guard AXIsProcessTrusted() else {
            finish(.noWindow, completion: completion)
            return
        }
        let geometry = Self.geometry()
        queue.async { [weak self] in
            guard let self else { return }
            guard !token.isCancelled else {
                self.finish(.cancelled, completion: completion)
                return
            }
            guard let element = self.frontWindow(processIdentifiers: processIdentifiers) else {
                self.finish(.noWindow, completion: completion)
                return
            }
            let outcome = self.move(
                element,
                targetDisplayID: targetDisplayID,
                geometry: geometry,
                token: token,
                waitForRestore: false
            )
            self.finish(outcome, completion: completion)
        }
    }

    func restoreThumbnail(
        title: String,
        fileURL: URL?,
        processIdentifiers: [pid_t],
        targetDisplayID: CGDirectDisplayID,
        token: MoveCancellation,
        completion: @escaping (MoveToCurrentScreenOutcome) -> Void
    ) {
        guard AXIsProcessTrusted() else {
            finish(.unbound, completion: completion)
            return
        }
        let geometry = Self.geometry()
        queue.async { [weak self] in
            guard let self else { return }
            guard !token.isCancelled else {
                self.finish(.cancelled, completion: completion)
                return
            }
            guard let element = self.boundMinimizedWindow(
                title: title,
                fileURL: fileURL,
                processIdentifiers: processIdentifiers
            ) else {
                self.finish(.unbound, completion: completion)
                return
            }
            let outcome = self.restoreBoundWindow(
                element,
                targetDisplayID: targetDisplayID,
                geometry: geometry,
                token: token
            )
            if outcome == .moved || outcome == .alreadyOnScreen {
                AXUIElementPerformAction(element, kAXRaiseAction as CFString)
            }
            self.finish(outcome, activate: self.pid(of: element), completion: completion)
        }
    }

    /// Tries to park the minimized window on the target screen before macOS
    /// plays the unminimize animation, then corrects at most twice if the
    /// animation still lands on the old screen.
    private func restoreBoundWindow(
        _ element: AXUIElement,
        targetDisplayID: CGDirectDisplayID,
        geometry: Geometry,
        token: MoveCancellation
    ) -> MoveToCurrentScreenOutcome {
        guard !token.isCancelled else { return .cancelled }
        guard screenIsConnected(targetDisplayID), geometry.primaryHeight > 1 else { return .screenUnavailable }
        let targetID = String(targetDisplayID)
        let minimizedFrame = frame(of: element, timeout: 0.08).map {
            DisplayCoordinateConverter.flipping($0, primaryHeight: geometry.primaryHeight)
        }
        let opening = ThumbnailRestoreOpening.make(
            minimizedFrame: minimizedFrame,
            screens: geometry.screens,
            targetID: targetID
        )
        switch opening {
        case .stop:
            return .screenUnavailable
        case .unminimizeInPlace:
            setMinimized(false, on: element)
            switch waitUntilReady(element, token: token, targetDisplayID: targetDisplayID) {
            case .ready:
                return .alreadyOnScreen
            case .timedOut:
                return .timedOut
            case .superseded:
                return .cancelled
            case .screenUnavailable:
                return .screenUnavailable
            }
        case let .prepositionThenUnminimize(destination):
            let quartzDestination = DisplayCoordinateConverter.flipping(
                destination,
                primaryHeight: geometry.primaryHeight
            )
            _ = apply(quartzDestination, to: element, timeout: 0.05)
            setMinimized(false, on: element)
            switch waitUntilReady(element, token: token, targetDisplayID: targetDisplayID) {
            case .ready:
                guard !token.isCancelled else { return .cancelled }
                guard screenIsConnected(targetDisplayID) else { return .screenUnavailable }
                correct(quartzDestination, on: element, token: token, targetDisplayID: targetDisplayID)
                return .moved
            case .timedOut:
                return .timedOut
            case .superseded:
                return .cancelled
            case .screenUnavailable:
                return .screenUnavailable
            }
        case .unminimizeThenPosition:
            setMinimized(false, on: element)
            switch waitUntilReady(element, token: token, targetDisplayID: targetDisplayID) {
            case .ready:
                guard !token.isCancelled else { return .cancelled }
                guard screenIsConnected(targetDisplayID) else { return .screenUnavailable }
                guard let quartzFrame = frame(of: element, timeout: 0.05) else { return .noWindow }
                let appKitFrame = DisplayCoordinateConverter.flipping(quartzFrame, primaryHeight: geometry.primaryHeight)
                switch MoveToCurrentScreenPlacement.decide(
                    windowFrame: appKitFrame,
                    screens: geometry.screens,
                    targetID: targetID
                ) {
                case .inPlace:
                    return .alreadyOnScreen
                case .unavailable:
                    return .screenUnavailable
                case let .move(destination):
                    let quartzDestination = DisplayCoordinateConverter.flipping(
                        destination,
                        primaryHeight: geometry.primaryHeight
                    )
                    correct(quartzDestination, on: element, token: token, targetDisplayID: targetDisplayID)
                    return .moved
                }
            case .timedOut:
                return .timedOut
            case .superseded:
                return .cancelled
            case .screenUnavailable:
                return .screenUnavailable
            }
        }
    }

    private func correct(
        _ quartzDestination: CGRect,
        on element: AXUIElement,
        token: MoveCancellation,
        targetDisplayID: CGDirectDisplayID
    ) {
        let immediate = frame(of: element, timeout: 0.05)
        if !RestoreFrameCorrection.matches(immediate, expected: quartzDestination) {
            guard !token.isCancelled, screenIsConnected(targetDisplayID) else { return }
            _ = apply(quartzDestination, to: element, timeout: 0.05)
        }
        Thread.sleep(forTimeInterval: WindowRestorePolling.settleDelay)
        guard !token.isCancelled, screenIsConnected(targetDisplayID) else { return }
        let settled = frame(of: element, timeout: 0.05)
        if !RestoreFrameCorrection.matches(settled, expected: quartzDestination) {
            _ = apply(quartzDestination, to: element, timeout: 0.05)
        }
    }

    private func setMinimized(_ minimized: Bool, on element: AXUIElement) {
        AXUIElementSetMessagingTimeout(element, 0.08)
        AXUIElementSetAttributeValue(
            element,
            kAXMinimizedAttribute as CFString,
            minimized ? kCFBooleanTrue : kCFBooleanFalse
        )
    }

    private func move(
        _ element: AXUIElement,
        targetDisplayID: CGDirectDisplayID,
        geometry: Geometry,
        token: MoveCancellation,
        waitForRestore: Bool
    ) -> MoveToCurrentScreenOutcome {
        if waitForRestore {
            switch waitUntilReady(element, token: token, targetDisplayID: targetDisplayID) {
            case .ready:
                break
            case .timedOut:
                return .timedOut
            case .superseded:
                return .cancelled
            case .screenUnavailable:
                return .screenUnavailable
            }
        }
        guard !token.isCancelled else { return .cancelled }
        guard screenIsConnected(targetDisplayID) else { return .screenUnavailable }
        guard let quartzFrame = frame(of: element), geometry.primaryHeight > 1 else { return .noWindow }
        let appKitFrame = DisplayCoordinateConverter.flipping(quartzFrame, primaryHeight: geometry.primaryHeight)
        let targetID = String(targetDisplayID)
        switch MoveToCurrentScreenPlacement.decide(
            windowFrame: appKitFrame,
            screens: geometry.screens,
            targetID: targetID
        ) {
        case .inPlace:
            return .alreadyOnScreen
        case .unavailable:
            return .screenUnavailable
        case let .move(destination):
            guard !token.isCancelled else { return .cancelled }
            guard screenIsConnected(targetDisplayID) else { return .screenUnavailable }
            let quartzDestination = DisplayCoordinateConverter.flipping(
                destination,
                primaryHeight: geometry.primaryHeight
            )
            guard apply(quartzDestination, to: element) else { return .noWindow }
            return .moved
        }
    }

    private func waitUntilReady(
        _ element: AXUIElement,
        token: MoveCancellation,
        targetDisplayID: CGDirectDisplayID
    ) -> WindowRestoreWait.Result {
        let started = Date().timeIntervalSinceReferenceDate
        let deadline = started + WindowRestoreWait.defaultTimeout
        var nextScreenCheck = started
        while true {
            if token.isCancelled {
                return .superseded
            }
            let now = Date().timeIntervalSinceReferenceDate
            if now >= nextScreenCheck {
                if !screenIsConnected(targetDisplayID) {
                    return .screenUnavailable
                }
                nextScreenCheck = now + 0.10
            }
            let sample = WindowRestoreSample(
                time: now,
                minimized: copyBool(element, kAXMinimizedAttribute as String, timeout: 0.03),
                role: copyString(element, kAXRoleAttribute as String, timeout: 0.03)
            )
            if WindowRestoreWait.evaluate(startedAt: started, samples: [sample]).isReady {
                return .ready(at: now)
            }
            if now >= deadline {
                return .timedOut
            }
            Thread.sleep(forTimeInterval: WindowRestorePolling.interval(elapsed: now - started))
        }
    }

    private func boundMinimizedWindow(
        title: String,
        fileURL: URL?,
        processIdentifiers: [pid_t]
    ) -> AXUIElement? {
        var elements: [String: AXUIElement] = [:]
        var candidates: [ThumbnailWindowCandidate] = []
        for pid in processIdentifiers {
            let application = AXUIElementCreateApplication(pid)
            for (index, window) in copyElements(application, kAXWindowsAttribute as String).enumerated() {
                let minimized = copyBool(window, kAXMinimizedAttribute as String) ?? false
                let id = "\(pid):\(index)"
                elements[id] = window
                candidates.append(ThumbnailWindowCandidate(
                    id: id,
                    title: copyString(window, kAXTitleAttribute as String) ?? "",
                    fileURL: copyURL(window, kAXDocumentAttribute as String),
                    minimized: minimized
                ))
            }
        }
        guard let match = ThumbnailWindowBinder.uniqueWindow(
            title: title,
            fileURL: fileURL,
            candidates: candidates
        ) else { return nil }
        return elements[match.id]
    }

    private func frontWindow(processIdentifiers: [pid_t]) -> AXUIElement? {
        var elements: [String: AXUIElement] = [:]
        var snapshots: [FrontWindowSnapshot] = []
        for pid in processIdentifiers {
            let application = AXUIElementCreateApplication(pid)
            let focused = copyElement(application, kAXFocusedWindowAttribute as String)
            let main = copyElement(application, kAXMainWindowAttribute as String)
            let ordered = copyElements(application, kAXWindowsAttribute as String)
            var seen: [AXUIElement] = []
            func append(_ element: AXUIElement?, focusedFlag: Bool, mainFlag: Bool, order: Int) {
                guard let element else { return }
                if seen.contains(where: { CFEqual($0, element) }) { return }
                seen.append(element)
                let id = "\(pid):\(seen.count)"
                elements[id] = element
                snapshots.append(FrontWindowSnapshot(
                    id: id,
                    role: copyString(element, kAXRoleAttribute as String),
                    subrole: copyString(element, kAXSubroleAttribute as String),
                    minimized: copyBool(element, kAXMinimizedAttribute as String) ?? false,
                    isFocused: focusedFlag || (focused.map { CFEqual($0, element) } ?? false),
                    isMain: mainFlag || (main.map { CFEqual($0, element) } ?? false),
                    order: order,
                    frame: frame(of: element) ?? .zero
                ))
            }
            append(focused, focusedFlag: true, mainFlag: false, order: 0)
            append(main, focusedFlag: false, mainFlag: true, order: 1)
            for (index, window) in ordered.enumerated() {
                append(window, focusedFlag: false, mainFlag: false, order: index + 2)
            }
        }
        guard let preferred = FrontWindowPicker.preferred(snapshots) else { return nil }
        return elements[preferred.id]
    }

    private func apply(_ quartzFrame: CGRect, to element: AXUIElement, timeout: Float = 0.08) -> Bool {
        AXUIElementSetMessagingTimeout(element, timeout)
        var origin = quartzFrame.origin
        var size = quartzFrame.size
        guard let position = withUnsafePointer(to: &origin, { AXValueCreate(.cgPoint, $0) }) else { return false }
        let moved = AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, position) == .success
        let current = frame(of: element)
        let sizeChanged = current.map {
            abs($0.width - quartzFrame.width) > 1 || abs($0.height - quartzFrame.height) > 1
        } ?? true
        guard sizeChanged, let dimensions = withUnsafePointer(to: &size, { AXValueCreate(.cgSize, $0) }) else {
            return moved
        }
        let resized = AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, dimensions) == .success
        return moved && resized
    }

    private func frame(of element: AXUIElement, timeout: Float = 0.08) -> CGRect? {
        AXUIElementSetMessagingTimeout(element, timeout)
        guard let position = copyValue(element, kAXPositionAttribute as String),
              let size = copyValue(element, kAXSizeAttribute as String),
              CFGetTypeID(position) == AXValueGetTypeID(),
              CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        var dimensions = CGSize.zero
        guard AXValueGetValue(position as! AXValue, .cgPoint, &point),
              AXValueGetValue(size as! AXValue, .cgSize, &dimensions),
              dimensions.width > 1, dimensions.height > 1 else { return nil }
        return CGRect(origin: point, size: dimensions)
    }

    private func screenIsConnected(_ displayID: CGDirectDisplayID) -> Bool {
        let check = {
            NSScreen.screens.contains { screen in
                (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
            }
        }
        if Thread.isMainThread { return check() }
        return DispatchQueue.main.sync(execute: check)
    }

    private func pid(of element: AXUIElement) -> pid_t {
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        return pid
    }

    private func finish(
        _ outcome: MoveToCurrentScreenOutcome,
        activate pid: pid_t? = nil,
        completion: @escaping (MoveToCurrentScreenOutcome) -> Void
    ) {
        DispatchQueue.main.async {
            if let pid, pid > 0, outcome == .moved || outcome == .alreadyOnScreen,
               let application = NSRunningApplication(processIdentifier: pid) {
                application.activate(options: [.activateAllWindows])
            }
            completion(outcome)
        }
    }

    private struct Geometry {
        var primaryHeight: CGFloat
        var screens: [MoveToCurrentScreenDisplay]
    }

    private static func geometry() -> Geometry {
        let capture = {
            let screens = NSScreen.screens.compactMap { screen -> MoveToCurrentScreenDisplay? in
                guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                    return nil
                }
                return MoveToCurrentScreenDisplay(
                    id: String(number.uint32Value),
                    frame: screen.frame,
                    visibleFrame: screen.visibleFrame
                )
            }
            let primary = NSScreen.screens.first { screen in
                guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                    return false
                }
                return CGDisplayIsMain(CGDirectDisplayID(number.uint32Value)) != 0
            }
            return Geometry(primaryHeight: primary?.frame.height ?? 0, screens: screens)
        }
        if Thread.isMainThread { return capture() }
        return DispatchQueue.main.sync(execute: capture)
    }

    private func copyElement(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let value = copyValue(element, attribute), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private func copyElements(_ element: AXUIElement, _ attribute: String) -> [AXUIElement] {
        copyValue(element, attribute) as? [AXUIElement] ?? []
    }

    private func copyBool(_ element: AXUIElement, _ attribute: String, timeout: Float = 0.08) -> Bool? {
        copyValue(element, attribute, timeout: timeout) as? Bool
    }

    private func copyString(_ element: AXUIElement, _ attribute: String, timeout: Float = 0.08) -> String? {
        copyValue(element, attribute, timeout: timeout) as? String
    }

    private func copyURL(_ element: AXUIElement, _ attribute: String) -> URL? {
        guard let raw = copyString(element, attribute) else { return nil }
        if let url = URL(string: raw), url.isFileURL { return url }
        if raw.hasPrefix("/") { return URL(fileURLWithPath: raw) }
        return nil
    }

    private func copyValue(_ element: AXUIElement, _ attribute: String, timeout: Float = 0.08) -> CFTypeRef? {
        AXUIElementSetMessagingTimeout(element, timeout)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value
    }
}

private extension WindowRestoreWait.Result {
    var isReady: Bool {
        if case .ready = self { return true }
        return false
    }
}
