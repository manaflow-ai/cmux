#if canImport(UIKit)
import CmuxMobileTransport
import Foundation

/// The Share extension's terminal destination (verify/share-extension.md): what was shared goes into
/// a terminal tab as the composer's Send puts it, one bracketed paste and, with a message, Return.
extension LiveCoordinator {
    /// Why a share could not reach its terminal.
    public struct TerminalPasteFailure: Error, Equatable, Sendable, LocalizedError {
        public enum Reason: Equatable, Sendable {
            /// The tab's Mac is not linked (after waiting for it).
            case offline
            /// The Mac no longer lists the tab.
            case gone
            /// The Mac answered with an error.
            case refused(String)
        }

        public var reason: Reason

        public var errorDescription: String? {
            switch reason {
            case .offline: "the Mac isn't connected"
            case .gone: "the terminal is gone"
            case .refused(let message): message
            }
        }
    }

    /// Whether the tab's Mac has a served link now (a share then sends at once).
    public func canReachTerminal(tabID: String, macID: String?) -> Bool {
        session(tabID: tabID, macID: macID)?.workspaces.daemon != nil
    }

    /// Pastes `text` into terminal tab `tabID` as one bracketed paste (the daemon brackets it by the
    /// terminal's own mode 2004), then Return when `submit`. Waits up to `budget` for the Mac.
    public func pasteIntoTerminal(tabID: String, macID: String?, text: String, submit: Bool,
                                  budget: Duration = .seconds(120)) async throws {
        if !canReachTerminal(tabID: tabID, macID: macID) {
            _ = await waitUntil(within: budget) { [weak self] in self?.canReachTerminal(tabID: tabID, macID: macID) == true }
        }
        guard let owner = session(tabID: tabID, macID: macID), let client = owner.workspaces.daemon else {
            throw TerminalPasteFailure(reason: .offline)
        }
        guard let place = keptTerminals.place(tabID: tabID, account: userID, macID: owner.macID, tree: owner.tree) else {
            throw TerminalPasteFailure(reason: .gone)
        }
        let reply: Data
        do {
            reply = try await client.request("send", params: ["surface": place.surface, "text": text, "paste": true, "submit": submit])
        } catch let error as LinkError {
            throw TerminalPasteFailure(reason: error.code == "no-link" ? .offline : .refused(error.message))
        }
        do {
            _ = try WorkspaceSync.check(reply)
        } catch {
            throw TerminalPasteFailure(reason: .refused((error as? LocalizedError)?.errorDescription ?? "\(error)"))
        }
    }
}
#endif
