import AppKit
@testable import CmuxNextBrowser
import Foundation
import Testing

/// Cmd-W on a pane's shown web tab landed on another web tab of the pane although the App's close rule had chosen a
/// tab that is no web page (a chat), whenever the pane held two or more other web tabs. Chromium's tab strip, having
/// lost its active tab, activates a neighbour itself and reports it in the same notification; the host took that for
/// an extension switching the window's tab and asked the App to select it. Which tab a pane shows after a close is
/// the App's rule alone, so that one activation selects nothing. An activation an extension makes still selects.
extension CEFSparePageSuites {
    @MainActor @Suite struct CEFCloseSuccessorTests {
        typealias Fixture = CEFSparePageSuites.CEFSparePageTests

        /// A pane showing browser 10 with two more web tabs behind it (40, 41) in the same window, and what the
        /// three ask the App for from here on.
        private static func pane(_ runtime: CEFRuntime) async throws -> (CEFPaneHost, ActivationRecorder) {
            let (host, shown, _) = try Fixture.liveHost(runtime)
            for browser in [Int32(40), 41] {
                SpareSpy.windows[browser] = 1
                host.adoptChromiumTab(browser: browser, disposition: .backgroundTab)
            }
            // The adoptions' own turn: the shown tab is the window's active tab again.
            for _ in 0..<20 { await Task.yield() }
            #expect(host.lastActivated == 10)
            let recorder = ActivationRecorder()
            let second = try #require(runtime.tabsByBrowser[40])
            let third = try #require(runtime.tabsByBrowser[41])
            for tab in [shown, second, third] { tab.delegate = recorder }
            return (host, recorder)
        }

        @Test func theNeighbourChromiumActivatesAfterItsActiveTabClosedIsNotSelected() async throws {
            let (runtime, root) = try Fixture.runtime()
            defer { Fixture.tearDown(runtime, root) }
            let (host, recorder) = try await Self.pane(runtime)

            // The shown tab closes: the strip loses it and activates its neighbour, then the browser closes.
            runtime.handle(.tab(.removed, browser: 10, window: 1, value: 0))
            runtime.handle(.tab(.activated, browser: 40, window: 1, value: 0))
            runtime.handle(.beforeClose(browser: 10))
            for _ in 0..<20 { await Task.yield() }

            #expect(recorder.activations.isEmpty, "Chromium's own pick of the closed tab's successor selected a tab over the App's close rule")
            #expect(host.lastActivated == 40, "the window's active tab is the one Chromium activated")
            #expect(host.closedActive == nil)

            // An extension switches the window's tab afterwards: that one is a choice, and selects.
            let third = try #require(runtime.tabsByBrowser[41])
            runtime.handle(.tab(.activated, browser: 41, window: 1, value: 0))
            for _ in 0..<20 where recorder.activations.isEmpty { await Task.yield() }
            #expect(recorder.activations == [third.id])
        }

        @Test func anActivationWithNoActiveTabLostStillSelects() async throws {
            let (runtime, root) = try Fixture.runtime()
            defer { Fixture.tearDown(runtime, root) }
            let (host, recorder) = try await Self.pane(runtime)

            // A background tab leaves the strip: the window's active tab stays, Chromium picks nothing.
            runtime.handle(.tab(.removed, browser: 41, window: 1, value: 0))
            #expect(host.closedActive == nil)
            // An extension switches the window's tab.
            let second = try #require(runtime.tabsByBrowser[40])
            runtime.handle(.tab(.activated, browser: 40, window: 1, value: 0))
            for _ in 0..<20 where recorder.activations.isEmpty { await Task.yield() }

            #expect(recorder.activations == [second.id])
        }

        @Test func aLossChromiumNamedNoSuccessorForEndsWithItsBrowser() async throws {
            let (runtime, root) = try Fixture.runtime()
            defer { Fixture.tearDown(runtime, root) }
            let (host, recorder) = try await Self.pane(runtime)

            runtime.handle(.tab(.removed, browser: 10, window: 1, value: 0))
            #expect(host.closedActive == 10)
            runtime.handle(.beforeClose(browser: 10))
            #expect(host.closedActive == nil)
            // Later, an extension switches the window's tab: not that loss's successor.
            let second = try #require(runtime.tabsByBrowser[40])
            runtime.handle(.tab(.activated, browser: 40, window: 1, value: 0))
            for _ in 0..<20 where recorder.activations.isEmpty { await Task.yield() }

            #expect(recorder.activations == [second.id])
        }
    }
}

/// The tabs that asked the App to select them, in order.
@MainActor private final class ActivationRecorder: BrowserTabDelegate {
    var activations: [BrowserTabID] = []
    func browserTab(_ tab: any BrowserTab, didRequest intent: BrowserTabIntent) {
        if case .activate = intent { activations.append(tab.id) }
    }
}
