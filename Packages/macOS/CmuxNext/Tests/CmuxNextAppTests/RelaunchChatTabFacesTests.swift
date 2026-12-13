import CmuxNextAgentLanes
import CmuxNextAgentPane
@testable import CmuxNextBridge
import CmuxNextCompat
@testable import CmuxNextDaemon
import Foundation
import Observation
import Testing
import CmuxNextWakeups
@testable import CmuxNextApp

/// Relaunch after Restart to Update: the first frame's tab strip read every chat tab as its workspace ("rj-chats")
/// with the plain chat glyph, and acpmux's first watch page then renamed each one ("rj long turn") and put on its
/// harness icon, a whole-strip change in the second frame (relaunch-shift frames, 2026-11-29). Leo, 2026-11-28:
/// "first frame is good, second frame ruins it, then the settled frame is the same as the first frame so you
/// shouldnt have torn down during second frame." The app now keeps each shown chat's title and icon at quit
/// (``KeptChatFaces``) and lays them in before the first frame; a live page equal to them writes nothing.
@MainActor
@Suite(.serialized)
struct RelaunchChatTabFacesTests {
    static let host = "install:relaunch-faces"
    static let chief = "chief:relaunch-faces"
    private nonisolated final class Woke: @unchecked Sendable { var value = false }

    static func ref(_ session: String, host: String = host, harness: String = "claude") -> AgentSessionRef {
        AgentSessionRef(host: host, session: session, harness: harness)
    }

    /// The last launch's store: two chats of this Mac (one with its own icon) and one of the Chief's acpmux.
    static func lastLaunch() -> AgentTurnStateStore {
        let turns = AgentTurnStateStore()
        turns.localHost = host
        turns.mirroredHosts = [chief]
        turns.replace(states: AgentTurnStates(), lastMessages: [:], muted: [],
                      titles: ["s1": "rj long turn", "s2": "rj chat turn"], generatedTitles: ["s1": "rj long turn"],
                      identities: ["s2": AgentSessionIdentity(displayName: "Mango", icon: .emoji("🥭", isOwn: true))], details: [:])
        turns.replace(states: AgentTurnStates(), lastMessages: [:], muted: [], titles: ["c1": "Chief task"], details: [:], source: chief)
        return turns
    }

    static let icons = HarnessIcons(specs: ["claude": .brand("claude", isOwn: false), "fox": .emoji("🦊", isOwn: true),
                                            "unused": .monogram("U", hue: 10, isOwn: false)])

    @Test func keptFacesRoundTripTheirFile() throws {
        let kept = Self.lastLaunch().keptFaces(sessions: ["s1", "s2", "c1", "gone"], harnesses: ["claude", "fox"], icons: Self.icons)
        #expect(kept.faces.map(\.session) == ["s1", "s2", "c1"], "a session with no record is not kept")
        #expect(kept.harnessIcons.keys.sorted() == ["claude", "fox"], "only the shown chats' harnesses")
        #expect(kept.faces.first { $0.session == "c1" }?.source == Self.chief)
        let read = try #require(KeptChatFaces(data: try kept.encoded()))
        #expect(read == kept)
        #expect(KeptChatFaces(data: Data(#"{"schema":99}"#.utf8)) == nil, "another schema is not read")
    }

    @Test func aSeededStoreNamesEachChatTabBeforeTheWatch() {
        let kept = Self.lastLaunch().keptFaces(sessions: ["s1", "s2", "c1"], harnesses: ["claude"], icons: Self.icons)
        let turns = AgentTurnStateStore()
        turns.seed(kept)
        #expect(turns.localHost == Self.host && turns.mirroredHosts == [Self.chief])
        #expect(AgentChatTabTitle.untitled(Self.ref("s1"), workspaceName: "rj-chats", turns: turns) == "rj long turn",
                "the first frame reads the chat, not its workspace")
        #expect(AgentChatTabTitle.untitled(Self.ref("c1", host: Self.chief), workspaceName: "rj-chats", turns: turns) == "Chief task")
        #expect(turns.displayName(for: Self.ref("s2")) == "Mango")
        #expect(turns.iconArt(for: Self.ref("s2")) != nil, "the chat's own icon draws in the first frame")
    }

    @Test func anEqualLivePageWritesNothingATabReads() {
        let kept = Self.lastLaunch().keptFaces(sessions: ["s1", "s2", "c1"], harnesses: [], icons: .none)
        let turns = AgentTurnStateStore()
        turns.seed(kept)
        let changed = Woke()
        withObservationTracking {
            for (session, host) in [("s1", Self.host), ("s2", Self.host), ("c1", Self.chief)] {
                let ref = Self.ref(session, host: host)
                _ = (turns.title(for: ref), turns.generatedTitle(for: ref), turns.sessionName(for: ref), turns.displayName(for: ref))
            }
        } onChange: { changed.value = true }
        // The watches' first pages, the same facts as the last launch's.
        turns.replace(states: AgentTurnStates(), lastMessages: [:], muted: [],
                      titles: ["s1": "rj long turn", "s2": "rj chat turn"], generatedTitles: ["s1": "rj long turn"],
                      identities: ["s2": AgentSessionIdentity(displayName: "Mango", icon: .emoji("🥭", isOwn: true))], details: [:])
        turns.replace(states: AgentTurnStates(), lastMessages: [:], muted: [], titles: ["c1": "Chief task"], details: [:], source: Self.chief)
        #expect(!changed.value, "a live page equal to the kept faces redrew a chat tab")
    }

    @Test func aChangedLivePageRenamesOnlyThatChat() {
        let kept = Self.lastLaunch().keptFaces(sessions: ["s1", "s2"], harnesses: [], icons: .none)
        let turns = AgentTurnStateStore()
        turns.seed(kept)
        let s1Changed = Woke(), s2Changed = Woke()
        withObservationTracking { _ = turns.title(for: Self.ref("s1")) } onChange: { s1Changed.value = true }
        withObservationTracking { _ = turns.title(for: Self.ref("s2")) } onChange: { s2Changed.value = true }
        turns.replace(states: AgentTurnStates(), lastMessages: [:], muted: [],
                      titles: ["s1": "renamed while away", "s2": "rj chat turn"], generatedTitles: ["s1": "renamed while away"],
                      identities: ["s2": AgentSessionIdentity(displayName: "Mango", icon: .emoji("🥭", isOwn: true))], details: [:])
        #expect(s1Changed.value && turns.title(for: Self.ref("s1")) == "renamed while away")
        #expect(!s2Changed.value)
    }

    @Test func theWatchsPageDropsAKeptChatItNoLongerLists() {
        let kept = Self.lastLaunch().keptFaces(sessions: ["s1", "c1"], harnesses: [], icons: .none)
        let turns = AgentTurnStateStore()
        turns.seed(kept)
        turns.replace(states: AgentTurnStates(), lastMessages: [:], muted: [], titles: [:], details: [:])
        #expect(turns.title(for: Self.ref("s1")) == nil, "a chat deleted while the app was away is not kept")
        #expect(turns.title(for: Self.ref("c1", host: Self.chief)) == "Chief task", "the local page leaves the Chief's chats alone")
    }

    @Test func aSeedAfterTheWatchIsUpWritesNothing() {
        let kept = Self.lastLaunch().keptFaces(sessions: ["s1"], harnesses: [], icons: .none)
        let turns = AgentTurnStateStore()
        turns.watching = true
        turns.seed(kept)
        #expect(turns.recordCount == 0)
    }

    @Test func theIconBookDrawsKeptIconsUntilAcpmuxAnswers() {
        let book = HarnessIconBook(work: BackgroundWork(), environment: { nil })
        let kept = HarnessIcons(specs: ["claude": .brand("claude", isOwn: false)])
        book.seed(kept)
        #expect(book.icons == kept)
        let changed = Woke()
        withObservationTracking { _ = book.icons } onChange: { changed.value = true }
        book.apply(kept)
        #expect(!changed.value, "an equal reply redrew every chat tab")
        book.apply(HarnessIcons(specs: [:]))
        book.seed(kept)
        #expect(book.icons == HarnessIcons(specs: [:]), "a kept seed never covers a reply")
    }

    @Test func everyIconSpecRoundTripsItsJSON() {
        let specs: [HarnessIconSpec] = [.brand("claude", isOwn: false), .glyph("terminal", isOwn: true), .emoji("🦊", isOwn: true),
                                        .symbol("star", monogram: "S", hue: 200, isOwn: false), .image(Data([1, 2, 3]), mime: "image/png", isOwn: true),
                                        .monogram("AB", hue: 5, isOwn: false)]
        for spec in specs { #expect(HarnessIconSpec(json: spec.json) == spec, "\(spec)") }
    }
}
