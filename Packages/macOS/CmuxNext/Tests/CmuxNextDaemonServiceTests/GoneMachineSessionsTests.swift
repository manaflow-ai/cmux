import Testing
@testable import CmuxNextDaemon
@testable import CmuxNextDaemonService

/// A Cloud machine that is gone for good takes its home record (and, in the daemon, its sidebar section) with it
/// (issue 74711: 55 sections of deleted Cloud machines filled one Mac's sidebar).
@MainActor
struct GoneMachineSessionsTests {
    private static func cloud(_ session: String, _ machine: String) -> SessionRecord {
        SessionRecord(id: session, transport: .object(["kind": .string("cloud"), "machine": .string(machine)]))
    }

    private let records: [SessionRecord] = [
        SessionRecord(id: "mac", transport: .object(["kind": .string("local")])),
        SessionRecord(id: "box", transport: .object(["kind": .string("ssh"), "machine": .string("vm-held")])),
        cloud("s-held", "vm-held"),
        cloud("s-gone-1", "vm-gone"),
        cloud("s-gone-2", "vm-gone"),
        cloud("s-other", "vm-other"),
    ]

    @Test func onlyCloudRecordsNameAMachine() {
        #expect(records.map(GoneMachineSessions.cloudMachine) == [nil, nil, "vm-held", "vm-gone", "vm-gone", "vm-other"])
        #expect(GoneMachineSessions.cloudMachine(of: SessionRecord(id: "bare")) == nil)
    }

    @Test func theSweepAsksEachUnheldCloudMachineOnce() {
        #expect(GoneMachineSessions.unheld(records, held: ["vm-held"]) == ["vm-gone", "vm-other"])
        #expect(GoneMachineSessions.unheld(records, held: ["vm-held", "vm-gone", "vm-other"]).isEmpty)
    }

    @Test func aGoneMachineForgetsEveryRecordNamingIt() async {
        let (forgotten, sink) = AsyncStream.makeStream(of: String.self)
        let records = records
        let gone = GoneMachineSessions(records: { records }, forget: { sink.yield($0) })
        gone.machineGone("vm-gone")
        gone.machineGone("vm-gone") // a second word while the first forget is on its way adds nothing
        var next = forgotten.makeAsyncIterator()
        let first = await next.next(), second = await next.next()
        #expect([first, second].compactMap { $0 }.sorted() == ["s-gone-1", "s-gone-2"])
        gone.machineGone("vm-unknown")
        gone.machineGone("vm-other")
        #expect(await next.next() == "s-other")
    }

    @Test func theSweepRunsOncePerLaunch() async {
        let (asked, sink) = AsyncStream.makeStream(of: String.self)
        let records = records
        let gone = GoneMachineSessions(records: { records }, forget: { _ in })
        gone.sweep(held: ["vm-held"]) { sink.yield($0) }
        gone.sweep(held: []) { sink.yield("again:\($0)") }
        var next = asked.makeAsyncIterator()
        let first = await next.next(), second = await next.next()
        #expect([first, second] == ["vm-gone", "vm-other"])
        sink.finish()
        #expect(await next.next() == nil) // the second sweep asked nothing
    }

    @Test func theSweepWaitsForTheHomeRecords() async {
        final class Box { var records: [SessionRecord] = [] }
        let box = Box()
        let (asked, sink) = AsyncStream.makeStream(of: String.self)
        let gone = GoneMachineSessions(records: { box.records }, forget: { _ in })
        gone.sweep(held: []) { sink.yield("early:\($0)") } // the records have not loaded: nothing asked, not spent
        box.records = records
        gone.sweep(held: ["vm-held", "vm-other"]) { sink.yield($0) }
        var next = asked.makeAsyncIterator()
        #expect(await next.next() == "vm-gone")
        sink.finish()
        #expect(await next.next() == nil)
    }
}
