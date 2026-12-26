import CmuxNextActions
import CmuxNextDesign
import CmuxNextPages
import CmuxNextTestSupport
import Foundation
import Testing
@testable import CmuxNextApp
@testable import CmuxNextServer
@testable import CmuxNextSettings

/// Settings > Devices' pairing tickets: the person's click makes one ticket and copies its line, the page
/// never sees the ticket, and every open ticket and paired computer can be revoked there.
@MainActor @Suite struct PairingTicketsTests {
    static let secret = "cmxt1.c2VjcmV0"
    static let start = Date(timeIntervalSince1970: 1_800_000_000)

    /// acpmux's pairing store, as its replies read.
    @MainActor final class Fake {
        var made: [Int] = []
        var revoked: [String] = []
        var copied: [String] = []
        var cleared = 0
        var now = PairingTicketsTests.start
        var makes = true
        var lists = true
        var url = "ws://127.0.0.1:47811"
        var tickets: [[String: Any]] = [
            ["id": "tk_old", "role": "client", "state": "expired", "expires_at": "2026-01-01T00:00:00Z"],
            ["id": "tk_used", "role": "client", "state": "used", "expires_at": "2099-01-01T00:00:00Z"],
        ]
        var devices: [[String: Any]] = [
            ["id": "dv_mini", "name": "mini", "role": "client", "connections": 1],
            ["id": "dv_tv", "name": "tv", "role": "read-only", "connections": 0],
            ["id": "dv_gone", "name": "gone", "role": "client", "connections": 0, "revoked_at": "2026-01-01T00:00:00Z"],
            ["id": "dv_phone", "name": "phone-p1", "role": "phone", "connections": 1],
        ]

        var services: PairingTicketsServices {
            PairingTicketsServices(
                list: { self.lists ? PairingRecords(["tickets": self.tickets, "devices": self.devices]) : nil },
                make: { seconds in
                    self.made.append(seconds)
                    guard self.makes else { return nil }
                    let end = self.now.addingTimeInterval(Double(seconds))
                    self.tickets.append(["id": "tk_new", "role": "client", "state": "open", "expires_at": end.formatted(.iso8601)])
                    return PairingTicketMade(["ticket": PairingTicketsTests.secret, "id": "tk_new", "url": self.url,
                                              "expires_at_unix": end.timeIntervalSince1970])
                },
                revoke: { id in
                    self.revoked.append(id)
                    self.tickets.removeAll { $0["id"] as? String == id }
                    self.devices.removeAll { $0["id"] as? String == id }
                    return true
                },
                copyConcealed: { self.copied.append($0) }, clearCopied: { self.cleared += 1 }, now: { self.now })
        }
    }

    private func page(_ model: PairingTicketsModel) throws -> [String: Any] {
        let data = try #require(model.pageData())
        return try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func ids(_ model: PairingTicketsModel) throws -> [String] {
        try #require(try page(model)["rows"] as? [[String: Any]]).compactMap { $0["id"] as? String }
    }

    @Test func oneTicketIsMadeCopiedAndShownWithoutItsSecret() async throws {
        let fake = Fake()
        let model = PairingTicketsModel(services: fake.services)
        await model.refresh()
        #expect(try page(model)["made"] == nil)
        #expect(await model.make() == nil)
        #expect(fake.made == [900], "one ticket, for 15 minutes")
        #expect(fake.copied == ["printf '%s\\n' '\(Self.secret)' | cmux host join"])
        let notice = try #require(try page(model)["made"] as? String)
        #expect(notice.contains("once") && notice.contains("47811"), "its use and the port to forward: \(notice)")
        let help = try #require(try page(model)["help"] as? String)
        #expect(help.contains("15") && help.contains("once"))
        let sent = try #require(model.pageData())
        #expect(!String(decoding: sent, as: UTF8.self).contains(Self.secret), "the page never gets the ticket")
        // The ticket ends: its notice and its row go.
        fake.now += 901
        #expect(try page(model)["made"] == nil)
        #expect(try !ids(model).contains("tk_new"))
    }

    @Test func theListHasOpenTicketsAndPairedComputersAndRevokesEach() async throws {
        let fake = Fake()
        let model = PairingTicketsModel(services: fake.services)
        await model.refresh()
        #expect(try ids(model) == ["dv_mini", "dv_tv"], "no used or expired ticket, no revoked computer, no phone")
        _ = await model.make()
        #expect(try ids(model) == ["tk_new", "dv_mini", "dv_tv"])
        #expect(await model.revoke("tk_new") == nil)
        #expect(try page(model)["made"] == nil, "a revoked ticket's notice goes")
        #expect(await model.revoke("dv_mini") == nil)
        #expect(fake.revoked == ["tk_new", "dv_mini"])
        #expect(try ids(model) == ["dv_tv"])
    }

    /// The copied line is a secret only while its ticket works: used, revoked or over, it leaves the pasteboard.
    @Test(arguments: ["used", "revoked", "over"]) func theCopiedLineGoesWithItsTicket(_ end: String) async throws {
        let fake = Fake()
        let model = PairingTicketsModel(services: fake.services)
        _ = await model.make()
        await model.refresh()
        #expect(fake.cleared == 0, "the ticket still works")
        // An unread list says nothing about the ticket.
        fake.lists = false
        await model.refresh()
        #expect(fake.cleared == 0)
        fake.lists = end == "used"
        switch end {
        case "used": fake.tickets = fake.tickets.map { $0.merging($0["id"] as? String == "tk_new" ? ["state": "used"] : [:]) { $1 } }
        case "revoked": _ = await model.revoke("tk_new")
        default: fake.now += 901
        }
        await model.refresh()
        #expect(fake.cleared == 1, "\(end)")
        await model.refresh()
        #expect(fake.cleared == 1, "once")
    }

    /// Only the copied line goes, never what the person copied after it.
    @Test func clearingTakesOnlyTheCopiedLine() {
        var count = 0, text: String?, marks: [String] = []
        let line = CopiedPairingLine(write: { count += 1; text = $0; marks = $1; return count }, changeCount: { count },
                                     empty: { count += 1; text = nil })
        line.copy("ticket line")
        #expect(text == "ticket line")
        #expect(marks.contains("org.nspasteboard.ConcealedType"), "screen sharing and clipboard managers skip it")
        line.clear()
        #expect(text == nil)
        line.copy("ticket line")
        count += 1
        text = "something else"
        line.clear()
        #expect(text == "something else")
    }

    @Test func aFailureIsShownAndCopiesNothing() async throws {
        let fake = Fake()
        fake.makes = false
        let model = PairingTicketsModel(services: fake.services)
        #expect(await model.make() == PairingTicketsStrings.makeFailed)
        #expect(fake.copied.isEmpty)
        #expect(try page(model)["error"] as? String == PairingTicketsStrings.makeFailed)
        #expect(try page(model)["empty"] as? String == PairingTicketsStrings.unread, "an unread list is not an empty one")
        // Made, but the list after it cannot be read: the ticket still shows, so it can be revoked.
        fake.makes = true
        fake.lists = false
        #expect(await model.make() == nil)
        #expect(try ids(model) == ["tk_new"])
        #expect(try page(model)["made"] != nil)
    }

    @Test func aTicketThatAShellLineCannotQuoteIsRefused() {
        let answer: [String: Any] = ["ticket": "a'; rm -rf ~ #", "id": "tk", "url": "wss://mac.example", "expires_at_unix": 1]
        #expect(PairingTicketMade(answer) == nil)
        #expect(PairingTicketMade(answer.merging(["ticket": Self.secret]) { $1 })?.forwardedPort == nil, "wss:// needs no forwarded port")
    }

    /// Page script, and a click that a process posted, make no ticket; one click makes one. Revoke needs none.
    @Test func onlyThePersonsOwnClickMakesOneTicket() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "cn-settings-pairing-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "cmux.json")
        try Data("{}".utf8).write(to: url)
        let settings = SettingsController(writer: TestSettingsWriter(), registry: ActionRegistry(catalog: []), design: DesignSettings(), fileURL: url,
            managedReader: FixedManagedPreferenceReader(ManagedPreferences()), managedWatchFiles: [])
        await settings.reload()
        let provider = SettingsPageProvider(settings: settings)
        let fake = Fake()
        let part = SettingsPairingPart(tickets: PairingTicketsModel(services: fake.services), requirePerson: provider.requirePersonsGesture)
        for op in SettingsPairingPart.ops { provider.parts[op] = part }
        provider.personBacksGesture = { $0 == 9 }
        let settingsPage = PageDescriptor.settings.id
        let refused = [
            PageCallContext(page: settingsPage),
            PageCallContext(page: settingsPage, userGesture: true, gestureEvent: 8), // posted by a process
        ]
        for context in refused {
            await #expect(throws: PageError.self) { try await provider.call(SettingsPairingPart.newOp, params: .object([:]), context: context) }
        }
        #expect(fake.made.isEmpty)
        let click = PageCallContext(page: settingsPage, userGesture: true, gestureEvent: 9)
        let answer = try await provider.call(SettingsPairingPart.newOp, params: .object([:]), context: click)
        #expect(answer == .object([:]), "the answer has no ticket")
        await #expect(throws: PageError.self) { try await provider.call(SettingsPairingPart.newOp, params: .object([:]), context: click) }
        #expect(fake.made == [900], "one click, one ticket")
        _ = try await provider.call(SettingsPairingPart.revokeOp, params: ["id": "tk_new"], context: PageCallContext(page: settingsPage))
        #expect(fake.revoked == ["tk_new"])
    }
}
