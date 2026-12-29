import CoreGraphics
import Foundation

/// One display in a single coordinate space. Callers convert Quartz frames
/// before asking which screen a window is on.
struct MoveToCurrentScreenDisplay: Equatable, Sendable {
    var id: String
    var frame: CGRect
    var visibleFrame: CGRect
}

/// AppKit's origin is the bottom-left of the primary display and Y grows up.
/// Quartz and Accessibility use the top-left of that same display and Y grows
/// down. The transform is its own inverse when `primaryHeight` is the primary
/// display's height.
enum DisplayCoordinateConverter {
    static func flipping(_ rect: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(
            x: rect.origin.x,
            y: primaryHeight - rect.origin.y - rect.height,
            width: rect.width,
            height: rect.height
        )
    }
}

enum WindowScreenLocator {
    /// Greatest overlap wins. An equal area uses the display that contains the
    /// window center, so a window sitting on a shared edge stays unambiguous.
    static func screen(
        containing windowFrame: CGRect,
        among screens: [MoveToCurrentScreenDisplay]
    ) -> MoveToCurrentScreenDisplay? {
        guard windowFrame.width > 0, windowFrame.height > 0, !screens.isEmpty else { return nil }
        let center = CGPoint(x: windowFrame.midX, y: windowFrame.midY)
        var best: (screen: MoveToCurrentScreenDisplay, area: CGFloat)?
        for screen in screens {
            let intersection = screen.frame.intersection(windowFrame)
            let area = intersection.isNull || intersection.isEmpty ? 0 : intersection.width * intersection.height
            guard area > 0 else { continue }
            if let current = best {
                if area > current.area + 0.5 {
                    best = (screen, area)
                } else if abs(area - current.area) <= 0.5, screen.frame.contains(center) {
                    best = (screen, area)
                }
            } else {
                best = (screen, area)
            }
        }
        if let best { return best.screen }
        return screens.first { $0.frame.contains(center) }
    }
}

enum MoveToCurrentScreenPlacement {
    enum Decision: Equatable {
        case inPlace
        case move(CGRect)
        case unavailable
    }

    /// Keeps the window's size when it fits, and centers that size in the
    /// target `visibleFrame`. A window already on `targetID` is not moved.
    static func decide(
        windowFrame: CGRect,
        screens: [MoveToCurrentScreenDisplay],
        targetID: String
    ) -> Decision {
        guard windowFrame.width > 0, windowFrame.height > 0,
              let target = screens.first(where: { $0.id == targetID }),
              target.visibleFrame.width > 1, target.visibleFrame.height > 1 else {
            return .unavailable
        }
        if WindowScreenLocator.screen(containing: windowFrame, among: screens)?.id == targetID {
            return .inPlace
        }
        return .move(destination(windowFrame, in: target.visibleFrame))
    }

    /// Centers the window in the target's usable area. The menu bar and the
    /// SameDock inset are already excluded from `targetVisible`.
    static func destination(_ windowFrame: CGRect, in targetVisible: CGRect) -> CGRect {
        let width = min(max(windowFrame.width, 1), targetVisible.width)
        let height = min(max(windowFrame.height, 1), targetVisible.height)
        return CGRect(
            x: targetVisible.midX - width / 2,
            y: targetVisible.midY - height / 2,
            width: width,
            height: height
        )
    }
}

struct ThumbnailWindowCandidate: Equatable, Sendable {
    var id: String
    var title: String
    var fileURL: URL?
    var minimized: Bool
}

enum ThumbnailWindowBinder {
    static let dockPlaceholderPath = "/System/Library/CoreServices/Dock.app"

    static func documentURL(_ url: URL?) -> URL? {
        guard let url, url.isFileURL else { return nil }
        if url.standardizedFileURL.resolvingSymlinksInPath().path == dockPlaceholderPath {
            return nil
        }
        return url
    }

    /// Exact URL, then exact title. Zero or several matches return nil so a
    /// click cannot move some other window.
    static func uniqueWindow(
        title: String,
        fileURL: URL?,
        candidates: [ThumbnailWindowCandidate]
    ) -> ThumbnailWindowCandidate? {
        let minimized = candidates.filter(\.minimized)
        let wantedURL = documentURL(fileURL)
        if let wantedURL {
            let urlMatches = minimized.filter { candidate in
                guard let candidateURL = candidate.fileURL else { return false }
                return canonical(candidateURL) == canonical(wantedURL)
            }
            if urlMatches.count == 1 { return urlMatches[0] }
            if urlMatches.count > 1 {
                return uniqueTitleMatch(title, in: urlMatches)
            }
            return nil
        }
        return uniqueTitleMatch(title, in: minimized)
    }

    private static func uniqueTitleMatch(
        _ title: String,
        in candidates: [ThumbnailWindowCandidate]
    ) -> ThumbnailWindowCandidate? {
        let wanted = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty else { return nil }
        let matches = candidates.filter {
            $0.title.trimmingCharacters(in: .whitespacesAndNewlines) == wanted
        }
        return matches.count == 1 ? matches[0] : nil
    }

    private static func canonical(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }
}

struct WindowRestoreSample: Equatable, Sendable {
    var time: TimeInterval
    var minimized: Bool?
    var role: String?
}

enum WindowRestorePolling {
    /// The first checks are the ones that hide the jump back to the old screen.
    static let earlyWindow: TimeInterval = 0.35
    static let earlyInterval: TimeInterval = 0.016
    static let laterInterval: TimeInterval = 0.04
    /// One short beat after the window is ready, to catch the system animation
    /// pulling it back to the pre-minimize position.
    static let settleDelay: TimeInterval = 0.04

    static func interval(elapsed: TimeInterval) -> TimeInterval {
        elapsed < earlyWindow ? earlyInterval : laterInterval
    }
}

enum WindowRestoreWait {
    static let defaultTimeout: TimeInterval = 1.35
    static let pollInterval: TimeInterval = WindowRestorePolling.laterInterval
    static let readyRole = "AXWindow"

    enum Result: Equatable {
        case ready(at: TimeInterval)
        case timedOut
        case superseded
        case screenUnavailable
    }

    /// `minimized == false` is not enough: Word reports that before `AXRole`
    /// is readable again. Only the same bound window's samples are considered.
    static func evaluate(
        startedAt: TimeInterval,
        samples: [WindowRestoreSample],
        timeout: TimeInterval = defaultTimeout,
        supersededAt: TimeInterval? = nil,
        screenConnected: Bool = true
    ) -> Result {
        guard screenConnected else { return .screenUnavailable }
        if let supersededAt, supersededAt <= startedAt {
            return .superseded
        }
        let deadline = startedAt + timeout
        for sample in samples.sorted(by: { $0.time < $1.time }) {
            if let supersededAt, sample.time >= supersededAt {
                return .superseded
            }
            if sample.time > deadline {
                return .timedOut
            }
            if sample.minimized == false, sample.role == readyRole {
                return .ready(at: sample.time)
            }
        }
        if let supersededAt, supersededAt <= deadline {
            return .superseded
        }
        return .timedOut
    }
}

enum ThumbnailRestoreAction: Equatable {
    case writeFrame(CGRect)
    case unminimize
}

enum ThumbnailRestoreOpening: Equatable {
    case stop
    case unminimizeInPlace
    case prepositionThenUnminimize(CGRect)
    case unminimizeThenPosition

    /// Writes the centered frame while the window is still minimized, then
    /// clears minimized. Apps that ignore a minimized `AXPosition` still get
    /// the unminimize; the follow-up pass positions them once they are ready.
    static func make(
        minimizedFrame: CGRect?,
        screens: [MoveToCurrentScreenDisplay],
        targetID: String
    ) -> ThumbnailRestoreOpening {
        guard let minimizedFrame, minimizedFrame.width > 1, minimizedFrame.height > 1 else {
            return .unminimizeThenPosition
        }
        switch MoveToCurrentScreenPlacement.decide(
            windowFrame: minimizedFrame,
            screens: screens,
            targetID: targetID
        ) {
        case .inPlace:
            return .unminimizeInPlace
        case .unavailable:
            return .stop
        case let .move(frame):
            return .prepositionThenUnminimize(frame)
        }
    }

    var actions: [ThumbnailRestoreAction] {
        switch self {
        case .stop:
            return []
        case .unminimizeInPlace, .unminimizeThenPosition:
            return [.unminimize]
        case let .prepositionThenUnminimize(frame):
            return [.writeFrame(frame), .unminimize]
        }
    }
}

enum RestoreFrameCorrection {
    static let tolerance: CGFloat = 12

    static func matches(_ observed: CGRect?, expected: CGRect, tolerance: CGFloat = tolerance) -> Bool {
        guard let observed else { return false }
        return abs(observed.origin.x - expected.origin.x) <= tolerance
            && abs(observed.origin.y - expected.origin.y) <= tolerance
            && abs(observed.width - expected.width) <= tolerance
            && abs(observed.height - expected.height) <= tolerance
    }

    /// The write as soon as the window is ready, then one more if a later
    /// sample shows the restore animation put it back. No third write.
    static func postReadyWrites(immediate: CGRect?, settled: CGRect?, expected: CGRect) -> [CGRect] {
        var writes: [CGRect] = []
        if !matches(immediate, expected: expected) {
            writes.append(expected)
        }
        if !matches(settled, expected: expected) {
            writes.append(expected)
        }
        return writes
    }
}

enum ThumbnailRestoreScript {
    static func actions(
        opening: ThumbnailRestoreOpening,
        wait: WindowRestoreWait.Result,
        immediate: CGRect? = nil,
        settled: CGRect? = nil
    ) -> [ThumbnailRestoreAction] {
        let prefix = opening.actions
        guard case let .prepositionThenUnminimize(expected) = opening, case .ready = wait else {
            return prefix
        }
        let followUp = RestoreFrameCorrection.postReadyWrites(
            immediate: immediate,
            settled: settled,
            expected: expected
        )
        return prefix + followUp.map { .writeFrame($0) }
    }
}

enum ThumbnailMoveSession {
    enum Result: Equatable {
        case stop
        case move(windowID: String, frame: CGRect)
    }

    static func result(
        boundWindowID: String?,
        wait: WindowRestoreWait.Result,
        placement: MoveToCurrentScreenPlacement.Decision
    ) -> Result {
        guard let boundWindowID, case .ready = wait, case let .move(frame) = placement else {
            return .stop
        }
        return .move(windowID: boundWindowID, frame: frame)
    }
}

struct FrontWindowSnapshot: Equatable, Sendable {
    var id: String
    var role: String?
    var subrole: String?
    var minimized: Bool
    var isFocused: Bool
    var isMain: Bool
    var order: Int
    var frame: CGRect
}

enum FrontWindowPicker {
    static func preferred(_ windows: [FrontWindowSnapshot]) -> FrontWindowSnapshot? {
        let ordinary = windows.filter { isOrdinary($0) && !$0.minimized }
        if let focused = ordinary.first(where: \.isFocused) { return focused }
        if let main = ordinary.first(where: \.isMain) { return main }
        return ordinary.min(by: { $0.order < $1.order })
    }

    static func isOrdinary(_ window: FrontWindowSnapshot) -> Bool {
        guard window.role == WindowRestoreWait.readyRole else { return false }
        switch window.subrole {
        case nil, "AXStandardWindow", "AXFloatingWindow", "AXSystemFloatingWindow":
            return true
        default:
            return false
        }
    }
}

enum MoveToCurrentScreenMenuPolicy {
    static func command(
        for item: DockItem,
        fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) -> DockItemContextMenuCommand? {
        guard isVisible(item, fileExists: fileExists) else { return nil }
        return DockItemContextMenuCommand(
            action: .moveToCurrentScreen,
            title: L10n.text("dock.menu.moveToCurrentScreen"),
            isEnabled: true
        )
    }

    static func isVisible(
        _ item: DockItem,
        fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    ) -> Bool {
        switch item.kind {
        case .nativeDockItem(_, true):
            return true
        case .application:
            guard item.isRunning, item.applicationURL.isFileURL else { return false }
            return fileExists(item.applicationURL)
        case .nativeDockItem(_, false), .fileShortcut, .trash, .dropPlaceholder:
            return false
        }
    }
}
