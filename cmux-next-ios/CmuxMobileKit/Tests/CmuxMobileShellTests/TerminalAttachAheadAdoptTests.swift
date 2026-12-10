#if os(iOS)
import CmuxMobileModel
import CmuxMobileTerminal
import CmuxMobileWorkspaces
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileShell

/// The terminal pages' side of the warm ahead: a touch starts one attach (no host, no surface,
/// not in the warm set of shown tabs), the page built after the lift adopts that session instead
/// of asking for its own, a scroll lets it go, and a memory warning drops every one.
@MainActor @Suite(.serialized) struct TerminalAttachAheadAdoptTests {
    @MainActor final class AheadSession: TerminalAttachAheadSession {
        let programName: String
        init(programName: String = "zsh") { self.programName = programName }
        var isAlternateScreen: Bool { false }
        var connectionState: TerminalConnectionState { .connecting(mac: nil) }
        var aheadStarts = 0
        var starts = 0
        var stops = 0
        func startAhead(spoiled: @escaping @MainActor () -> Void) -> Bool {
            aheadStarts += 1
            return true
        }
        func start(_ handler: @escaping @MainActor (TerminalSessionEvent) -> Void) { starts += 1 }
        func send(_ bytes: Data) {}
        func resize(columns: Int, rows: Int) {}
        func stop() { stops += 1 }
    }

    struct Rig {
        let content: GhosttyTerminalTabContent
        let workspace: Workspace
        let made: () -> [AheadSession]
    }

    static func rig() throws -> Rig {
        let content = GhosttyTerminalTabContent()
        content.frameStore = nil
        content.accountUserIDProvider = { "acct-ahead" }
        var made: [AheadSession] = []
        content.sessionProvider = { tab, _ in
            let session = AheadSession(programName: tab.title)
            made.append(session)
            return session
        }
        content.hasLiveSession = { _, _ in true }
        var workspace = try #require(AppStore.mock().workspaces.first { !$0.macID.isEmpty })
        workspace.tabs = (0..<6).map { WorkspaceTab(id: "term-\($0)", kind: .terminal, title: "zsh \($0)") }
        return Rig(content: content, workspace: workspace, made: { made })
    }

    static func show(_ content: GhosttyTerminalTabContent, _ tab: WorkspaceTab, in workspace: Workspace) {
        _ = content.page(for: tab, in: workspace,
                         context: TerminalTabContext(safeAreaInsets: .init(), isInteractive: true,
                                                     isZoomGestureActive: false, reportScroll: { _ in }))
    }

    @Test func aTouchStartsOneAttachAndThePageAdoptsIt() throws {
        let rig = try Self.rig()
        defer { rig.content.reset() }
        let tab = rig.workspace.tabs[0]
        rig.content.attachAhead(for: tab, in: rig.workspace)
        rig.content.attachAhead(for: tab, in: rig.workspace)
        #expect(rig.made().count == 1, "a held finger started \(rig.made().count) attaches")
        #expect(rig.made()[0].aheadStarts == 1)
        #expect(rig.content.model(forTabID: tab.id) == nil, "the attach ahead built a host (a surface) before the page")

        Self.show(rig.content, tab, in: rig.workspace)
        #expect(rig.made().count == 1, "the page asked for its own session instead of adopting the one started ahead")
        let model = try #require(rig.content.model(forTabID: tab.id))
        #expect((model.session as AnyObject) === rig.made()[0])
        #expect(rig.made()[0].stops == 0)
        #expect(rig.content.ahead.count == 0)
        #expect(rig.content.ahead.taken == 1)
    }

    @Test func aScrollLetsGoAndThePageAttachesOnItsOwn() throws {
        let rig = try Self.rig()
        defer { rig.content.reset() }
        let tab = rig.workspace.tabs[0]
        rig.content.attachAhead(for: tab, in: rig.workspace)
        rig.content.letGoAttachAhead()
        #expect(rig.made()[0].stops == 1)
        Self.show(rig.content, tab, in: rig.workspace)
        #expect(rig.made().count == 2)
        #expect(rig.content.model(forTabID: tab.id).map { $0.session as AnyObject } === rig.made()[1])
    }

    @Test func aWarmTabStartsNothingAndTheCapHolds() throws {
        let rig = try Self.rig()
        defer { rig.content.reset() }
        Self.show(rig.content, rig.workspace.tabs[0], in: rig.workspace)
        let shown = rig.made().count
        rig.content.attachAhead(for: rig.workspace.tabs[0], in: rig.workspace)
        #expect(rig.made().count == shown, "a tab already live started an attach ahead")
        for tab in rig.workspace.tabs.dropFirst() { rig.content.attachAhead(for: tab, in: rig.workspace) }
        #expect(rig.content.ahead.count == rig.content.ahead.limits.limit)
        let ahead = rig.made().dropFirst(shown)
        #expect(ahead.filter { $0.stops == 0 }.count == rig.content.ahead.limits.limit)
    }

    @Test func goingToTheBackgroundLetsGoOfEveryAttachAhead() throws {
        let rig = try Self.rig()
        defer { rig.content.reset() }
        for tab in rig.workspace.tabs.prefix(2) { rig.content.attachAhead(for: tab, in: rig.workspace) }
        #expect(rig.content.ahead.count == 2)
        rig.content.setAppActive(false)
        #expect(rig.content.ahead.count == 0)
        #expect(rig.made().allSatisfy { $0.stops == 1 })
        rig.content.setAppActive(true)
    }

    @Test func aMemoryWarningDropsEveryAttachAheadAndHoldsNewOnes() throws {
        let rig = try Self.rig()
        defer { rig.content.reset() }
        for tab in rig.workspace.tabs.prefix(3) { rig.content.attachAhead(for: tab, in: rig.workspace) }
        #expect(rig.content.ahead.count == 3)
        MemoryPressure.shared.relieve()
        #expect(rig.content.ahead.count == 0)
        #expect(rig.made().allSatisfy { $0.stops == 1 })
        let before = rig.made().count
        rig.content.attachAhead(for: rig.workspace.tabs[4], in: rig.workspace)
        #expect(rig.made().count == before, "an attach started right after a memory warning")
    }
}
#endif
