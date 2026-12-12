import CmuxMobileAuth
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
@testable import CmuxMobileShell

#if os(iOS)
import UIKit
/// The root tab bar stays while a finger is down on it and while the lift's release settles
/// (``TabBarHold``, ``ShellModel/tabBarPressed``), so the shell never hides it under a press: iOS 26
/// left the pressed item drawn 1.16x, clipped by its pill, when the bar hid under the finger (Aziz,
/// 2026-12-06). It hides once the release is still; with no finger on it, at once. The settle runs
/// on an injected clock (`UpdatingTestClock`), so these tests move time by hand.
@MainActor @Suite(.serialized) struct TabBarPressTests {
    func makeShell() -> ShellModel {
        let auth = CmuxMobileAuthModel.live(environment: ["CMUX_MOBILE_MOCK_AUTH": "1"], bundleIdentifier: "dev.cmux.mobile.tests",
                                            devTag: nil, devBuild: false)
        let defaults = UserDefaults(suiteName: "TabBarPressTests-\(UUID().uuidString)")!
        return ShellModel(store: .mock(), auth: auth, settings: SettingsStore(defaults: defaults), sidebar: SidebarModel(),
                          lastOpen: LastOpenMemory(load: { nil }, save: { _ in }), feedEnabled: false)
    }

    @Test func aPageOpenedUnderAPressKeepsTheBarUntilTheLift() throws {
        let shell = makeShell()
        shell.tab = .workspaces
        shell.tabBarPressed = true
        shell.workspacesPath = [try #require(shell.store.workspaces.first)]
        #expect(shell.showsTabBar(on: .workspaces, layout: .phone))
        shell.tabBarPressed = false
        #expect(!shell.showsTabBar(on: .workspaces, layout: .phone))
    }

    @Test func withNoPressThePageHidesTheBarAsBefore() throws {
        let shell = makeShell()
        shell.tab = .workspaces
        #expect(shell.showsTabBar(on: .workspaces, layout: .phone))
        shell.workspacesPath = [try #require(shell.store.workspaces.first)]
        #expect(!shell.showsTabBar(on: .workspaces, layout: .phone))
        shell.workspacesPath = []
        #expect(shell.showsTabBar(on: .workspaces, layout: .phone))
    }

    @Test func withNoFingerNothingIsHeld() async {
        let clock = UpdatingTestClock()
        let hold = TabBarHold(clock: clock)
        let changes = Changes()
        hold.changed = { changes.list.append($0) }
        await clock.advance(by: .seconds(5))
        #expect(!hold.holds, "no press: the enforcer hides the bar at once")
        #expect(!hold.isPressed)
        #expect(changes.list.isEmpty)
        hold.pressEnded()
        await clock.advance(by: .seconds(1))
        #expect(!hold.holds, "a lift with no press before it holds nothing")
        #expect(changes.list.isEmpty)
    }

    @Test func aPressHoldsTheBarUntilTheReleaseSettles() async {
        let clock = UpdatingTestClock()
        let hold = TabBarHold(clock: clock)
        let changes = Changes()
        hold.changed = { changes.list.append($0) }
        #expect(TabBarHold.settleTime == .milliseconds(500))
        hold.pressBegan()
        #expect(hold.holds && hold.isPressed)
        #expect(changes.list == [true], "the shell keeps the bar from the touch-down")
        await clock.advance(by: .seconds(3))
        #expect(hold.holds, "held for as long as the finger is down")
        hold.pressEnded()
        #expect(hold.holds && !hold.isPressed, "the lift's release still moves")
        await clock.advance(by: .milliseconds(499))
        #expect(hold.holds)
        #expect(changes.list == [true])
        await clock.advance(by: .milliseconds(1))
        #expect(!hold.holds, "the release is still: the bar may hide")
        #expect(changes.list == [true, false])
    }

    @Test func aNewPressDuringTheSettleKeepsTheHold() async {
        let clock = UpdatingTestClock()
        let hold = TabBarHold(clock: clock)
        let changes = Changes()
        hold.changed = { changes.list.append($0) }
        hold.pressBegan()
        hold.pressEnded()
        await clock.advance(by: .milliseconds(300))
        hold.pressBegan()
        await clock.advance(by: .seconds(2))
        #expect(hold.holds, "the first lift's settle was dropped: the second finger is still down")
        #expect(changes.list == [true], "one hold from the first touch-down, never released in between")
        hold.pressEnded()
        await clock.advance(by: .milliseconds(500))
        #expect(!hold.holds)
        #expect(changes.list == [true, false])
    }

    /// The system cancels the touch (a call, Control Center, the app leaving the screen): the
    /// watch ends the press as for a lift, so the bar's hide still goes through after the settle.
    @Test func aCancelledTouchEndsTheHoldAsALiftDoes() async {
        let clock = UpdatingTestClock()
        let watch = TabBarTouchWatch(hold: TabBarHold(clock: clock))
        #expect(!watch.cancelsTouchesInView && !watch.delaysTouchesBegan && !watch.delaysTouchesEnded,
                "the watch never takes, delays or cancels the bar's touches")
        watch.touchesBegan([], with: UIEvent())
        #expect(watch.hold.holds && watch.hold.isPressed)
        watch.touchesCancelled([], with: UIEvent())
        #expect(watch.lastEnd == "cancelled")
        #expect(watch.hold.holds && !watch.hold.isPressed)
        await clock.advance(by: .milliseconds(500))
        #expect(!watch.hold.holds, "a cancelled touch lets the hide through")
    }

    @Test func aLiftEndsTheHoldAfterTheSettle() async {
        let clock = UpdatingTestClock()
        let watch = TabBarTouchWatch(hold: TabBarHold(clock: clock))
        watch.touchesBegan([], with: UIEvent())
        watch.touchesEnded([], with: UIEvent())
        #expect(watch.lastEnd == "ended")
        #expect(watch.hold.holds)
        await clock.advance(by: .milliseconds(500))
        #expect(!watch.hold.holds)
    }
}

/// The hold's start (true) and end (false), in order.
@MainActor private final class Changes {
    var list: [Bool] = []
}
#endif
