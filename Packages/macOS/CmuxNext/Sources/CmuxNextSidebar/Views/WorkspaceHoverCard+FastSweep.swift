import AppKit
import CmuxNextDesign
import CmuxNextIcons

extension WorkspaceHoverCardController {
    /// Cached machine status tone lookup scoped to this controller instance (no global mutable static).
    func cachedConnectionTone(_ status: SidebarMachine.Status) -> HoverCardTone {
        if let cached = connectionTones[status] { return cached }
        let tone = WorkspaceHoverCardContent.connectionTone(status)
        connectionTones[status] = tone
        return tone
    }

    /// Configures `body` with workspace `ws`'s card content. When `needsFullContent` is false (collapsed card
    /// during a sidebar sweep), skips reading the 100-entry timeline and defers full Rust fact computation
    /// until details expand or the card rests.
    @discardableResult
    func fillCard(_ body: WorkspaceHoverCardView, with workspace: SidebarWorkspace, _ ws: WorkspaceID,
                  in list: SidebarListView, needsFullContent: Bool = true) -> WorkspaceHoverCardContent {
        let machine = list.sections.values.lazy.compactMap(\.machine).first { $0.id == workspace.machineID }
        let options = DesignSettings.shared.workspaceHoverCard
        let wantsTimeline = options.layout != .classic
        let now = Date()
        let content: WorkspaceHoverCardContent
        var hasDeferredTimeline = false
        if needsFullContent {
            let timeline = wantsTimeline ? (timelineSource?(ws, Self.timelineReadLimit) ?? []) : []
            let looked = ws != list.model.activeWorkspaceID ? SidebarLookedStore.shared.stamps[ws] : nil
            content = WorkspaceHoverCardContent.make(workspace, machine: machine, now: now, options: options, timeline: timeline,
                                                     looked: looked, pullRequests: SidebarSessionTree.shared.pullRequests[ws])
            body.onExpandDetailsLoad = nil
        } else {
            if let fast = WorkspaceHoverCardContent.makeCollapsed(
                workspace, machine: machine, now: now, options: options, tone: { [weak self] in self?.cachedConnectionTone($0) ?? .secondary }
            ) {
                content = fast
            } else {
                content = WorkspaceHoverCardContent.make(workspace, machine: machine, now: now, options: options, timeline: [],
                                                         looked: nil, pullRequests: SidebarSessionTree.shared.pullRequests[ws])
                if wantsTimeline, !content.hasInlineDetails, let timelineSource {
                    hasDeferredTimeline = !timelineSource(ws, 1).isEmpty
                }
            }
            body.onExpandDetailsLoad = { [weak self, weak list] in
                guard let self, let list, let current = list.hoverCardRow(ws) else { return nil }
                let machine = list.sections.values.lazy.compactMap(\.machine).first { $0.id == current.machineID }
                let options = DesignSettings.shared.workspaceHoverCard
                let timeline = options.layout != .classic ? (self.timelineSource?(ws, Self.timelineReadLimit) ?? []) : []
                let looked = ws != list.model.activeWorkspaceID ? SidebarLookedStore.shared.stamps[ws] : nil
                return WorkspaceHoverCardContent.make(current, machine: machine, now: Date(), options: options, timeline: timeline,
                                                      looked: looked, pullRequests: SidebarSessionTree.shared.pullRequests[ws])
            }
        }
        body.hasDeferredTimeline = hasDeferredTimeline
        body.configure(content, now: now, colorTabs: false)
        body.configureTabs(title: ws.rawValue, tabs: workspace.tabs, now: now, machine: machine)
        body.configurePaneShape(workspace.paneShape, tabs: workspace.tabs)
        return content
    }
}

extension WorkspaceHoverCardView {
    func updateTitleWrapWidth() {
        let age = ageLabel.isHidden ? 0 : ageLabel.intrinsicContentSize.width + Self.iconGap
        let icon = kindIcon.isHidden ? 0 : Self.iconSize + Self.iconGap
        let hostWidth = hostLabel.isHidden ? 0 : hostLabel.intrinsicContentSize.width + Self.iconGap
        let dot = hostDot.isHidden ? 0 : hostDot.intrinsicContentSize.width + Self.iconGap
        titleLabel.preferredMaxLayoutWidth = width - 2 * Self.padding - icon - age - hostWidth - dot
    }

    func configureDetailRows(_ content: WorkspaceHoverCardContent, now: Date) {
        statsLabel.stringValue = content.stats ?? ""
        statsRow.isHidden = content.stats == nil
        ageLabel.stringValue = content.age ?? ""
        activity.configure(content.activity, style: content.activityStyle)
        let word = Strings.activity(content.activity)
        activityWord = word
        activityLabel.stringValue = word.map { WorkspaceHoverCardContent.withElapsed($0, since: content.activitySince, now: now) } ?? ""
        activityRow.isHidden = word == nil
        while factViews.count < content.facts.count { addFactRow() }
        let wrap = width - 2 * Self.padding - Self.textInset
        for (index, row) in factViews.enumerated() {
            let fact = index < content.facts.count ? content.facts[index] : nil
            row.isHidden = fact == nil || fact?.kind == "machine"
            guard let fact else { continue }
            var shown = fact.row
            shown.text = WorkspaceHoverCardContent.withElapsed(fact.text, since: fact.since, now: now)
            row.configure(shown, image: Self.ownImage(fact) ?? NSImage.icon(fact.icon, size: Self.iconSize),
                          font: fact.since == nil ? Self.bodyFont : Self.liveFont, wrapWidth: wrap,
                          truncation: Self.truncation(fact))
            row.applyColors()
        }
        for (index, row) in factViews.enumerated() {
            let next = index + 1 < content.facts.count ? content.facts[index + 1] : nil
            factsStack.setCustomSpacing(next?.isPreview == true ? Metrics.space3 : NSStackView.useDefaultSpacing, after: row)
        }
        factsStack.isHidden = !content.facts.contains { $0.kind != "machine" }
    }
}

extension WorkspaceHoverCardView {
    /// Recolors the labels in the card's theme scope; the panel runs it on
    /// adopt and on every change of that scope.
    func applyColors(includeTabs: Bool = true) {
        if includeTabs { tabList.applyColors() }
        detailsToggle.applyColors()
        paneShape.applyColors()
        let colorsDetails = showsDetails
        performWithTheme {
            // The frosted material (Lawrence msg 19245: glass over a busy terminal was hard to read): a veil of
            // the theme's window background over the glass, below the overlay rule's solid alpha.
            wantsLayer = true
            layer?.cornerRadius = Self.cardCornerRadius
            layer?.cornerCurve = .continuous
            // 0.55: as dense as the overlay rule allows a body's tint (under 0.6).
            layer?.backgroundColor = style.material == .frosted ? Palette.windowBackground.withAlphaComponent(0.55).cgColor : nil
            summaryLabel.textColor = Palette.textSecondary
            titleLabel.textColor = Palette.textPrimary
            kindIcon.contentTintColor = Palette.textSecondary
            hostLabel.textColor = hostColor
            ageLabel.textColor = Palette.textSecondary
            activityLabel.textColor = Palette.textPrimary
            statsLabel.textColor = Palette.textSecondary
            customError.textColor = Palette.textSecondary
            if colorsDetails { timeline.applyColors() }
        }
        detailsToggle.needsDisplay = true
        // A clear title, muted metadata, and what was said in the primary ink (Leo 2026-10-19,
        // Claude desktop's session card), each row in its own theme tokens; no fill of its own,
        // the shared overlay glass shows.
        if colorsDetails {
            for row in factViews where !row.isHidden { row.applyColors() }
            if resourceShown { resourceRow.applyColors() }
        }
        for row in portViews where !row.isHidden { row.applyColors() }
        if !hostDot.isHidden { hostDot.applyColors() }
    }

    /// The machine's name in its color pick, else the secondary ink like the rest of the header (read in the
    /// card's theme scope).
    private var hostColor: NSColor { hostMachine.flatMap { MachineColor(name: $0).pickedCardTextColor } ?? Palette.textSecondary }

    /// A machine color picked while the card shows reaches the header only through this hook (a store
    /// repaint carries no new theme).
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        performWithTheme { hostLabel.textColor = hostColor }
    }
}
