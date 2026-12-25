@testable import CmuxNextServer
import Observation
import Testing

@MainActor @Observable private final class RearmSetting { var value = 0 }
@MainActor @Observable private final class RearmMemoSignal { var epoch = 0 }

/// An observer that re-arms its tracking from the tracking's `onChange` keeps ONE tracking armed. One write can call a
/// plain `withObservationTracking`'s `onChange` twice: the observer read a setting and a composite token's memo, and the
/// memo's own tracking of that setting bumps the memo's signal inside the setting's will-set (`TokenMemo.drop`). Each
/// call queued a re-arm, so the observer had two trackings after one such write and four after the next; each wrote
/// itself into the registrar of every value it read. With the sidebar look settings (text size, density, group header
/// background, all inputs of the composite tokens) a bench app's memory grew by what all earlier changes had added per
/// change (+48, +127, +151, +388, +1,503, +2,547, +3,317 MiB) and it died growing a registrar's dictionary.
///
/// The owner here is ``JoinedMachineStore/followAccount(_:)``, one of the owners that had the shape, because its tracked
/// read is a closure the test owns: each armed tracking reads the account once per write, so reads per write is the
/// number of trackings armed.
///
/// A will-set calls the callbacks of the trackings on its value in the order of the registrar's set of them, which
/// differs by process, so the memo trackings are armed on both sides of the follow's (before each write: newer than the
/// follow's; after it, before the hops run: older than the ones the hops arm) and each follow has its own number of
/// them. A script of this shape on macOS 27.2.1 woke an owner 2, 4, 8, 16, 32, 64, 128, 255 times per write, in each
/// of 40 processes.
@MainActor @Suite struct ObserverRearmOnceTests {
    @MainActor private final class Follow {
        let setting = RearmSetting(), signal = RearmMemoSignal()
        let memos: Int
        var reads = 0
        var readsPerWrite: [Int] = []
        private(set) var store: JoinedMachineStore?

        init(memos: Int) {
            self.memos = memos
            store = JoinedMachineStore(service: { nil }).following(account: { [unowned self] in
                self.reads += 1
                _ = self.signal.epoch
                return String(self.setting.value)
            })
        }

        /// Memo trackings of the setting: the change of each bumps the signal the follow read too.
        func armMemos() {
            for _ in 0..<memos {
                // observation-allow: stands in for `TokenMemo`'s own tracking of its inputs.
                withObservationTracking { _ = setting.value } onChange: { [signal] in MainActor.assumeIsolated { signal.epoch += 1 } }
            }
        }
    }

    @Test func aFollowWokenTwiceByOneWriteKeepsOneTrackingArmed() async {
        let follows = (0..<16).map { Follow(memos: 1 + $0 % 8) }
        #expect(follows.allSatisfy { $0.reads == 1 })
        for write in 1...8 {
            let before = follows.map(\.reads)
            for follow in follows {
                follow.armMemos()
                follow.setting.value = write
                follow.armMemos()
            }
            for _ in 0..<64 { await Task.yield() }
            for (follow, before) in zip(follows, before) { follow.readsPerWrite.append(follow.reads - before) }
        }
        let most = follows.max { ($0.readsPerWrite.last ?? 0) < ($1.readsPerWrite.last ?? 0) }?.readsPerWrite ?? []
        let doubled = follows.count { $0.readsPerWrite.contains { $0 > 1 } }
        print("re-arm once: \(follows.count) follows, \(doubled) read more than once for a write; the most, account reads per write: \(most)")
        #expect(doubled == 0, "one tracking armed reads once per write; the most reads per write were \(most)")
    }
}
