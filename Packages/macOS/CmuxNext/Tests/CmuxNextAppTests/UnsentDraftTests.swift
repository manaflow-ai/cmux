import CmuxNextActions
import CmuxNextAgentPane
import Foundation
import Testing
@testable import CmuxNextApp

/// cx-z5vd: a new chat's typed text, from before it has an acpmux session, comes back after a
/// relaunch. The page's `chat.unsentDraft` reaches the tab's kept drafts on disk, and the next run
/// opens that tab as the chat with the text as its draft (not as the New Tab page). Once the chat
/// has a session, acpmux keeps its draft and the tab's copy is gone.
@MainActor
struct UnsentDraftTests {
    static func request(_ method: String, _ params: [String: Any]) -> AgentPaneRequest {
        AgentPaneRequest(body: ["method": method, "params": params])
    }

    @Test func aMultiMegabyteDraftComesBackAfterARelaunch() throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: AgentUnsentDrafts.fileName), files = AgentPaneStateFiles()
        let large = String(repeating: "x", count: 2 * 1024 * 1024)
        AgentUnsentDrafts(file: file, files: files).set(large, for: "tab-large")
        #expect(AgentUnsentDrafts(file: file, files: files).draft(for: "tab-large") == large)
    }

    static func directory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appending(path: "unsent-drafts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    /// A seed made but never taken (the host failed before its handshake, and a stand-in page mounted
    /// without the draft) leaves the draft waiting: that page's empty text does not clear it, and the
    /// next host gets it. Taken, the page's clear clears it.
    @Test func aSeedNeverTakenKeepsTheDraftForTheNextHost() async throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: AgentUnsentDrafts.fileName), files = AgentPaneStateFiles()
        AgentUnsentDrafts(file: file, files: files).set("the saved draft", for: "tab-1")

        let drafts = AgentUnsentDrafts(file: file, files: files)
        _ = try #require(drafts.seed(for: "tab-1", session: nil))
        drafts.typed("", for: "tab-1")
        #expect(AgentUnsentDrafts(file: file, files: files).draft(for: "tab-1") == "the saved draft")
        let retry = try #require(drafts.seed(for: "tab-1", session: nil))
        #expect(await retry.take()?.draft == "the saved draft")
        drafts.typed("", for: "tab-1")
        #expect(AgentUnsentDrafts(file: file, files: files).draft(for: "tab-1") == nil)
    }

    /// A file this run cannot read is set aside, never replaced by an empty or partial one.
    @Test func anUnreadableFileIsSetAsideNotOverwritten() throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: AgentUnsentDrafts.fileName), files = AgentPaneStateFiles()
        let corrupt = Data("{\"tab-1\": \"half a dra".utf8)
        try corrupt.write(to: file)

        let drafts = AgentUnsentDrafts(file: file, files: files)
        // Nothing written yet: the file is as it was.
        drafts.typed("", for: "tab-2")
        #expect(try Data(contentsOf: file) == corrupt)
        drafts.typed("new text", for: "tab-2")
        // A fresh store reads after the queued save (AgentPaneStateFile), so the move has run too.
        #expect(AgentUnsentDrafts(file: file, files: files).draft(for: "tab-2") == "new text")
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        let aside = try #require(names.first { $0.contains("unreadable") })
        #expect(try Data(contentsOf: directory.appending(path: aside)) == corrupt)
    }

    /// A file that could not be read when the store loaded is set aside even when it reads by the
    /// first save (a read that failed once): the store never loaded its drafts, so it never writes
    /// over them.
    @Test func aFileUnreadableAtLoadIsSetAsideEvenWhenItReadsLater() throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: AgentUnsentDrafts.fileName), files = AgentPaneStateFiles()
        try Data("{\"tab-1\": \"half a dra".utf8).write(to: file)

        let drafts = AgentUnsentDrafts(file: file, files: files)
        let readable = Data("{\"tab-1\":\"kept draft\"}".utf8)
        try readable.write(to: file)
        drafts.typed("new text", for: "tab-2")
        #expect(AgentUnsentDrafts(file: file, files: files).draft(for: "tab-2") == "new text")
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        let aside = try #require(names.first { $0.contains("unreadable") })
        #expect(try Data(contentsOf: directory.appending(path: aside)) == readable)
    }

    /// A draft larger than the former limit is retained and merged without loss.
    @Test func aLargeTypedMergeKeepsTheSavedDraft() throws {
        let directory = try Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: AgentUnsentDrafts.fileName), files = AgentPaneStateFiles()
        let saved = String(repeating: "s", count: 2 * 1024 * 1024)
        AgentUnsentDrafts(file: file, files: files).set(saved, for: "tab-1")

        let drafts = AgentUnsentDrafts(file: file, files: files)
        drafts.typed("x", for: "tab-1")
        #expect(drafts.draft(for: "tab-1") == saved + "\n\nx")
        #expect(AgentUnsentDrafts(file: file, files: files).draft(for: "tab-1") == saved + "\n\nx")
    }

    /// Another machine's tab whose id a tab of this Mac also has keeps its own draft: closing it
    /// clears that one only, never this Mac's (#36767 review at a3fa88d2: the close cleared by bare id).
    @Test func closingAnotherMachinesTabWithTheSameIDKeepsThisMacsDraft() {
        let tabs = AgentTabStore(build: nil, registry: ActionRegistry(), environment: [:], showcase: true)
        tabs.unsentDrafts = AgentUnsentDrafts(file: nil, files: AgentPaneStateFiles()) { "this-mac" }
        tabs.unsentDrafts.typed("local draft", for: "tab-1")
        tabs.unsentDrafts.set("remote draft", for: "tab-1", machine: "other-mac")
        #expect(tabs.unsentDrafts.hasDraft("tab-1", machine: "this-mac"), "this Mac's tab keeps the bare id")
        tabs.release("tab-1", machine: "other-mac")
        #expect(tabs.unsentDrafts.draft(for: "tab-1") == "local draft")
        #expect(!tabs.unsentDrafts.hasDraft("tab-1", machine: "other-mac"))
    }

    /// The merge keeps both texts once, and leaves a text that already holds the other as it is.
    @Test func theMergeKeepsBothOnce() {
        #expect(AgentUnsentDrafts.merged(typed: "b", kept: "a") == "a\n\nb")
        #expect(AgentUnsentDrafts.merged(typed: "a", kept: "a") == "a")
        #expect(AgentUnsentDrafts.merged(typed: "a\n\nb", kept: "a") == "a\n\nb")
        // Never by substring: both drafts stay.
        #expect(AgentUnsentDrafts.merged(typed: "debugging", kept: "bug") == "bug\n\ndebugging")
        #expect(AgentUnsentDrafts.merged(typed: "a and more", kept: "a") == "a\n\na and more")
        #expect(AgentUnsentDrafts.merged(typed: "b", kept: "a\n\nb") == "a\n\nb")
    }
}
