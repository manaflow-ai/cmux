import CmuxMobileAgentChat
import Foundation
import Testing
@testable import CmuxMobileLive

/// `daemon.updating`: the Mac's cmux is finishing an update (its daemon restarting on the new
/// version) and takes this iPhone's chats in a moment (T45, third review). Unlike
/// `daemon.outdated`, a genuinely older Mac, there is nothing for the person to update: a chat's
/// start is asked again quietly, as while the Mac's pairing record for the phone is pending, and
/// only a start still refused past the last pause says "cmux on <Mac> is finishing an update; try
/// again in a moment". `daemon.outdated` still says to update cmux on the Mac.
@MainActor
@Suite struct MacFinishingAnUpdateTests {
    static let english = "cmux on this Mac is finishing an update; try again in a moment"

    /// The mobile host's refusal of an agent verb with `reason`, in the Mac's English.
    static func refused(_ reason: String) -> Data {
        Data(#"{"id":"1","ok":false,"error":"\#(english)","error_code":"not_trusted","data":{"reason":"\#(reason)"}}"#.utf8)
    }

    /// The phone's own sentence, naming the Mac when it knows its name, never the Mac's English
    /// and never "Update cmux"; an older Mac's `daemon.outdated` still says to update.
    @Test func aMacFinishingAnUpdateSaysToTryAgainInAMoment() {
        let named = AgentStartCopy.refusal("daemon.updating", mac: "Studio Mac")
        let unnamed = AgentStartCopy.refusal("daemon.updating")
        #expect(named == AgentStartCopy.updating("Studio Mac"))
        #expect(unnamed == AgentStartCopy.updating(nil))
        #expect(named == "cmux on Studio Mac is finishing an update; try again in a moment.")
        #expect(unnamed == "cmux on the Mac is finishing an update; try again in a moment.")
        #expect(named != AgentStartCopy.outdated("Studio Mac"))
        let rpc = AcpmuxConnection.RPCError(code: -32003, message: Self.english, reason: "daemon.updating")
        #expect(rpc.errorDescription == unnamed)
        #expect(rpc.shownMessage(mac: "Studio Mac") == named)
        #expect(AcpmuxSessionSource.message(rpc, macName: "Studio Mac") == named)

        #expect(AgentStartCopy.refusal("daemon.outdated", mac: "Studio Mac") == AgentStartCopy.outdated("Studio Mac"))
        #expect(AgentStartCopy.outdated("Studio Mac").hasPrefix("Update cmux on Studio Mac"))
    }

    /// A start while the Mac finishes an update is asked again quietly after each pause and starts
    /// once the update is done; still refused past the last pause, the start says the phone's
    /// sentence naming the Mac. An older Mac's `daemon.outdated` is asked once and reads as a Mac
    /// to update (``AppTabStartResult/unsupported``: "Update cmux on <Mac> to start this chat").
    @Test func aStartWhileTheMacFinishesAnUpdateIsAskedAgainQuietly() async throws {
        typealias B = LiveWorkspaceCreationBackend
        var asked = 0
        var paused: [Duration] = []
        let started = try await B.askedWhilePending(pauses: [.seconds(1), .seconds(2), .seconds(4)], sleep: { paused.append($0) }) {
            asked += 1
            return asked < 3 ? Self.refused("daemon.updating") : PhoneCredentialReplacedOrPendingTests.started
        }
        #expect(asked == 3)
        #expect(paused == [.seconds(1), .seconds(2)])
        #expect(try B.appTabStartResult(started, cwd: "/Users/me/app", bound: nil) == .bound(session: "s1"))

        asked = 0
        let still = try await B.askedWhilePending(pauses: [.seconds(1), .seconds(2)], sleep: { _ in }) {
            asked += 1
            return Self.refused("daemon.updating")
        }
        #expect(asked == 3)
        let error = #expect(throws: WorkspaceCreationError.self) {
            try B.appTabStartResult(still, cwd: "/Users/me/app", bound: nil, mac: "Studio Mac")
        }
        #expect(error?.message == AgentStartCopy.updating("Studio Mac"))
        #expect(error?.isForPerson == true)
        #expect(error?.message.contains(Self.english) == false)

        asked = 0
        let outdated = try await B.askedWhilePending(pauses: [.seconds(1)], sleep: { _ in }) {
            asked += 1
            return Self.refused("daemon.outdated")
        }
        #expect(asked == 1)
        #expect(try B.appTabStartResult(outdated, cwd: "/Users/me/app", bound: nil, mac: "Studio Mac") == .unsupported)
    }
}
