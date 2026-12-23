#if os(iOS)
import CmuxMobileSupport
import Testing

/// `MenuSnapshot`, the one rule every live menu reads through.
@MainActor
struct MenuSnapshotTests {
    @Test func keepsTheModelWhileOpenAndLandsTheLastReadingAtClose() {
        let snapshot = MenuSnapshot<[String]>()
        snapshot.offer(["a", "b"])
        #expect(snapshot.model == ["a", "b"])
        snapshot.setPresented(true)
        snapshot.offer(["b", "a"])
        snapshot.offer(["b", "a", "c"])
        #expect(snapshot.model == ["a", "b"])
        snapshot.setPresented(false)
        #expect(snapshot.model == ["b", "a", "c"])
    }

    @Test func anEqualityThatIgnoresOrderKeepsTheOrderStill() {
        let snapshot = MenuSnapshot<[String]>(same: { $0.sameMembers(as: $1) })
        snapshot.offer(["a", "b"])
        snapshot.offer(["b", "a"])
        #expect(snapshot.model == ["a", "b"])
        snapshot.offer(["b", "a", "c"])
        #expect(snapshot.model == ["b", "a", "c"])
    }

    @Test func aChangeThatMustReachAnOpenMenuPasses() {
        let snapshot = MenuSnapshot<[String]>(passesWhileOpen: { $1.isEmpty })
        snapshot.offer(["a"])
        snapshot.setPresented(true)
        snapshot.offer(["b"])
        #expect(snapshot.model == ["a"])
        snapshot.offer([])
        #expect(snapshot.model == [])
        snapshot.setPresented(false)
        #expect(snapshot.model == [])
    }
}
#endif
