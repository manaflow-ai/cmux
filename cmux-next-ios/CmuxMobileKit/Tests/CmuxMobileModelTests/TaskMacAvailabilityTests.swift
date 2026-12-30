import Foundation
import Testing
@testable import CmuxMobileModel

/// A backend whose link to each Mac is up, coming back, or gone, as the test says: a link coming
/// back (a redial after the app returns to the foreground, a bind still under way) creates
/// nothing this instant, yet a create waits for it, so the Mac still takes work.
@MainActor
final class RedialingBackend: WorkspaceCreationBackend {
    /// Macs whose link is up and bound now.
    var linkUp: Set<String> = []
    /// Macs this phone has a way to: a link up, or one dialing or redialing.
    var reachable: Set<String> = []

    func canCreate(on macID: String) -> Bool { linkUp.contains(macID) }
    func canReach(on macID: String) -> Bool { reachable.contains(macID) || linkUp.contains(macID) }
    func options(on macID: String) -> WorkspaceCreationOptions {
        WorkspaceCreationOptions(directories: true, agents: [""], browser: true)
    }
    func create(_ request: NewWorkspaceRequest, placeholder: Workspace) async throws -> Workspace { placeholder }
}

/// T134 (Aziz, 2026-12-22): back from the background, the Workspaces composer flipped quickly
/// between "No Mac is online" and "New task on <Mac>…" while the link redialed. It says no Mac
/// only when that is settled: none listed, every Mac said it went (asleep, quit), or one went
/// quiet without a word and stayed so past the settle window. A redial, a bind under way or a
/// presence blip keeps the Mac; a Mac coming back is used at once.
@MainActor @Suite struct TaskMacAvailabilityTests {
    final class Clock { var now = Date(timeIntervalSince1970: 1_800_000_000) }

    let defaults: UserDefaults
    let suite = "cmuxMobile.tests.taskMac.\(UUID().uuidString)"

    init() throws {
        defaults = try #require(UserDefaults(suiteName: suite))
    }

    static let team = "team-manaflow"
    static let studio = "mac-studio"
    static let draft = TaskDraft(prompt: "go")

    func make() -> (AppStore, WorkspaceCreator, RedialingBackend, Clock) {
        let clock = Clock()
        let store = AppStore.mock(now: clock.now, tabMemory: .inMemory())
        store.now = { clock.now }
        let backend = RedialingBackend()
        backend.linkUp = [Self.studio]
        backend.reachable = [Self.studio]
        return (store, WorkspaceCreator(store: store, backend: backend, defaults: defaults), backend, clock)
    }

    /// The composer's placeholder reads "No Mac is online" exactly when this is `.noMac`.
    func showsNoMac(_ creator: WorkspaceCreator) -> Bool { creator.taskBlocker(Self.draft) == .noMac }
    func startsOn(_ creator: WorkspaceCreator) -> String? { creator.taskMac(for: Self.draft)?.id }

    func setStudio(_ store: AppStore, online: Bool, reason: MacOfflineReason? = nil) {
        var macs = store.teams.first { $0.id == Self.team }?.macs ?? []
        if let index = macs.firstIndex(where: { $0.id == Self.studio }) {
            macs[index].isOnline = online
            macs[index].offlineReason = reason
        }
        store.setMacs(macs, teamID: Self.team)
    }

    /// Foregrounding: connected, then the link redials and presence blips several times, then it
    /// is connected again. At no step does the composer say no Mac, and it keeps the same Mac.
    @Test func reconnectBlipsNeverSayNoMac() {
        let (store, creator, backend, clock) = make()
        var seen: [String] = []
        func step(_ name: String) {
            if showsNoMac(creator) || startsOn(creator) != Self.studio { seen.append(name) }
        }
        step("connected")
        for blip in 0..<4 {
            // The link drops and redials (connecting, waiting, connected but not bound yet).
            backend.linkUp = []
            clock.now += 0.3
            step("redial \(blip)")
            // The Mac's signaling socket resets too: presence says offline, with no reason.
            setStudio(store, online: false)
            clock.now += 0.4
            step("presence blip \(blip)")
            backend.linkUp = [Self.studio]
            clock.now += 0.2
            step("link back \(blip)")
            setStudio(store, online: true)
            clock.now += 0.1
            step("presence back \(blip)")
        }
        // A signaling reset as long as the rig's longest (13 to 16 s) while the link redials.
        backend.linkUp = []
        setStudio(store, online: false)
        clock.now += 15
        step("15 s reset")
        backend.linkUp = [Self.studio]
        setStudio(store, online: true)
        step("connected again")
        #expect(seen.isEmpty, "the composer said no Mac at: \(seen)")
    }

    /// A Mac that really went: quiet without a word and no link, past the settle window. Within it
    /// the Mac is kept; after it, no Mac. Coming back is immediate.
    @Test func aSustainedOfflineSaysNoMacAfterTheWindowAndComingBackIsImmediate() {
        let (store, creator, backend, clock) = make()
        backend.linkUp = []
        setStudio(store, online: false)
        clock.now += 5
        #expect(!showsNoMac(creator))
        #expect(startsOn(creator) == Self.studio)
        clock.now += 25
        #expect(showsNoMac(creator))
        #expect(startsOn(creator) == nil)
        // Presence brings it back: the Mac at once, before the link is even up.
        setStudio(store, online: true)
        #expect(!showsNoMac(creator))
        #expect(startsOn(creator) == Self.studio)
    }

    /// The device picker follows the same rule: a picked Mac whose link redials keeps the task and
    /// reads as ready; gone for good, it says Offline and the task goes to no other Mac.
    @Test func aPickedMacStaysReadyThroughARedial() {
        let (store, creator, backend, clock) = make()
        var draft = Self.draft
        draft.chooseMac(Self.studio)
        func picked() -> TaskMacChoice? { creator.taskMacChoices.first { $0.id == Self.studio } }
        backend.linkUp = []
        setStudio(store, online: false)
        clock.now += 5
        #expect(picked()?.canStart == true && creator.unavailablePick(draft) == nil)
        #expect(creator.taskMac(for: draft)?.id == Self.studio)
        clock.now += 25
        #expect(picked()?.unavailable == .offline(nil))
        #expect(creator.taskMac(for: draft) == nil)
    }

    /// A Mac that said it went (asleep, quit) is gone at once: no window for a word that is sure.
    @Test func aMacThatSaidItWentIsNoMacAtOnce() {
        let (store, creator, backend, _) = make()
        backend.linkUp = []
        setStudio(store, online: false, reason: .sleep)
        #expect(showsNoMac(creator))
    }

    /// A Mac the phone has no way to (no session at all) takes nothing, however online it is.
    @Test func aMacWithNoWayToItTakesNothing() {
        let (_, creator, backend, _) = make()
        backend.linkUp = []
        backend.reachable = []
        #expect(showsNoMac(creator))
    }

    /// No Mac on the team: no Mac, at once.
    @Test func noPairedMacSaysNoMacAtOnce() {
        let (store, creator, _, _) = make()
        store.setMacs([], teamID: Self.team)
        #expect(showsNoMac(creator))
        #expect(startsOn(creator) == nil)
    }
}
