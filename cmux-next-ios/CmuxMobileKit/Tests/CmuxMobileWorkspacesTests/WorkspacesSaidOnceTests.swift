#if os(iOS)
import CmuxMobileDesign
import CmuxMobileModel
import Foundation
import SwiftUI
import Testing
import UIKit
@testable import CmuxMobileWorkspaces

/// Redundant-UI audit, lane I40: the Workspaces list says each thing once.
/// - workspaces-01: with every Mac offline and no row, "Your Macs are offline" was a header row
///   over the empty state that says the same words. The header shows only over rows.
/// - workspaces-02: the navigation subtitle repeated "2 need you" (Needs You and the tab badge
///   say it) and "1 of 2 Macs online" (each offline Mac has its own line).
/// - workspaces-04: a working row had the gutter's spinner and a shimmer sweeping its words.
/// - workspaces-09: a teammate's Mac, which this phone never dials, had a fold line with a
///   Connect that did nothing, a Filter entry and a place in the online count.
/// - settings-19: the first load's placeholder rows had a caption over them saying they load.
@MainActor
@Suite struct WorkspacesSaidOnceTests {
    static let now = Date(timeIntervalSince1970: 1_000_000)

    static func row(_ id: String, mac: String, attention: Bool = false) -> Workspace {
        Workspace(id: id, macID: mac, title: id, directory: "~/src/\(id)", tabs: [], lastActivityAt: now,
                  needsAttention: attention)
    }

    static func store(macs: [MacDevice], rows: [Workspace]) -> AppStore {
        let store = AppStore(teams: [Team(id: "t", name: "T", macs: macs)], activeTeamID: "t", workspaces: rows, feed: [],
                             tabMemory: .inMemory())
        store.teamDataState = .loaded
        return store
    }

    static func list(_ store: AppStore) -> WorkspacesList {
        WorkspacesList(store: store, creator: WorkspaceCreator(store: store, backend: MockWorkspaceCreationBackend(latency: .zero)),
                       filter: MacFilter(defaults: UserDefaults(suiteName: "ws-said-once-\(UUID().uuidString)")!), open: { _ in })
    }

    static let asleep = [
        MacDevice(id: "studio", name: "Studio", isOnline: false, lastSeenAt: now.addingTimeInterval(-7200)),
        MacDevice(id: "mbp", name: "MacBook Pro", isOnline: false, lastSeenAt: now.addingTimeInterval(-60)),
    ]

    // MARK: workspaces-01

    @Test func everyMacAsleepWithNoRowSaysItOnceInTheEmptyState() {
        let inbox = WorkspaceInbox(scope: .all, macs: Self.asleep, workspaces: [])
        #expect(inbox.allAsleep)
        #expect(inbox.isEmpty, "the empty state shows")
        #expect(!inbox.showsAsleepHeader, "no header over it")
        let list = Self.list(Self.store(macs: Self.asleep, rows: []))
        #expect(!list.listModel(list.inbox).sections.contains { $0.id == "asleep" })
    }

    @Test func everyMacAsleepWithRowsKeepsTheHeaderOverTheirLines() {
        let rows = [Self.row("a", mac: "studio"), Self.row("b", mac: "mbp")]
        let inbox = WorkspaceInbox(scope: .all, macs: Self.asleep, workspaces: rows)
        #expect(inbox.allAsleep && !inbox.isEmpty)
        #expect(inbox.showsAsleepHeader)
        let list = Self.list(Self.store(macs: Self.asleep, rows: rows))
        let sections = list.listModel(list.inbox).sections.map(\.id)
        #expect(sections.first == "asleep", "\(sections)")
    }

    // MARK: workspaces-02

    static func subtitle(scoped: String? = nil, updating: Bool = false, state: WorkspacesLaunchState = .content(refreshFailed: false),
                         inbox: WorkspaceInbox?, rowsLive: Bool = true, offline: Bool = false) -> String {
        WorkspacesList.subtitle(scoped: scoped, updating: updating, state: state, inbox: inbox,
                                rowsLive: { rowsLive }, offline: { offline })
    }

    @Test func subtitleSaysNoCountOfWaitingRowsOrOnlineMacs() {
        let macs = [MacDevice(id: "studio", name: "Studio", isOnline: true), Self.asleep[1]]
        let rows = [Self.row("a", mac: "studio", attention: true), Self.row("b", mac: "studio", attention: true),
                    Self.row("c", mac: "mbp")]
        let inbox = WorkspaceInbox(scope: .all, macs: macs, workspaces: rows)
        #expect(inbox.needsYou.count == 2, "the Needs You section lists them")
        #expect(Self.subtitle(inbox: inbox) == "", "no \"2 need you\", no \"1 of 2 Macs online\"")
        #expect(Self.subtitle(inbox: WorkspaceInbox(scope: .all, macs: macs, workspaces: [])) == "")
    }

    @Test func subtitleKeepsTheFilteredMacAndTheLoadStates() {
        let macs = [MacDevice(id: "studio", name: "Studio", isOnline: true)]
        let inbox = WorkspaceInbox(scope: .all, macs: macs, workspaces: [Self.row("a", mac: "studio", attention: true)])
        #expect(Self.subtitle(scoped: "Studio · Online", inbox: inbox) == "Studio · Online")
        #expect(Self.subtitle(updating: true, inbox: inbox) == "Updating…")
        // A failed refresh over rows no live Mac backs: the rows are the last known.
        #expect(Self.subtitle(state: .content(refreshFailed: true), inbox: inbox, rowsLive: false) == "Couldn't refresh · last known")
        #expect(Self.subtitle(state: .content(refreshFailed: true), inbox: inbox, rowsLive: false, offline: true) == "Offline · last known")
        #expect(Self.subtitle(state: .content(refreshFailed: true), inbox: inbox, rowsLive: true) == "")
    }

    @Test func theListsSubtitleReadsNoCountsFromTheStore() {
        let macs = [MacDevice(id: "studio", name: "Studio", isOnline: true), Self.asleep[1]]
        let list = Self.list(Self.store(macs: macs, rows: [Self.row("a", mac: "studio", attention: true)]))
        #expect(list.subtitle(list.inbox) == "")
    }

    // MARK: workspaces-09

    @Test func aTeammatesMacsAreNotListed() {
        let macs = [
            MacDevice(id: "mine", name: "Studio", isOnline: true, ownerUserID: "me"),
            MacDevice(id: "theirs", name: "Lawrence's Mac", isOnline: true, ownerUserID: "lawrence"),
            MacDevice(id: "theirs-asleep", name: "Austin's Mac", isOnline: false, ownerUserID: "austin"),
        ]
        let store = Self.store(macs: macs, rows: [Self.row("a", mac: "mine"), Self.row("z", mac: "theirs-asleep")])
        store.tracksMacData = true
        store.handleMacData(.received(count: 1), macID: "mine")
        store.teammateMacIDs = ["theirs", "theirs-asleep"]
        let list = Self.list(store)
        #expect(list.macs.map(\.id) == ["mine"], "no Filter entry (the menu shows with 2+ Macs) and no count")
        let inbox = list.inbox
        #expect(inbox.folds.isEmpty, "no \"Not connected\" line with a Connect, no offline line: \(inbox.folds.map(\.mac.id))")
        #expect(inbox.recent.map(\.id) == ["a"])
        let model = list.listModel(inbox)
        #expect(!model.sections.contains { $0.id.contains("theirs") || $0.items.contains { $0.contains("theirs") } })
    }

    // MARK: workspaces-04

    @Test func aWorkingRowHasOneWorkingMark() throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CmuxMobileWorkspaces/WorkspacesList.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        #expect(!text.contains("ShimmerText"), "line 2 is plain text; the gutter's spinner says it works")
        #expect(!text.contains("ShimmerHighlight"))
        // VoiceOver still says it works.
        var ws = Self.row("a", mac: "studio")
        ws.isWorking = true
        #expect(StatusLine.words(ws, status: .working, macName: nil).first == "Working")
    }

    // MARK: settings-19

    @Test func placeholderRowsDrawNoCaption() {
        func height(_ caption: LocalizedStringKey?) -> CGFloat {
            let host = UIHostingController(rootView: SkeletonList(rows: 3, leadingSquare: nil, delay: .zero, caption: caption))
            return host.sizeThatFits(in: CGSize(width: 402, height: CGFloat.greatestFiniteMagnitude)).height
        }
        // A drawn caption took a line over the rows; the words are now the rows' VoiceOver label only.
        #expect(height("Loading workspaces…") == height(nil))
        #expect(height(nil) == 180)
    }
}
#endif
