#if os(iOS)
import CmuxMobileDesign
import CmuxMobileLinkFFI
@testable import CmuxMobilePaging
import Foundation
import Testing

/// The adapter between PagedList and the phone's paging core: a PagedListModel over a
/// PagedWindowSource draws exactly what the core holds, reply after reply.
@MainActor
@Suite struct PagedWindowSourceTests {
    struct Row: Identifiable, Equatable, Sendable {
        var id: String
        var title: String
        var placeholder = false
    }

    /// A Mac that answers each request with the next canned reply, and keeps the requests.
    @MainActor
    final class Mac {
        var replies: [String]
        var requests: [[String: Any]] = []
        var notPaged = false

        init(_ replies: [String]) { self.replies = replies }

        func send(_ window: String) throws -> String {
            requests.append((try? JSONSerialization.jsonObject(with: Data(window.utf8))) as? [String: Any] ?? [:])
            if notPaged { return #"{"workspaces": []}"# }
            guard !replies.isEmpty else { throw MacError.noReply }
            return replies.removeFirst()
        }
    }

    enum MacError: Error { case noReply }

    @MainActor
    final class Box<Value> {
        var value: Value
        init(_ value: Value) { self.value = value }
    }

    static func source(_ mac: Mac, list: PagedListKind = .workspaces, idKey: String = "resource_id") -> PagedWindowSource<Row> {
        PagedWindowSource<Row>(
            list: list,
            page: 40,
            send: { try mac.send($0) },
            decode: { body in
                guard let row = (try? JSONSerialization.jsonObject(with: Data(body.json.utf8))) as? [String: Any],
                      let id = row[idKey] as? String else { return nil }
                return Row(id: id, title: row["title"] as? String ?? "")
            },
            placeholder: { Row(id: $0, title: "", placeholder: true) })
    }

    /// A reply with these prefix rows (all sent), sticky rows and more.
    static func reply(_ ids: [String], sticky: [(String, String)] = [], more: Bool = false, total: Int? = nil,
                      count: Int? = nil, withPrefix: Bool = true, bodies: [String]? = nil) -> String {
        var window: [String: Any] = [
            "rows": (bodies ?? ids).map { id in
                ["resource_id": id, "title": "row \(id)", "digest": "00000000000000\(id.count % 10)\(id.count % 7)", "place": "prefix"]
            },
            "count": count ?? ids.count,
            "more": more,
            "total": total ?? ids.count,
            "registry_id": "r1",
            "sticky": sticky.map { [$0.0, $0.1] },
            "sticky_digest": String(format: "%016x", sticky.count + 1),
        ]
        if withPrefix { window["prefix"] = [["ids": ids]] }
        if let last = ids.last { window["anchor"] = last }
        let data = try! JSONSerialization.data(withJSONObject: ["workspaces": [], "window": window], options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    /// Waits for the source's reads and the model's coalesced changes (at most about a second).
    static func settle(_ source: PagedWindowSource<Row>, until done: () -> Bool) async {
        await source.idle()
        var tries = 0
        while !done(), tries < 200 {
            tries += 1
            try? await Task.sleep(for: .milliseconds(5))
            await source.idle()
        }
    }

    // MARK: Replies recorded against the daemon's own compose

    /// The transcripts cmux-mobile-paging's daemon parity test records against the daemon's
    /// `list_window::compose` (Fixtures/), fed to the adapter as the Mac's replies: after every
    /// reply the model draws the core's rows, in its order, and its older edge follows the window.
    @Test(arguments: ["workspaces-churn", "complete-list-grows"])
    func recordedRepliesDrawWhatTheCoreHolds(name: String) async throws {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"))
        let transcript = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let steps = try #require(transcript["steps"] as? [[String: Any]])
        let replies = try steps.map { step in
            String(decoding: try JSONSerialization.data(withJSONObject: step["reply"] ?? [:]), as: UTF8.self)
        }
        let mac = Mac(replies)
        let source = Self.source(mac)
        let model = PagedListModel(direction: .down, source: source)
        let listening = Task { await model.listen() }
        defer { listening.cancel() }
        for (index, step) in steps.enumerated() {
            let drawn = try #require((step["after"] as? [String: Any])?["drawn"] as? [String])
            switch step["kind"] as? String {
            case "First": await model.loadFirst()
            case "Page": await model.loadMore()
            default: source.check(urgent: true)
            }
            await Self.settle(source) { model.items.map(\.id) == drawn }
            #expect(model.items.map(\.id) == drawn, "step \(index): the model draws the core's rows")
            #expect(source.core.drawn() == drawn, "step \(index)")
            #expect(model.items.allSatisfy { !$0.placeholder }, "step \(index): every drawn row has its body")
            #expect((model.edge == .end) == !source.core.more(), "step \(index): the older edge")
        }
        #expect(mac.replies.isEmpty, "every recorded reply was read, and no other read was made")
    }

    // MARK: Rules through the adapter

    /// The first page, then a page: the model reads them through the source, and each request
    /// carries what the core holds.
    @Test func pagesReadThroughTheCore() async throws {
        let first = (0..<40).map { "w\($0)" }
        let second = (40..<60).map { "w\($0)" }
        let mac = Mac([Self.reply(first, more: true, total: 60), Self.reply(first + second, total: 60, bodies: second)])
        let source = Self.source(mac)
        let model = PagedListModel(direction: .down, source: source)
        await model.loadFirst()
        #expect(model.items.map(\.id) == first)
        #expect(model.edge == .more)
        await model.loadMore()
        #expect(model.items.map(\.id) == first + second)
        #expect(model.edge == .end)
        #expect(mac.requests[0]["count"] as? Int == 0)
        #expect(mac.requests[1]["count"] as? Int == 40)
        #expect((mac.requests[1]["prefix"] as? [[Any]])?.count == 1, "the held prefix goes as one chunk")
    }

    /// WS-PAGE-32 on the phone: a held row the phone sees blocked moves into Needs You at once, the
    /// check it asks for reads the Mac's sticky list, and that reply moves nothing.
    @Test func localNeedsYouMovesOnceAndTheMacAgrees() async throws {
        let ids = ["a", "b", "c", "d"]
        let mac = Mac([Self.reply(ids), Self.reply(ids, sticky: [("c", "needs_you")], withPrefix: false, bodies: [])])
        let source = Self.source(mac)
        let replies = Box<[PagedApplied]>([])
        source.onApplied = { replies.value.append($0) }
        let model = PagedListModel(direction: .down, source: source)
        let listening = Task { await model.listen() }
        defer { listening.cancel() }
        await model.loadFirst()
        source.needsYou("c", true)
        await Self.settle(source) { model.items.first?.id == "c" && mac.replies.isEmpty }
        #expect(model.items.map(\.id) == ["c", "a", "b", "d"])
        #expect(source.place(of: "c") == .sticky(why: "needs_you"))
        #expect(replies.value.count == 2)
        #expect(replies.value.last?.outcome == .applied)
        #expect(replies.value.last?.edits == [], "the Mac's answer moves no row")
    }

    /// A Mac that does not page this list answers without a window: the screen hears it and keeps
    /// its whole-list path.
    @Test func aMacWithoutWindowsIsNotPaged() async {
        let mac = Mac([])
        mac.notPaged = true
        let source = Self.source(mac)
        let heard = Box(false)
        source.onNotPaged = { heard.value = true }
        let model = PagedListModel(direction: .down, source: source)
        await model.loadFirst()
        #expect(heard.value)
        if case .failed = model.phase {} else { Issue.record("the first page fails over to the whole-list path") }
    }

    /// A reply that does not fit what the phone holds drops the window: every row leaves, and the
    /// first window is read again and drawn.
    @Test func aReplyThatDoesNotFitReadsTheWindowAgain() async throws {
        let ids = ["a", "b", "c"]
        let mac = Mac([Self.reply(ids), Self.reply(ids, count: 9), Self.reply(["x", "a"])])
        let source = Self.source(mac)
        let model = PagedListModel(direction: .down, source: source)
        let listening = Task { await model.listen() }
        defer { listening.cancel() }
        await model.loadFirst()
        source.check(urgent: true)
        await Self.settle(source) { model.items.map(\.id) == ["x", "a"] }
        #expect(model.items.map(\.id) == ["x", "a"])
        #expect(mac.replies.isEmpty)
        #expect(mac.requests.last?["count"] as? Int == 0, "the window is read from the start")
    }
}
#endif
