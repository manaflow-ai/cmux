import CmuxMobileModel
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// Outside Needs You the phone's Workspaces are the Mac sidebar's order, groups and all, at every
/// moment (Aziz, 2026-12-03: "workspaces and workspace group order that isn't in Needs You should
/// be exactly the same as in Mac"). The Mac's sidebar document (`sidebar.get`) is that order.
/// A phone seeing a Mac for the first time (no cache, no list before) drew its first list in the
/// daemon's order, flat, and moved it into the Mac's order a round trip later.
@MainActor
@Suite(.serialized) struct WorkspaceMacOrderTests {
    /// Four workspaces of registry `r`, in the daemon's order w1, w2, w3, w4.
    static let four = #"{"ok":true,"data":{"workspace_revision":1,"registry_id":"r","workspaces":[{"id":1,"key":"w1","name":"one","resource_id":"ws_1","screens":[]},{"id":2,"key":"w2","name":"two","resource_id":"ws_2","screens":[]},{"id":3,"key":"w3","name":"three","resource_id":"ws_3","screens":[]},{"id":4,"key":"w4","name":"four","resource_id":"ws_4","screens":[]}]}}"#

    enum Entry {
        case loose(String)
        case group(String, name: String, members: [String])
    }

    /// A `sidebar.get` reply whose machine section `sec_m_r` draws `entries` in order.
    static func document(_ entries: [Entry], revision: Int = 5) -> String {
        func workspace(_ ws: String, order: String, parent: String? = nil) -> String {
            let parentField = parent.map { #""parent":"\#($0)","# } ?? ""
            return #"{"id":"itm_w_r_ws_\#(ws)","section":"sec_m_r",\#(parentField)"order":"\#(order)","body":{"type":"workspace","ref":{"session_id":"r","workspace_id":"ws_\#(ws)"}}}"#
        }
        var items: [String] = []
        for (offset, entry) in entries.enumerated() {
            let order = String(UnicodeScalar(UInt8(97 + offset)))
            switch entry {
            case .loose(let ws):
                items.append(workspace(ws, order: order))
            case let .group(id, name, members):
                items.append(#"{"id":"itm_g_\#(id)","section":"sec_m_r","order":"\#(order)","body":{"type":"group","name":"\#(name)","collapsed":false}}"#)
                for (index, member) in members.enumerated() {
                    items.append(workspace(member, order: String(UnicodeScalar(UInt8(97 + index))), parent: "itm_g_\(id)"))
                }
            }
        }
        return #"{"ok":true,"result":{"revision":"\#(revision)","sections":[],"items":["# + items.joined(separator: ",") + "]}}"
    }

    /// The workspaces in the order the list draws them, each with its group.
    nonisolated static func drawn(_ tree: DaemonTree) -> [String] {
        tree.workspaces.sorted { ($0.sidebarIndex ?? .max) < ($1.sidebarIndex ?? .max) }
            .map { ws in ws.group.map { "\(ws.id)@\($0.id)" } ?? ws.id }
    }

    /// The Mac draws: three, the group Ship (one, four), the empty group Later, two.
    static let shipFirst = document([.loose("3"), .group("g1", name: "Ship", members: ["1", "4"]), .group("g2", name: "Later", members: []), .loose("2")])

    /// A Mac the phone has never listed: its first list is already the Mac's order and groups, and
    /// every list after it too.
    @Test func aMacSeenForTheFirstTimeDrawsItsFirstListInTheMacsOrder() async throws {
        let channel = ReplayDaemonChannel(snapshotBody: Self.four, documentBody: Self.shipFirst)
        defer { channel.finish() }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        var published: [DaemonTree] = []
        sync.onTree = { published.append($0) }
        sync.onRows = { tree, _, _ in published.append(tree) }
        await sync.bind(channel, macID: "mac", owner: MockMacLink())
        let first = try #require(published.first)
        #expect(Self.drawn(first) == ["w3", "w1@g1", "w4@g1", "w2"], "the first list was not the Mac's order")
        // The empty group is placed where the Mac draws it: after the three rows before it.
        #expect(first.groups.map(\.id) == ["g1", "g2"])
        #expect(first.groups.map(\.topIndex) == [1, 3])
        _ = try await sync.listNow()
        #expect(published.allSatisfy { Self.drawn($0) == ["w3", "w1@g1", "w4@g1", "w2"] }, "a published list left the Mac's order")
        #expect(channel.listPersonalRequests >= 1, "the rest of the arrangement was not read after the first list")
        await sync.unbind()
    }

    /// A part of the list (its first pages, read in the Mac's sidebar order) draws in the Mac's
    /// arrangement, in its groups, and no row it shows moves when the list goes whole: each part
    /// is the top of the whole list as drawn, and each group header it shows stands where the whole
    /// list draws it (the rig, 2026-12-08: a first part drawn flat, then every row moved at live).
    @Test func aPartOfTheListNeverMovesARowWhenItGoesWhole() throws {
        let arrangement = WorkspaceSync.arrangement(personal: nil, layout: nil, document: Data(Self.shipFirst.utf8))
        // The pages: the Mac's sidebar order, three, one, four, two.
        let rows = [3, 1, 4, 2].map { n in #"{"id":\#(n),"key":"w\#(n)","name":"n\#(n)","resource_id":"ws_\#(n)","screens":[]}"# }
        func drawn(_ count: Int) throws -> DaemonTree {
            let body = #"{"ok":true,"data":{"workspace_revision":1,"registry_id":"r","workspaces":["# + rows.prefix(count).joined(separator: ",") + "]}}"
            var tree = try DaemonTree(reply: Data(body.utf8), macID: "mac")
            tree.apply(arrangement)
            return tree
        }
        let whole = try drawn(rows.count)
        #expect(Self.drawn(whole) == ["w3", "w1@g1", "w4@g1", "w2"])
        for count in 1..<rows.count {
            let part = try drawn(count)
            #expect(Self.drawn(part) == Array(Self.drawn(whole).prefix(count)), "a row of the \(count)-row part moved going whole")
            for group in part.groups {
                guard let top = group.topIndex, top < count else { continue }
                let place: Int? = whole.groups.first { $0.id == group.id }?.topIndex ?? nil
                #expect(place == top, "group \(group.id) drawn at \(top) in the part, \(place ?? -1) whole")
            }
        }
    }

    /// A Mac with no sidebar document (an older Mac) answers `sidebar.get` with nothing: its first
    /// list is the daemon's order, at once.
    @Test func aMacWithoutTheDocumentDrawsTheDaemonsOrder() async throws {
        let channel = ReplayDaemonChannel(snapshotBody: Self.four)
        defer { channel.finish() }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        var published: [DaemonTree] = []
        sync.onTree = { published.append($0) }
        await sync.bind(channel, macID: "mac", owner: MockMacLink())
        let first = try #require(published.first)
        #expect(Self.drawn(first) == ["w1", "w2", "w3", "w4"])
        #expect(first.groups.isEmpty)
        await sync.unbind()
    }

    /// A reorder on the Mac (rows and groups moved, a row into another place of its group) reaches
    /// the phone with the Mac's `personal-changed`: the next list is the Mac's new order.
    @Test(.timeLimit(.minutes(1)))
    func aReorderOnTheMacReachesThePhone() async throws {
        let channel = ReplayDaemonChannel(snapshotBody: Self.four, documentBody: Self.shipFirst)
        defer { channel.finish() }
        let sync = WorkspaceSync(deviceID: "test", deviceName: "iPhone")
        await sync.bind(channel, macID: "mac", owner: MockMacLink())
        _ = try await sync.listNow()
        #expect(Self.drawn(try #require(sync.tree)) == ["w3", "w1@g1", "w4@g1", "w2"])

        let (updates, continuation) = AsyncStream<DaemonTree>.makeStream()
        defer { continuation.finish() }
        sync.onTree = { continuation.yield($0) }
        sync.onRows = { tree, _, _ in continuation.yield(tree) }
        let reordered = Self.document([.group("g2", name: "Later", members: []), .loose("2"),
                                       .group("g1", name: "Ship", members: ["4", "1"]), .loose("3")], revision: 6)
        channel.replaceDocument(reordered)
        channel.emit(#"{"event":"personal-changed","personal_revision":2}"#)
        let after = try await replayValue(updates) { tree in Self.drawn(tree) == ["w2", "w4@g1", "w1@g1", "w3"] }
        #expect(after.groups.map(\.id) == ["g2", "g1"])
        #expect(after.groups.map(\.topIndex) == [0, 1])
        await sync.unbind()
    }
}
