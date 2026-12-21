#if canImport(UIKit)
import CmuxMobileShare
import Foundation
import Testing
@testable import CmuxMobileShareUI

/// The share sheet's rules: what it can send, which destination it starts on, what it warns about,
/// and the job it hands to the app.
@MainActor @Suite struct ShareSheetModelTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)

    var agent: ShareDestination {
        ShareDestination(id: "agent:m1:w1:a", kind: .agent, title: "Fix login flow", macID: "m1", macName: "Studio",
                         workspaceID: "w1", tabID: "a", activityAt: now)
    }
    var terminal: ShareDestination {
        ShareDestination(id: "terminal:m2:w2:t", kind: .terminal, title: "zsh", macID: "m2", macName: "Air",
                         workspaceID: "w2", tabID: "t")
    }

    func snapshot(account: ShareSnapshot.Account = .ready, writtenAt: Date? = nil) -> ShareSnapshot {
        ShareSnapshot(account: account, userID: "u1",
                      macs: [.init(id: "m1", name: "Studio", isOnline: true), .init(id: "m2", name: "Air", isOnline: false)],
                      destinations: [.chief(macID: "m1", macName: "Studio"), agent, terminal],
                      writtenAt: writtenAt ?? now)
    }

    func photo(_ state: ShareSheetItem.State = .ready) -> ShareSheetItem {
        ShareSheetItem(kind: .image, name: "IMG_1.HEIC", uti: "public.heic", byteCount: 1_000, file: "IMG_1.HEIC", state: state)
    }

    @Test func availabilityFollowsTheSnapshot() {
        #expect(ShareSheetModel(snapshot: nil, recents: ShareRecents()).availability == .notOpenedYet)
        #expect(ShareSheetModel(snapshot: snapshot(account: .signedOut), recents: ShareRecents()).availability == .signedOut)
        #expect(ShareSheetModel(snapshot: snapshot(), recents: ShareRecents()).availability == .ready)
        let noMac = ShareSnapshot(account: .noMac, userID: "u1", macs: [], destinations: [], writtenAt: now)
        #expect(ShareSheetModel(snapshot: noMac, recents: ShareRecents()).availability == .noMac)
    }

    /// Sharing to the same chat again is one tap: the latest destination is already picked.
    @Test func startsOnTheMostRecentDestination() {
        var recents = ShareRecents()
        recents.record(terminal.id, at: now)
        let model = ShareSheetModel(snapshot: snapshot(), recents: recents, now: { now })
        #expect(model.selected?.id == terminal.id)
    }

    @Test func sendsNeitherWhileLoadingNorWithNothing() {
        let model = ShareSheetModel(snapshot: snapshot(), recents: ShareRecents(), items: [photo(.loading)], now: { now })
        #expect(!model.canSend, "an item still copying holds Send")
        model.update(photo(.ready).with(id: model.items[0].id))
        #expect(model.canSend)
        model.remove(model.items[0])
        #expect(!model.canSend, "no items and no text")
        model.text = "  look at this  "
        #expect(model.canSend, "text alone is a share")
        #expect(model.job()?.text == "look at this")
    }

    @Test func failedItemsAreLeftOutAndSaidOnce() {
        let model = ShareSheetModel(snapshot: snapshot(), recents: ShareRecents(),
                                    items: [photo(), photo(.failed("unreadable")), photo(.failed("unreadable"))], now: { now })
        #expect(model.notices.contains(.itemsFailed(count: 2)))
        #expect(model.job()?.items.count == 1)
    }

    @Test func warnsWhenTheMacIsOfflineOrTheListIsOld() {
        let model = ShareSheetModel(snapshot: snapshot(writtenAt: now.addingTimeInterval(-2 * 24 * 3600)),
                                    recents: ShareRecents(), items: [photo()], now: { now })
        model.select(terminal)
        #expect(model.notices.contains(.macOffline(name: "Air")))
        #expect(model.notices.contains(.stale))
        model.select(agent)
        #expect(!model.notices.contains(.macOffline(name: "Studio")))
    }

    @Test func theJobNamesTheAccountAndTheDestination() {
        let model = ShareSheetModel(snapshot: snapshot(), recents: ShareRecents(), items: [photo()], text: "hi", now: { now })
        model.select(agent)
        let job = model.job()
        #expect(job?.userID == "u1")
        #expect(job?.destination.id == agent.id)
        #expect(job?.items.map(\.file) == ["IMG_1.HEIC"])
    }

    @Test func sendCommitsRemembersAndOpens() async {
        let host = RecordingHost()
        let model = ShareSheetModel(snapshot: snapshot(), recents: ShareRecents(), items: [photo()], host: host, now: { now })
        model.select(agent)
        await model.send()
        #expect(host.committed.count == 1)
        #expect(host.remembered == [agent.id])
        #expect(model.phase == .handedOff(opened: true))
        #expect(host.finished)
    }

    @Test func aFailedSaveCanBeSentAgain() async {
        let host = RecordingHost()
        host.failCommit = true
        let model = ShareSheetModel(snapshot: snapshot(), recents: ShareRecents(), items: [photo()], host: host, now: { now })
        await model.send()
        #expect(model.phase == .failed(ShareStrings.couldNotSave))
        #expect(model.canSend)
        host.failCommit = false
        await model.send()
        #expect(model.phase == .handedOff(opened: true))
    }
}

@MainActor
private final class RecordingHost: ShareSheetHost {
    struct Refused: Error {}
    var failCommit = false
    var committed: [ShareJob] = []
    var remembered: [String] = []
    var finished = false

    func commit(_ job: ShareJob) async throws {
        if failCommit { throw Refused() }
        committed.append(job)
    }
    func remember(_ destination: ShareDestination) { remembered.append(destination.id) }
    func openApp(for job: ShareJob) async -> Bool { true }
    func cancel() {}
    func finish() { finished = true }
    func openAppAlone() async -> Bool { true }
}

private extension ShareSheetItem {
    func with(id: String) -> ShareSheetItem {
        var copy = self
        copy.id = id
        return copy
    }
}
#endif
