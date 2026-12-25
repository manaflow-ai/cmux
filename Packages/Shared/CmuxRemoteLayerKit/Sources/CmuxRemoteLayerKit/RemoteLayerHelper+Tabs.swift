import CmuxRemoteLayerWire
public import Foundation

/// What became of the tabs a helper saved something for (PROTOCOL.md, "Tabs that last").
extension RemoteLayerHelper {
    /// Where the tab behind a link is (``RemoteLayerMessage/SurfaceOpen/link``).
    public enum TabStatus: String, Sendable, CaseIterable {
        case open
        /// Closed, and Reopen Closed Tab, its link or a saved group can bring it back.
        case reopenable
        /// Nothing can bring it back: what the helper saved for it can go.
        case gone
        /// cmux cannot tell. **Never delete anything on it**: the link may be another cmux's (a second build on this
        /// Mac), cmux may still be starting, or it is an older cmux. A build in Preview is always told this.
        case unknown
    }

    /// Asks cmux where the tabs behind `links` are. Every link gets an answer, ``TabStatus/unknown`` while cmux is not
    /// connected. A helper hears only about tabs cmux gave it; any other link is `unknown`.
    public func tabStatus(of links: [URL]) async -> [URL: TabStatus] {
        await withCheckedContinuation { continuation in
            tabs.ask(links) { continuation.resume(returning: $0) }
        }
    }

    /// Deletes what the helper saved for tabs that are gone for good: asks when cmux connects (a tab can go while the
    /// helper is not running), each time cmux opens a pane, and now. `saved` gives the links the helper has data for;
    /// `delete` gets each one whose tab is ``TabStatus/gone``, and no other.
    ///
    /// ```swift
    /// helper.cleanUpTabs(saved: { notes.links }, delete: { notes.delete($0) })
    /// ```
    public func cleanUpTabs(saved: @escaping @MainActor () -> [URL], delete: @escaping @MainActor (URL) -> Void) {
        tabs.cleanUp = (saved, delete)
        tabs.runCleanUp()
    }
}

/// The helper's questions about its tabs that cmux has not answered yet.
@MainActor
final class RemoteLayerTabQuestions {
    typealias Status = RemoteLayerHelper.TabStatus

    var cleanUp: (saved: @MainActor () -> [URL], delete: @MainActor (URL) -> Void)?
    /// Sends to the connected cmux; nil while there is none that answers.
    private var send: ((RemoteLayerMessage) -> Bool)?
    private var waiting: [UInt64: @MainActor ([String: String]) -> Void] = [:]
    private var last: UInt64 = 0

    func connected(_ send: @escaping (RemoteLayerMessage) -> Bool) {
        self.send = send
        runCleanUp()
    }

    /// Nobody will answer what is still open.
    func disconnected() {
        send = nil
        let unanswered = waiting.values
        waiting = [:]
        for answer in unanswered { answer([:]) }
    }

    func ask(_ links: [URL], answer: @escaping @MainActor ([URL: Status]) -> Void) {
        let told: @MainActor ([String: String]) -> Void = { tabs in
            answer(Dictionary(links.map { ($0, tabs[$0.absoluteString].flatMap(Status.init) ?? .unknown) }, uniquingKeysWith: { first, _ in first }))
        }
        guard let send, !links.isEmpty else { return told([:]) }
        last += 1
        waiting[last] = told
        if !send(.tabsCheck(.init(id: last, links: links.map(\.absoluteString)))) { waiting.removeValue(forKey: last)?([:]) }
    }

    func answered(_ status: RemoteLayerMessage.TabsStatus) { waiting.removeValue(forKey: status.id)?(status.tabs) }

    func runCleanUp() {
        guard send != nil, let cleanUp else { return }
        let links = cleanUp.saved(), limit = RemoteLayerMessage.TabsCheck.limit
        for start in stride(from: 0, to: links.count, by: limit) {
            ask(Array(links[start..<min(start + limit, links.count)])) { tabs in
                for (link, status) in tabs where status == .gone { cleanUp.delete(link) }
            }
        }
    }
}
