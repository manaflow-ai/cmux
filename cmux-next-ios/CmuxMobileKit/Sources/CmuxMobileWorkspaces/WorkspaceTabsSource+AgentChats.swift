#if os(iOS)
import CmuxTabsKit
import CmuxMobileAgentChat
import CmuxMobileBrowserStream
import CmuxMobileDesign
import CmuxMobileLinkFFI
import CmuxMobileModel
import CmuxMobileScreenSharing
import Observation
import QuartzCore
import OSLog
import SwiftUI
import UIKit

/// Agent chats: open one here or in a new workspace, its folder in a terminal, Agent Teams.
extension WorkspaceTabsSource {
    /// The Chats list's Open: the chat as a tab here (the tab already showing it, else a new
    /// one), made active once the Mac lists it. Nil on success, else what to tell the person.
    public func openAgentChat(_ chat: AgentChatListing) async -> String? {
        guard let workspace, let chatsBackend else { return PlainCopy.connectFirst(macName) }
        do {
            let tab = try await chatsBackend.openAgentChat(chat, in: workspace)
            if store.workspace(id: workspaceID)?.tabStubs.contains(where: { $0.id == tab.id }) != true {
                store.appendTab(tab, to: workspaceID)
            }
            activate(tab.id)
            openedTab = tab.id
            return nil
        } catch {
            CmuxMobileTheme.standard.haptics.error()
            return Self.personMessage(error, macName: macName)
        }
    }

    /// The Chats list's Open in New Workspace: a new workspace whose only tab is the chat,
    /// shown once the Mac lists it. Nil on success, else what to tell the person.
    public func openAgentChatInNewWorkspace(_ chat: AgentChatListing) async -> String? {
        guard let workspace, let chatsBackend else { return PlainCopy.connectFirst(macName) }
        do {
            let created = try await chatsBackend.openAgentChatInNewWorkspace(chat, on: workspace.macID)
            if let tab = created.tabs.first { store.requestOpen(tabID: tab.id, in: created.id) }
            openWorkspace?(created)
            return nil
        } catch {
            CmuxMobileTheme.standard.haptics.error()
            return Self.personMessage(error, macName: macName)
        }
    }

    /// A refusal in the person's words: the phone's or the Mac's own sentence, else the
    /// Mac's reason after a plain lead-in.
    static func personMessage(_ error: any Error, macName: String) -> String {
        if let error = error as? WorkspaceCreationError, error.isForPerson {
            return error.message.replacingOccurrences(of: "your Mac", with: macName).replacingOccurrences(of: "this Mac", with: macName)
        }
        return "\(macName) couldn't do that: \(message(error))"
    }

    /// The Mac's Open Chat Folder in Terminal (`agentPane.openCwdInTerminal`): a new terminal
    /// tab beside the chat, in the chat's folder, which then comes to the front.
    public func openChatFolderInTerminal(_ id: TabsKitTab.ID) async {
        guard let workspace, let chatsBackend, let tab = workspaceTab(id), tab.kind == .agent, pendingTabTitle == nil else { return }
        pendingTabTitle = "New Terminal"
        defer { pendingTabTitle = nil }
        do {
            let terminalTab = try await chatsBackend.openChatFolderInTerminal(tab, in: workspace)
            if store.workspace(id: workspaceID)?.tabStubs.contains(where: { $0.id == terminalTab.id }) != true {
                store.appendTab(terminalTab, to: workspaceID)
            }
            activate(terminalTab.id)
            openedTab = terminalTab.id
        } catch {
            show(error, doing: "open a terminal for", tab.title)
        }
    }

    /// Launch Claude Teams / Launch Codex Teams: a new terminal beside the tab shown, in its
    /// folder (the Mac's focused tab's), that runs the team's line.
    public func launchAgentTeams(_ teams: AgentTeamsLaunch) async {
        // Hidden (UnfinishedFeature, v1): no route opens it, a stale menu option included.
        guard teams.feature.isEnabled(in: featureDefaults) else { return }
        guard let workspace, let chatsBackend, pendingTabTitle == nil else {
            if let pending = pendingTabTitle { show(Self.stillOpening(pending)) }
            return
        }
        let current = selectedTabID.flatMap { workspaceTab($0) }
        let shown: String? = switch current?.kind {
        case .terminal: current?.subtitle
        case .agent: AgentSessionDirectory.shared.existingStore(id: current?.id ?? "", macID: workspace.macID)?.summary.cwd
        default: nil
        }
        // The shown tab's folder when it is one on this Mac, else the workspace's.
        let folder = [shown, workspace.directory].compactMap { $0 }.first { $0.hasPrefix("/") || $0.hasPrefix("~/") }
        pendingTabTitle = teams.title
        defer { pendingTabTitle = nil }
        do {
            let terminalTab = try await chatsBackend.launchAgentTeams(teams, beside: current, folder: folder, in: workspace)
            if store.workspace(id: workspaceID)?.tabStubs.contains(where: { $0.id == terminalTab.id }) != true {
                store.appendTab(terminalTab, to: workspaceID)
            }
            activate(terminalTab.id)
            openedTab = terminalTab.id
        } catch {
            show(error, doing: "open a terminal for", teams.title)
        }
    }

    /// The page menu's Search Agent Chats (the Mac's `agentPane.searchChats`).
    var chatsItems: [TabsKitMenuItem] {
        guard canListAgentChats else { return [] }
        return [TabsKitMenuItem(id: "Search Agent Chats", title: String(localized: "Search Agent Chats", bundle: .module), systemImage: "bubble.left.and.text.bubble.right") { [weak self] in
            self?.showsAgentChats = true
        }]
    }
}
#endif
