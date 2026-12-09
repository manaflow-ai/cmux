import CmuxMobileAgentChat
import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileLive

/// The Mac's cmux is finishing an update and takes this iPhone's chats in a moment (T45, third
/// review): hostd's `daemon.updating` (its daemon restarting on the new version), and the
/// daemon's `acpmux.outdated` (its agent service still the one from before the update, which the
/// Mac app replaces at its launch). Neither is anything for the person to update: a chat's start
/// is asked again quietly, as while the Mac's pairing record for the phone is pending, and only a
/// start still refused past the last pause says "cmux on <Mac> is finishing an update; try again
/// in a moment". An older Mac's `daemon.outdated` still says to update cmux on it.
@MainActor
@Suite struct MacFinishingAnUpdateTests {
    static let english = "cmux on this Mac is finishing an update; try again in a moment"
    static let reasons = ["daemon.updating", "acpmux.outdated"]

    /// The Mac's refusal of an agent verb with `reason`, in its English (the mobile host's
    /// `not_trusted`, the daemon's `agent_session.not_trusted`).
    static func refused(_ reason: String) -> Data {
        let code = reason == "acpmux.outdated" ? "agent_session.not_trusted" : "not_trusted"
        return Data(#"{"id":"1","ok":false,"error":"\#(english)","error_code":"\#(code)","data":{"reason":"\#(reason)","retryable":true}}"#.utf8)
    }

    /// The phone's own sentence, naming the Mac when it knows its name, never the Mac's English
    /// and never "Update cmux".
    @Test func aMacFinishingAnUpdateSaysToTryAgainInAMoment() {
        for reason in Self.reasons {
            let named = AgentStartCopy.refusal(reason, mac: "Studio Mac")
            let unnamed = AgentStartCopy.refusal(reason)
            #expect(named == AgentStartCopy.updating("Studio Mac"), "\(reason)")
            #expect(unnamed == AgentStartCopy.updating(nil), "\(reason)")
            #expect(named == "cmux on Studio Mac is finishing an update; try again in a moment.", "\(reason)")
            #expect(unnamed == "cmux on the Mac is finishing an update; try again in a moment.", "\(reason)")
            #expect(named?.hasPrefix("Update cmux") == false, "\(reason)")
            let rpc = AcpmuxConnection.RPCError(code: -32003, message: Self.english, reason: reason)
            #expect(rpc.errorDescription == unnamed, "\(reason)")
            #expect(rpc.shownMessage(mac: "Studio Mac") == named, "\(reason)")
            #expect(AcpmuxSessionSource.message(rpc, macName: "Studio Mac") == named, "\(reason)")
        }
        // An older Mac's daemon still reads as a Mac to update.
        #expect(AgentStartCopy.refusal("daemon.outdated", mac: "Studio Mac") == AgentStartCopy.outdated("Studio Mac"))
        #expect(AgentStartCopy.outdated("Studio Mac").hasPrefix("Update cmux on Studio Mac"))
    }

    /// A start while the Mac finishes an update is asked again quietly after each pause and starts
    /// once the update is done; still refused past the last pause, the start says the phone's
    /// sentence naming the Mac, never a Mac to update (``AppTabStartResult/unsupported``).
    @Test func aStartWhileTheMacFinishesAnUpdateIsAskedAgainQuietly() async throws {
        typealias B = LiveWorkspaceCreationBackend
        for reason in Self.reasons {
            var asked = 0
            var paused: [Duration] = []
            let started = try await B.askedWhilePending(pauses: [.seconds(1), .seconds(2), .seconds(4)], sleep: { paused.append($0) }) {
                asked += 1
                return asked < 3 ? Self.refused(reason) : PhoneCredentialReplacedOrPendingTests.started
            }
            #expect(asked == 3, "\(reason)")
            #expect(paused == [.seconds(1), .seconds(2)], "\(reason)")
            #expect(try B.appTabStartResult(started, cwd: "/Users/me/app", bound: nil) == .bound(session: "s1"), "\(reason)")

            asked = 0
            let still = try await B.askedWhilePending(pauses: [.seconds(1), .seconds(2)], sleep: { _ in }) {
                asked += 1
                return Self.refused(reason)
            }
            #expect(asked == 3, "\(reason)")
            let error = #expect(throws: WorkspaceCreationError.self, "\(reason)") {
                try B.appTabStartResult(still, cwd: "/Users/me/app", bound: nil, mac: "Studio Mac")
            }
            #expect(error?.message == AgentStartCopy.updating("Studio Mac"), "\(reason)")
            #expect(error?.isForPerson == true, "\(reason)")
            #expect(error?.message.contains(Self.english) == false, "\(reason)")
        }

        // An older Mac's `daemon.outdated` is asked once and reads as a Mac to update
        // (``AppTabStartResult/unsupported``: "Update cmux on <Mac> to start this chat").
        var asked = 0
        let outdated = try await B.askedWhilePending(pauses: [.seconds(1)], sleep: { _ in }) {
            asked += 1
            return Self.refused("daemon.outdated")
        }
        #expect(asked == 1)
        #expect(try B.appTabStartResult(outdated, cwd: "/Users/me/app", bound: nil, mac: "Studio Mac") == .unsupported)
    }

    /// The daemon's `acpmux.outdated` in a chat's start: asked again quietly with the app-tab
    /// start's own pauses (0.5, 1, 2 and 4 s), then the update-finishing sentence, never "Update
    /// cmux on <Mac> to start this chat".
    @Test func anOlderAgentServiceIsAskedAgainQuietlyThenSaysTheUpdateIsFinishing() async throws {
        typealias B = LiveWorkspaceCreationBackend
        #expect(B.passingReasons.contains("acpmux.outdated"))
        var asked = 0
        var paused: [Duration] = []
        let reply = try await B.askedWhilePending(pauses: B.pendingPauses, sleep: { paused.append($0) }) {
            asked += 1
            return Self.refused("acpmux.outdated")
        }
        #expect(asked == 5)
        #expect(paused == [.milliseconds(500), .seconds(1), .seconds(2), .seconds(4)])
        let error = #expect(throws: WorkspaceCreationError.self) {
            try B.appTabStartResult(reply, cwd: "/Users/me/app", bound: nil, mac: "Studio Mac")
        }
        #expect(error?.message == AgentStartCopy.updating("Studio Mac"))
        #expect(error?.message != AgentStartCopy.update("Studio Mac"))
    }
}
