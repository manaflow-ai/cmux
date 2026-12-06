import AppKit

/// Layout helpers for the Priority panel's Snoozed and Done folds, split from `SidebarPriorityPanelView.swift`.
extension SidebarPriorityPanelView {
    /// Installs the Snoozed, Done, and Archived folds inside `document`.
    func mountTriageFolds() {
        snoozedHeader.onPress = { [weak self] in self.map { $0.onAction?(.setSnoozedFolded(!$0.panel.snoozed.folded)) } }
        snoozedHeader.isHidden = true
        document.addSubview(snoozedHeader)
        doneHeader.onPress = { [weak self] in self.map { $0.onAction?(.setDoneFolded(!$0.panel.done.folded)) } }
        doneMore.onAction = { [weak self] action in self?.onAction?(action) }
        doneHeader.isHidden = true
        doneMore.isHidden = true
        document.addSubview(doneHeader)
        document.addSubview(doneMore)
        archivedHeader.onPress = { [weak self] in self.map { $0.onAction?(.setArchivedFolded(!$0.panel.archived.folded)) } }
        archivedMore.onAction = { [weak self] action in self?.onAction?(action) }
        archivedHeader.isHidden = true
        archivedMore.isHidden = true
        document.addSubview(archivedHeader)
        document.addSubview(archivedMore)
    }

    static func triageFoldsHeight(_ panel: SidebarPriorityPanel) -> CGFloat {
        snoozedHeight(panel.snoozed) + archivedHeight(panel.done) + archivedHeight(panel.archived)
    }

    func placeTriageFolds(from foldsTop: CGFloat, width: CGFloat) {
        let snoozedH = Self.snoozedHeight(panel.snoozed)
        let doneH = Self.archivedHeight(panel.done)
        let archivedH = Self.archivedHeight(panel.archived)
        document.frame = NSRect(x: 0, y: 0, width: width, height: foldsTop + snoozedH + doneH + archivedH)
        placeSnoozed(top: foldsTop, width: width)
        placeDone(top: foldsTop + snoozedH, width: width)
        placeArchived(top: foldsTop + snoozedH + doneH, width: width)
    }

    /// The Snoozed fold's height: nothing while no chat is snoozed, else its header and open rows.
    static func snoozedHeight(_ snoozed: SidebarSnoozedChats) -> CGFloat {
        guard snoozed.isVisible else { return 0 }
        return CGFloat(1 + snoozed.rows.count) * SidebarSnoozedChatRowView.height
    }

    /// Lays out the Snoozed fold from `top`.
    func placeSnoozed(top: CGFloat, width: CGFloat) {
        let snoozed = panel.snoozed, height = SidebarSnoozedChatRowView.height
        snoozedHeader.isHidden = !snoozed.isVisible || panel.collapsed
        snoozedHeader.configure(title: Strings.snoozedFold(snoozed.count), collapsed: snoozed.folded)
        snoozedHeader.frame = NSRect(x: 0, y: top, width: width, height: height)
        let shown = Set(snoozed.rows.map(\.id))
        for (id, row) in snoozedRows where !shown.contains(id) {
            row.removeFromSuperview()
            snoozedRows[id] = nil
        }
        var y = top + height
        for chat in snoozed.rows {
            let row = snoozedRows[chat.id] ?? {
                let row = SidebarSnoozedChatRowView()
                row.onAction = { [weak self] action in self?.onAction?(action) }
                document.addSubview(row)
                snoozedRows[chat.id] = row
                return row
            }()
            if row.chat != chat { row.configure(chat) }
            row.frame = NSRect(x: 0, y: y, width: width, height: height)
            y += height
        }
    }

    /// Lays out the Done (settled chats) fold from `top`.
    func placeDone(top: CGFloat, width: CGFloat) {
        let done = panel.done, height = SidebarArchivedChatRowView.height
        doneHeader.isHidden = !done.isVisible || panel.collapsed
        doneHeader.configure(title: Strings.doneFold(done.count), collapsed: done.folded)
        doneHeader.frame = NSRect(x: 0, y: top, width: width, height: height)
        let shown = Set(done.rows.map(\.id))
        for (id, row) in doneRows where !shown.contains(id) {
            row.removeFromSuperview()
            doneRows[id] = nil
        }
        var y = top + height
        for chat in done.rows {
            let row = doneRows[chat.id] ?? {
                let row = SidebarArchivedChatRowView(mode: .done)
                row.onAction = { [weak self] action in self?.onAction?(action) }
                document.addSubview(row)
                doneRows[chat.id] = row
                return row
            }()
            if row.chat != chat { row.configure(chat) }
            row.frame = NSRect(x: 0, y: y, width: width, height: height)
            y += height
        }
        doneMore.isHidden = done.hiddenCount == 0
        if done.hiddenCount > 0 {
            doneMore.configureShowMore(hidden: done.hiddenCount)
            doneMore.frame = NSRect(x: 0, y: y, width: width, height: height)
        }
    }
}
