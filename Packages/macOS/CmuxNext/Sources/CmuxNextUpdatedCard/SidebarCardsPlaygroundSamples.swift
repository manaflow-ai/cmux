import CmuxNextDesign
import CmuxNextSidebar
import CmuxNextUpdater
import Foundation

/// Sample fixtures covering every native sidebar card, hover popover, chat history, and group editor state.
enum SidebarCardsPlaygroundSamples {
    static func updatedWithHighlight(background: Bool) -> UpdatedCardText {
        var highlights = UpdateHighlights(
            version: "0.64.0-nightly.20261208",
            build: "20261208",
            fromVersion: "0.63.0-nightly.20261206",
            fromBuild: "20261206",
            notes: nil,
            appcast: nil
        )
        highlights.date = "2026-12-08"
        highlights.head = "8f3a0fb"
        highlights.source = .whatsNew
        highlights.items = [
            UpdateHighlights.Item(id: "1", title: "Native Swift sidebar cards and popovers",
                                  summary: "Updated card, hover notes, chat history, and group editor now render natively with zero web views.",
                                  category: .new),
            UpdateHighlights.Item(id: "2", title: "Zero flicker on sidebar hover previews",
                                  summary: "Hover popovers open instantaneously in AppKit glass without waiting for WebKit.",
                                  category: .fixed),
            UpdateHighlights.Item(id: "3", title: "Virtualized native chat history scrolling",
                                  summary: "Pinned and Earlier chats recycle rows smoothly at any list length.",
                                  category: .improved),
        ]
        highlights.rest = [
            UpdateHighlights.Item(id: "4", title: "Live density scaling for update surfaces",
                                  summary: "Compact, Comfortable, and Expanded densities update immediately.",
                                  category: .improved),
            UpdateHighlights.Item(id: "5", title: "IME-safe group rename commit on dismiss",
                                  summary: "Marked text flushes cleanly before closing the group editor.",
                                  category: .fixed),
        ]
        highlights.moreCount = 2
        highlights.pullRequests = BuildPullRequests(
            groups: [
                BuildPullRequests.Group(area: "Sidebar", items: [
                    BuildPullRequests.Item(pr: 77203, title: "Move all sidebar React surfaces to native Swift", author: "lawrence",
                                           url: sampleURL("https://github.com/manaflow-ai/cmux/pull/77203"), build: "20261208"),
                    BuildPullRequests.Item(pr: 77180, title: "Preserve glass tint across theme switches", author: "leo",
                                           url: sampleURL("https://github.com/manaflow-ai/cmux/pull/77180"), build: "20261208"),
                ]),
                BuildPullRequests.Group(area: "Tabs", items: [
                    BuildPullRequests.Item(pr: 77216, title: "Native Swift tab-bar chat tools in Flat mode", author: "lawrence",
                                           url: sampleURL("https://github.com/manaflow-ai/cmux/pull/77216"), build: "20261208"),
                ]),
            ],
            internalCount: 4
        )
        return UpdatedCardText(highlights, background: background)
    }

    private static func sampleURL(_ string: String) -> URL {
        URL(string: string) ?? URL(fileURLWithPath: "/")
    }

    static func updatedBrief() -> UpdatedCardText {
        var highlights = UpdateHighlights(
            version: "0.64.0-nightly.20261208",
            build: "20261208",
            fromVersion: "0.63.0-nightly.20261206",
            fromBuild: "20261206",
            notes: nil,
            appcast: nil
        )
        highlights.date = "2026-12-08"
        highlights.source = .none
        highlights.items = []
        highlights.rest = []
        highlights.moreCount = 0
        return UpdatedCardText(highlights, background: false)
    }

    static func stagedUpdateCard(installing: Bool) -> SidebarUpdateCard {
        SidebarUpdateCard(
            title: "Update Ready",
            detail: "nightly 8f3a0fb · Dec 8",
            seeAllTitle: "See all changes",
            buttonTitle: installing ? "Installing…" : "Restart to Update",
            isEnabled: !installing,
            automaticUpdatesTitle: "Automatic Updates",
            automaticUpdates: true,
            notes: SidebarUpdateCard.Notes(headline: "0.63.0 → 0.64.0", keepsRunning: "Sessions stay running."),
            closeTitle: installing ? nil : "Hide",
            closeLabel: "Hide Until a Newer Version",
            closeAction: "hide"
        )
    }

    static func updateAvailableNotice() -> SidebarNoticeCard {
        SidebarNoticeCard(
            id: "preview-available",
            title: "Update Available",
            detail: "cmux 0.64.0-nightly.20261208 is ready to download.",
            actions: [SidebarNoticeCard.Action(id: "update", title: "Update", prominent: true)],
            dismissLabel: "Hide Until a Newer Version",
            dismissTitle: "Hide"
        )
    }

    static func downloadingNotice() -> SidebarNoticeCard {
        var notice = SidebarNoticeCard(
            id: "preview-downloading",
            title: "Downloading Update…",
            detail: "0.64.0-nightly.20261208 · 62%",
            progress: .fraction(0.62),
            trailing: SidebarNoticeCard.Trailing(id: "cancel", symbol: "xmark", label: "Cancel Download")
        )
        notice.leadingSpinner = false
        return notice
    }

    static func gettingNewestNotice() -> SidebarNoticeCard {
        var notice = SidebarNoticeCard(
            id: "preview-newest",
            title: "Getting the Newest Build…",
            detail: "This build was pulled.",
            progress: .indeterminate
        )
        notice.leadingSpinner = false
        return notice
    }

    static func tipNotice() -> SidebarNoticeCard {
        SidebarNoticeCard(
            id: "preview-tip",
            eyebrow: "Did you know?",
            title: "Split any pane from the tab bar",
            detail: "Click Terminal or Browser in the top right to open a side split in this workspace's folder.",
            actions: [SidebarNoticeCard.Action(id: "try", title: "Try It")],
            shortcut: "⌘D",
            dismissLabel: "Dismiss Tip"
        )
    }

    static func starNotice() -> SidebarNoticeCard {
        SidebarNoticeCard(
            id: "preview-star",
            symbol: "star",
            title: "Enjoying cmux?",
            detail: "Star cmux on GitHub to help others find it.",
            actions: [SidebarNoticeCard.Action(id: "star", title: "Star on GitHub", prominent: true)],
            dismissLabel: "Dismiss"
        )
    }

    static func chatHistoryState() -> SidebarChatHistoryState {
        let now = Date()
        return SidebarChatHistoryState(
            pinned: [
                SidebarHistoryChat(id: "claude:1", title: "Move sidebar cards to Swift", updatedAt: now.addingTimeInterval(-300), harness: "claude-code"),
                SidebarHistoryChat(id: "codex:2", title: "Flat-mode native tab bar tools", updatedAt: now.addingTimeInterval(-3600), harness: "codex"),
            ],
            earlier: [
                SidebarHistoryChat(id: "claude:3", title: "Debug Liquid Glass tint contrast", updatedAt: now.addingTimeInterval(-7200), harness: "claude-code"),
                SidebarHistoryChat(id: "gemini:4", title: "Audit Chromium nativeHoles teardown", updatedAt: now.addingTimeInterval(-86_400), harness: "gemini"),
                SidebarHistoryChat(id: "other:5", title: "Release checklist for v0.64", updatedAt: now.addingTimeInterval(-172_800), harness: "custom-agent"),
            ],
            hasEarlier: true,
            hasMore: true,
            earlierFolded: false,
            loading: false
        )
    }

    static func groupEditorSample() -> (SidebarGroup, [[SidebarGroupEditorItem]]) {
        let group = SidebarGroup(id: GroupID("preview-group"), name: "Core Architecture", color: .blue, workspaces: [])
        let items: [[SidebarGroupEditorItem]] = [
            [
                SidebarGroupEditorItem(id: "new-workspace", title: "New Workspace in Group", icon: .workspaceNew, shortcut: "⌘N"),
                SidebarGroupEditorItem(id: "pin-group", title: "Pin Group", icon: .actionPin),
            ],
            [
                SidebarGroupEditorItem(id: "ungroup", title: "Ungroup", icon: .groupUngroup),
                SidebarGroupEditorItem(id: "close-group", title: "Delete Group", icon: .actionDelete),
            ],
        ]
        return (group, items)
    }
}
