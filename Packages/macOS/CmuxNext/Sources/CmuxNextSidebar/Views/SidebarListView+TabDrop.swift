import AppKit
import CmuxNextDesign
import QuartzCore
// External tab drags driven by the App TabDragSession.
extension SidebarListViewComponents {
    // MARK: - External tab drag
    final class ExternalDrag {
        var proposal: SidebarTabDrop?
        var windowPoint: NSPoint
        var sourceMachine: MachineID?
        /// `externalDragMoved`'s slot dwell, kept for autoscroll's re-hit.
        var wholeGroup = false
        var groupBlocks: [SidebarGroupDragPlan.Block]?
        var slotDwell: CFTimeInterval = 0
        var springTarget: WorkspaceID?
        var springGroupTarget: GroupID?
        var springTask: Task<Void, Never>?
        /// Collapsed groups the spring-load opened: they close again when the drag leaves or ends, except the one
        /// the drop goes into (a drag never changes a group's fold for good, Leo 2026-10-20).
        var springOpened: [GroupID] = []
        /// The drag's base layout and tab drop rules (`SidebarListView.tabDragBase`), made once per row set, look and source machine.
        var base: (key: SidebarDragBaseKey, machine: MachineID?, layout: SidebarLayout, rules: DropResolver.TabDragRules?)?
        /// The slot between two rows the pointer is in, and since when (its gap opens after the dwell).
        var slot: (drop: SidebarTabDrop, since: CFTimeInterval)?
        /// When the slot under a resting pointer opens its gap; nil when none is pending.
        var slotDeadline: CFTimeInterval?
        init(windowPoint: NSPoint, sourceMachine: MachineID?) {
            self.windowPoint = windowPoint
            self.sourceMachine = sourceMachine
        }
    }
    /// Updates an external tab drag at a window point. Returns the proposal
    /// and its highlight rect in this view's coordinates, or nil when the
    /// point is outside the list or no drop is possible there. `slotDwell`:
    /// the slot between two rows opens its new-workspace gap only after the
    /// pointer has stayed in it this long; before that the row under the
    /// pointer takes the tab, so a hand crossing the slot on its way to the
    /// row does not slide the row away from under it (cx-8g6ez).
    func externalDragMoved(windowPoint: NSPoint, sourceMachine: MachineID?,
                           slotDwell: CFTimeInterval = 0, wholeGroup: Bool = false) -> (SidebarTabDrop, NSRect)? {
        guard drag == nil, !model.isFiltering else { return nil }
        let point = convert(windowPoint, from: nil)
        guard visibleRect.contains(point) else {
            externalDragExited()
            return nil
        }
        let external = self.external ?? ExternalDrag(windowPoint: windowPoint, sourceMachine: sourceMachine)
        external.windowPoint = windowPoint
        external.sourceMachine = sourceMachine
        external.slotDwell = slotDwell
        if self.external == nil {
            self.external = external
            setHovered(nil)
        }
        autoscroll.update(windowPoint: windowPoint)
        if let baseY = DropResolver.baseY(forDisplayY: dropY(point.y), gapY: displayed.gapY, gapHeight: displayed.gapShift) {
            let (base, rules) = tabDragBase(external)
            var proposal = rules?.drop(y: baseY)
            external.wholeGroup = wholeGroup
            if wholeGroup, let current = proposal {
                let targetsMachine: Bool = switch current {
                case let .newWorkspace(section, _, _):
                    if case .machine = section { true } else { false }
                case let .intoWorkspace(id):
                    if case .machine = SidebarEdits.position(of: id, in: model.sections)?.section { true } else { false }
                case let .intoGroup(group):
                    if case .machine = model.groupSection(group)?.id { true } else { false }
                }
                if targetsMachine {
                    if external.groupBlocks == nil {
                        external.groupBlocks = SidebarGroupDragPlan.blocks(of: base.rows.filter { row in
                            guard case let .machine(machine) = row.section else { return false }
                            return external.sourceMachine.map { $0 == machine } ?? true
                        })
                    }
                    proposal = SidebarGroupDragPlan.externalDrop(at: baseY, in: external.groupBlocks ?? [])
                } else {
                    proposal = nil
                }
            }
            external.slotDeadline = nil
            if slotDwell > 0, let slot = proposal, case .newWorkspace = slot {
                let now = CACurrentMediaTime()
                if external.slot?.drop != slot { external.slot = (slot, now) }
                let deadline = (external.slot?.since ?? now) + slotDwell
                // Only on a row: the empty list below the last row opens its gap at once.
                if now < deadline, base.row(at: baseY) != nil, let row = rules?.drop(y: baseY, wholeRows: true),
                   case .intoWorkspace = row {
                    proposal = row
                    external.slotDeadline = deadline
                }
            } else {
                external.slot = nil
            }
            if proposal != external.proposal {
                external.proposal = proposal
                reload(animated: true)
                // That reload only drew the proposal's gap, which the base leaves out: the base still holds.
                if external.base?.key.reloads == reloads &- 1 { external.base?.key.reloads = reloads }
            }
        }
        updateSpringLoad(external)
        guard let proposal = external.proposal, let rect = highlightRect(for: proposal) else { return nil }
        return (proposal, rect)
    }
    /// Where no drop is possible at a window point: why, and the refused
    /// row's rect in this view (tab-dnd: the sidebar previews a refusal
    /// instead of nothing).
    func externalDragRefusal(windowPoint: NSPoint, sourceMachine: MachineID?) -> (SidebarTabDropRefusal, NSRect)? {
        guard drag == nil, !model.isFiltering else { return nil }
        let point = convert(windowPoint, from: nil)
        guard let baseY = DropResolver.baseY(forDisplayY: dropY(point.y), gapY: displayed.gapY, gapHeight: displayed.gapShift) else { return nil }
        let external = self.external ?? ExternalDrag(windowPoint: windowPoint, sourceMachine: sourceMachine)
        external.sourceMachine = sourceMachine
        guard let (key, reason) = tabDragBase(external).rules?.refusal(y: baseY), let row = displayed.row(for: key) else { return nil }
        return (reason, drawnFrame(for: row))
    }
    /// A tab drag's base layout (no gap) and its drop rules in the Rust reducer, made again only when the rows, their
    /// look or the tab's machine change, so a move lays out nothing and crosses into Rust with its y only.
    private func tabDragBase(_ external: ExternalDrag) -> (layout: SidebarLayout, rules: DropResolver.TabDragRules?) {
        let key = SidebarDragBaseKey(content: model.contentRevision, reloads: reloads, width: bounds.width, metrics: metrics, ungroupedFirst: false)
        if let base = external.base, base.key == key, base.machine == external.sourceMachine { return (base.layout, base.rules) }
        let layout = SidebarLayout.make(sections: listSections, metrics: metrics, options: options(includeGap: false))
        let rules = DropResolver.TabDragRules(base: layout, sections: model.sections, sourceMachine: external.sourceMachine)
        external.groupBlocks = nil
        external.base = (key, external.sourceMachine, layout, rules)
        return (layout, rules)
    }
    /// When the slot under a resting pointer opens its gap (`externalDragMoved`'s dwell).
    var externalDragSlotDeadline: CFTimeInterval? { external?.slotDeadline }
    func externalDragExited() { endExternalDrag(dropping: nil) }
    /// Ends an external drag and returns what it would do. The App commits
    /// the proposal (one daemon command) and updates the model.
    func externalDragEnded() -> SidebarTabDrop? {
        let proposal = external?.proposal
        endExternalDrag(dropping: proposal)
        return proposal
    }
    /// Ends an external drag: the groups its spring-load opened close again, but for the one `drop` goes into.
    private func endExternalDrag(dropping drop: SidebarTabDrop?) {
        guard let external else { return }
        external.springTask?.cancel()
        self.external = nil
        autoscroll.stop()
        let kept = drop.flatMap { Self.dropGroup(of: $0, in: model.sections) }
        for group in external.springOpened where group != kept && model.group(group)?.isCollapsed == false {
            model.send(.toggleCollapse(.group(group)))
        }
        reload(animated: true)
    }
    /// The group a tab drop lands in, if any.
    static func dropGroup(of drop: SidebarTabDrop, in sections: [SidebarSection]) -> GroupID? {
        switch drop {
        case let .intoGroup(group): group
        case let .newWorkspace(_, group, _): group
        case let .intoWorkspace(id): SidebarEdits.position(of: id, in: sections)?.group
        }
    }
    func highlightRect(for proposal: SidebarTabDrop) -> NSRect? {
        switch proposal {
        case let .intoWorkspace(id):
            return displayed.row(for: .workspace(id)).map(drawnFrame(for:))
        case let .intoGroup(id):
            return displayed.groupRow(id).map(drawnFrame(for:))
        case .newWorkspace:
            return displayed.gapY.map { NSRect(x: inset, y: $0, width: indentWidth, height: displayed.gapHeight) }
        }
    }
    /// Spring loading: hovering a row for `springLoadDelay` selects
    /// it so the user can keep dragging into that workspace's panes.
    func updateSpringLoad(_ external: ExternalDrag) {
        let target: WorkspaceID? = if case let .intoWorkspace(id)? = external.proposal { id } else { nil }
        let groupTarget: GroupID? = if case let .intoGroup(id)? = external.proposal { id } else { nil }
        guard target != external.springTarget || groupTarget != external.springGroupTarget else { return }
        external.springTask?.cancel()
        external.springTarget = target
        external.springGroupTarget = groupTarget
        guard target != nil || groupTarget != nil else { return }
        let clock = springLoadClock
        let delay = springLoadDelay
        external.springTask = Task { [weak self] in
            // wakeup-allow: one-shot spring-load delay while a tab hovers a row, cancelled when it leaves
            do { try await clock.sleep(for: delay) } catch { return }
            guard let self, self.external === external,
                  external.springTarget == target, external.springGroupTarget == groupTarget else { return }
            if let target, self.model.activeWorkspaceID != target {
                self.model.click(target)
            } else if let groupTarget, self.model.group(groupTarget)?.isCollapsed == true {
                external.springOpened.append(groupTarget)
                self.model.send(.toggleCollapse(.group(groupTarget)))
            }
            self.reload(animated: true)
        }
    }
}
