import AppKit
import CmuxNextAgentPane
import CmuxNextSettings
import CmuxNextTestSupport
import Foundation
import Testing
@testable import CmuxNextDiff
@testable import CmuxNextTerminalComments

@MainActor
@Suite(.serialized)
struct TerminalCommentsPopupTests {
    final class GatedCommentsHost: DiffCommentsStoring {
        var comments: [String: [JSONValue]] = [:]
        var releaseDelete: CheckedContinuation<Void, Never>?
        var deleteStarted: CheckedContinuation<Void, Never>?

        var supportsCommentThreads: Bool { true }

        func listComments(root: String) async throws(AgentPaneGitFailure) -> JSONValue {
            ["root": .string(root), "comments": .array(comments[root] ?? [])]
        }

        func saveComment(root: String, comment: JSONValue, key: String) async throws(AgentPaneGitFailure) -> JSONValue {
            guard case .object(var record) = comment else { throw AgentPaneGitFailure.failed }
            record["id"] = .string("c\((comments[root]?.count ?? 0) + 1)")
            record["updatedAt"] = .number(1)
            comments[root, default: []].append(.object(record))
            return ["comment": .object(record)]
        }

        func deleteComments(root: String, ids: [String], versions: [String: JSONValue], key: String) async throws(AgentPaneGitFailure) -> JSONValue {
            deleteStarted?.resume()
            deleteStarted = nil
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                releaseDelete = cont
            }
            comments[root]?.removeAll { ids.contains($0["id"]?.stringValue ?? "") }
            return ["deleted": .number(Double(ids.count)), "ids": .array(ids.map(JSONValue.string))]
        }

        func postReview(root: String, ids: [String], versions: [String: JSONValue], key: String) async throws(AgentPaneGitFailure) -> JSONValue { [:] }
        func sendComments(root: String, acpSession: String, ids: [String], versions: [String: JSONValue], text: String, key: String) async throws(AgentPaneGitFailure) -> JSONValue { ["sent": .number(Double(ids.count))] }
        func sendThreadedComments(root: String, acpSession: String, ids: [String], text: String?, key: String) async throws(AgentPaneGitFailure) -> JSONValue {
            ["sent": .number(Double(ids.count)), "cleared": [], "threads": .array(ids.map(JSONValue.string))]
        }
    }

    static let root = "/Users/me/project"

    @Test func terminalCommentsPopupIgnoresStaleCrossTerminalResolveAndClosesWhenEmptiedExternally() async throws {
        _ = NSApplication.shared
        let host = GatedCommentsHost()
        let model = CommentThreadsModel(root: Self.root, store: host, interval: .seconds(60))
        let termA = CommentedTerminal(id: "tab-A", title: "zsh", cwd: Self.root)
        let termB = CommentedTerminal(id: "tab-B", title: "zsh", cwd: Self.root)
        let threadA = try await model.comment(on: termA, quote: "a", message: "msgA", acpSession: "acp-1", key: "op-a")
        _ = try await model.comment(on: termB, quote: "b", message: "msgB", acpSession: "acp-1", key: "op-b")
        model.stopPolling()

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        let anchor = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        window.contentView?.addSubview(anchor)
        window.orderFrontRegardless()
        defer { window.closeAfterTest() }

        let popup = TerminalCommentsPopup()
        defer { popup.close() }
        popup.show(model, terminalID: "tab-A", anchor: anchor, makeKey: false, reveal: { _ in })
        #expect(popup.isShown)

        // Start resolving tab-A's only thread, then switch the popup to tab-B before resolve finishes.
        let started = Task { @MainActor in
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                host.deleteStarted = cont
            }
        }
        popup.state.onResolve(threadA.id)
        await started.value

        popup.show(model, terminalID: "tab-B", anchor: anchor, makeKey: false, reveal: { _ in })
        #expect(popup.isShown)
        #expect(popup.state.terminalID == "tab-B")

        // Finish tab-A's resolve and drain main-actor turns: tab-B's popup must stay open.
        host.releaseDelete?.resume()
        host.releaseDelete = nil
        for _ in 0..<40 where !model.threads(onTerminal: "tab-A").isEmpty {
            await Task.yield()
        }
        for _ in 0..<10 { await Task.yield() }
        #expect(model.threads(onTerminal: "tab-A").isEmpty)
        #expect(popup.isShown, "stale resolve from tab-A must not close tab-B's popup")
        #expect(popup.state.terminalID == "tab-B")

        // External resolution empties tab-B's threads: popup must auto-close via follow/resize.
        host.comments[Self.root] = []
        await model.refresh()
        for _ in 0..<40 where popup.isShown {
            await Task.yield()
        }
        #expect(!popup.isShown, "popup must auto-close when its terminal's last thread disappears externally")
    }
}
