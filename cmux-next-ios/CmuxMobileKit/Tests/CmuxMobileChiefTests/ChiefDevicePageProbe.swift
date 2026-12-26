import CmuxConversationCore
import CmuxMobileTransport
import Foundation
import Testing
@testable import CmuxMobileChief

final class ProbeStop: @unchecked Sendable { private let l = NSLock(); private var v = false; var on: Bool { get { l.withLock { v } } set { l.withLock { v = newValue } } } }

extension ChiefDevicePageRefreshTests {
    nonisolated(unsafe) static var probeOld = false
    nonisolated(unsafe) static var probeShape: MockMacLink.Shape?

    static func probeVisit() async throws -> [PageResult] {
        let disk = ChiefAttachmentDiskTests.Disk()
        let folder = FileManager.default.temporaryDirectory.appending(path: "chief-device-page-\(UUID().uuidString)")
        defer { disk.remove(); try? FileManager.default.removeItem(at: folder) }
        let transcripts = ConversationTranscriptCache(directory: folder, writeDelay: .milliseconds(0))
        transcripts.activate(account: "acct_1")
        let mac = ScriptedChiefMac([(true, ScriptedChiefMac.report)])
        let seeded = seed(mac.daemon, count: 530)
        let counts = Counts()
        let phone = try await open(mac, transcripts: transcripts, kept: disk.launch(), counts: counts)
        defer { phone.session.store.stop() }
        try await settle(phone.session.store, mac, counts, seeded)
        return try await readUp(phone, mac: mac, transcripts: transcripts, counts: counts, seeded: seeded, pages: 3)
    }

    @Test func probeA() async throws { try await Self.many([("new busy A", false, true, 0, 0, 5)]) }
    @Test func probeB() async throws { try await Self.many([("new busy B", false, true, 0, 0, 5)]) }
    @Test func probeC() async throws { try await Self.many([("new busy C", false, true, 0, 0, 5)]) }
    @Test func probeD() async throws { try await Self.many([("new busy D", false, true, 0, 0, 5)]) }
    @Test func probeE() async throws { try await Self.many([("new busy E", false, true, 0, 0, 5)]) }
    @Test func probeF() async throws { try await Self.many([("new fault never-shows-some", false, false, 0, 2, 1)]) }

    static func many(_ runs: [(String, Bool, Bool, Int, Int, Int)]) async throws {
        let cores = ProcessInfo.processInfo.activeProcessorCount
        for (name, old, load, trip, fault, times) in runs {
            var green = 0
            for _ in 0..<times {
                Self.probeOld = old; chiefProbeFault = fault
                Self.probeShape = trip == 0 ? nil : .init(roundTrip: .milliseconds(trip), bytesPerSecond: 50_000_000)
                let stop = ProbeStop()
                if load { for _ in 0..<(cores * 3) { let t = Thread { while !stop.on {} }; t.qualityOfService = .userInitiated; t.start() } }
                let start = ContinuousClock.now
                await withKnownIssue(isIntermittent: true) {
                    let pages = try await Self.probeVisit()
                    let ok = pages.allSatisfy { $0.messages == 50 && $0.attachments == 10 && $0.changedMessages == 0 && $0.liveChanges <= 11 && $0.photosShown == 5 && $0.postersShown == 5 }
                    if ok { green += 1 }
                    print("PROBE \(name) \(ok ? "green" : "RED") \(Self.ms(ContinuousClock.now - start)) ms", pages.map { "live \($0.liveChanges) photos \($0.photosShown) posters \($0.postersShown)" })
                }
                stop.on = true
            }
            print("PROBE TOTAL \(name): \(green) of \(times) green")
        }
        chiefProbeFault = 0; Self.probeOld = false; Self.probeShape = nil
    }
}
