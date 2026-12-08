public import AppKit
import CmuxNextCompat
import CmuxNextDesign
public import CmuxNextDevices
import CmuxNextWakeups
import Observation

/// What the home page asks of its owner.
public struct MacScreenHomeActions {
    /// Show one of the user's devices in this tab, asking the hub for the scope (nil: the Connect card).
    public var openDevice: (String, SessionScope?) -> Void = { _, _ in }
    /// Show one of the user's devices in a new tab.
    public var openDeviceInNewTab: (String, SessionScope?) -> Void = { _, _ in }
    /// Sign In under Your Devices while this Mac is signed out of cmux.
    public var signIn: () -> Void = {}
    /// What that Sign In signs in to ("Signs in to cmux.com"), the line under it.
    public var signInBackend: String?
    /// Start the same guided Share This Mac action used by the sidebar and Devices.
    public var shareThisMac: () -> Void = {}

    public init() {}
}

/// Mac Screen's home page (AppKit, plans/cmux-next/no-swiftui-DESIGN.md): the
/// user's devices from the device hub, Allow Mac Screen on This Mac, and the
/// keyboard setting. Mac Screen works only through the device hub (pairing
/// links are gone): without one, or signed out, the page says how to set it
/// up. Drawn in the tab's theme (`MacScreenColors`, `MacScreenType`).
///
/// It reads what it shows into a value (`MacScreenHomeSnapshot`) under
/// Observation and builds its rows again only when that value changes; every
/// control calls the models (`MacScreenHomeActions`, the hub host, the
/// system shortcut tap) directly, as a person's press.
@MainActor
final class MacScreenHomeView: MacScreenThemedView {
    let host: MacScreenShareHost
    let actions: MacScreenHomeActions
    let systemShortcuts: MacScreenSystemShortcuts?
    let devices: MacScreenHomeDevices?
    private let scroll = MacScreenLazyRows.scrollView()
    private let document = MacScreenFlippedView()
    private let column = MacScreenStack.make(.vertical, spacing: 28, alignment: .leading)
    /// What the rows show now (nil before the first build).
    private(set) var shown: MacScreenHomeSnapshot?
    /// Reads the permissions of the hosts listed (this Mac's access to each).
    private var permissionsRead: Task<Void, Never>?
    private var readFor: [String] = []
    private var builtWithBorders = true
    /// Your Devices' Offline group is open (the quiet look folds offline Macs under one row).
    var offlineExpanded = false
    /// The snapshot the rows were last built from (the page's own or a test's), for a rebuild after a local toggle.
    private(set) var built: MacScreenHomeSnapshot?
    /// Holds This Mac's joining note until the join has lasted the quiet bound (`hubNoteShows`).
    private lazy var hubJoining = MacScreenHomeSnapshot.hubJoiningHold()
    /// The armed tracking of `render`, replaced (cancelled) by each render: the joining hold also calls `render`, and a
    /// second tracking armed beside the live one made two chains that each re-rendered and re-armed for good.
    private var renderRegistration: CancellableTracking?
    /// The last build's wrapping labels, which `layoutPage` fits.
    let wrappingLabels = MacScreenWrappingLabels()
    /// `.frame(maxWidth: 620).padding(.horizontal, 32)`: the column's width for the page's.
    private lazy var columnWidth = column.widthAnchor.constraint(equalToConstant: 620)

    init(host: MacScreenShareHost, actions: MacScreenHomeActions, systemShortcuts: MacScreenSystemShortcuts? = nil,
         devices: MacScreenHomeDevices? = nil) {
        self.host = host
        self.actions = actions
        self.systemShortcuts = systemShortcuts
        self.devices = devices
        super.init(frame: .zero)
        // A plain NSView is not an accessibility element, so its identifier never reached the AX tree (the
        // feature-flows probe's `macScreen.home` read found nothing, 2026-11-22 09:50Z). A labelled group keeps its
        // children reachable and names the page for VoiceOver.
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(L.t("macScreen.home.title", "Screen Sharing"))
        setAccessibilityIdentifier("macScreen.home")
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.borderType = .noBorder
        scroll.autoresizingMask = [.width, .height]
        SystemScrollers.follow(scroll)
        // The document is framed by `layout()` (the scroll view's width, the column's height); the
        // column inside it is Auto Layout at a width set from that frame.
        scroll.documentView = document
        document.addSubview(column)
        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: document.topAnchor, constant: 36),
            column.centerXAnchor.constraint(equalTo: document.centerXAnchor),
            columnWidth,
        ])
        scroll.frame = bounds
        addSubview(scroll)
        render()
    }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        layoutPage()
    }

    /// The page follows its own size at once (a pane resize, a split), not only on a layout pass.
    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        layoutPage()
    }

    /// Frames the scroll view to the page, sets the column's width from it and frames the
    /// document to the column's height (`.frame(maxWidth: 620).padding(32, 36)`, centered).
    ///
    /// Field hangs hq#40967 (1a578a5de1, ac5de86357, 871c773b84): `column.fittingSize` here ran a whole second
    /// constraint solve of the page (`systemLayoutSizeFitting`) on every `layout()` and `resizeSubviews`, 3.2-3.6 s
    /// a time on a page of many rows, again every few seconds. The column has no bottom constraint, so once laid
    /// out its frame height is its fitted height: the page reads that, and does nothing when its width, its rows
    /// and the column's pending layout are all as they were at the last pass.
    func layoutPage() {
        if scroll.frame != bounds { scroll.frame = bounds }
        let width = scroll.contentSize.width
        let key = PageLayoutKey(width: width, viewport: scroll.contentSize.height, generation: buildGeneration)
        if key == laidOutFor, !column.needsLayout, !column.needsUpdateConstraints { return }
        pageMeasures += 1
        let target = max(0, min(620, width - 64))
        if abs(columnWidth.constant - target) > 0.5 { columnWidth.constant = target }
        // Wrapping labels learn their width from one pass and report their height to the next.
        for _ in 0..<4 {
            column.layoutSubtreeIfNeeded()
            var changed = false
            for label in wrappingLabels.labels where label.fitLines() { changed = true }
            if !changed { break }
        }
        column.layoutSubtreeIfNeeded()
        // Before the column is in a laid-out engine (no window, zero width) its frame says nothing yet.
        let columnHeight = column.frame.height > 0 ? column.frame.height : column.fittingSize.height
        let height = max(scroll.contentSize.height, ceil(columnHeight) + 72)
        let size = NSSize(width: width, height: height)
        if document.frame.size != size { document.setFrameSize(size) }
        laidOutFor = column.frame.height > 0 ? key : nil
    }

    /// What one `layoutPage` pass was measured for: a pass with the same one and nothing pending in the column
    /// would measure the same page.
    private struct PageLayoutKey: Equatable {
        var width: CGFloat
        var viewport: CGFloat
        var generation: Int
    }

    private var laidOutFor: PageLayoutKey?
    /// Bumped by every `build`: the rows changed, so the page measures again.
    private var buildGeneration = 0
    /// How many `layoutPage` passes measured the page (tests: a repeated layout of an unchanged page measures nothing).
    private(set) var pageMeasures = 0

    override func colorsChanged() {
        wantsLayer = true
        layer?.backgroundColor = colors.page.cgColor
        // Hairlines between device rows come and go with `appearance.borders`.
        if colors.borders != builtWithBorders, let shown { build(shown) }
        super.colorsChanged()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else {
            // The page left: its read of the hosts' permissions ends, and runs again when it is back.
            permissionsRead?.cancel()
            permissionsRead = nil
            readFor = []
            return
        }
        // The page appears: read the permissions again (granted in System Settings meanwhile).
        Task { [host] in await host.refreshPermissions() }
        systemShortcuts?.refreshAccessibility()
        readPermissions(shown?.deviceIDs ?? [])
    }

    // MARK: Drawing

    /// Reads the page's state and builds the rows when it changed; again on every change of what it read.
    private func render() {
        renderRegistration?.cancel()
        let (snapshot, registration) = CancellableTracking.track { MacScreenHomeSnapshot(home: self) } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.render() }
        }
        renderRegistration = registration
        guard snapshot != shown else { return }
        let hadSharing = shown?.sharing != nil
        shown = snapshot
        build(snapshot)
        if snapshot.sharing != nil, !hadSharing, window != nil { Task { [host] in await host.refreshPermissions() } }
        readPermissions(snapshot.deviceIDs)
    }

    /// Whether This Mac's hub note shows: never once registered; a failure at once; joining only once it has
    /// lasted the quiet bound, when the hold draws the page again.
    func hubNoteShows(registered: Bool, status: DeviceHub.Status) -> Bool {
        var failed = false
        if case .failed = status { failed = true }
        hubJoining.update(!registered && !failed) { [weak self] in self?.render() }
        return !registered && (failed || !hubJoining.held)
    }

    /// A switch shows its model's value, not the click: after a press, on the next turn (never
    /// inside the switch's own event), it shows what the model says until the model's write lands.
    func syncSwitchesSoon() {
        Task { @MainActor [weak self] in self?.syncSwitches() }
    }

    private func syncSwitches() {
        for view in views(under: column) {
            guard let toggle = view as? MacScreenSwitch else { continue }
            switch toggle.accessibilityIdentifier() {
            case "macScreen.home.allowToggle": toggle.isOn = devices?.hubHost.isSharing ?? false
            case "macScreen.home.systemShortcuts": toggle.isOn = systemShortcuts?.enabled ?? false
            default: break
            }
        }
    }

    private func views(under root: NSView) -> [NSView] {
        root.subviews.flatMap { [$0] + views(under: $0) }
    }

    /// What one section of the page was built from: the section is built again only when this changes.
    struct SectionKey: Equatable {
        enum Part: Equatable {
            case header, firstUse
            case devices(MacScreenHomeSnapshot.Devices, MacScreenDevicesLook, MacScreenSetupPlacement, offlineExpanded: Bool)
            case sharing(MacScreenHomeSnapshot.Sharing, MacScreenSharingLook)
            case keyboard(MacScreenHomeSnapshot.Keyboard)
        }
        var part: Part
        var borders: Bool
        var typeSizes: [CGFloat]
    }

    /// The sections shown now, in order, each with what it was built from.
    private(set) var sections: [(key: SectionKey, view: NSView)] = []

    /// Builds the rows of `snapshot` (the page's own draw; tests and galleries pass a made-up one).
    ///
    /// Only a section whose inputs changed is built again: a hub session tick, a permission read or one
    /// device going offline used to tear down and re-add every row of the page, and with a long device list
    /// that churn was 9-16 s of Auto Layout solving on the main thread (hang-watch 091ebfd102, hq#40963).
    func build(_ snapshot: MacScreenHomeSnapshot) {
        built = snapshot
        builtWithBorders = colors.borders
        var parts: [SectionKey.Part] = [.header]
        if snapshot.sharing?.showFirstUse == true { parts.append(.firstUse) }
        if let list = snapshot.devices {
            parts.append(.devices(list, snapshot.devicesLook, snapshot.setupPlacement, offlineExpanded: offlineExpanded))
        }
        if let sharing = snapshot.sharing { parts.append(.sharing(sharing, snapshot.sharingLook)) }
        if let keyboard = snapshot.keyboard { parts.append(.keyboard(keyboard)) }
        let keys = parts.map { SectionKey(part: $0, borders: colors.borders, typeSizes: snapshot.typeSizes) }
        let old = sections
        var reused = Set<ObjectIdentifier>()
        let next: [(key: SectionKey, view: NSView)] = keys.map { key in
            if let match = old.first(where: { $0.key == key && !reused.contains(ObjectIdentifier($0.view)) }) {
                reused.insert(ObjectIdentifier(match.view))
                return match
            }
            return (key, section(key.part))
        }
        guard next.map({ ObjectIdentifier($0.view) }) != old.map({ ObjectIdentifier($0.view) }) else { return }
        for entry in old where !reused.contains(ObjectIdentifier(entry.view)) { entry.view.removeFromSuperview() }
        for (index, entry) in next.enumerated() {
            if entry.view.superview === column {
                if column.arrangedSubviews.firstIndex(of: entry.view) != index {
                    column.removeArrangedSubview(entry.view)
                    column.insertArrangedSubview(entry.view, at: index)
                }
            } else {
                column.insertArrangedSubview(entry.view, at: index)
                entry.view.widthAnchor.constraint(
                    equalTo: column.widthAnchor, constant: -(column.edgeInsets.left + column.edgeInsets.right)
                ).isActive = true
                paint(entry.view)
            }
        }
        sections = next
        wrappingLabels.endBuild(views(under: column))
        // The rows changed: the page measures again on the next pass.
        buildGeneration += 1
        laidOutFor = nil
        needsLayout = true
    }

    private func section(_ part: SectionKey.Part) -> NSView {
        switch part {
        case .header: header()
        case .firstUse: firstUseGuide()
        case let .devices(list, look, placement, _): yourDevices(list, look: look, placement: placement)
        case let .sharing(sharing, look): sharingSection(sharing, look: look)
        case let .keyboard(keyboard): keyboardSection(keyboard)
        }
    }

    private func header() -> NSView {
        let title = MacScreenStack.make(.horizontal, spacing: 8, alignment: .centerY, [
            MacScreenGlyph("display", font: MacScreenType.title, ink: \.primary),
            MacScreenText(L.t("macScreen.home.title", "Screen Sharing"), font: MacScreenType.title),
        ])
        let column = MacScreenStack.make(.vertical, spacing: 6, alignment: .leading)
        column.addArrangedSubview(title)
        MacScreenStack.addFullWidth(MacScreenText(L.t("macScreen.home.subtitle", "See and control your other Macs from a cmux tab."),
                                                  font: MacScreenType.subtitle, ink: \.secondary, wraps: true), to: column)
        return column
    }

    /// The first-use recipe stays above the device list so a person knows which
    /// Mac needs the permission and which buttons to press here.
    private func firstUseGuide() -> NSView {
        MacScreenHomeParts.note(L.t("macScreen.home.firstUse",
            "First time? 1. Turn on Allow Mac Screen on the other Mac. 2. Click View Only or Full Control here."))
    }

    /// This Mac's access to each host is that host's permission list: read it for the hosts shown, again when they change.
    private func readPermissions(_ ids: [String]) {
        guard window != nil, ids != readFor else { return }
        readFor = ids
        permissionsRead?.cancel()
        permissionsRead = nil
        guard !ids.isEmpty, let hub = devices?.box.hub else { return }
        // task-owner: one read of the listed hosts' permissions; cancelled when the list changes or the page goes
        // One batched read (a few hosts at a time, one write): a write per host redrew the whole page once per host.
        permissionsRead = Task { await hub.refreshPermissions(hosts: ids) }
    }

    // MARK: Keyboard

    /// Send System Shortcuts to the Remote Mac, and the Accessibility it needs.
    private func keyboardSection(_ keyboard: MacScreenHomeSnapshot.Keyboard) -> NSView {
        let content = MacScreenHomeParts.cardColumn()
        let toggle = MacScreenHomeParts.switchRow(
            title: L.t("macScreen.home.systemShortcuts", "Send system shortcuts to the remote Mac"),
            detail: L.t("macScreen.home.systemShortcutsDetail", "While a Mac’s screen has the keyboard, ⌘Tab, ⌘Space, Mission Control, Spaces, screenshots and ⌘Q, ⌘W, ⌘H, ⌘M go to that Mac. ⌃⌥⎋ still releases the keyboard."),
            isOn: keyboard.enabled, id: "macScreen.home.systemShortcuts"
        ) { [weak self] on in
            self?.systemShortcuts?.setEnabled(on)
            self?.syncSwitchesSoon()
        }
        MacScreenStack.addFullWidth(toggle, to: content)
        if keyboard.needsAccessibility {
            MacScreenStack.addFullWidth(MacScreenFill.divider(), to: content)
            let row = MacScreenHomeParts.permissionRow(
                title: L.t("macScreen.home.accessibility", "Accessibility"),
                detail: L.t("macScreen.home.systemShortcutsAccessibility", "Lets cmux take system shortcuts before macOS does, to send them to the other Mac."),
                granted: false, action: L.t("macScreen.home.allowAccessibility", "Allow Accessibility"),
                id: "macScreen.home.systemShortcutsAccessibility"
            ) { [weak self] in self?.systemShortcuts?.requestAccessibility() }
            MacScreenStack.addFullWidth(row, to: content)
        }
        return MacScreenHomeParts.section(L.t("macScreen.home.keyboardTitle", "Keyboard"), content: content)
    }
}

/// A top-down document view for a scroll view.
@MainActor
final class MacScreenFlippedView: NSView {
    override var isFlipped: Bool { true }
}
