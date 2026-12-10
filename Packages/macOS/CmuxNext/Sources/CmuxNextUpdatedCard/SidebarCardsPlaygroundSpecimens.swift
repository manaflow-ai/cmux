import AppKit
import CmuxNextSidebar

/// Filter categories for the real-sidebar Card States Playground.
enum SidebarCardsPlaygroundCategory: Int, CaseIterable {
    case all = 0, updated, staged, notices, historyAndGroup

    var label: String {
        switch self {
        case .all: "All (15)"
        case .updated: "Updated"
        case .staged: "Update Ready"
        case .notices: "Notices"
        case .historyAndGroup: "History & Group"
        }
    }
}

/// One real-sidebar card/popover state shown in ``SidebarCardsPlaygroundView``.
@MainActor
struct SidebarCardsPlaygroundSpecimen {
    enum PopoverAnchor { case bottomCard, openGroup }

    let title: String
    let category: SidebarCardsPlaygroundCategory
    let updatedCard: SidebarUpdatedCard?
    let updateCard: SidebarUpdateCard?
    let noticeCard: SidebarNoticeCard?
    let chatHistory: SidebarChatHistoryState?
    let surfaces: (() -> StaticSidebarUpdateSurfaces)?
    let popover: ((NSView, @escaping @MainActor (NSView) -> Void) -> NSView)?
    let popoverAnchor: PopoverAnchor

    init(
        title: String,
        category: SidebarCardsPlaygroundCategory,
        updatedCard: SidebarUpdatedCard? = nil,
        updateCard: SidebarUpdateCard? = nil,
        noticeCard: SidebarNoticeCard? = nil,
        chatHistory: SidebarChatHistoryState? = nil,
        surfaces: (() -> StaticSidebarUpdateSurfaces)? = nil,
        popover: ((NSView, @escaping @MainActor (NSView) -> Void) -> NSView)? = nil,
        popoverAnchor: PopoverAnchor = .bottomCard
    ) {
        self.title = title
        self.category = category
        self.updatedCard = updatedCard
        self.updateCard = updateCard
        self.noticeCard = noticeCard
        self.chatHistory = chatHistory
        self.surfaces = surfaces
        self.popover = popover
        self.popoverAnchor = popoverAnchor
    }

    static func all() -> [Self] {
        let updatedCardMeta = SidebarUpdatedCard(title: "Updated to Nightly", whatsNewTitle: "What's New", dismissLabel: "Dismiss")
        let highlight = SidebarCardsPlaygroundSamples.updatedWithHighlight(background: false)
        let backgroundHighlight = SidebarCardsPlaygroundSamples.updatedWithHighlight(background: true)
        let brief = SidebarCardsPlaygroundSamples.updatedBrief()
        let (group, groupItems) = SidebarCardsPlaygroundSamples.groupEditorSample()

        return [
            Self(
                title: "Updated to Nightly — Highlight (hover for × & notes)",
                category: .updated,
                updatedCard: updatedCardMeta,
                surfaces: { StaticSidebarUpdateSurfaces(updated: highlight) }
            ),
            Self(
                title: "Updated to Nightly — Background Relaunch",
                category: .updated,
                updatedCard: updatedCardMeta,
                surfaces: { StaticSidebarUpdateSurfaces(updated: backgroundHighlight) }
            ),
            Self(
                title: "Updated to Nightly — Brief (no changes)",
                category: .updated,
                updatedCard: updatedCardMeta,
                surfaces: { StaticSidebarUpdateSurfaces(updated: brief) }
            ),
            Self(
                title: "Updated to Nightly — Hover Notes Popover (anchored beside real sidebar)",
                category: .updated,
                updatedCard: updatedCardMeta,
                surfaces: { StaticSidebarUpdateSurfaces(updated: highlight) },
                popover: { host, _ in
                    let notes = UpdatedNotesView()
                    notes.text = highlight
                    let w: CGFloat = 340
                    return SidebarCardPreviewFactory.popoverPanel(notes, width: w, height: notes.fittingHeight(width: w), in: host)
                },
                popoverAnchor: .bottomCard
            ),
            Self(
                title: "Restart to Update — Staged Card",
                category: .staged,
                updateCard: SidebarCardsPlaygroundSamples.stagedUpdateCard(installing: false),
                surfaces: { StaticSidebarUpdateSurfaces(updated: highlight, ready: highlight) }
            ),
            Self(
                title: "Restart to Update — Installing…",
                category: .staged,
                updateCard: SidebarCardsPlaygroundSamples.stagedUpdateCard(installing: true),
                surfaces: { StaticSidebarUpdateSurfaces(updated: highlight, ready: highlight) }
            ),
            Self(
                title: "Restart to Update — Hover Highlights (rich + PRs, click version/PRs)",
                category: .staged,
                updateCard: SidebarCardsPlaygroundSamples.stagedUpdateCard(installing: false),
                surfaces: { StaticSidebarUpdateSurfaces(updated: highlight, ready: highlight) },
                popover: { host, onResize in
                    let ready = UpdateReadyHighlightsView()
                    ready.text = highlight
                    let w: CGFloat = 340
                    let panel = SidebarCardPreviewFactory.popoverPanel(ready, width: w, height: min(360, ready.fittingHeight(width: w)), in: host)
                    ready.onHeightChange = { [weak ready, weak panel] in
                        guard let ready, let panel else { return }
                        let newH = min(430, ready.fittingHeight(width: w))
                        panel.frame.size.height = newH
                        panel.layoutSubtreeIfNeeded()
                        onResize(panel)
                    }
                    return panel
                },
                popoverAnchor: .bottomCard
            ),
            Self(
                title: "Restart to Update — Hover Highlights (brief, click version)",
                category: .staged,
                updateCard: SidebarCardsPlaygroundSamples.stagedUpdateCard(installing: false),
                surfaces: { StaticSidebarUpdateSurfaces(updated: brief, ready: brief) },
                popover: { host, onResize in
                    let ready = UpdateReadyHighlightsView()
                    ready.text = brief
                    let w = ready.preferredWidth
                    let panel = SidebarCardPreviewFactory.popoverPanel(ready, width: w, height: ready.fittingHeight(width: w), in: host)
                    ready.onHeightChange = { [weak ready, weak panel] in
                        guard let ready, let panel else { return }
                        let nw = ready.preferredWidth
                        let nh = ready.fittingHeight(width: nw)
                        panel.frame.size = NSSize(width: nw, height: nh)
                        panel.layoutSubtreeIfNeeded()
                        onResize(panel)
                    }
                    return panel
                },
                popoverAnchor: .bottomCard
            ),
            Self(
                title: "Notice — Update Available",
                category: .notices,
                noticeCard: SidebarCardsPlaygroundSamples.updateAvailableNotice()
            ),
            Self(
                title: "Notice — Downloading Update (62%)",
                category: .notices,
                noticeCard: SidebarCardsPlaygroundSamples.downloadingNotice()
            ),
            Self(
                title: "Notice — Getting Newest Build (pulled)",
                category: .notices,
                noticeCard: SidebarCardsPlaygroundSamples.gettingNewestNotice()
            ),
            Self(
                title: "Notice — Did You Know Tip",
                category: .notices,
                noticeCard: SidebarCardsPlaygroundSamples.tipNotice()
            ),
            Self(
                title: "Notice — Star cmux on GitHub",
                category: .notices,
                noticeCard: SidebarCardsPlaygroundSamples.starNotice()
            ),
            Self(
                title: "Sidebar Chat History — Pinned & Earlier (live inside real sidebar list)",
                category: .historyAndGroup,
                chatHistory: SidebarCardsPlaygroundSamples.chatHistoryState()
            ),
            Self(
                title: "Workspace Group Editor — Native Glass Panel (anchored to Open group)",
                category: .historyAndGroup,
                popover: { host, _ in
                    SidebarCardPreviewFactory.groupEditor(group: group, items: groupItems, width: SidebarGroupEditor.width, in: host)
                },
                popoverAnchor: .openGroup
            ),
        ]
    }
}
