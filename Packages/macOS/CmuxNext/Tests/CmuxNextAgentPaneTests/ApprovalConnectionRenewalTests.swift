import Foundation
import Testing
@testable import CmuxNextAgentPane

/// The connection an answer's prompt was read on goes away while the answer reads the prompt again
/// (``AcpmuxPersonSession`` renews it once): what the answer may still send on the new one.
@MainActor @Suite struct ApprovalConnectionRenewalTests {
    typealias Line = AcpmuxPersonSessionTests.FakeLine

    private static let environment = AcpmuxEnvironment(
        executable: URL(fileURLWithPath: "/usr/bin/true"), home: URL(fileURLWithPath: "/tmp/acpmux-renewal", isDirectory: true),
        socketPath: "/tmp/acpmux-renewal/acpmux.sock", daemonArguments: [], childEnvironment: [:])
    private static let pending: [String: Any] = ["sessionId": "s1", "pending": [["permissionId": "p1", "request": [
        "toolCall": ["title": "Bash", "rawInput": ["command": "ls"]],
        "options": [["optionId": "once", "kind": "allow_once"], ["optionId": "no", "kind": "reject_once"]]] as [String: Any]]]]

    /// Lines of a daemon with one prompt. The first is the person's and ends at its second call; every later one is
    /// the person's when `renewedIsPerson`.
    private func session(renewedIsPerson: Bool, opened: @escaping (Line) -> Void) -> AcpmuxPersonSession {
        var first = true
        return AcpmuxPersonSession(idleTimeout: .seconds(60)) { _, _, _, _ in
            let line = Line(isPerson: first || renewedIsPerson), ends = first
            first = false
            line.handler = { this, method, _ in
                if ends, this.calls.count == 2 { this.isClosed = true; return nil }
                return method == "_acpmux/info" ? Self.pending : ["ok": true]
            }
            opened(line)
            return .success(line)
        }
    }

    @Test(arguments: [(true, true), (true, false), (false, true), (false, false)])
    func anAnswerGoesOutOnlyWhereItsProofHolds(allow: Bool, renewedIsPerson: Bool) async throws {
        var lines: [Line] = []
        let session = session(renewedIsPerson: renewedIsPerson) { lines.append($0) }
        defer { session.invalidate() }
        let answerer = AcpmuxApprovalAnswerer(environment: Self.environment, chiefHomeID: nil, personSession: session)
        let approval = try #require(await answerer.pendingApproval(session: "local/s1"))
        var spent = 0
        let answered = await answerer.answerOnce(approval, allow: allow, spend: { spent += 1; return true })
        // A deny needs no person; an allow does.
        let goes = !allow || renewedIsPerson
        #expect(answered == goes)
        #expect(lines.count == 2)
        #expect(lines[0].calls.map(\.method) == ["_acpmux/info", "_acpmux/info"])
        #expect(lines[1].calls.map(\.method) == (goes ? ["_acpmux/info", "_acpmux/permission_respond"] : ["_acpmux/info"]))
        #expect(spent == (goes ? 1 : 0), "an answer that does not go out keeps its ticket")
    }

    @Test(arguments: [true, false]) func aCallFollowsItsProofToTheNewConnection(renewedIsPerson: Bool) async throws {
        var lines: [Line] = []
        let session = session(renewedIsPerson: renewedIsPerson) { lines.append($0) }
        defer { session.invalidate() }
        #expect(await session.call(Self.environment, method: "_acpmux/ping", params: [:]) != nil)
        let line = try #require(await session.open(Self.environment))
        defer { line.close() }
        #expect(line.isPerson)
        #expect((await line.call("_acpmux/github_app_lease", ["token": "t"]) != nil) == renewedIsPerson)
        #expect(line.isPerson == renewedIsPerson, "the line says whose the connection is now")
        #expect(lines.count == 2)
        #expect(lines[1].calls.map(\.method) == (renewedIsPerson ? ["_acpmux/github_app_lease"] : []))
    }
}
