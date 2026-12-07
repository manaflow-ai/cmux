import CmuxNextAgentLanes
import CmuxNextDaemon
import CmuxNextTabs
import Foundation
import Testing

/// The look a terminal keeps for its conversation is what its tab's title rule reads, and so its workspace's sidebar
/// row: each write that changes the look on a surface names that surface, and the same write again names nothing.
@MainActor @Suite struct TerminalChatTabsRowChangesTests {
    static func chats(_ probe: RowChangesProbe) -> TerminalChatTabs {
        TerminalChatTabs(defaults: UserDefaults(suiteName: "terminal-chat-rows-\(UUID().uuidString)")!, rows: probe.rows)
    }

    static func face(_ title: String, run: String? = nil) -> TerminalChatTabs.Face {
        TerminalChatTabs.Face(title: title, icon: .terminalAgentMark("claude"), machine: "mac-1", run: run)
    }

    @Test func aLookKeptNamesItsSurfaceAndTheSameLookAgainNothing() {
        let probe = RowChangesProbe(), chats = Self.chats(probe), surface = SurfaceID(rawValue: 31)
        #expect(probe.took { chats.keep(Self.face("Fix the build", run: "run-1"), on: surface) } == ["surface:31"])
        #expect(probe.took { chats.keep(Self.face("Fix the build", run: "run-1"), on: surface) }.isEmpty)
        #expect(probe.took { chats.keep(nil, on: surface) }.isEmpty)
        #expect(probe.took { chats.keep(Self.face("Build fixed", run: "run-1"), on: surface) } == ["surface:31"])
        #expect(probe.took { chats.keep(Self.face("Other", run: "run-2"), on: SurfaceID(rawValue: 32)) } == ["surface:32"])
    }

    @Test func aLookDroppedOrPutBackNamesItsSurfaceOnlyWhenItChanges() {
        let probe = RowChangesProbe(), chats = Self.chats(probe), surface = SurfaceID(rawValue: 41)
        #expect(probe.took { chats.dropFace(surface) }.isEmpty)
        chats.keep(Self.face("Fix the build", run: "run-1"), on: surface)
        let before = chats.look(on: surface)
        // Another chat's look is not this run's to drop.
        #expect(probe.took { chats.dropFace(surface, of: "run-2") }.isEmpty)
        #expect(probe.took { chats.put(back: before, on: surface) }.isEmpty)
        #expect(probe.took { chats.keep(Self.face("As it was"), on: surface) } == ["surface:41"])
        #expect(probe.took { chats.put(back: before, on: surface) } == ["surface:41"])
        #expect(probe.took { chats.dropFace(surface, of: "run-1") } == ["surface:41"])
        #expect(probe.took { chats.dropFace(surface, of: "run-1") }.isEmpty)
        #expect(probe.took { chats.put(back: nil, on: surface) }.isEmpty)
        #expect(probe.took { chats.put(back: before, on: surface) } == ["surface:41"])
        #expect(probe.took { chats.dropFace(surface) } == ["surface:41"])
        #expect(probe.took { chats.dropFace(surface) }.isEmpty)
    }

    /// A failed hand-off drops its chat's looks: exactly the surfaces that read as that chat are named, never all rows.
    @Test func droppingAChatsLooksNamesExactlyTheSurfacesThatWoreThem() {
        let probe = RowChangesProbe(), chats = Self.chats(probe)
        let made = SurfaceID(rawValue: 51), second = SurfaceID(rawValue: 52), other = SurfaceID(rawValue: 53), frozen = SurfaceID(rawValue: 54)
        chats.keep(Self.face("Fix the build", run: "run-1"), on: made)
        chats.keep(Self.face("Fix the build", run: "run-1"), on: second)
        chats.keep(Self.face("Other", run: "run-2"), on: other)
        chats.keep(Self.face("As it was"), on: frozen)
        #expect(probe.took { chats.dropFaces(of: "run-1") } == ["surface:51", "surface:52"])
        #expect(probe.alls.isEmpty)
        #expect(!chats.keepsFace(made) && !chats.keepsFace(second) && chats.keepsFace(other) && chats.keepsFace(frozen))
        #expect(probe.took { chats.dropFaces(of: "run-1") }.isEmpty)
    }

    /// The surfaces that read as a chat, for the writer of that chat's lane: kept by every write of a look.
    @Test func theSurfacesWearingAChatFollowEveryWrite() {
        let probe = RowChangesProbe(), chats = Self.chats(probe)
        let first = SurfaceID(rawValue: 61), second = SurfaceID(rawValue: 62)
        #expect(chats.surfaces(wearing: "run-1").isEmpty)
        chats.keep(Self.face("Fix the build", run: "run-1"), on: first)
        chats.keep(Self.face("Fix the build", run: "run-1"), on: second)
        #expect(chats.surfaces(wearing: "run-1") == [first, second])
        // The terminal's chat takes the conversation back: the look it keeps is no chat's.
        chats.keep(Self.face("As it was"), on: first)
        #expect(chats.surfaces(wearing: "run-1") == [second])
        chats.keep(Self.face("Other", run: "run-2"), on: second)
        #expect(chats.surfaces(wearing: "run-1").isEmpty && chats.surfaces(wearing: "run-2") == [second])
        let look = chats.look(on: second)
        chats.dropFace(second)
        #expect(chats.surfaces(wearing: "run-2").isEmpty)
        chats.put(back: look, on: second)
        #expect(chats.surfaces(wearing: "run-2") == [second])
        chats.dropFaces(of: "run-2")
        #expect(chats.surfaces(wearing: "run-2").isEmpty)
    }
}
