import CmuxNextAppCore
import CmuxNextBrowser
import CmuxNextDaemon
import CmuxNextDaemonService
import Foundation

/// Saved passwords are not filled into a page an agent drives
/// (plans/cmux-next/browser.md, "Secure sign-in"): an automated click counts
/// as a user gesture, which would let page script, and so the agent, read
/// the filled value. The mark belongs to the tab, so the page that replaces
/// a hibernated or deferred one keeps it (`install`).
extension TabContentCache {
    /// Called by every agent entry point (for agent `session`, ``TabAgentMarks/sessions``) before it acts on (or, `reading`, reads) tab `key`'s page. Never cleared.
    func markAgentDriven(_ key: String, reading: Bool = false, session: String? = nil) {
        agentMarks.mark(tab: key, session: session)
        browsers[key]?.tab.markAgent(reading: reading, session: session)
    }

    /// Replaces `key`'s live page with a new Chromium page for the same URL,
    /// marked before it exists: nothing filled into the old page, and no
    /// `window.opener` or `window.open` handle to another window, carries
    /// over. The old page leaves the cache at once, so no agent operation can
    /// reach it while the new one loads (unlike a reload, which keeps the old
    /// document until the new one commits).
    func rebuildForAgent(_ key: String) {
        guard let page = browsers[key]?.tab else { return }
        // A page with no URL yet starts over blank.
        reroute(key, to: page.state.url ?? StaticURL.blank.url, closesImmediately: true)
        // `reroute` makes nothing while a page is already being made, or
        // without a record; the old page goes regardless.
        if let entry = browsers.removeValue(forKey: key) {
            browserTabs.untrack(key)
            entry.close()
        }
    }

    /// A tab an agent asked for (`openBrowser` from the CLI, MCP or a
    /// script) is marked before its page exists, so its first page load
    /// never fills a saved password. When the page already exists by the time
    /// the tab arrives, the agent's first operation rebuilds it instead.
    func markAgentDriven(surface: SurfaceID, session: String? = nil) { agentMarks.mark(surface: surface, session: session) }

    /// A browser split an agent asked for, by its new pane (``TabAgentMarks/mark(pane:machine:)``).
    func markAgentDriven(pane: String, machine: String) { agentMarks.mark(pane: pane, machine: machine) }
    func settleAgentDriven(pane: String, machine: String, surface: SurfaceID?) { agentMarks.settle(pane: pane, machine: machine, surface: surface) }

    /// `createdBy`: the tab's record of who made it; an agent's or a script's tab is the agent's (cmux#76601).
    func claimAgentDriven(surface: SurfaceID, key: String, pane: String? = nil, machine: String = "", createdBy: WorkspaceCreator? = nil) {
        agentMarks.claim(surface: surface, key: key, pane: pane, machine: machine, hasPage: browsers[key] != nil, createdBy: createdBy)
    }
}

extension TabContentCache {
    var agentDrivenTabs: Set<String> {
        get { agentMarks.tabs }
        set { agentMarks.tabs = newValue }
    }

    var agentDrivenSurfaces: Set<SurfaceID> {
        get { agentMarks.surfaces }
        set { agentMarks.surfaces = newValue }
    }

    /// The person allowed agents in tab `key` although an enabled extension
    /// of its profile can reach its page (plans/cmux-next/passwords.md,
    /// section 3.4). Only a native confirmation calls this; the mark ends
    /// with the tab.
    func allowAgentWithExtensions(_ key: String) { agentMarks.extensionOverrides.insert(key) }
    func agentMayUseExtensionTab(_ key: String) -> Bool { agentMarks.extensionOverrides.contains(key) }
}
