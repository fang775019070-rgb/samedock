import AppKit
import CoreGraphics
import Foundation
import Testing
@testable import EchoDock

struct MoveToCurrentScreenTests {
    private let lower = MoveToCurrentScreenDisplay(
        id: "lower",
        frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
        visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 875)
    )
    private let upper = MoveToCurrentScreenDisplay(
        id: "upper",
        frame: CGRect(x: 0, y: 900, width: 1440, height: 900),
        visibleFrame: CGRect(x: 0, y: 900, width: 1440, height: 900)
    )
    private let left = MoveToCurrentScreenDisplay(
        id: "left",
        frame: CGRect(x: -1920, y: 0, width: 1920, height: 1080),
        visibleFrame: CGRect(x: -1920, y: 0, width: 1920, height: 1055)
    )
    private let primary = MoveToCurrentScreenDisplay(
        id: "primary",
        frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
        visibleFrame: CGRect(x: 0, y: 25, width: 1920, height: 1030)
    )

    @Test func windowAlreadyOnTheTargetScreenIsNotMoved() {
        let window = CGRect(x: 120, y: 1100, width: 640, height: 420)
        let decision = MoveToCurrentScreenPlacement.decide(
            windowFrame: window,
            screens: [lower, upper],
            targetID: upper.id
        )
        var moveCount = 0
        if case .move = decision { moveCount += 1 }
        #expect(decision == .inPlace)
        #expect(moveCount == 0)
    }

    @Test func crossScreenMovesAreCenteredInTheTargetVisibleFrame() {
        let upward = moved(
            CGRect(x: 80, y: 120, width: 640, height: 420),
            screens: [lower, upper],
            target: upper.id
        )
        #expect(upward.size == CGSize(width: 640, height: 420))
        expectCentered(upward, in: upper.visibleFrame)

        let rightward = moved(
            CGRect(x: -1500, y: 180, width: 700, height: 480),
            screens: [left, primary],
            target: primary.id
        )
        #expect(rightward.size == CGSize(width: 700, height: 480))
        expectCentered(rightward, in: primary.visibleFrame)

        let external = MoveToCurrentScreenDisplay(
            id: "external",
            frame: CGRect(x: 0, y: -1440, width: 2560, height: 1440),
            visibleFrame: CGRect(x: 0, y: -1360, width: 2560, height: 1336)
        )
        let ontoExternal = moved(
            CGRect(x: 40, y: 80, width: 900, height: 600),
            screens: [primary, external],
            target: external.id
        )
        #expect(ontoExternal.size == CGSize(width: 900, height: 600))
        expectCentered(ontoExternal, in: external.visibleFrame)
    }

    @Test func windowLargerThanTheTargetShrinksToTheVisibleFrame() {
        let big = MoveToCurrentScreenDisplay(
            id: "big",
            frame: CGRect(x: 0, y: 0, width: 3200, height: 2000),
            visibleFrame: CGRect(x: 0, y: 0, width: 3200, height: 2000)
        )
        let small = MoveToCurrentScreenDisplay(
            id: "small",
            frame: CGRect(x: 3200, y: 0, width: 1280, height: 800),
            visibleFrame: CGRect(x: 3200, y: 25, width: 1280, height: 750)
        )
        let destination = moved(
            CGRect(x: 100, y: 100, width: 2400, height: 1600),
            screens: [big, small],
            target: small.id
        )
        #expect(destination == small.visibleFrame)
        expectCentered(destination, in: small.visibleFrame)
    }

    @Test func quartzAndAppKitFramesRoundTripAcrossStackedAndNegativeDisplays() {
        let height: CGFloat = 1080
        let onPrimary = CGRect(x: 100, y: 100, width: 800, height: 600)
        let quartzPrimary = DisplayCoordinateConverter.flipping(onPrimary, primaryHeight: height)
        #expect(quartzPrimary == CGRect(x: 100, y: 380, width: 800, height: 600))
        #expect(DisplayCoordinateConverter.flipping(quartzPrimary, primaryHeight: height) == onPrimary)

        let above = CGRect(x: 40, y: 1300, width: 400, height: 300)
        #expect(DisplayCoordinateConverter.flipping(above, primaryHeight: height) == CGRect(x: 40, y: -520, width: 400, height: 300))

        let onLeft = CGRect(x: -1400, y: 200, width: 500, height: 400)
        #expect(DisplayCoordinateConverter.flipping(onLeft, primaryHeight: height) == CGRect(x: -1400, y: 480, width: 500, height: 400))

        let quartzWindow = CGRect(x: 100, y: 680, width: 400, height: 300)
        let appKitWindow = DisplayCoordinateConverter.flipping(quartzWindow, primaryHeight: height)
        let decision = MoveToCurrentScreenPlacement.decide(
            windowFrame: appKitWindow,
            screens: [lower, upper],
            targetID: upper.id
        )
        guard case let .move(destination) = decision else {
            Issue.record("Expected a cross-screen move")
            return
        }
        let quartzDestination = DisplayCoordinateConverter.flipping(destination, primaryHeight: height)
        #expect(destination.size == CGSize(width: 400, height: 300))
        expectCentered(destination, in: upper.visibleFrame)
        #expect(quartzDestination.origin.y < 0)
        let centeredQuartz = DisplayCoordinateConverter.flipping(
            CGRect(
                x: upper.visibleFrame.midX - 200,
                y: upper.visibleFrame.midY - 150,
                width: 400,
                height: 300
            ),
            primaryHeight: height
        )
        #expect(quartzDestination == centeredQuartz)
    }

    @Test func delayedRestoreWaitsThroughAnUnreadRoleAndMovesOnlyTheBoundWindow() {
        let started: TimeInterval = 10
        let wait = WindowRestoreWait.evaluate(
            startedAt: started,
            samples: [
                WindowRestoreSample(time: 10.10, minimized: true, role: "AXWindow"),
                WindowRestoreSample(time: 10.63, minimized: false, role: nil),
                WindowRestoreSample(time: 10.70, minimized: false, role: "AXWindow")
            ]
        )
        #expect(wait == .ready(at: 10.70))
        let destination = CGRect(x: 20, y: 40, width: 300, height: 200)
        let result = ThumbnailMoveSession.result(
            boundWindowID: "word-1",
            wait: wait,
            placement: .move(destination)
        )
        guard case let .move(windowID, frame) = result else {
            Issue.record("Expected the bound window to move")
            return
        }
        #expect(windowID == "word-1")
        #expect(frame == destination)
        #expect(ThumbnailMoveSession.result(boundWindowID: "other", wait: wait, placement: .move(destination)) != result)
    }

    @Test func missingAmbiguousExpiredAndTimedOutRestoresDoNotMove() {
        let tile = "Report.docx"
        let url = URL(fileURLWithPath: "/Users/test/Report.docx")
        let other = ThumbnailWindowCandidate(id: "other", title: "Other.docx", fileURL: URL(fileURLWithPath: "/Users/test/Other.docx"), minimized: true)
        #expect(ThumbnailWindowBinder.uniqueWindow(title: tile, fileURL: url, candidates: [other]) == nil)
        let twinA = ThumbnailWindowCandidate(id: "a", title: tile, fileURL: url, minimized: true)
        let twinB = ThumbnailWindowCandidate(id: "b", title: tile, fileURL: url, minimized: true)
        #expect(ThumbnailWindowBinder.uniqueWindow(title: tile, fileURL: url, candidates: [twinA, twinB]) == nil)
        let visible = ThumbnailWindowCandidate(id: "visible", title: tile, fileURL: url, minimized: false)
        #expect(ThumbnailWindowBinder.uniqueWindow(title: tile, fileURL: nil, candidates: [visible, twinA, twinB]) == nil)

        let unique = ThumbnailWindowBinder.uniqueWindow(title: "ignored", fileURL: url, candidates: [
            ThumbnailWindowCandidate(id: "only", title: "Report", fileURL: url, minimized: true),
            other
        ])
        #expect(unique?.id == "only")

        let started: TimeInterval = 0
        let timedOut = WindowRestoreWait.evaluate(
            startedAt: started,
            samples: [
                WindowRestoreSample(time: 0.63, minimized: false, role: nil),
                WindowRestoreSample(time: 1.40, minimized: false, role: nil)
            ]
        )
        #expect(timedOut == .timedOut)
        let superseded = WindowRestoreWait.evaluate(
            startedAt: started,
            samples: [WindowRestoreSample(time: 0.70, minimized: false, role: "AXWindow")],
            supersededAt: 0.40
        )
        #expect(superseded == .superseded)
        let disconnected = WindowRestoreWait.evaluate(
            startedAt: started,
            samples: [WindowRestoreSample(time: 0.70, minimized: false, role: "AXWindow")],
            screenConnected: false
        )
        #expect(disconnected == .screenUnavailable)

        for wait in [timedOut, superseded, disconnected] {
            let result = ThumbnailMoveSession.result(
                boundWindowID: "only",
                wait: wait,
                placement: .move(CGRect(x: 0, y: 0, width: 100, height: 100))
            )
            #expect(result == .stop)
            #expect(moveCount(result) == 0)
        }
        let unbound = ThumbnailMoveSession.result(
            boundWindowID: nil,
            wait: .ready(at: 0.7),
            placement: .move(CGRect(x: 0, y: 0, width: 100, height: 100))
        )
        #expect(unbound == .stop)
        #expect(moveCount(unbound) == 0)
        let inPlace = ThumbnailMoveSession.result(
            boundWindowID: "only",
            wait: .ready(at: 0.7),
            placement: .inPlace
        )
        #expect(moveCount(inPlace) == 0)
    }

    @Test func moveCommandAppearsOnlyForRunningAppsAndMinimizedThumbnails() throws {
        #expect(MoveToCurrentScreenMenuPolicy.command(for: application(section: .pinned, running: false), fileExists: { _ in true }) == nil)
        #expect(MoveToCurrentScreenMenuPolicy.command(for: application(section: .pinned, running: true), fileExists: { _ in false }) == nil)
        #expect(MoveToCurrentScreenMenuPolicy.command(for: shortcut(), fileExists: { _ in true }) == nil)

        let pinned = try #require(MoveToCurrentScreenMenuPolicy.command(
            for: application(section: .pinned, running: true),
            fileExists: { _ in true }
        ))
        let running = try #require(MoveToCurrentScreenMenuPolicy.command(
            for: application(section: .running, running: true),
            fileExists: { _ in true }
        ))
        let thumbnail = try #require(MoveToCurrentScreenMenuPolicy.command(
            for: minimizedThumbnail(),
            fileExists: { _ in false }
        ))
        #expect(pinned.action == .moveToCurrentScreen)
        #expect(pinned.isEnabled)
        #expect(pinned.title == L10n.text("dock.menu.moveToCurrentScreen"))
        #expect(running.action == .moveToCurrentScreen)
        #expect(thumbnail.action == .moveToCurrentScreen)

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
        #expect(try value("dock.menu.moveToCurrentScreen", "en") == "Move to This Screen")
        #expect(try value("dock.menu.moveToCurrentScreen", "zh-Hans") == "移到当前屏")
        #expect(try value("settings.general.moveWindowsToCurrentScreen", "en").isEmpty == false)
        #expect(try value("settings.general.moveWindowsToCurrentScreen", "zh-Hans").isEmpty == false)
        #expect(try value(StatusItemWindowTeleportMenu.titleKey, "en") == "Window Teleport")
        #expect(try value(StatusItemWindowTeleportMenu.titleKey, "zh-Hans") == "窗口瞬移")
        #expect(StatusItemWindowTeleportMenu.isChecked(moveWindowsToCurrentScreen: true))
        #expect(!StatusItemWindowTeleportMenu.isChecked(moveWindowsToCurrentScreen: false))
    }

    @Test func minimizedWindowIsPositionedBeforeItIsRestored() {
        let window = CGRect(x: 80, y: 120, width: 640, height: 420)
        let opening = ThumbnailRestoreOpening.make(
            minimizedFrame: window,
            screens: [lower, upper],
            targetID: upper.id
        )
        guard case let .prepositionThenUnminimize(destination) = opening else {
            Issue.record("Expected a pre-positioned restore")
            return
        }
        expectCentered(destination, in: upper.visibleFrame)
        #expect(opening.actions == [.writeFrame(destination), .unminimize])

        let alreadyThere = ThumbnailRestoreOpening.make(
            minimizedFrame: CGRect(x: 200, y: 1100, width: 640, height: 420),
            screens: [lower, upper],
            targetID: upper.id
        )
        #expect(alreadyThere == .unminimizeInPlace)
        #expect(alreadyThere.actions == [.unminimize])
        #expect(alreadyThere.actions.compactMap { action -> CGRect? in
            if case let .writeFrame(frame) = action { return frame }
            return nil
        }.isEmpty)
    }

    @Test func earlyRestorePollsAreDenserThanTheLaterOnes() {
        #expect(WindowRestorePolling.interval(elapsed: 0) == 0.016)
        #expect(WindowRestorePolling.interval(elapsed: 0.20) == 0.016)
        #expect(WindowRestorePolling.interval(elapsed: 0.50) == WindowRestorePolling.laterInterval)
        #expect(WindowRestorePolling.earlyInterval < 0.05)
        #expect(WindowRestorePolling.settleDelay <= 0.04)
        let started: TimeInterval = 10
        let stillWaiting = WindowRestoreWait.evaluate(
            startedAt: started,
            samples: [
                WindowRestoreSample(time: 10.016, minimized: true, role: "AXWindow"),
                WindowRestoreSample(time: 10.032, minimized: false, role: nil)
            ]
        )
        #expect(stillWaiting == .timedOut)
        let ready = WindowRestoreWait.evaluate(
            startedAt: started,
            samples: [
                WindowRestoreSample(time: 10.016, minimized: false, role: nil),
                WindowRestoreSample(time: 10.048, minimized: false, role: "AXWindow")
            ]
        )
        #expect(ready == .ready(at: 10.048))
    }

    @Test func restoreSnapBackIsRewrittenOnceAndFailuresDoNotKeepWriting() {
        let expected = CGRect(x: 400, y: 1100, width: 640, height: 420)
        let oldScreen = CGRect(x: 80, y: 120, width: 640, height: 420)
        let opening = ThumbnailRestoreOpening.prepositionThenUnminimize(expected)

        let snappedBack = ThumbnailRestoreScript.actions(
            opening: opening,
            wait: .ready(at: 0.7),
            immediate: expected,
            settled: oldScreen
        )
        #expect(snappedBack == [.writeFrame(expected), .unminimize, .writeFrame(expected)])

        let ignoredWhileMinimized = ThumbnailRestoreScript.actions(
            opening: opening,
            wait: .ready(at: 0.08),
            immediate: oldScreen,
            settled: expected
        )
        #expect(ignoredWhileMinimized == [.writeFrame(expected), .unminimize, .writeFrame(expected)])

        let stayedOnTarget = ThumbnailRestoreScript.actions(
            opening: opening,
            wait: .ready(at: 0.08),
            immediate: expected,
            settled: expected
        )
        #expect(stayedOnTarget == [.writeFrame(expected), .unminimize])

        let timedOut = ThumbnailRestoreScript.actions(
            opening: opening,
            wait: .timedOut,
            immediate: oldScreen,
            settled: oldScreen
        )
        #expect(timedOut == [.writeFrame(expected), .unminimize])

        #expect(ThumbnailRestoreScript.actions(opening: .stop, wait: .timedOut).isEmpty)
        #expect(ThumbnailRestoreOpening.make(
            minimizedFrame: nil,
            screens: [lower, upper],
            targetID: upper.id
        ) == .unminimizeThenPosition)
        let pulledBackTwice = RestoreFrameCorrection.postReadyWrites(
            immediate: oldScreen,
            settled: oldScreen,
            expected: expected
        )
        #expect(pulledBackTwice.count == 2)
        #expect(pulledBackTwice.allSatisfy { $0 == expected })
    }

    @MainActor
    @Test func moveToCurrentScreenDefaultsToOff() throws {
        let name = "MoveToCurrentScreenTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = PreferencesStore(defaults: defaults)
        #expect(!store.moveWindowsToCurrentScreen)
        #expect(!StatusItemWindowTeleportMenu.isChecked(moveWindowsToCurrentScreen: store.moveWindowsToCurrentScreen))
        store.moveWindowsToCurrentScreen = false
        #expect(!store.moveWindowsToCurrentScreen)
        #expect(StatusItemWindowTeleportMenu.state(moveWindowsToCurrentScreen: store.moveWindowsToCurrentScreen) == .off)
        store.moveWindowsToCurrentScreen = true
        #expect(StatusItemWindowTeleportMenu.state(moveWindowsToCurrentScreen: store.moveWindowsToCurrentScreen) == .on)
    }

    private func expectCentered(_ rect: CGRect, in visible: CGRect) {
        #expect(visible.contains(rect))
        #expect(abs(rect.midX - visible.midX) < 0.01)
        #expect(abs(rect.midY - visible.midY) < 0.01)
    }

    private func moved(_ window: CGRect, screens: [MoveToCurrentScreenDisplay], target: String) -> CGRect {
        let decision = MoveToCurrentScreenPlacement.decide(windowFrame: window, screens: screens, targetID: target)
        guard case let .move(frame) = decision else {
            Issue.record("Expected a move")
            return .zero
        }
        return frame
    }

    private func moveCount(_ result: ThumbnailMoveSession.Result) -> Int {
        if case .move = result { return 1 }
        return 0
    }

    private func application(section: DockItemSection, running: Bool) -> DockItem {
        DockItem(
            identity: ApplicationIdentity(rawValue: "app:\(section.rawValue)"),
            bundleIdentifier: "com.example.app",
            applicationURL: URL(fileURLWithPath: "/Applications/Example.app"),
            displayName: "Example",
            section: section,
            isRunning: running,
            isActive: false,
            isHidden: false,
            transientState: .normal
        )
    }

    private func minimizedThumbnail() -> DockItem {
        DockItem(
            identity: ApplicationIdentity(rawValue: "native:window"),
            bundleIdentifier: nil,
            applicationURL: URL(fileURLWithPath: "/Users/test/Report.docx"),
            displayName: "Report.docx",
            section: .files,
            kind: .nativeDockItem(id: "tile", isWindow: true),
            isRunning: false,
            isActive: false,
            isHidden: false,
            transientState: .normal
        )
    }

    private func shortcut() -> DockItem {
        DockItem(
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
    }
}
