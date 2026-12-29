import CoreGraphics
import Foundation

/// The system Dock already owns an edge when its visible-frame inset is real.
/// SameDock stays flush with that edge only after the inset disappears.
enum CompanionEdgeClearance {
    static let occupiedGap: CGFloat = 2

    static func systemDockOccupiesBottom(frame: CGRect, visibleFrame: CGRect) -> Bool {
        visibleFrame.minY - frame.minY > occupiedGap
    }

    static func panelDisplayRect(frame: CGRect, visibleFrame: CGRect, position: DockPosition) -> CGRect {
        guard position == .bottom, systemDockOccupiesBottom(frame: frame, visibleFrame: visibleFrame) else {
            return frame
        }
        return visibleFrame
    }

    static func reservationHeight(
        _ base: CGFloat,
        frame: CGRect,
        visibleFrame: CGRect,
        position: DockPosition
    ) -> CGFloat {
        guard position == .bottom, systemDockOccupiesBottom(frame: frame, visibleFrame: visibleFrame) else {
            return max(0, base)
        }
        return 0
    }
}

enum NativeDockAutoHideMirroring {
    /// System Dock auto-hide must not become SameDock's own auto-hide.
    /// Copying it makes SameDock slide away with the system Dock.
    static func shouldCopySystemAutoHide(showCompanionOnNativeDockScreen: Bool) -> Bool {
        !showCompanionOnNativeDockScreen
    }
}

enum NativeDockScreenToggle {
    static func canEnableEchoDock(
        isMirrorSecondary: Bool,
        isNativeDockScreen: Bool,
        allowNativeDockScreen: Bool
    ) -> Bool {
        !isMirrorSecondary && (allowNativeDockScreen || !isNativeDockScreen)
    }

    static func showsEchoDock(
        storedEnabled: Bool,
        isNativeDockScreen: Bool,
        allowNativeDockScreen: Bool
    ) -> Bool {
        storedEnabled && (allowNativeDockScreen || !isNativeDockScreen)
    }
}

enum NativeDockPlacementPolicy {
    // Wait for a real observation (or reserved Dock edge) on first launch.
    // A primary-screen guess can put a duplicate over the MacBook's Dock.
    static func mayShowCompanion(
        on display: UInt32,
        nativeDisplay: UInt32?,
        allowNativeDockScreen: Bool = false
    ) -> Bool {
        if allowNativeDockScreen { return true }
        guard let nativeDisplay else { return false }
        return display != nativeDisplay
    }

    /// A missing observation must not erase the last screen that still exists.
    /// Returning nil hides SameDock on every display.
    static func retainedNativeDisplay(
        observed: UInt32?,
        previous: UInt32?,
        inferred: UInt32?,
        available: Set<UInt32>
    ) -> UInt32? {
        excludedDisplay(observed: observed, previous: previous, inferred: inferred, available: available)
    }

    static func excludedDisplay(observed: UInt32?, previous: UInt32?, inferred: UInt32?, available: Set<UInt32>) -> UInt32? {
        [observed, previous, inferred].compactMap { $0 }.first { available.contains($0) }
    }
}
