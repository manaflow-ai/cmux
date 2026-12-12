#if DEBUG || CMUX_BENCH_HOOKS
import AppKit
@testable import CmuxNextDesign
import CmuxNextDesignTokens
@testable import CmuxNextSidebar
import Testing

/// A row paints its part views before the window's display pass, so no display of a scroll tick, a hover or a
/// focus change has a row invalidate a view.
///
/// AppKit lays a window out and displays it, then Core Animation displays the layers, which is where a layer-backed
/// view's `updateLayer()` runs. AppKit runs its display cycle once more after that, and it has work only when a view
/// was invalidated in between: it then displays the window again inside the transaction and lays out and displays
/// every layer of every window of the app by walking them all (`WindowDisplayPasses`, macOS 27.2). A row sets its
/// part views' inks and tints in `updateLayer()`. An image view is invalidated by every tint set on it, a changed
/// one or an equal one, so a row view that took another row's content did that on its tick, and a group header,
/// which set its pin's tint with no check, on every display of its own.
///
/// A row that asked for display paints in its `layout()` now (`SidebarRowView.paintAhead`), in the window's layout
/// pass, and every image tint a row sets is set only when it changed. This suite counts the late passes whose view
/// a ROW wrote to. A part that writes to its own subviews in its own `updateLayer()` is printed, not judged here.
@MainActor @Suite(.serialized) struct SidebarScrollDisplayCleanTests {
    /// The states the rows cycle through: neighbours differ, so a row view that takes the next row's content changes
    /// what it paints.
    static let states: [(UnreadState, StatusIndicatorState)] = [
        (.none, .idle), (.dot, .idle), (.count(3), .idle), (.none, .working(progress: nil)), (.count(1), .waiting(kind: .question)),
        (.none, .error), (.dot, .success),
    ]
    static let light = ThemeInput(background: ThemeRGB(hex: 0xFAF7F0), foreground: ThemeRGB(hex: 0x2B2A28))
    static let dark = ThemeInput(background: ThemeRGB(hex: 0x1E1E1E), foreground: ThemeRGB(hex: 0xD4D4D4))

    private struct Harness {
        var sidebar: SidebarView, window: NSWindow
        var list: SidebarListView { sidebar.list }
    }

    /// `count` workspaces in a sidebar 900 pt tall, six in a group, then six loose, and so on, in the states above.
    /// Two of three are agent chats (each takes its mark's tint from its own id), every fifth one is muted and every
    /// eleventh archived; the groups take the palette's colors in turn and the first one is pinned.
    private func make(_ count: Int) -> Harness {
        _ = NSApplication.shared
        LayoutPassGuard.shared.install() // counts the window layout passes, and starts the display passes' count
        let machine = SidebarMachine(id: .local, name: "This Mac", kind: .local)
        let rows: [SidebarWorkspace] = (0..<count).map { index in
            var ws = SidebarWorkspace(id: WorkspaceID("clean-\(index)"), title: "clean-\(index)", kind: index % 3 == 0 ? .terminal : .harness)
            (ws.unread, ws.activity) = Self.states[index % Self.states.count]
            ws.muted = index % 5 == 4
            ws.isArchived = index % 11 == 10
            return ws
        }
        let colors = GroupColor.allCases
        var nodes: [SidebarNode] = [], next = 0, groups = 0
        while next < count {
            let end = min(next + 6, count)
            nodes.append(.group(SidebarGroup(id: GroupID("clean-group-\(groups)"), name: "Group \(groups)", color: colors[groups % colors.count],
                                             isPinned: groups == 0, workspaces: Array(rows[next..<end]))))
            groups += 1
            let loose = min(end + 6, count)
            nodes += rows[end..<loose].map(SidebarNode.workspace)
            next = loose
        }
        let model = SidebarModel(sections: [SidebarSection(kind: .machine(machine), nodes: nodes)], activeWorkspaceID: rows[20].id)
        let sidebar = SidebarView(model: model, design: DesignSettings())
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 260, height: 900), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = sidebar
        sidebar.frame = NSRect(x: 0, y: 0, width: 260, height: 900)
        sidebar.renderNow()
        sidebar.layoutSubtreeIfNeeded()
        window.orderFrontRegardless() // AppKit displays a window that is on screen
        return Harness(sidebar: sidebar, window: window)
    }

    private func move(_ h: Harness, to y: CGFloat) {
        let clip = h.sidebar.scrollView.contentView
        clip.scroll(to: NSPoint(x: 0, y: y))
        h.sidebar.scrollView.reflectScrolledClipView(clip)
    }

    private func display(_ layer: CALayer) {
        layer.displayIfNeeded()
        layer.sublayers?.forEach(display)
    }

    /// What one transaction did after the window's own display pass.
    private struct Late {
        /// Late display passes and late layout passes (`WindowDisplayPasses`).
        var displays = 0, layouts = 0
        /// The views those passes were for, each with the view whose paint wrote to it (`lateViews`' names).
        var views: [String: Int] = [:]
        /// How the transaction ran: a commit of this process, or the same steps by hand.
        var ran = ""
        /// The late passes that came from the paint of a view of class `writer`.
        func by(_ writer: String) -> Int { views.filter { $0.key.hasSuffix("(in \(writer))") }.values.reduce(0, +) }
        /// The late passes a row's own `updateLayer()` caused.
        var byRows: Int { Self.rowClasses.reduce(0) { $0 + by($1) } }
        static let rowClasses = ["WorkspaceRowView", "GroupHeaderRowView", "SectionHeaderRowView", "ListHeaderRowView", "FolderHeaderRowView",
                                 "SidebarItemListRowView", "EmptyGroupRowView", "SidebarDoneFoldRowView", "StatusHeaderRowView",
                                 "SidebarBlockRowView"]
        var named: String { views.isEmpty ? "none" : views.sorted { $0.value > $1.value }.map { "\($0.key) x\($0.value)" }.joined(separator: "; ") }
        mutating func add(_ other: Late) {
            displays += other.displays
            layouts += other.layouts
            for (name, count) in other.views { views[name, default: 0] += count }
        }
    }

    /// One transaction of `window`, to its end, with the late passes' views named (the caller turned
    /// `namesLateViews` on). A commit of this process displays its windows when AppKit's display cycle runs in it.
    /// When it does not, the same steps by hand in AppKit's order: the window's layout pass and its display pass,
    /// Core Animation's display of the layers, then the second run: the layout pass, and the display pass when a
    /// view asks for one.
    private func commit(_ window: NSWindow) -> Late {
        let counts = LayoutPassGuard.shared.displayPasses
        let (passes, late, layouts, named) = (counts.passes, counts.late, counts.lateLayouts, counts.lateViews)
        CATransaction.flush()
        var ran = "commit"
        if counts.passes == passes {
            ran = "by hand"
            window.layoutIfNeeded()
            window.displayIfNeeded()
            if let layer = window.contentView?.layer { display(layer) }
            window.layoutIfNeeded()
            if window.viewsNeedDisplay { window.displayIfNeeded() }
            CATransaction.flush()
        }
        var views: [String: Int] = [:]
        for (name, count) in counts.lateViews where count > named[name, default: 0] { views[name] = count - named[name, default: 0] }
        return Late(displays: counts.late - late, layouts: counts.lateLayouts - layouts, views: views, ran: ran)
    }

    /// The shown workspace rows whose view does not show its own workspace's inks, by what is wrong: the workspace
    /// the view and its badges were set for, the title's ink and the icon's weight (an archived row's), and the
    /// agent mark's tint (the workspace's own color, or the attention color while it waits).
    private func wrongInks(_ h: Harness) -> [String] {
        var wrong: [String] = []
        for (key, view) in h.list.rowViews {
            guard case .workspace(let id) = key, let row = view as? WorkspaceRowView, !row.isHidden, let ws = h.list.workspaces[id] else { continue }
            let waits = if case .waiting = row.activityState { true } else { false }
            let own: GroupColor? = WorkspaceRowView.agentMarkFallbackColor(ws, variant: row.agentMarkVariant)
            let title: NSColor = row.performWithTheme { SidebarStyle.nameInk(.title, archived: ws.isArchived) }
            let mark: NSColor = row.performWithTheme { waits ? Palette.statusAttention : own.map { SidebarStyle.color($0) } ?? Palette.textSecondary }
            let icon = (ws.isArchived ? SidebarStyle.archivedAlpha : 1) * SidebarStyle.glyphOpacity
            if row.lastConfiguration?.0.id != id { wrong.append("\(id.rawValue): set for \(row.lastConfiguration?.0.id.rawValue ?? "nothing")") }
            if row.shownBadges?.workspace != id { wrong.append("\(id.rawValue): badges of \(row.shownBadges?.workspace.rawValue ?? "nothing")") }
            if row.title.textColor != title { wrong.append("\(id.rawValue): title ink") }
            if abs(row.icon.alphaValue - icon) > 0.001 { wrong.append("\(id.rawValue): icon alpha \(row.icon.alphaValue)") }
            if row.agentMark.contentTintColor != mark { wrong.append("\(id.rawValue): agent mark tint") }
        }
        return wrong
    }

    /// A row with one image part whose tint its paint sets, as a workspace row's agent mark: `ink` is its content.
    private final class ProbeRow: SidebarRowView {
        let mark = NSImageView()
        var ink = NSColor.systemGray
        private(set) var paints = 0

        func install() {
            mark.image = NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil) // a template image: the tint draws it
            mark.frame = NSRect(x: 4, y: 8, width: 12, height: 12)
            addSubview(mark)
        }

        override func updateLayer() {
            paints += 1
            mark.setTint(ink)
        }
    }

    /// The hook by itself: a row whose content changed asks for layout and display together (each row's `configure`),
    /// and paints its part in the layout pass. Painted in the layers' display instead, each change is a late pass.
    @Test func aRowThatAskedForLayoutAndDisplayPaintsItsPartInTheLayoutPass() throws {
        _ = NSApplication.shared
        LayoutPassGuard.shared.install()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 60), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 60))
        host.wantsLayer = true
        window.contentView = host
        let row = ProbeRow(key: .workspace(WorkspaceID("probe")))
        row.install()
        row.frame = NSRect(x: 0, y: 16, width: 200, height: 28)
        host.addSubview(row)
        window.orderFrontRegardless()
        LayoutPassGuard.shared.displayPasses.namesLateViews = true
        defer {
            LayoutPassGuard.shared.displayPasses.namesLateViews = false
            window.close()
        }
        for _ in 0..<3 { _ = commit(window) }
        let ahead = SidebarPerfCounters.count(.rowPaintsAhead), paints = row.paints
        var late = Late(), ran: Set<String> = []
        for ink in [NSColor.systemRed, .systemBlue, .systemGreen, .systemOrange, .systemPurple] {
            row.ink = ink
            row.needsLayout = true
            row.needsDisplay = true
            let now = commit(window)
            ran.insert(now.ran)
            late.add(now)
            #expect(row.mark.contentTintColor == ink, "the part does not show the row's ink after the transaction")
        }
        let painted = SidebarPerfCounters.count(.rowPaintsAhead) - ahead
        print("SIDEBAR-SCROLL-DISPLAY-CLEAN probe row, 5 content changes (\(ran.sorted().joined(separator: ", "))): painted in the layout pass \(painted), "
            + "paints in all \(row.paints - paints), late display passes \(late.displays), late layout passes \(late.layouts), late views: \(late.named)")
        #expect(painted == 5, "the row painted in the layout pass \(painted) times of 5")
        #expect(late.displays + late.layouts == 0, "a row that asked for layout and display left \(late.displays) late display passes and \(late.layouts) late layout passes in 5 transactions (\(late.named))")
    }

    @Test func aScrollTicksDisplayHasNoRowInvalidateAView() throws {
        let h = make(480)
        LayoutPassGuard.shared.displayPasses.namesLateViews = true
        defer {
            LayoutPassGuard.shared.displayPasses.namesLateViews = false
            h.window.close()
        }
        try #require(h.sidebar.layer != nil, "the sidebar has no layer: nothing displays")
        // Settled first: a row view's first paint sets every ink once.
        for _ in 0..<3 { _ = commit(h.window) }
        let configures = SidebarPerfCounters.count(.rowConfigures), ahead = SidebarPerfCounters.count(.rowPaintsAhead)
        var y: CGFloat = 0, entered = 0, enteredWorkspaces = 0, lateTicks = 0, late = Late(), wrong: [String] = [], ran: Set<String> = []
        for _ in 0..<60 {
            y += 180 // the benchmark's flick: six rows a tick
            let before = Set(h.list.rowViews.keys)
            move(h, to: y)
            for key in h.list.rowViews.keys where !before.contains(key) {
                entered += 1
                if case .workspace = key { enteredWorkspaces += 1 }
            }
            let now = commit(h.window) // the first transaction that shows the rows this tick brought in
            ran.insert(now.ran)
            if now.displays + now.layouts > 0 { lateTicks += 1 }
            late.add(now)
            if wrong.count < 8 { wrong += wrongInks(h) }
        }
        let configured = SidebarPerfCounters.count(.rowConfigures) - configures
        let painted = SidebarPerfCounters.count(.rowPaintsAhead) - ahead
        print("SIDEBAR-SCROLL-DISPLAY-CLEAN 60 ticks of 180 pt (\(ran.sorted().joined(separator: ", "))): \(entered) rows entered (\(enteredWorkspaces) workspaces), "
            + "\(configured) row configures, \(painted) rows painted in the layout pass; ticks with a late pass \(lateTicks) of 60 "
            + "(late display passes \(late.displays), late layout passes \(late.layouts)); late passes a row's paint caused \(late.byRows); late views: \(late.named)")
        #expect(enteredWorkspaces > 100, "the scroll brought in \(enteredWorkspaces) workspace rows")
        #expect(painted >= enteredWorkspaces, "\(painted) rows painted in the layout pass, of \(enteredWorkspaces) workspace rows the scroll gave new content")
        #expect(late.byRows == 0, "a row's paint invalidated a view after the window's display pass \(late.byRows) times in 60 ticks (\(late.named)): AppKit displays the window again inside the transaction and walks every layer of the app")
        #expect(wrong.isEmpty, "rows that did not show their own inks in the first transaction that showed them: \(wrong.prefix(8))")
    }

    /// A workspace row's hover, selection and focus ring each show after one transaction, and none has the row
    /// invalidate a view in its display.
    @Test func aHoverASelectionAndAFocusRepaintAWorkspaceRowInOneTransaction() throws {
        let h = make(120)
        LayoutPassGuard.shared.displayPasses.namesLateViews = true
        defer {
            LayoutPassGuard.shared.displayPasses.namesLateViews = false
            h.window.close()
        }
        for _ in 0..<3 { _ = commit(h.window) }
        let rows = h.list.rowViews.values.compactMap { $0 as? WorkspaceRowView }.filter { !$0.isHidden && !$0.isSelected && !$0.paintsFill }
        let row = try #require(rows.first, "the list shows no plain workspace row")
        var late = Late()
        row.isHovered = true
        late.add(commit(h.window))
        #expect(row.paintsFill == DesignSettings.shared.showsHoverFills, "a hovered row paints its fill: \(row.paintsFill)")
        row.isHovered = false
        late.add(commit(h.window))
        #expect(!row.paintsFill, "the hover fill cleared")
        row.isSecondarySelected = true
        late.add(commit(h.window))
        #expect(row.layer?.backgroundColor == row.performWithTheme { Palette.secondarySelectionFill.cgColor }, "a selected row paints the selection fill")
        row.isKeyboardFocused = true
        late.add(commit(h.window))
        #expect((row.layer?.borderWidth ?? 0) > 0, "a focused row draws its ring")
        #expect(row.layer?.borderColor == row.performWithTheme { Palette.focusRing.cgColor }, "the ring is the focus color")
        row.isKeyboardFocused = false
        late.add(commit(h.window))
        #expect((row.layer?.borderWidth ?? 0) == 0, "the ring cleared")
        row.isSecondarySelected = false
        late.add(commit(h.window))
        #expect(!row.paintsFill, "the selection fill cleared")
        print("SIDEBAR-SCROLL-DISPLAY-CLEAN workspace row hover, selection, focus (6 transactions): late display passes \(late.displays), "
            + "late layout passes \(late.layouts), a row's paint caused \(late.byRows); late views: \(late.named)")
        #expect(late.byRows == 0, "a row's paint invalidated a view in the display of a hover, a selection or a focus change \(late.byRows) times (\(late.named))")
    }

    /// A group header sets its pin's and its machine mark's tint on every paint. Each set of an image view's tint
    /// invalidates it, an equal one too, so every display of a header (a hover, a focus change) was a late pass.
    @Test func aGroupHeadersHoverAndFocusInvalidateNoView() throws {
        let h = make(120)
        LayoutPassGuard.shared.displayPasses.namesLateViews = true
        defer {
            LayoutPassGuard.shared.displayPasses.namesLateViews = false
            h.window.close()
        }
        for _ in 0..<3 { _ = commit(h.window) }
        let headers = h.list.rowViews.values.compactMap { $0 as? GroupHeaderRowView }.filter { !$0.isHidden }
        let header = try #require(headers.first { !$0.pin.isHidden } ?? headers.first, "the list shows no group header")
        var late = Late()
        for _ in 0..<3 {
            header.isHovered = true
            late.add(commit(h.window))
            header.isHovered = false
            late.add(commit(h.window))
            header.isKeyboardFocused = true
            late.add(commit(h.window))
            header.isKeyboardFocused = false
            late.add(commit(h.window))
        }
        print("SIDEBAR-SCROLL-DISPLAY-CLEAN group header (pin shown: \(!header.pin.isHidden)) hover and focus, 12 transactions: late display passes \(late.displays), "
            + "late layout passes \(late.layouts), a row's paint caused \(late.byRows); late views: \(late.named)")
        #expect(late.byRows == 0, "a group header's paint invalidated a view in \(late.byRows) of 12 displays (\(late.named))")
    }

    /// A sidebar in a theme tree of its own (nothing of the app's theme moves), light, with one row selected and
    /// keyboard focused.
    private func themed(_ h: Harness) throws -> (store: ThemeStore, scope: ThemeScope, row: WorkspaceRowView) {
        let store = ThemeStore()
        let scope = ThemeScope(root: store)
        store.apply(Self.light)
        scope.root(h.sidebar)
        for _ in 0..<3 { _ = commit(h.window) }
        let rows = h.list.rowViews.values.compactMap { $0 as? WorkspaceRowView }.filter { !$0.isHidden && !$0.isSelected && !$0.paintsFill }
        let row = try #require(rows.first, "the list shows no plain workspace row")
        row.isSecondarySelected = true
        row.isKeyboardFocused = true
        _ = commit(h.window)
        return (store, scope, row)
    }

    /// Light to dark: the scope's repaint tells every row and asks it for display; one transaction later the rows
    /// show the dark theme's fill and inks.
    @Test func aThemeChangeRepaintsTheRowsInOneTransaction() throws {
        let h = make(120)
        LayoutPassGuard.shared.displayPasses.namesLateViews = true
        defer {
            LayoutPassGuard.shared.displayPasses.namesLateViews = false
            h.window.close()
        }
        let theme = try themed(h)
        let row = theme.row
        let light = try #require(row.layer?.backgroundColor, "a selected row has no fill")
        #expect(light == row.performWithTheme { Palette.secondarySelectionFill.cgColor }, "the selected row paints the light theme's selection fill")
        theme.store.apply(Self.dark)
        ThemeRepaint.request(h.sidebar, roots: { [sidebar = h.sidebar] () -> [NSView] in [sidebar] }, scope: theme.scope, animated: true)
        let late = commit(h.window)
        let dark = row.performWithTheme { Palette.secondarySelectionFill.cgColor }
        try #require(dark != light, "the selection fill is the same in both themes: this proves nothing")
        #expect(row.layer?.backgroundColor == dark, "one transaction after the theme changed the selected row still shows the light fill")
        #expect(wrongInks(h).isEmpty, "rows without their own inks one transaction after the theme changed: \(wrongInks(h).prefix(6))")
        #expect(row.themeScope === theme.scope, "the row draws in the test's theme tree")
        print("SIDEBAR-SCROLL-DISPLAY-CLEAN light to dark, 1 transaction (\(late.ran)): late display passes \(late.displays), late layout passes \(late.layouts), "
            + "a row's paint caused \(late.byRows); late views: \(late.named)")
    }

    /// An accent change: the focused row's ring takes the new accent in one transaction.
    @Test func anAccentChangeRepaintsTheFocusRingInOneTransaction() throws {
        let h = make(120)
        LayoutPassGuard.shared.displayPasses.namesLateViews = true
        defer {
            LayoutPassGuard.shared.displayPasses.namesLateViews = false
            h.window.close()
        }
        let theme = try themed(h)
        let row = theme.row
        let before = try #require(row.layer?.borderColor, "a focused row has no ring color")
        #expect(before == row.performWithTheme { Palette.focusRing.cgColor }, "the ring is the theme's focus color")
        theme.store.setAccent(theme.store.accent == .blue ? .magenta : .blue)
        ThemeRepaint.request(h.sidebar, roots: { [sidebar = h.sidebar] () -> [NSView] in [sidebar] }, scope: theme.scope, animated: true)
        let late = commit(h.window)
        let after = row.performWithTheme { Palette.focusRing.cgColor }
        try #require(after != before, "the accent does not change the focus color here: this proves nothing")
        #expect(row.layer?.borderColor == after, "one transaction after the accent changed the ring is still the old accent's")
        #expect(row.themeScope === theme.scope, "the row draws in the test's theme tree")
        print("SIDEBAR-SCROLL-DISPLAY-CLEAN accent change, 1 transaction (\(late.ran)): late display passes \(late.displays), late layout passes \(late.layouts), "
            + "a row's paint caused \(late.byRows); late views: \(late.named)")
    }

    /// A theme repaint blends from the colors on screen to the ones its views paint, and reads the new ones before
    /// any transaction (`ThemeRepaint.settle`): a row told of a new theme shows it at once, with no display pass.
    @Test func aThemeRepaintsSettleReachesARowWithNoTransaction() throws {
        let h = make(120)
        defer { h.window.close() }
        let theme = try themed(h)
        let row = theme.row
        let light = try #require(row.layer?.backgroundColor, "a selected row has no fill")
        let passes = LayoutPassGuard.shared.displayPasses.passes
        theme.store.apply(Self.dark)
        let dark = row.performWithTheme { Palette.secondarySelectionFill.cgColor }
        try #require(dark != light, "the selection fill is the same in both themes: this proves nothing")
        // What a repaint does to each of its views (`ThemeRepaint.apply`), then its settle; no transaction runs.
        row.viewDidChangeEffectiveAppearance()
        row.needsDisplay = true
        ThemeRepaint.settle([h.sidebar], views: [row])
        #expect(row.layer?.backgroundColor == dark, "the row did not paint the dark fill when the repaint settled")
        #expect(row.title.textColor == row.performWithTheme { SidebarStyle.nameInk(.title, archived: row.isArchived) }, "the title keeps the light theme's ink")
        #expect(LayoutPassGuard.shared.displayPasses.passes == passes, "the settle displayed a window")
        #expect(row.themeScope === theme.scope, "the row draws in the test's theme tree")
    }
}
#endif
