import CoreGraphics
import Testing
@testable import EchoDock

/// T270LG main display at 1920x1080 points with the native Dock on another
/// screen: the system visible frame reaches the bottom, so Excel opened its
/// workbook window under the companion Dock (installed 1.1.8 left it there
/// because the window was not exactly maximized or tiled).
struct WindowAppearingReservationTests {
    private let id = DisplayIdentity(rawValue: "main")
    private var display: WindowReservationDisplayGeometry {
        WindowReservationDisplayGeometry(
            identity: id,
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: 30, width: 1920, height: 1050),
            reservedHeight: WindowReservationMetrics.reservedHeight(iconSize: 55))
    }
    // SameDock body (resting glass) in AX coordinates, as on this Mac.
    private var body: WindowEdgeSnapRegion {
        WindowEdgeSnapRegion(displayIdentity: id, frame: CGRect(x: 365, y: 995, width: 1190, height: 79))
    }

    @Test func largeFreeFormWindowUnderTheDockIsShortenedKeepingItsTop() throws {
        // Not on the tile grid, so the maximized/tiled rule ignores it.
        let excel = CGRect(x: 37, y: 52, width: 1810, height: 1028)
        #expect(WindowReservationGeometryPolicy.adjustment(for: excel, displays: [display]) == nil)
        let a = try #require(WindowReservationGeometryPolicy.appearingWindowAdjustment(
            for: excel, displays: [display], regions: [body]))
        #expect(a.targetFrame.minY == 52)
        #expect(a.targetFrame.minX == 37 && a.targetFrame.width == 1810)
        #expect(a.targetFrame.maxY == display.availableFrame.maxY)
        #expect(a.targetFrame.maxY <= body.frame.minY)
    }

    @Test func windowThatFitsAboveTheDockIsMovedUpNotResized() throws {
        let w = CGRect(x: 500, y: 500, width: 800, height: 560)
        let a = try #require(WindowReservationGeometryPolicy.appearingWindowAdjustment(
            for: w, displays: [display], regions: [body]))
        #expect(a.targetFrame.size == w.size)
        #expect(a.targetFrame.maxY == display.availableFrame.maxY)
    }

    @Test func windowsTheDockDoesNotCoverAreLeftAlone() {
        // Beside the Dock bar, above it, or full screen.
        #expect(WindowReservationGeometryPolicy.appearingWindowAdjustment(
            for: CGRect(x: 0, y: 600, width: 340, height: 480), displays: [display], regions: [body]) == nil)
        #expect(WindowReservationGeometryPolicy.appearingWindowAdjustment(
            for: CGRect(x: 400, y: 100, width: 900, height: 700), displays: [display], regions: [body]) == nil)
        #expect(WindowReservationGeometryPolicy.appearingWindowAdjustment(
            for: CGRect(x: 0, y: 0, width: 1920, height: 1080), displays: [display], regions: [body]) == nil)
    }

    @Test func windowsOnAScreenWithoutTheCompanionAreLeftAlone() {
        // e.g. the built-in display hosting the native Dock.
        #expect(WindowReservationGeometryPolicy.appearingWindowAdjustment(
            for: CGRect(x: 300, y: 1200, width: 1000, height: 836), displays: [display], regions: [body]) == nil)
    }

    @Test func tinyLeftoverHeightIsNotForced() {
        let w = CGRect(x: 500, y: 960, width: 600, height: 120)
        // Moving up fits, so it moves rather than shrinks.
        let moved = WindowReservationGeometryPolicy.appearingWindowAdjustment(for: w, displays: [display], regions: [body])
        #expect(moved?.targetFrame.height == 120)
        // A display too short to keep 160 pt above the Dock: leave it.
        let short = WindowReservationDisplayGeometry(identity: id, frame: CGRect(x: 0, y: 0, width: 1920, height: 300),
            visibleFrame: CGRect(x: 0, y: 30, width: 1920, height: 270), reservedHeight: 116)
        let shortBody = WindowEdgeSnapRegion(displayIdentity: id, frame: CGRect(x: 365, y: 215, width: 1190, height: 79))
        #expect(WindowReservationGeometryPolicy.appearingWindowAdjustment(
            for: CGRect(x: 100, y: 30, width: 1700, height: 270), displays: [short], regions: [shortBody]) == nil)
    }

    /// Built-in screen measured with SameDock 2026120102. AX/CG frame
    /// `(255, 1080, 1470, 956)`, companion `(515, 1951, 949, 79)`. Excel
    /// “示例表格” `(255, 1113, 1470, 923)` is the system visible frame,
    /// so its bottom is the physical bottom and it covers the companion by 85pt.
    @Test func excelDocumentOnTheBuiltinScreenStopsAtMaxY1950() throws {
        let builtin = WindowReservationDisplayGeometry(
            identity: DisplayIdentity(rawValue: "built-in"),
            frame: CGRect(x: 255, y: 1080, width: 1470, height: 956),
            visibleFrame: CGRect(x: 255, y: 1113, width: 1470, height: 923),
            reservedHeight: 86)
        let region = WindowEdgeSnapRegion(
            displayIdentity: builtin.identity,
            frame: CGRect(x: 515, y: 1951, width: 949, height: 79))
        let excel = CGRect(x: 255, y: 1113, width: 1470, height: 923)
        #expect(excel.maxY - region.frame.minY == 85)
        // A published region keeps this screen, including when it hosts the system Dock.
        let reserved = try #require(WindowReservationGeometryPolicy.visibleCompanionGeometry(builtin, regions: [region]))
        #expect(WindowReservationGeometryPolicy.visibleCompanionGeometry(builtin, regions: []) == nil)
        #expect(reserved.reservedHeight == 86)
        let adjustment = try #require(WindowReservationGeometryPolicy.adjustment(for: excel, displays: [reserved]))
        #expect(adjustment.targetFrame.maxY == 1950)
        #expect(adjustment.targetFrame.minY == excel.minY)
        #expect(adjustment.targetFrame.width == excel.width)
    }

    @Test func visibleCompanionOnTheNativeDockScreenIsIncludedInGeometries() throws {
        let builtin = WindowReservationDisplayGeometry(
            identity: DisplayIdentity(rawValue: "built-in"),
            frame: CGRect(x: 255, y: 1080, width: 1470, height: 956),
            visibleFrame: CGRect(x: 255, y: 1113, width: 1470, height: 923),
            reservedHeight: 86)
        let region = WindowEdgeSnapRegion(
            displayIdentity: builtin.identity,
            frame: CGRect(x: 515, y: 1951, width: 949, height: 79))
        let included = try #require(WindowReservationGeometryPolicy.visibleCompanionGeometry(
            builtin, regions: [region]))
        #expect(included.identity == builtin.identity)
        #expect(WindowReservationGeometryPolicy.visibleCompanionGeometry(builtin, regions: []) == nil)
    }

    /// Right display Cocoa `(1725, -916, 1032, 916)`, top flush with the main
    /// display's bottom. In the AX space used above that is `(1725, 1080, 1032, 916)`.
    /// Word “示例文档” `(1759, 1110, 959, 840)` overlaps the companion
    /// `(1766, 1911, 949, 79)` by 39pt and is neither maximized nor tiled.
    @Test func wordDocumentOnTheRightScreenStopsAtMaxY1910() throws {
        let external = WindowReservationDisplayGeometry(
            identity: DisplayIdentity(rawValue: "right"),
            frame: CGRect(x: 1725, y: 1080, width: 1032, height: 916),
            visibleFrame: CGRect(x: 1725, y: 1080, width: 1032, height: 916),
            reservedHeight: 86)
        let region = WindowEdgeSnapRegion(
            displayIdentity: external.identity,
            frame: CGRect(x: 1766, y: 1911, width: 949, height: 79))
        let word = CGRect(x: 1759, y: 1110, width: 959, height: 840)
        #expect(word.maxY - region.frame.minY == 39)
        let reserved = try #require(WindowReservationGeometryPolicy.visibleCompanionGeometry(external, regions: [region]))
        #expect(reserved.reservedHeight == 86)
        #expect(WindowReservationGeometryPolicy.adjustment(for: word, displays: [reserved]) == nil)
        let adjustment = try #require(WindowReservationGeometryPolicy.appearingWindowAdjustment(
            for: word, displays: [reserved], regions: [region]))
        #expect(adjustment.targetFrame.maxY == 1910)
        #expect(adjustment.targetFrame.minX == word.minX)
        #expect(adjustment.targetFrame.width == word.width)
        #expect(adjustment.targetFrame.minY == word.minY)
    }

    /// Built-in workbook zoomed to the system visible frame. The short 0.45s
    /// retries can finish while Excel is still restoring that frame; it stays
    /// pending for a slower retry and for app activation. Clicking the window
    /// or letting Office write the visible frame back is not a user drag.
    @Test func builtinZoomedExcelRemainsPendingAfterTheShortRetriesFail() throws {
        let builtin = WindowReservationDisplayGeometry(
            identity: DisplayIdentity(rawValue: "built-in"),
            frame: CGRect(x: 255, y: 1080, width: 1470, height: 956),
            visibleFrame: CGRect(x: 255, y: 1113, width: 1470, height: 923),
            reservedHeight: 86)
        let region = WindowEdgeSnapRegion(
            displayIdentity: builtin.identity,
            frame: CGRect(x: 515, y: 1951, width: 949, height: 79))
        let excel = CGRect(x: 255, y: 1113, width: 1470, height: 923)
        let reserved = try #require(WindowReservationGeometryPolicy.visibleCompanionGeometry(builtin, regions: [region]))
        let adjustment = try #require(WindowReservationGeometryPolicy.adjustment(for: excel, displays: [reserved]))
        #expect(adjustment.targetFrame.maxY == 1950)
        #expect(excel.maxY == 2036)
        #expect(WindowReservationPlacementPolicy.isVisibleFrameZoom(excel, on: reserved))
        #expect(!WindowReservationRetryPolicy.writeClearedDock(appliedMaxY: excel.maxY, targetMaxY: 1950))
        #expect(!WindowReservationRetryPolicy.shouldRetry(
            writeClearedDock: false,
            userDriven: false,
            previousAttempts: WindowReservationRetryPolicy.maximumAttempts))
        #expect(WindowReservationRetryPolicy.followUpDelay >= 1.5)
        #expect(WindowReservationRetryPolicy.followUpDelay <= 2)
        #expect(WindowReservationRetryPolicy.shouldScheduleFollowUp(
            writeClearedDock: false,
            userPlaced: false,
            isVisibleFrameZoom: true,
            shortAttemptsExhausted: true,
            followUpAttempts: 0))
        #expect(WindowReservationRetryPolicy.shouldScheduleFollowUp(
            writeClearedDock: false,
            userPlaced: false,
            isVisibleFrameZoom: true,
            shortAttemptsExhausted: true,
            followUpAttempts: WindowReservationRetryPolicy.maximumFollowUpAttempts - 1))
        #expect(!WindowReservationRetryPolicy.shouldScheduleFollowUp(
            writeClearedDock: false,
            userPlaced: false,
            isVisibleFrameZoom: true,
            shortAttemptsExhausted: true,
            followUpAttempts: WindowReservationRetryPolicy.maximumFollowUpAttempts))
        #expect(WindowReservationRetryPolicy.shouldRetryOnActivation(
            userPlaced: false,
            isVisibleFrameZoom: true,
            followUpAttempts: 0,
            alreadyCleared: false))
        #expect(!WindowReservationPlacementPolicy.shouldRecordUserPlacement(
            frameChanged: true,
            mouseDriven: true,
            isVisibleFrameZoom: true))
    }

    @Test func userDraggedWindowIsStillNotPushed() {
        let builtin = WindowReservationDisplayGeometry(
            identity: DisplayIdentity(rawValue: "built-in"),
            frame: CGRect(x: 255, y: 1080, width: 1470, height: 956),
            visibleFrame: CGRect(x: 255, y: 1113, width: 1470, height: 923),
            reservedHeight: 86)
        let dragged = CGRect(x: 400, y: 1400, width: 700, height: 420)
        #expect(!WindowReservationPlacementPolicy.isVisibleFrameZoom(dragged, on: builtin))
        #expect(WindowReservationPlacementPolicy.shouldRecordUserPlacement(
            frameChanged: true,
            mouseDriven: true,
            isVisibleFrameZoom: false))
        #expect(!WindowReservationRetryPolicy.shouldRetry(
            writeClearedDock: false,
            userDriven: true,
            previousAttempts: 0))
        #expect(!WindowReservationRetryPolicy.shouldScheduleFollowUp(
            writeClearedDock: false,
            userPlaced: true,
            isVisibleFrameZoom: false,
            shortAttemptsExhausted: true,
            followUpAttempts: 0))
        #expect(!WindowReservationRetryPolicy.shouldRetryOnActivation(
            userPlaced: true,
            isVisibleFrameZoom: false,
            followUpAttempts: 0,
            alreadyCleared: false))
    }

    /// Main-screen workbook already sitting on the reserved bottom (maxY 994).
    /// Confirming it stayed clear is not another failure and must not schedule
    /// another write.
    @Test func alreadyClearedMainScreenWindowIsNotAFailure() {
        let main = WindowReservationDisplayGeometry(
            identity: DisplayIdentity(rawValue: "main"),
            frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            visibleFrame: CGRect(x: 0, y: 30, width: 1920, height: 1050),
            reservedHeight: 86)
        let cleared = CGRect(x: 0, y: 30, width: 1920, height: 964)
        #expect(cleared.maxY == 994)
        #expect(main.availableFrame.maxY == 994)
        #expect(WindowReservationGeometryPolicy.adjustment(for: cleared, displays: [main]) == nil)
        #expect(WindowReservationRetryPolicy.writeClearedDock(appliedMaxY: cleared.maxY, targetMaxY: 994))
        #expect(!WindowReservationPlacementPolicy.isVisibleFrameZoom(cleared, on: main))
        #expect(!WindowReservationRetryPolicy.shouldRetry(
            writeClearedDock: true,
            userDriven: false,
            previousAttempts: 0))
        #expect(!WindowReservationRetryPolicy.shouldScheduleFollowUp(
            writeClearedDock: true,
            userPlaced: false,
            isVisibleFrameZoom: false,
            shortAttemptsExhausted: true,
            followUpAttempts: 0))
        #expect(!WindowReservationRetryPolicy.shouldRetryOnActivation(
            userPlaced: false,
            isVisibleFrameZoom: false,
            followUpAttempts: 0,
            alreadyCleared: true))
    }

    /// Excel on the built-in screen shrinks height; the primary order is
    /// size-then-position. When that write leaves maxY at 2036, the same pass
    /// must try height-only (no position write) and then position-then-size
    /// before the attempt is counted failed. A cleared primary write gets no
    /// alternate rewrite (Chrome on the same screen).
    @Test func officeWriteThatLeavesMaxYUnchangedGetsAlternateStrategies() {
        let current = CGRect(x: 0, y: 1113, width: 1470, height: 923)
        let target = CGRect(x: 0, y: 1113, width: 1470, height: 837)
        #expect(current.maxY == 2036)
        #expect(target.maxY == 1950)
        let primary = WindowReservationFrameApplyPolicy.primary(current: current, target: target)
        #expect(primary == .sizeThenPosition)
        #expect(WindowReservationFrameApplyPolicy.alternates(
            after: primary,
            writeClearedDock: false) == [.heightOnlyKeepTop, .positionThenSize])
        #expect(WindowReservationFrameApplyPolicy.alternates(
            after: primary,
            writeClearedDock: true).isEmpty)
        #expect(WindowReservationFrameApplyPolicy.strategiesForApply(
            current: current,
            target: target) == [.sizeThenPosition])
    }

    @Test func successfulPrimaryWriteIsNotRewrittenWithAlternates() {
        let current = CGRect(x: 100, y: 1200, width: 800, height: 700)
        let target = CGRect(x: 100, y: 1200, width: 800, height: 650)
        let primary = WindowReservationFrameApplyPolicy.primary(current: current, target: target)
        #expect(primary == .sizeThenPosition)
        // Chrome cleared on the first write — do not fire height-only or reorder.
        #expect(WindowReservationFrameApplyPolicy.alternates(
            after: primary,
            writeClearedDock: true).isEmpty)
        #expect(WindowReservationRetryPolicy.writeClearedDock(
            appliedMaxY: target.maxY,
            targetMaxY: target.maxY))
    }

    @Test func growingWindowUsesPositionThenSizePrimary() {
        let current = CGRect(x: 40, y: 100, width: 400, height: 300)
        let target = CGRect(x: 40, y: 80, width: 500, height: 400)
        #expect(WindowReservationFrameApplyPolicy.primary(
            current: current,
            target: target) == .positionThenSize)
        #expect(WindowReservationFrameApplyPolicy.alternates(
            after: .positionThenSize,
            writeClearedDock: false) == [.heightOnlyKeepTop, .sizeThenPosition])
    }

}
