@testable import CmuxNextCloudUI
import CmuxNextDaemon
import Foundation
import Testing

@MainActor
struct StudioPersistenceTests {
    private final class Wire: StudioTransport {
        var writes = [StudioMessage]()
        var snapshots = [(String, StudioLayout)]()
        var accepting = true
        var sends: [StudioMessage] { writes.filter { $0["op"] as? String == "send" } }
        func start(receive: @escaping @MainActor @Sendable (Data) -> Void, ended: @escaping @MainActor @Sendable () -> Void) {}
        func stop() {}
        func save(_ state: StudioLayout, receipt: String, failed: @escaping @MainActor @Sendable () -> Void) {
            snapshots.append((receipt, state))
        }
        func send(_ message: StudioMessage) -> Bool {
            guard accepting else { return false }
            writes.append(message)
            return true
        }
    }

    @MainActor
    private final class Fixture {
        let host = StudioDeviceTests.Window()
        let wire = Wire()
        let device: StudioDevice
        init() {
            device = StudioDevice(host: host, machineID: "paired", store: DaemonStore())
            device.bridge = wire
            device.bridgeAlive = true
            device.scope = StudioKey.make()
            device.link = .online
            device.layout.preferences.warm = false
        }
        func startChat(_ text: String) throws -> StudioTab {
            let key = try #require(device.create(mode: .chat))
            let item = try #require(device.layout.works.first { $0.key == key })
            let chat = try #require(item.panes.first?.tabs.first)
            device.update(chat.id) { $0.draft = text }
            device.submit(chat.id)
            return chat
        }
    }

    @Test func failedSaveReturnsTheMessageAheadOfNewerEdits() throws {
        let f = Fixture()
        let tab = try f.startChat("First")
        f.device.update(tab.id) { $0.draft = "Next" }
        let id = try #require(f.wire.snapshots.first?.0)
        f.device.reconcile(tab.id)
        #expect(f.wire.writes.isEmpty)
        f.device.receive(["type": "error", "request": id])
        #expect(f.device.tab(tab.id)?.draft == "First\nNext")
        #expect(f.device.tab(tab.id)?.pending == nil)
        #expect(!f.device.warning.isEmpty)
        f.device.receive(["type": "saved", "request": id])
        #expect(f.wire.sends.isEmpty)
        f.device.flush()
        let final = try #require(f.wire.snapshots.last)
        #expect(final.0 != id)
        #expect(final.1.works[0].panes[0].tabs[0].draft == "First\nNext")
        f.device.receive(["type": "saved", "request": final.0])
        #expect(f.device.warning.isEmpty)
        f.device.stop()
    }

    @Test func aLateSaveCannotSendTheReplacementTurn() throws {
        let f = Fixture()
        let tab = try f.startChat("First")
        let first = try #require(f.wire.snapshots.first?.0)
        f.device.cancel(tab.id)
        #expect(f.device.tab(tab.id)?.draft == "First")
        f.device.update(tab.id) { $0.draft = "Second" }
        f.device.submit(tab.id)
        let pending = try #require(f.device.tab(tab.id)?.pending)
        #expect(f.wire.snapshots.count == 1)
        f.device.receive(["type": "saved", "request": first])
        f.device.receive(["type": "saved", "request": first])
        #expect(f.wire.sends.isEmpty)
        try #require(f.wire.snapshots.count == 2)
        let second = f.wire.snapshots[1].0
        f.device.receive(["type": "saved", "request": second])
        f.device.receive(["type": "saved", "request": second])
        #expect(f.wire.sends.count == 1)
        #expect(f.wire.sends.first?["id"] as? String == pending.id)
        #expect(f.wire.sends.first?["text"] as? String == "Second")
        f.device.stop()
    }

    @Test func simultaneousTurnsWaitForTheirOwnSavedSnapshot() throws {
        let f = Fixture()
        let first = try f.startChat("Please look")
        for i in 1...9 { _ = try f.startChat("Another message \(i)") }
        try #require(f.wire.snapshots.count == 1)
        f.device.didSave(f.wire.snapshots[0].0)
        #expect(f.wire.sends.count == 1)
        #expect(f.wire.sends.first?["tab"] as? String == first.id)
        try #require(f.wire.snapshots.count == 2)
        f.device.didSave(f.wire.snapshots[1].0)
        #expect(Set(f.wire.sends.compactMap { $0["id"] as? String }).count == 10)
        #expect(f.device.stagedTurns.isEmpty)
        f.device.stop()
    }

    @Test func closingBeforeSaveKeepsAnEditableDraftOnReopen() throws {
        let f = Fixture()
        let tab = try f.startChat("Saved for later")
        let receipt = try #require(f.wire.snapshots.first?.0)
        try #require(f.device.close(tabs: [tab.key]))
        f.device.didSave(receipt)
        try #require(f.device.reopenLatest(in: "main", after: nil))
        #expect(f.device.tab(tab.id)?.draft == "Saved for later")
        #expect(f.device.tab(tab.id)?.pending == nil)
        #expect(f.wire.sends.isEmpty)
        f.device.stop()
    }

    @Test func disconnectBeforeSaveDoesNotLeaveAnUndeliverableMessage() throws {
        let f = Fixture()
        let tab = try f.startChat("Offline")
        let receipt = try #require(f.wire.snapshots.first?.0)
        f.device.disconnected(.offline, message: "")
        f.device.didSave(receipt)
        #expect(f.wire.sends.isEmpty)
        #expect(f.device.tab(tab.id)?.draft == "Offline")
        #expect(f.device.tab(tab.id)?.pending == nil)
        f.device.stop()
    }

    @Test func refusedSendReleasesCallbackAndRestoresText() throws {
        let f = Fixture()
        let tab = try f.startChat("Original")
        let receipt = try #require(f.wire.snapshots.first?.0)
        f.wire.accepting = false
        f.device.didSave(receipt)
        #expect(f.device.requests.isEmpty)
        #expect(f.device.launchesInFlight.isEmpty)
        #expect(f.device.tab(tab.id)?.draft == "Original")
        f.device.stop()
    }

    @Test func staleReferencesRecoverButStructuralDamagePreservesTheFile() throws {
        let f = Fixture()
        let item = StudioCreation(StudioPreferences(), mode: .chat).workspace()
        var layout = StudioLayout()
        layout.works = [item]
        layout.works[0].focused = ""
        layout.works[0].panes[0].selection = StudioKey.make()
        let data = try JSONEncoder().encode(layout)
        let repaired = try #require(StudioLayout.restoring(String(decoding: data, as: UTF8.self)))
        #expect(repaired.works[0].focused == item.focused)
        #expect(repaired.works[0].panes[0].selection == item.panes[0].selection)
        layout.works[0].panes[0].tabs.removeAll()
        let damaged = try JSONEncoder().encode(layout)
        f.device.scope = ""
        f.device.restore(["id": StudioKey.make(), "text": String(decoding: damaged, as: UTF8.self)])
        #expect(f.device.link == .recovery)
        #expect(f.device.create(mode: .chat) == nil)
        f.device.stop()
        #expect(f.wire.snapshots.isEmpty)
    }
}
