import Foundation
import Testing
@testable import CmuxMobileModel

/// A new workspace that fails says why in plain words, and offers Retry only when a second try
/// can work and can't make a second workspace (Aziz, 2026-12-04: the toast said only "Couldn't
/// create a workspace on Aziz's MacBook Pro (NIGHTLY)").
@MainActor @Suite struct WorkspaceCreationNoticeTests {
    let mac = "Aziz's MacBook Pro (NIGHTLY)"

    @Test func aLostLinkSaysTheConnectionDroppedAndOffersRetryWhenKeyed() {
        let lost = WorkspaceCreationError("daemon channel closed", kind: .lostConnection, retrySafe: true)
        let notice = WorkspaceCreationNotice.make(mac: mac, message: lost.message, error: lost, taskPlace: nil)
        #expect(notice.title == "Couldn't create a workspace on \(mac)")
        #expect(notice.detail == "The connection to \(mac) dropped before it answered.")
        #expect(notice.offersRetry)
        // Not keyed (an older Mac's lane, a terminal workspace): the Mac may have made it, so no Retry.
        let unkeyed = WorkspaceCreationError("reply timed out", kind: .lostConnection)
        #expect(!WorkspaceCreationNotice.make(mac: mac, message: unkeyed.message, error: unkeyed, taskPlace: nil).offersRetry)
    }

    @Test func noLinkAndABusyMacSayWhy() {
        let offline = WorkspaceCreationError("Not connected", kind: .notConnected, retrySafe: true)
        let notice = WorkspaceCreationNotice.make(mac: mac, message: offline.message, error: offline, taskPlace: nil)
        #expect(notice.detail == "This iPhone isn't connected to \(mac) right now.")
        #expect(notice.offersRetry)
        let busy = WorkspaceCreationError("database is locked", kind: .macBusy, retrySafe: true)
        #expect(WorkspaceCreationNotice.make(mac: mac, message: busy.message, error: busy, taskPlace: nil).detail
            == "\(mac) was busy and didn't make it.")
        // The daemon's own words for its lock read as busy too, never as SQLite's.
        let raw = WorkspaceCreationError("database is locked")
        let said = WorkspaceCreationNotice.make(mac: mac, message: raw.message, error: raw, taskPlace: nil)
        #expect(said.detail == "\(mac) was busy and didn't make it.")
        #expect(!said.offersRetry)
    }

    @Test func theMacsOwnRefusalIsSaidAsItsWordsWithoutRetry() {
        let folder = WorkspaceCreationError("Agent chats start in a project folder, not the home folder. Pick a project folder.",
                                            isForPerson: true)
        let notice = WorkspaceCreationNotice.make(mac: mac, message: folder.message, error: folder, taskPlace: nil)
        #expect(notice.detail == folder.message)
        #expect(!notice.offersRetry)
        // A sentence from the Mac that wasn't written for the person is quoted as the Mac's.
        let quoted = WorkspaceCreationError("Workspace names are at most 128 characters")
        #expect(WorkspaceCreationNotice.make(mac: mac, message: quoted.message, error: quoted, taskPlace: nil).detail
            == "\(mac) said: Workspace names are at most 128 characters")
        // A code or a dump is never shown.
        let code = WorkspaceCreationError("workspace_key_conflict")
        #expect(WorkspaceCreationNotice.make(mac: mac, message: code.message, error: code, taskPlace: nil).detail == nil)
    }

    @Test func aRefusedTaskKeepsItsOwnWords() {
        let lost = WorkspaceCreationError("daemon channel closed", kind: .lostConnection, retrySafe: true)
        #expect(WorkspaceCreationNotice.make(mac: mac, message: lost.message, error: lost, taskPlace: .composer).title
            == "Couldn't start the task on \(mac). It's back in the composer.")
        #expect(WorkspaceCreationNotice.make(mac: mac, message: lost.message, error: lost, taskPlace: .mayHaveStarted).title
            == "The task may have started on \(mac). Check its workspaces before starting it again.")
    }

    // MARK: Retry

    let suite = "cmuxMobile.tests.notice.\(UUID().uuidString)"

    func make() throws -> (AppStore, WorkspaceCreator, ScriptedBackend) {
        let store = AppStore.mock(tabMemory: .inMemory())
        let backend = ScriptedBackend()
        let defaults = try #require(UserDefaults(suiteName: suite))
        return (store, WorkspaceCreator(store: store, backend: backend, defaults: defaults), backend)
    }

    @Test func retrySendsTheSameKeyedRequestUnderTheSamePlaceholder() async throws {
        let (store, creator, backend) = try make()
        backend.result = { _ in .failure(WorkspaceCreationError("daemon channel closed", kind: .lostConnection, retrySafe: true)) }
        let placeholder = try #require(creator.create())
        await creator.settle()
        #expect(!store.workspaces.contains { $0.id == placeholder.id })
        let notice = try #require(creator.failureNotice(placeholder.id, macName: "Mac Studio"))
        #expect(notice.offersRetry)

        let real = Workspace(id: "w9", macID: "mac-studio", title: placeholder.title, directory: "~", tabs: placeholder.tabs,
                             lastActivityAt: Date())
        backend.result = { _ in .success(real) }
        let again = try #require(creator.retry(placeholder.id))
        #expect(again.id == placeholder.id)
        #expect(store.isPending(placeholder.id))
        await creator.settle()
        // One creation key across both tries: the Mac answers the second with what the first made.
        #expect(backend.requests.count == 2)
        #expect(backend.requests[0].creationKey == backend.requests[1].creationKey)
        #expect(store.workspaces.filter { $0.id == "w9" }.count == 1)
        #expect(creator.phases[placeholder.id] == .created("w9"))
        #expect(creator.failureNotice(placeholder.id, macName: "Mac Studio") == nil)
    }

    @Test func noRetryForTheMacsRefusalAnUnkeyedLossOrATask() async throws {
        let (_, creator, backend) = try make()
        backend.result = { _ in .failure(WorkspaceCreationError("Pick a project folder.", isForPerson: true)) }
        let refused = try #require(creator.create())
        await creator.settle()
        #expect(creator.failureNotice(refused.id, macName: "Mac Studio")?.offersRetry == false)
        #expect(creator.retry(refused.id) == nil)

        backend.result = { _ in .failure(WorkspaceCreationError("reply timed out", kind: .lostConnection)) }
        let unkeyed = try #require(creator.create())
        await creator.settle()
        #expect(creator.retry(unkeyed.id) == nil)
        #expect(backend.requests.count == 2)
    }

    @Test func everyRequestHasItsOwnLowercaseKey() {
        let first = NewWorkspaceRequest(macID: "m")
        let second = NewWorkspaceRequest(macID: "m")
        #expect(first.creationKey != second.creationKey)
        #expect(first.creationKey == first.creationKey.lowercased())
        #expect(UUID(uuidString: first.creationKey) != nil)
    }
}
