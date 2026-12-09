import CmuxMobileModel
import Foundation
import Testing
@testable import CmuxMobileLive

/// New Agent Chat from the phone in any folder the Mac can open (Aziz, 2026-12-05: "Couldn't create
/// a workspace on Aziz's MacBook Pro (NIGHTLY). Agent chats start in a project folder, not the home
/// folder."). The phone refuses no folder: the workspace is made, and the chat's first send names the
/// folder to the Mac's daemon (`agent-session-start`), which judges it as the Mac's own New Agent Chat
/// does (the home folder after "Start in your home folder?").
@MainActor
@Suite(.serialized) struct AnyFolderChatCreationTests {
    let keyed = KeyedWorkspaceCreationTests()

    /// The folder the first send of the chat made for `directory` gives the Mac, after the create.
    func firstSendFolder(_ directory: String?) async throws -> String? {
        let daemon = KeyedWorkspaceCreationTests.FakeDaemon()
        let (backend, sync) = try await keyed.connected(daemon)
        let asked = NewWorkspaceRequest(macID: "m", directory: directory, start: .agent(""),
                                        creationKey: UUID().uuidString.lowercased())
        let made = try await backend.create(asked, placeholder: keyed.placeholder(asked))
        #expect(made.id == asked.creationKey)
        #expect(daemon.created.count == 1)
        let tab = try #require(sync.tree?.workspaces.first { $0.id == made.id }?.tabs.first)
        _ = try? await backend.startAppTab(tabID: tab.id, macID: "m", cwd: nil)
        let start = try #require(daemon.sent("agent-session-start").last)
        return start["cwd"] as? String
    }

    @Test func theHomeFolderMakesTheWorkspaceAndTheMacAsksAtTheFirstSend() async throws {
        #expect(try await firstSendFolder("~") == "/Users/me")
        #expect(try await firstSendFolder("/Users/me") == "/Users/me")
    }

    @Test func aFolderNoMacWorkspaceHasStartsThere() async throws {
        #expect(try await firstSendFolder("~/Downloads/notes") == "/Users/me/Downloads/notes")
        #expect(try await firstSendFolder("/opt/tools") == "/opt/tools")
    }

    @Test func noFolderLeavesTheChoiceToTheMac() async throws {
        #expect(try await firstSendFolder(nil) == nil)
    }

    @Test func aFolderNamedOnlyRelativeIsStillRefused() async throws {
        let daemon = KeyedWorkspaceCreationTests.FakeDaemon()
        let (backend, _) = try await keyed.connected(daemon)
        let asked = NewWorkspaceRequest(macID: "m", directory: "src/../..", start: .agent(""),
                                        creationKey: UUID().uuidString.lowercased())
        await #expect(throws: WorkspaceCreationError.self) {
            _ = try await backend.create(asked, placeholder: keyed.placeholder(asked))
        }
        #expect(daemon.created.isEmpty)
    }
}
