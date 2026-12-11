#if os(iOS)
import CmuxMobileModel
import UIKit

/// `devswitch.chat.reopenKeep` `one`: the chat page a popped workspace screen showed, kept for the
/// same chat opened again.
///
/// A reopen built the page again in the frame after the push started: the controller, its list,
/// the cells on screen and their drawings (27 to 31 ms of main-thread CPU, the open bench
/// 2026-12-11), for a chat whose store never left. Kept, the same chat's page is the controller
/// it had, as it was.
///
/// What is kept is the UIKit half only: `ChatTranscriptController` (its list, cells and hosted
/// roots) and the `AgentChatSurface` they were made with. The workspace screen, its tabs and the
/// SwiftUI page around the controller are built again as today: SwiftUI owns a navigation
/// destination's graph and takes it down when the page is popped.
///
/// Kept right:
/// - One page: the one that was on screen (not the pages beside it), and only a plain one: at
///   its newest turn, with no find bar, turn navigator, edit, sheet, route or attachment open.
///   Anything else is freed as today, so a reopen never comes back to a state Back used to end.
/// - While kept the list does nothing (`AgentChatSurface.pageOffScreen`): the store goes on
///   taking the stream, and the page takes all of it in at once in the update that shows it again
///   (the same rule as a tab page beside the one on screen), so its first frame is the chat as it is.
/// - What pointed at the popped screen is cut when it is kept (the tab's actions, the draft's
///   saver, the grid's hold, the scroll report) and set again by the screen that takes it.
/// - Let go: on a memory warning, `seconds` after the pop, when another workspace's chat is
///   asked for, and when another page is kept.
@MainActor
public final class ChatReopenKeep {
    /// Read once a launch.
    public static let isOn = DevSwitch.chatReopenKeep.current() == "one"
    public static let shared = ChatReopenKeep()
    static let seconds: TimeInterval = 60

    private var page: ChatTranscriptController?
    private var face: AgentChatSurface?
    private var generation = 0
    /// What the keep did, for the open bench: pages kept, taken back, and let go unused.
    public private(set) var counts: [String: Int] = [:]

    private init() {
        _ = NotificationCenter.default.addObserver(forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.drop("memory") }
        }
    }

    /// The kept surface of `tabID` in `workspaceID`, for the workspace screen that opens it
    /// again: handed out once. Another workspace asking lets the kept page go.
    public func surface(workspaceID: String, tabID: String) -> AgentChatSurface? {
        guard Self.isOn, let surface = face, let key = surface.keepKey else { return nil }
        guard key.workspaceID == workspaceID else {
            drop("otherWorkspace")
            return nil
        }
        guard key.tabID == tabID else { return nil }
        face = nil
        return surface
    }

    /// The kept controller for the page being made, if it is this surface's and shows this store.
    func take(surface: AgentChatSurface, store: AgentChatStore, placement: ChatDockPlacement) -> ChatTranscriptController? {
        guard Self.isOn, let controller = page, controller.keptSurface === surface else { return nil }
        page = nil
        face = nil
        generation += 1
        guard controller.keptShows(store), controller.placement == placement else {
            counts["mismatch", default: 0] += 1
            return nil
        }
        counts["taken", default: 0] += 1
        return controller
    }

    /// A page SwiftUI is taking down: kept if it is the one that was on screen and it is plain.
    func offer(_ controller: ChatTranscriptController) {
        guard Self.isOn, controller.keptCanRest else { return }
        drop("replaced")
        controller.restForKeep()
        page = controller
        face = controller.keptSurface
        counts["kept", default: 0] += 1
        generation += 1
        let mine = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.seconds) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.generation == mine else { return }
                self.drop("time")
            }
        }
    }

    /// Lets the kept page go now (the open bench, to read what it held). True when one was kept.
    @discardableResult
    public func release() -> Bool {
        let had = page != nil
        drop("asked")
        return had
    }

    private func drop(_ why: String) {
        guard page != nil || face != nil else { return }
        if page != nil { counts["dropped." + why, default: 0] += 1 }
        page = nil
        face = nil
        generation += 1
    }
}

extension AgentChatSurface {
    /// The workspace tab this surface is for (`ChatReopenKeep`).
    public struct KeepKey: Equatable, Sendable {
        public var workspaceID: String
        public var tabID: String
        public init(workspaceID: String, tabID: String) {
            self.workspaceID = workspaceID
            self.tabID = tabID
        }
    }

    /// Nothing is open on the chat that Back used to end: it is at its newest turn with no bar,
    /// sheet, route, edit or attachment.
    var isPlainForKeep: Bool {
        guard following, !showJump, !holdsTranscript, attachments.isEmpty else { return false }
        guard !showArtifacts, !showStatus, !showCopyChoices, !showDisplaySettings else { return false }
        if diffRoute != nil || parityRoute != nil { return false }
        if turnNavigator != nil || editingEarlier != nil || find != nil { return false }
        return true
    }
}
#endif
