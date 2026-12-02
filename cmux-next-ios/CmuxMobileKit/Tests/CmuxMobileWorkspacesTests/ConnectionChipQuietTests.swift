#if os(iOS)
@testable import CmuxMobileDesign
import Foundation
import Testing

/// The shared connection quiet bound (cmuxterm-hq
/// docs/handbook/connection-state-with-no-action-or-bound.md): one value, the schema's, read by
/// every held connection line. On a clock that moves only when told, so no wall time is read.
@MainActor @Suite struct ConnectionChipQuietTests {
    private func settle() async {
        for _ in 0 ..< 20 { await Task.yield() }
    }

    @Test func theBoundIsTheSchemas() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appending(path: "schemas/notice-timing/notice-timing.json"))
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let ms = try #require(json["connectionQuietMs"] as? Int)
        #expect(QuietStatusGate.threshold == .milliseconds(ms))
    }

    @Test func aFreshDropWaitsTheWholeBound() async {
        let clock = RecordedClock()
        let gate = QuietStatusGate(clock: clock)
        gate.update(down: true)
        #expect(!gate.isShown, "nothing at the drop")
        await settle()
        #expect(clock.sleptUntil == [RecordedClock.at(QuietStatusGate.threshold)])
        #expect(gate.isShown, "shown once the bound has passed")
    }

    @Test func aLinkBackBeforeTheBoundShowsNothing() async {
        let gate = QuietStatusGate(clock: ContinuousClock())
        gate.update(down: true)
        gate.update(down: false)
        await settle()
        #expect(!gate.isShown)
    }
}
#endif
