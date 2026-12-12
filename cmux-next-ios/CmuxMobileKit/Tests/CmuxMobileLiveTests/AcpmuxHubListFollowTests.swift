import CmuxMobileAgentChat
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileLive

/// The chat list is read once, then followed (Aziz, 2026-12-11). Aziz's Mac sent its phone the
/// whole chat list on every link-up: 181 `_acpmux/sessions` replies of about 1 MB of text in 79
/// minutes, 26.6 MB on the link, 67.7% of all chat bytes, against 43 link-ups. The Mac's acpmux
/// answers "what changed since" (`_acpmux/watch {afterSeq, listEpoch}`, capability
/// `session-list-follow-v1`); the phone never asked.
///
/// These tests use only the hub's public surface and what the Mac was asked, so they build on a
/// phone from before the fix too, where the counts fail.
@MainActor
@Suite(.serialized) struct AcpmuxHubListFollowTests {
    /// A Mac's acpmux with a chat list kept as a row log (acpmux `hub/row_log.rs`): every change
    /// of a row takes the next list position, a list reply names the position it is current to,
    /// and a watch with `afterSeq` of this run's `listEpoch` is answered with the rows changed and
    /// gone since. One `MacModel` outlives its connections (``channel()`` makes one each), and
    /// counts every request and every reply's bytes by method.
    // crash-allow: every mutable field is read and written under `lock`.
    final class MacModel: @unchecked Sendable {
        private let lock = NSLock()
        /// Whether this acpmux follows a cursor. An older one stamps no position, lists no
        /// capability and ignores `afterSeq`: it answers the list's first page.
        let follows: Bool
        /// Whether the Mac's phone host reads `_cmuxFollow`. One from before it does not, and
        /// its acpmux never sees a cursor.
        let hostFollows: Bool
        /// The lists the phone host saw read (`_cmuxFollow.holder`).
        private var holders: Set<String> = []
        /// The most rows one list page carries (acpmux cuts a page at 1 MiB: about 40 of Aziz's rows).
        let pageRowsMost: Int
        /// The most rows one follow reply carries before it says `more`.
        var followRowsMost = 1000
        private var epoch = "run-1"
        private var head = 0
        /// The newest position a cursor may no longer follow from (a restart, a dropped removal).
        private var floor = 0
        /// Each chat's title and the position of its last change.
        private var rows: [String: (title: String, updated: Int, at: Int)] = [:]
        private var gone: [(id: String, at: Int)] = []
        private var asked: [(connection: Int, method: String, params: [String: Any], bytes: Int)] = []
        private var connections = 0
        /// Later pages still to hold back without an answer (a link that died mid-read).
        var hangPages = false

        init(chats: Int, follows: Bool = true, hostFollows: Bool = true, pageRowsMost: Int = 40) {
            self.follows = follows
            self.hostFollows = hostFollows
            self.pageRowsMost = pageRowsMost
            for i in 0..<chats { rows["s\(i)"] = ("Chat \(i)", 1_000_000 - i, 0) }
        }

        // MARK: What happens on the Mac

        /// Chat `id` changes (or is new): its title is `title` from now on.
        func change(_ id: String, title: String) {
            lock.withLock {
                head += 1
                rows[id] = (title, 2_000_000 + head, head)
            }
        }

        /// Chat `id` is purged.
        func purge(_ id: String) {
            lock.withLock {
                head += 1
                rows[id] = nil
                gone.append((id, head))
            }
        }

        /// The daemon restarts: a new run, whose positions start over.
        func restart() {
            lock.withLock {
                epoch = "run-\(connections + 100)"
                head = 0
                floor = 0
                gone = []
                for id in rows.keys { rows[id]?.at = 0 }
            }
        }

        /// The log lets go of its oldest removals: no cursor before now can be followed.
        func dropLog() { lock.withLock { floor = head } }

        /// The Mac's list as a chat list shows it: each chat's title by id.
        var titles: [String: String] { lock.withLock { rows.mapValues(\.title) } }

        // MARK: What the phone asked

        /// How many `method` requests connection `n` (1 is the first) sent; every connection when nil.
        func count(_ method: String, on n: Int? = nil) -> Int {
            lock.withLock { asked.filter { $0.method == method && (n == nil || $0.connection == n) }.count }
        }

        /// The bytes of the replies to `method` on connection `n`; every connection when nil.
        func bytes(_ method: String, on n: Int? = nil) -> Int {
            lock.withLock { asked.filter { $0.method == method && (n == nil || $0.connection == n) }.reduce(0) { $0 + $1.bytes } }
        }

        /// The params of each `method` request on connection `n`.
        func params(_ method: String, on n: Int) -> [[String: Any]] {
            lock.withLock { asked.filter { $0.method == method && $0.connection == n }.map(\.params) }
        }

        var connectionCount: Int { lock.withLock { connections } }

        func channel() -> Channel {
            let n = lock.withLock { () -> Int in
                connections += 1
                return connections
            }
            return Channel(mac: self, number: n)
        }

        // MARK: Replies

        /// About 3 KB of text a row, as a chat's summary is on the wire.
        private static func row(_ id: String, _ row: (title: String, updated: Int, at: Int)) -> String {
            let preview = String(repeating: "reply text ", count: 250)
            return #"{"sessionId":"\#(id)","name":"\#(id)","title":"\#(row.title)","titleSource":"generated","harness":"claude","#
                + #""cwd":"/Users/me/src/app","status":"idle","preview":"\#(preview)","pendingPermissions":0,"lastSeq":7,"#
                + #""updatedAt":\#(row.updated),"lastTurn":{"status":"completed","turnId":"t-\#(id)","endedAt":\#(row.updated)}}"#
        }

        /// The list from `start`, newest first, at most `limit` rows and ``pageRowsMost``.
        private func page(from start: Int, limit: Int, position: Bool, reset: Bool = false) -> String {
            let order = rows.sorted { $0.value.updated != $1.value.updated ? $0.value.updated > $1.value.updated : $0.key < $1.key }
            let end = min(order.count, start + min(limit, pageRowsMost))
            let text = order[min(start, end)..<end].map { Self.row($0.key, $0.value) }.joined(separator: ",")
            let next = end < order.count ? #""c\#(end)""# : "null"
            let stamp = position && follows ? #","listSeq":\#(head),"listEpoch":"\#(epoch)""# : ""
            return #"{"sessions":[\#(text)],"nextCursor":\#(next)\#(stamp)\#(reset ? #","reset":true"# : "")}"#
        }

        /// `_acpmux/watch`: a follow from a cursor this run can follow, else the first page
        /// (marked `reset` when a cursor was sent and could not be followed).
        private func watch(_ params: [String: Any]) -> String {
            let limit = (params["limit"] as? NSNumber)?.intValue ?? rows.count
            // The Mac's phone host (cmux-mobile-host `acpmux_list_follow.rs`) hands acpmux the
            // cursor of a list it saw this phone read; an older host hands acpmux the parameter,
            // which it ignores.
            let asked = hostFollows ? params["_cmuxFollow"] as? [String: Any] : nil
            let holder = asked?["holder"] as? String
            let known = holder.map { holders.contains($0) } ?? false
            if let holder { holders.insert(holder) }
            guard follows, known, let after = (asked?["afterSeq"] as? NSNumber)?.intValue else {
                return page(from: 0, limit: limit, position: true)
            }
            guard asked?["listEpoch"] as? String == epoch, after >= floor, after <= head else {
                return page(from: 0, limit: limit, position: true, reset: true)
            }
            var changes: [(at: Int, text: String, gone: Bool)] = rows.filter { $0.value.at > after }.map {
                ($0.value.at, Self.row($0.key, $0.value), false)
            }
            changes += gone.filter { $0.at > after }.map { ($0.at, #"{"sessionId":"\#($0.id)"}"#, true) }
            changes.sort { $0.at < $1.at }
            let more = changes.count > followRowsMost
            let sent = changes.prefix(followRowsMost)
            let covered = more ? sent.last?.at ?? head : head
            let changed = sent.filter { !$0.gone }.map(\.text).joined(separator: ",")
            let removed = sent.filter(\.gone).map(\.text).joined(separator: ",")
            return #"{"follow":true,"listEpoch":"\#(epoch)","listSeq":\#(covered),"more":\#(more),"gone":[\#(removed)],"sessions":[\#(changed)]}"#
        }

        /// The reply to one request; nil when the Mac holds it back (``hangPages``).
        fileprivate func answer(_ data: Data, connection: Int) -> Data? {
            guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let method = object["method"] as? String else { return nil }
            let rid = object["id"].map { "\($0)" } ?? "null"
            let params = object["params"] as? [String: Any] ?? [:]
            return lock.withLock {
                let result: String?
                switch method {
                case "initialize":
                    let names = follows ? #""session-list-follow-v1""# : ""
                    result = #"{"protocolVersion":1,"_meta":{"acpmux":{"capabilities":[\#(names)]}}}"#
                case "_acpmux/watch":
                    result = watch(params)
                case "_acpmux/sessions":
                    let start = (params["cursor"] as? String).flatMap { Int($0.dropFirst()) } ?? 0
                    let limit = (params["limit"] as? NSNumber)?.intValue ?? rows.count
                    result = hangPages && params["cursor"] != nil ? nil : page(from: start, limit: limit, position: false)
                case "_acpmux/events":
                    result = #"{"events":[]}"#
                default:
                    result = "{}"
                }
                let reply = result.map { Data(#"{"jsonrpc":"2.0","id":\#(rid),"result":\#($0)}"#.utf8) }
                asked.append((connection, method, params, reply?.count ?? 0))
                return reply
            }
        }
    }

    /// One connection to a ``MacModel``.
    // crash-allow: the iterator is read by the one task that receives; the continuation is Sendable.
    final class Channel: LinkChannel, @unchecked Sendable {
        let id: UInt32 = 1
        let mac: MacModel
        let number: Int
        private let inbox: AsyncStream<Data>
        private let continuation: AsyncStream<Data>.Continuation
        private var iterator: AsyncStream<Data>.AsyncIterator

        init(mac: MacModel, number: Int) {
            self.mac = mac
            self.number = number
            (inbox, continuation) = AsyncStream.makeStream()
            iterator = inbox.makeAsyncIterator()
        }

        func send(_ data: Data) async throws {
            if let reply = mac.answer(data, connection: number) { continuation.yield(reply) }
        }

        /// A notification from the Mac on this connection.
        func notify(_ method: String, _ params: String) {
            continuation.yield(Data(#"{"jsonrpc":"2.0","method":"\#(method)","params":\#(params)}"#.utf8))
        }

        func receive() async throws -> Data? { await iterator.next() }
        func close(code: String, reason: String) async { continuation.finish() }
    }

    /// A link-up: the old channel unbinds (the link dropped), a new one binds, and the test waits
    /// for the list read it started, as a phone that came back or was brought to the front does.
    @discardableResult
    static func linkUp(_ hub: AcpmuxHub, _ mac: MacModel) async -> Channel {
        await hub.bind(nil)
        let channel = mac.channel()
        await hub.bind(channel)
        await hub.restOfList?.value
        return channel
    }

    /// The cursor a watch asked to follow from (`_cmuxFollow`), nil for a list read.
    static func cursor(_ watch: [String: Any]?) -> (after: Int, epoch: String)? {
        guard let follow = watch?["_cmuxFollow"] as? [String: Any], let after = (follow["afterSeq"] as? NSNumber)?.intValue,
              let epoch = follow["listEpoch"] as? String else { return nil }
        return (after, epoch)
    }

    /// The chats the hub holds, each with its title: what a chat list draws.
    static func held(_ hub: AcpmuxHub) -> [String: String] {
        hub.sessions.mapValues { $0.title ?? "" }
    }

    /// 366 chats, as Aziz's Mac has. One link-up reads the list once; a reconnect, a return to
    /// the front (another reconnect) and a Feed refresh read only what changed since, and the
    /// list the phone holds equals the Mac's after each. Before the fix each of the three
    /// connections read every page again (9 `_acpmux/sessions` a connection, as on his Mac) and
    /// the refresh read the newest rows once more: 28 requests where 9 were needed.
    @Test func theListIsReadOncePerHubThenFollowed() async throws {
        let mac = MacModel(chats: 366)
        let hub = AcpmuxHub()

        await Self.linkUp(hub, mac)
        #expect(hub.isReady)
        #expect(Self.held(hub) == mac.titles)
        let firstPages = mac.count("_acpmux/sessions", on: 1)
        #expect(firstPages > 0, "the first link-up reads the list's later pages")

        // While the phone is away: a chat is renamed, a new one starts, one is purged.
        mac.change("s200", title: "Renamed while away")
        mac.change("new-1", title: "Started while away")
        mac.purge("s300")

        await Self.linkUp(hub, mac)
        #expect(hub.isReady)
        #expect(mac.count("_acpmux/sessions", on: 2) == 0, "a reconnect read the list's pages again")
        #expect(Self.held(hub) == mac.titles, "the list after a reconnect is not the Mac's")
        #expect(hub.sessions["s300"] == nil, "a chat purged while the phone was away is still listed")
        #expect(hub.sessions["new-1"]?.title == "Started while away")

        // Back to the front after a while in the background: the link comes up again.
        mac.change("s5", title: "Renamed in the background")
        await Self.linkUp(hub, mac)
        #expect(mac.count("_acpmux/sessions", on: 3) == 0, "a return to the front read the list's pages again")
        #expect(Self.held(hub) == mac.titles)

        // The Feed's pull to refresh on the live connection.
        mac.change("s9", title: "Renamed before a refresh")
        let newest = try await hub.newestChats(timeout: .seconds(20))
        #expect(mac.count("_acpmux/sessions", on: 3) == 0, "a refresh read the newest rows again")
        #expect(newest.first { $0.id == "s9" }?.title == "Renamed before a refresh")
        #expect(Self.held(hub) == mac.titles)

        let total = mac.count("_acpmux/sessions")
        let later = mac.bytes("_acpmux/sessions", on: 2) + mac.bytes("_acpmux/sessions", on: 3)
            + mac.bytes("_acpmux/watch", on: 2) + mac.bytes("_acpmux/watch", on: 3)
        print("SESSIONS-ONCE link-up + reconnect + foreground + refresh: \(total) _acpmux/sessions requests, "
            + "\(mac.bytes("_acpmux/sessions")) B of sessions replies, \(mac.count("_acpmux/watch")) watches, "
            + "\(mac.bytes("_acpmux/watch")) B of watch replies; after the first link-up: \(later) B of list replies")
        #expect(total == firstPages, "\(total) _acpmux/sessions requests for one link-up, a reconnect, a return to the front and a refresh; the list needs \(firstPages)")
        // What a reconnect costs is what changed: a few rows, not the list (about 1.1 MB here).
        #expect(later < 64 * 1024, "the list replies after the first link-up were \(later) B")
    }

    /// A reconnect's watch names the position the list held is current to, and still asks for
    /// the first page only: a Mac that cannot follow answers its list, never the whole one.
    @Test func aReconnectAsksWhatChangedSince() async throws {
        let mac = MacModel(chats: 150)
        let hub = AcpmuxHub()
        await Self.linkUp(hub, mac)
        #expect(Self.cursor(mac.params("_acpmux/watch", on: 1).first) == nil, "a first watch has no position to follow from")

        mac.change("s1", title: "Changed")
        await Self.linkUp(hub, mac)
        let watch = try #require(mac.params("_acpmux/watch", on: 2).first)
        #expect(Self.cursor(watch)?.after == 0)
        #expect(Self.cursor(watch)?.epoch == "run-1")
        #expect((watch["limit"] as? NSNumber)?.intValue == 100)
        // acpmux's own cursor is never sent: the Mac's phone host decides whether it goes on.
        #expect(watch["afterSeq"] == nil && watch["listEpoch"] == nil)

        // The next one follows from where that follow ended, not from the first list again.
        await Self.linkUp(hub, mac)
        let next = try #require(mac.params("_acpmux/watch", on: 3).first)
        #expect(Self.cursor(next)?.after == 1)
        #expect(mac.bytes("_acpmux/watch", on: 3) < 512, "nothing changed, and the watch's reply was \(mac.bytes("_acpmux/watch", on: 3)) B")
    }

    /// An old Mac (an acpmux from before the row log): no capability, no position, `afterSeq`
    /// ignored. Every connection reads its list as before, and the list held is the Mac's.
    @Test func anOldMacIsReadAsBefore() async throws {
        let mac = MacModel(chats: 150, follows: false)
        let hub = AcpmuxHub()
        await Self.linkUp(hub, mac)
        let pages = mac.count("_acpmux/sessions", on: 1)
        #expect(pages > 0)

        mac.change("s40", title: "Renamed while away")
        mac.purge("s60")
        await Self.linkUp(hub, mac)
        #expect(Self.cursor(mac.params("_acpmux/watch", on: 2).first) == nil, "a Mac that names no position was sent one")
        #expect(mac.count("_acpmux/sessions", on: 2) == pages, "an old Mac's list was not read again")
        #expect(Self.held(hub) == mac.titles)
    }

    /// A Mac whose acpmux follows but whose phone host is from before `_cmuxFollow`: acpmux never
    /// sees a cursor, so every connection reads the list, as before, and it is the Mac's.
    @Test func aMacWithAnOlderPhoneHostIsReadAsBefore() async throws {
        let mac = MacModel(chats: 150, hostFollows: false)
        let hub = AcpmuxHub()
        await Self.linkUp(hub, mac)
        let pages = mac.count("_acpmux/sessions", on: 1)

        mac.change("s40", title: "Renamed while away")
        mac.purge("s60")
        await Self.linkUp(hub, mac)
        #expect(mac.count("_acpmux/sessions", on: 2) == pages)
        #expect(Self.held(hub) == mac.titles)
        #expect(hub.sessions["s60"] == nil)
    }

    /// The Mac's daemon restarted while the phone was away: its positions start over, so it
    /// answers the cursor with its list (`reset`). The phone reads the list again, lets go of
    /// what the Mac no longer has, and follows the new run from then on.
    @Test func aRestartedMacIsReadAgainThenFollowed() async throws {
        let mac = MacModel(chats: 150)
        let hub = AcpmuxHub()
        await Self.linkUp(hub, mac)
        let pages = mac.count("_acpmux/sessions", on: 1)

        mac.purge("s70")
        mac.restart()
        mac.change("s3", title: "Renamed after the restart")
        await Self.linkUp(hub, mac)
        #expect(mac.count("_acpmux/sessions", on: 2) == pages, "the restarted Mac's list was not read to its end")
        #expect(Self.held(hub) == mac.titles)
        #expect(hub.sessions["s70"] == nil, "a chat purged before the restart is still listed")

        mac.change("s4", title: "Renamed later")
        await Self.linkUp(hub, mac)
        #expect(mac.count("_acpmux/sessions", on: 3) == 0, "the new run was not followed")
        #expect(Self.cursor(mac.params("_acpmux/watch", on: 3).first)?.epoch != "run-1")
        #expect(Self.held(hub) == mac.titles)
    }

    /// A cursor older than the Mac's log (it let go of its oldest removals) is answered with the
    /// list: read again, and equal to the Mac's.
    @Test func aCursorTheMacCannotFollowReadsTheList() async throws {
        let mac = MacModel(chats: 150)
        let hub = AcpmuxHub()
        await Self.linkUp(hub, mac)
        let pages = mac.count("_acpmux/sessions", on: 1)

        mac.purge("s10")
        mac.change("s11", title: "Renamed")
        mac.dropLog()
        await Self.linkUp(hub, mac)
        #expect(mac.count("_acpmux/sessions", on: 2) == pages)
        #expect(Self.held(hub) == mac.titles)
        #expect(hub.sessions["s10"] == nil)
    }

    /// Many rows changed while the phone was away: the Mac cuts its follow at a reply's size
    /// (`more`), and the phone follows on from each reply's position until one is whole.
    @Test func aFollowCutShortIsFollowedToItsEnd() async throws {
        let mac = MacModel(chats: 150)
        mac.followRowsMost = 10
        let hub = AcpmuxHub()
        await Self.linkUp(hub, mac)

        for i in 0..<35 { mac.change("s\(i)", title: "Changed \(i)") }
        mac.purge("s140")
        await Self.linkUp(hub, mac)
        #expect(mac.count("_acpmux/watch", on: 2) == 4, "36 changes at 10 a reply are four follows")
        #expect(mac.count("_acpmux/sessions", on: 2) == 0)
        #expect(Self.held(hub) == mac.titles)
    }

    /// The link died while the list's later pages were being read: the phone holds part of a
    /// list, so it has no position to follow from, and the next connection reads the list.
    @Test func aListReadCutShortIsReadAgain() async throws {
        let mac = MacModel(chats: 150)
        let hub = AcpmuxHub()
        mac.hangPages = true
        await hub.bind(mac.channel())
        #expect(hub.isReady)
        mac.hangPages = false

        mac.change("s120", title: "Renamed meanwhile")
        await Self.linkUp(hub, mac)
        #expect(Self.cursor(mac.params("_acpmux/watch", on: 2).first) == nil, "a list read in part was followed")
        #expect(mac.count("_acpmux/sessions", on: 2) > 0)
        #expect(Self.held(hub) == mac.titles)
    }
}
