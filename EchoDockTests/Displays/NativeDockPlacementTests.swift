import Foundation
import Testing
@testable import EchoDock

@Suite struct NativeDockPlacementTests {
    @Test func neverPlacesACompanionUntilTheNativeScreenIsKnown() {
        #expect(!NativeDockPlacementPolicy.mayShowCompanion(on: 1, nativeDisplay: nil))
        #expect(!NativeDockPlacementPolicy.mayShowCompanion(on: 2, nativeDisplay: 2))
        #expect(NativeDockPlacementPolicy.mayShowCompanion(on: 1, nativeDisplay: 2))
    }
    @Test func followsNativeDockInsteadOfMainScreenAndKeepsOtherScreens() {
        let screens: Set<UInt32> = [1, 2, 3]
        let first = NativeDockPlacementPolicy.excludedDisplay(observed: 2, previous: nil, inferred: 1, available: screens)
        #expect(first == 2)
        #expect(screens.filter { $0 != first } == Set([1, 3]))
        #expect(NativeDockPlacementPolicy.excludedDisplay(observed: 3, previous: first, inferred: 1, available: screens) == 3)
    }
    @Test func retainsObservationAcrossTransitionsButDropsDisconnectedScreen() {
        #expect(NativeDockPlacementPolicy.excludedDisplay(observed: nil, previous: 2, inferred: 1, available: [1, 2]) == 2)
        #expect(NativeDockPlacementPolicy.excludedDisplay(observed: nil, previous: 2, inferred: 1, available: [1]) == 1)
        #expect(NativeDockPlacementPolicy.excludedDisplay(observed: nil, previous: nil, inferred: nil, available: [1, 2]) == nil)
    }

    @Test func hiddenDockKeepsTheLastKnownScreenInsteadOfClearingIt() {
        let screens: Set<UInt32> = [10, 20]
        let retained = NativeDockPlacementPolicy.retainedNativeDisplay(
            observed: nil,
            previous: 20,
            inferred: nil,
            available: screens
        )
        #expect(retained == 20)
        #expect(NativeDockPlacementPolicy.mayShowCompanion(on: 10, nativeDisplay: retained) == true)
        #expect(NativeDockPlacementPolicy.mayShowCompanion(on: 20, nativeDisplay: retained) == false)
    }

    @Test func companionCanShareTheNativeDockScreenOnlyWhenAsked() {
        #expect(!NativeDockPlacementPolicy.mayShowCompanion(on: 20, nativeDisplay: 20, allowNativeDockScreen: false))
        #expect(NativeDockPlacementPolicy.mayShowCompanion(on: 20, nativeDisplay: 20, allowNativeDockScreen: true))
        #expect(NativeDockPlacementPolicy.mayShowCompanion(on: 10, nativeDisplay: 20, allowNativeDockScreen: true))
        #expect(NativeDockPlacementPolicy.mayShowCompanion(on: 10, nativeDisplay: nil, allowNativeDockScreen: true))
    }

    @Test func nativeDockScreenToggleStaysLockedUntilThePreferenceAllowsIt() {
        #expect(!NativeDockScreenToggle.canEnableEchoDock(
            isMirrorSecondary: false, isNativeDockScreen: true, allowNativeDockScreen: false))
        #expect(NativeDockScreenToggle.canEnableEchoDock(
            isMirrorSecondary: false, isNativeDockScreen: true, allowNativeDockScreen: true))
        #expect(!NativeDockScreenToggle.canEnableEchoDock(
            isMirrorSecondary: true, isNativeDockScreen: false, allowNativeDockScreen: true))
        #expect(!NativeDockScreenToggle.showsEchoDock(
            storedEnabled: true, isNativeDockScreen: true, allowNativeDockScreen: false))
        #expect(NativeDockScreenToggle.showsEchoDock(
            storedEnabled: true, isNativeDockScreen: true, allowNativeDockScreen: true))
        #expect(!NativeDockScreenToggle.showsEchoDock(
            storedEnabled: false, isNativeDockScreen: true, allowNativeDockScreen: true))
    }

    @Test func sameDockReservesTheBottomEdgeOnlyAfterTheSystemDockLeavesIt() {
        let frame = CGRect(x: 0, y: -956, width: 1470, height: 956)
        let occupied = CGRect(x: 0, y: -875, width: 1470, height: 845)
        let hidden = CGRect(x: 0, y: -956, width: 1470, height: 926)
        #expect(CompanionEdgeClearance.systemDockOccupiesBottom(frame: frame, visibleFrame: occupied))
        #expect(!CompanionEdgeClearance.systemDockOccupiesBottom(frame: frame, visibleFrame: hidden))
        #expect(CompanionEdgeClearance.panelDisplayRect(frame: frame, visibleFrame: occupied, position: .bottom) == occupied)
        #expect(CompanionEdgeClearance.panelDisplayRect(frame: frame, visibleFrame: hidden, position: .bottom) == frame)
        #expect(CompanionEdgeClearance.reservationHeight(79, frame: frame, visibleFrame: occupied, position: .bottom) == 0)
        #expect(CompanionEdgeClearance.reservationHeight(79, frame: frame, visibleFrame: hidden, position: .bottom) == 79)
    }

    @Test func sharingTheNativeDockScreenSkipsThumbnailsButNotTheReadAndDoesNotRelocateTheEdge() {
        #expect(!NativeDockPrivacyPolicy.allowsThumbnailCapture(userEnabled: true, showCompanionOnNativeDockScreen: true))
        #expect(NativeDockPrivacyPolicy.allowsThumbnailCapture(userEnabled: true, showCompanionOnNativeDockScreen: false))
        #expect(!NativeDockPrivacyPolicy.allowsThumbnailCapture(userEnabled: false, showCompanionOnNativeDockScreen: false))
        var policy = NativeDockPrivacyPolicy()
        policy.enabled = true
        policy.panelsEnabled = true
        policy.hasAvailableDisplay = true
        policy.thumbnailsEnabled = false
        #expect(policy.mayRead)
        #expect(!policy.mayCapture(permissionGranted: true))
        #expect(!NativeDockLockGeometry.allowsEdgeRelocation(showCompanionOnNativeDockScreen: true))
        #expect(NativeDockLockGeometry.allowsEdgeRelocation(showCompanionOnNativeDockScreen: false))
    }

    @Test func forcedVisibleCompanionKeepsWindowReservationDespiteLeftoverAutoHide() {
        #expect(WindowReservationConfiguration.isActive(
            reserveSpace: true, dockEnabled: true, autoHide: true, companionStaysVisible: true))
        #expect(!WindowReservationConfiguration.isActive(
            reserveSpace: true, dockEnabled: true, autoHide: true, companionStaysVisible: false))
        #expect(!WindowReservationConfiguration.isActive(
            reserveSpace: false, dockEnabled: true, autoHide: true, companionStaysVisible: true))
        let frame = CGRect(x: 0, y: -956, width: 1470, height: 956)
        let occupied = CGRect(x: 0, y: -875, width: 1470, height: 845)
        #expect(CompanionEdgeClearance.reservationHeight(79, frame: frame, visibleFrame: occupied, position: .bottom) == 0)
    }

    @Test func nativeDockScreenModeDoesNotInheritSystemAutoHide() {
        #expect(!NativeDockAutoHideMirroring.shouldCopySystemAutoHide(showCompanionOnNativeDockScreen: true))
        #expect(NativeDockAutoHideMirroring.shouldCopySystemAutoHide(showCompanionOnNativeDockScreen: false))
        #expect(DockPanelPresentationPolicy.mode(
            autoHide: true,
            autoHideInFullScreen: false,
            isFullScreenActive: false,
            forceVisible: true
        ) == .alwaysVisible)
        #expect(DockPanelPresentationPolicy.mode(
            autoHide: true,
            autoHideInFullScreen: false,
            isFullScreenActive: false
        ) == .autoHidden)
        #expect(DockPanelPresentationPolicy.mode(
            autoHide: true,
            autoHideInFullScreen: true,
            isFullScreenActive: true,
            forceVisible: true
        ) == .suppressed)
    }

    @MainActor
    @Test func companionOnNativeDockScreenDefaultsToOff() throws {
        let name = "NativeDockPlacementTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = PreferencesStore(defaults: defaults)
        #expect(!store.showCompanionOnNativeDockScreen)
        store.showCompanionOnNativeDockScreen = true
        #expect(store.showCompanionOnNativeDockScreen)
    }
}

extension NativeDockPlacementTests {
    @MainActor @Test func builtInDisplayRequiresOptInAndRemembersIt() throws {
        let name = "DisplayDefaults.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let store = PreferencesStore(defaults: defaults)
        let screens = [true, false].map { builtIn in
            DisplayDescriptor(identity: DisplayIdentity(rawValue: builtIn ? "internal" : "external"),
                displayID: builtIn ? 1 : 2, localizedName: "Test", frame: .zero,
                isMain: !builtIn, isBuiltIn: builtIn, mirroredDisplayID: nil)
        }
        store.registerDisplays([screens[0]])
        store.registerDisplays(screens)
        #expect(!store.permitsNativeDockScreen(screens[0]))
        #expect(store.permitsNativeDockScreen(screens[1]))
        for native in [nil, UInt32(1), UInt32(2)] {
            #expect(NativeDockPlacementPolicy.mayShowCompanion(on: 2, nativeDisplay: native,
                allowNativeDockScreen: store.permitsNativeDockScreen(screens[1])))
        }
        #expect(!store.moveWindowsToCurrentScreen)
        #expect(!store.isDisplayEnabled(screens[0].identity))
        #expect(store.isDisplayEnabled(screens[1].identity))
        #expect(!TeleportSetup.apply(store: store, screens: screens, confirmed: false, autoHide: true))
        #expect(!TeleportSetup.apply(store: store, screens: screens, confirmed: true, autoHide: false))
        #expect(!store.moveWindowsToCurrentScreen && !store.showCompanionOnNativeDockScreen)
        #expect(!store.isDisplayEnabled(screens[0].identity))
        #expect(TeleportSetup.apply(store: store, screens: screens, confirmed: true, autoHide: true))
        #expect(store.showCompanionOnNativeDockScreen)
        let restored = PreferencesStore(defaults: defaults)
        restored.registerDisplays(screens)
        #expect(restored.isDisplayEnabled(screens[0].identity))
        #expect(restored.moveWindowsToCurrentScreen)
    }
}
