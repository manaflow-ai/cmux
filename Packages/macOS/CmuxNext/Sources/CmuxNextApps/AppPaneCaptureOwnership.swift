public import AppKit
public import CmuxNextActions

/// Caller-bound app-pane tabs that may be revealed by a masked screenshot.
@MainActor
public struct AppPaneCaptureOwnership {
    private enum Owner: Equatable {
        case agent(String)
        case terminal(String)
        case app(String)
        case homeChat

        init?(_ invocation: ActionInvocation) {
            if let session = invocation.callerAgentSession, !session.isEmpty { self = .agent(session) }
            else if let terminal = invocation.callerTerminal, !terminal.isEmpty { self = .terminal(terminal) }
            else if let app = invocation.callerApp, !app.isEmpty { self = .app(app) }
            else if invocation.callerHomeChat { self = .homeChat }
            else { return nil }
        }
    }

    private final class Entry {
        let owner: Owner
        weak var view: NSView?

        init(owner: Owner, view: NSView) {
            self.owner = owner
            self.view = view
        }
    }

    private var owners: [String: Entry] = [:]

    public init() {}

    public mutating func claim(tabKey: String, view: NSView, for invocation: ActionInvocation) {
        if let owner = Owner(invocation) { owners[tabKey] = Entry(owner: owner, view: view) }
    }

    public func views(for invocation: ActionInvocation) -> Set<ObjectIdentifier> {
        guard let owner = Owner(invocation) else { return [] }
        return Set(owners.values.compactMap { entry in
            guard entry.owner == owner, let view = entry.view else { return nil }
            return ObjectIdentifier(view)
        })
    }
}
