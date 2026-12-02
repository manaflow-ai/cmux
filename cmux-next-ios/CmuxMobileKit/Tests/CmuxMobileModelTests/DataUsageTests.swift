import Testing
@testable import CmuxMobileModel

@Suite struct DataUsageTests {
    typealias B = DataUsage.Bytes

    @Test func sinceSubtractsPerPathAndChannel() {
        let base = DataUsage(cellular: B(sent: 10, received: 100), wifi: B(sent: 1, received: 2),
                             channels: ["terminal": B(sent: 5, received: 50)])
        let now = DataUsage(cellular: B(sent: 30, received: 400), wifi: B(sent: 1, received: 9),
                            channels: ["terminal": B(sent: 25, received: 350), "screen": B(received: 57)])
        let d = now.since(base)
        #expect(d.cellular == B(sent: 20, received: 300))
        #expect(d.wifi == B(sent: 0, received: 7))
        #expect(d.channels["terminal"] == B(sent: 20, received: 300))
        #expect(d.channels["screen"] == B(received: 57))
        #expect(d.total == B(sent: 20, received: 307))
    }

    @Test func counterThatWentBackwardsReadsZero() {
        #expect(B(sent: 3, received: 3).since(B(sent: 9, received: 9)) == B())
    }

    @Test func rankedChannelsDropsIdleAndSortsLargestFirst() {
        let u = DataUsage(channels: ["chat": B(received: 10), "screen": B(sent: 1, received: 900), "idle": B()])
        #expect(u.rankedChannels.map(\.name) == ["screen", "chat"])
    }
}
