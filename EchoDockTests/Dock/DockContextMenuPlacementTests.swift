import AppKit
import Testing
@testable import EchoDock

struct DockContextMenuPlacementTests {
    @Test func bottomExternalDisplayKeepsShortAndTallMenusAboveTheIcon() {
        let visible = NSRect(x: 0, y: -1080, width: 1920, height: 1055)
        let icon = NSRect(x: 800, y: -1072, width: 64, height: 56)
        let primary = NSRect(x: 0, y: 0, width: 1920, height: 1080)
        expectAboveIcon(
            menu: NSSize(width: 220, height: 48),
            icon: icon,
            visible: visible,
            other: primary
        )
        expectAboveIcon(
            menu: NSSize(width: 240, height: 360),
            icon: icon,
            visible: visible,
            other: primary
        )
    }

    @Test func verticallyStackedDisplayWithANegativeOriginDoesNotClipTheMenu() {
        let visible = NSRect(x: 0, y: -1440, width: 2560, height: 1400)
        let icon = NSRect(x: 1200, y: -1432, width: 72, height: 64)
        let primary = NSRect(x: 0, y: 0, width: 2560, height: 1440)
        expectAboveIcon(
            menu: NSSize(width: 180, height: 44),
            icon: icon,
            visible: visible,
            other: primary
        )
        expectAboveIcon(
            menu: NSSize(width: 260, height: 420),
            icon: icon,
            visible: visible,
            other: primary
        )
    }

    @Test func displayAboveThePrimaryKeepsTheMenuOnThatDisplay() {
        let visible = NSRect(x: 0, y: 1180, width: 1728, height: 1000)
        let icon = NSRect(x: 500, y: 1188, width: 64, height: 56)
        let primary = NSRect(x: 0, y: 0, width: 1728, height: 1080)
        expectAboveIcon(
            menu: NSSize(width: 200, height: 44),
            icon: icon,
            visible: visible,
            other: primary
        )
        expectAboveIcon(
            menu: NSSize(width: 220, height: 300),
            icon: icon,
            visible: visible,
            other: primary
        )
    }

    @Test func menuBesideANegativeHorizontalEdgeStaysOnTheLeftDisplay() {
        let visible = NSRect(x: -1920, y: 0, width: 1890, height: 1055)
        let icon = NSRect(x: -100, y: 8, width: 64, height: 56)
        let primary = NSRect(x: 0, y: 0, width: 1920, height: 1080)
        expectAboveIcon(
            menu: NSSize(width: 400, height: 280),
            icon: icon,
            visible: visible,
            other: primary
        )
    }

    @Test func cornerDisplayWithNegativeAxesContainsTheFullMenu() {
        let visible = NSRect(x: -1600, y: -1200, width: 1500, height: 1100)
        let icon = NSRect(x: -900, y: -1190, width: 48, height: 48)
        let neighbor = NSRect(x: 0, y: -1200, width: 1400, height: 1100)
        expectAboveIcon(
            menu: NSSize(width: 180, height: 300),
            icon: icon,
            visible: visible,
            other: neighbor
        )
    }

    @Test func tallMenuOnALowerDisplayDoesNotCrossIntoTheUpperDisplay() {
        let visible = NSRect(x: 0, y: -1080, width: 1920, height: 1055)
        let icon = NSRect(x: 400, y: -180, width: 64, height: 56)
        let upper = NSRect(x: 0, y: 0, width: 1920, height: 1080)
        let frame = DockContextMenuPlacement.menuFrame(
            menuSize: NSSize(width: 220, height: 400),
            anchorFrame: icon,
            visibleScreenFrame: visible
        )
        expectInside(frame, visible: visible, other: upper)
        #expect(frame.size == NSSize(width: 220, height: 400))
        #expect(frame.maxY <= visible.maxY - DockContextMenuPlacement.screenMargin)
    }

    private func expectAboveIcon(menu: NSSize, icon: NSRect, visible: NSRect, other: NSRect) {
        let frame = DockContextMenuPlacement.menuFrame(
            menuSize: menu,
            anchorFrame: icon,
            visibleScreenFrame: visible
        )
        expectInside(frame, visible: visible, other: other)
        #expect(frame.size == menu)
        #expect(frame.minY >= icon.maxY)
    }

    private func expectInside(_ frame: NSRect, visible: NSRect, other: NSRect) {
        let limits = visible.insetBy(
            dx: DockContextMenuPlacement.screenMargin,
            dy: DockContextMenuPlacement.screenMargin
        )
        #expect(frame.minX >= limits.minX - 0.01)
        #expect(frame.maxX <= limits.maxX + 0.01)
        #expect(frame.minY >= limits.minY - 0.01)
        #expect(frame.maxY <= limits.maxY + 0.01)
        #expect(!other.intersects(frame))
        #expect(frame.width > 1)
        #expect(frame.height > 1)
    }
}
