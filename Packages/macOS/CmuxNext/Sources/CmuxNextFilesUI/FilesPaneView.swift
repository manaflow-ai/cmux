public import AppKit
public import CmuxNextFiles
import CmuxNextCompat
import CmuxNextDesign
public import Quartz

/// A Files pane: toolbar (Back, Forward, Enclosing Folder, path bar, layout,
/// filter), the folder in list, icon or column layout, and a status line.
///
/// Built from a ``FileBrowserModel`` the host owns; the host also says how a
/// file opens (a cmux viewer or the default app):
///
/// ```swift
/// let model = FileBrowserModel(folder: FileManager.default.homeDirectoryForCurrentUser)
/// let sidebar = SidebarModel(home: home, defaults: .standard)
/// let pane = FilesPaneView(model: model, sidebar: sidebar, icons: icons) { url in NSWorkspace.shared.open(url) }
/// ```
@MainActor
public final class FilesPaneView: NSView {
    let model: FileBrowserModel
    let icons: FileIconProvider
    let openFile: (URL) -> Void
    let sidebar: SidebarModel
    let home: URL
    var infoWindows: [URL: FileInfoWindow] = [:]
    private lazy var sidebarView = FileSidebarView(actions: makeSidebarActions())
    private var sidebarWidth: NSLayoutConstraint?
    let quickLook = QuickLookSource()
    /// The shared file menu (Open With, Share) the host gives; nil leaves those rows out.
    public var fileMenu: FileActionsMenu?
    lazy var prompts = FilesPrompts(window: { [weak self] in self?.window })
    private let toolbar = NSStackView()
    private let backButton = NSButton()
    private let forwardButton = NSButton()
    private let upButton = NSButton()
    private let pathControl = NSPathControl()
    private let layoutControl = NSSegmentedControl()
    private let filterField = NSSearchField()
    private let content = NSView()
    private let status = NSTextField(labelWithString: "")
    let zoomSlider = NSSlider(value: 96, minValue: 32, maxValue: 256, target: nil, action: nil)
    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()
    private struct AppliedSidebarKey: Equatable {
        let favorites: [URL]
        let locations: [SidebarVolume]
        let home: URL
        let folder: URL
        let userScale: CGFloat
    }

    private var available: (folder: URL, bytes: Int64?)?
    private var cachedAvailableText: (bytes: Int64, text: String)?
    private var appliedSidebarKey: AppliedSidebarKey?
    internal private(set) var sidebarReloadCount = 0
    internal private(set) var byteFormatCount = 0
    private var views: [FileViewMode: any FileContentView] = [:]
    private var shown: (any FileContentView)?
    private var observation: Task<Void, Never>?

    /// Makes a pane over `model` and starts showing it.
    /// - Parameters:
    ///   - model: The pane's state (the host keeps it for history and restore).
    ///   - sidebar: Favorites and Locations (one model shared by every Files pane).
    ///   - icons: Shared icon and thumbnail cache.
    ///   - home: The person's home folder (Go menu, sidebar symbols).
    ///   - openFile: Opens a file the person activated.
    public init(model: FileBrowserModel, sidebar: SidebarModel, icons: FileIconProvider,
                home: URL = FileManager.default.homeDirectoryForCurrentUser, openFile: @escaping (URL) -> Void) {
        self.model = model
        self.sidebar = sidebar
        self.icons = icons
        self.home = home
        self.openFile = openFile
        super.init(frame: .zero)
        buildChrome()
        observation = Task { [weak self] in
            guard let model = self?.model else { return }
            guard let sidebar = self?.sidebar else { return }
            for await _ in ObservationStream({ [model, sidebar] in
                _ = (model.entries, model.selection, model.folder, model.viewMode, model.phase, model.canGoBack,
                     model.canGoForward, model.showHidden, model.transferProgress, model.lastError,
                     sidebar.favorites, sidebar.locations, sidebar.isVisible, Typography.userScale, Typography.body.pointSize)
            }) {
                let captionFont = Typography.system(size: TypeScale.caption)
                if self?.status.font != captionFont { self?.status.font = captionFont }
                self?.render()
            }
        }
        if model.phase != .ready { Task { await model.reload() } }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// Stops observing and watching (the tab closed).
    public func stop() {
        observation?.cancel()
        for window in infoWindows.values { window.panel.close() }
        model.stop()
    }

    override public var acceptsFirstResponder: Bool { true }

    override public func becomeFirstResponder() -> Bool {
        if let focus = shown?.focusView { return window?.makeFirstResponder(focus) ?? false }
        return super.becomeFirstResponder()
    }

    /// The pane's tab title when no folder is known ("Files", localized).
    public nonisolated static var paneTitle: String { FilesStrings.title }
    /// The word Duplicate adds to names ("copy", localized as Finder does).
    public nonisolated static var copyWord: String { FilesStrings.copyWord }
    /// The word Make Alias adds to names ("alias", localized as Finder does).
    public nonisolated static var aliasWord: String { FilesStrings.aliasWord }

    /// A new tab's model on `folder`: reads through `lister` (and, when that reads in another process,
    /// watches without opening the folder here), names copies and aliases in this pane's words, and
    /// remembers each folder's view in `defaults`.
    public static func model(folder: URL, lister: any DirectoryListing, defaults: UserDefaults = .standard) -> FileBrowserModel {
        FileBrowserModel(folder: folder, lister: lister,
                         watcher: FolderWatcher(watchesRoot: { !lister.readsOutOfProcess }),
                         files: FileOperator(namer: FileNamer(copyWord: copyWord, aliasWord: aliasWord)),
                         memory: FolderViewMemory(defaults: defaults))
    }

    var currentContent: (any FileContentView)? { shown }
    var filterFieldForFocus: NSView { filterField }

    /// The view keyboard focus goes to (the current layout's list).
    public var focusTarget: NSView { shown?.focusView ?? self }

    // MARK: Rendering

    private func render() {
        let view = contentView(for: model.viewMode)
        if shown !== view {
            shown?.view.removeFromSuperview()
            view.view.frame = content.bounds
            view.view.autoresizingMask = [.width, .height]
            content.addSubview(view.view)
            shown = view
        }
        (view as? FileColumnsView)?.setShowsHidden(model.showHidden)
        view.show(model.entries, of: model.folder, selection: model.selection)
        let hideSidebar = !sidebar.isVisible
        if sidebarView.view.isHidden != hideSidebar { sidebarView.view.isHidden = hideSidebar }
        let targetSidebarWidth: CGFloat = sidebar.isVisible ? 170 : 0
        if sidebarWidth?.constant != targetSidebarWidth { sidebarWidth?.constant = targetSidebarWidth }
        if sidebar.isVisible {
            let sidebarKey = AppliedSidebarKey(favorites: sidebar.favorites, locations: sidebar.locations, home: home, folder: model.folder, userScale: Typography.userScale)
            if appliedSidebarKey != sidebarKey {
                sidebarView.show(FileSidebarRow.rows(for: sidebar, home: home), current: model.folder)
                appliedSidebarKey = sidebarKey
                sidebarReloadCount += 1
            }
        } else {
            appliedSidebarKey = nil
        }
        if backButton.isEnabled != model.canGoBack { backButton.isEnabled = model.canGoBack }
        if forwardButton.isEnabled != model.canGoForward { forwardButton.isEnabled = model.canGoForward }
        if upButton.isEnabled != model.canGoUp { upButton.isEnabled = model.canGoUp }
        if pathControl.url != model.folder { pathControl.url = model.folder }
        let targetSegment = FileViewMode.allCases.firstIndex(of: model.viewMode) ?? 1
        if layoutControl.selectedSegment != targetSegment { layoutControl.selectedSegment = targetSegment }
        if filterField.stringValue != model.filterText { filterField.stringValue = model.filterText }
        let nextStatus = statusText()
        if status.stringValue != nextStatus { status.stringValue = nextStatus }
        let hideZoom = model.viewMode != .icons
        if zoomSlider.isHidden != hideZoom { zoomSlider.isHidden = hideZoom }
        if available?.folder != model.folder { loadAvailable(model.folder) }
        let selectedURLs = model.selectedEntries.map(\.url)
        if quickLook.urls != selectedURLs {
            quickLook.urls = selectedURLs
            quickLook.refresh()
        }
    }

    private func statusText() -> String {
        if let progress = model.transferProgress {
            return FilesStrings.copying(progress.itemsTotal) + " " + String(format: "%.0f%%", progress.fraction * 100)
        }
        switch model.phase {
        case .loading: return FilesStrings.loading
        case .failed(let message): return FilesStrings.cannotOpen + " " + message
        case .ready:
            let free = available?.bytes.map { FilesStrings.available(formattedAvailableBytes($0)) }
            let counts = model.entries.isEmpty ? FilesStrings.empty
                : model.selection.isEmpty ? FilesStrings.items(model.entries.count)
                : FilesStrings.selected(model.selection.count, of: model.entries.count)
            return [counts, free].compactMap { $0 }.joined(separator: ", ")
        }
    }

    private func loadAvailable(_ folder: URL) {
        available = (folder, nil)
        Task { [weak self] in
            let bytes = await FileInfoReader().availableCapacity(of: folder)
            guard let self, self.available?.folder == folder else { return }
            self.available = (folder, bytes)
            self.status.stringValue = self.statusText()
        }
    }

    private func contentView(for mode: FileViewMode) -> any FileContentView {
        if let made = views[mode] { return made }
        let actions = makeActions()
        let made: any FileContentView = switch mode {
        case .list: FileListView(actions: actions, icons: icons)
        case .icons: FileIconGridView(actions: actions, icons: icons, tileSize: CGFloat(zoomSlider.doubleValue))
        case .columns: FileColumnsView(actions: actions, icons: icons, lister: model.lister)
        }
        views[mode] = made
        return made
    }

    // MARK: Chrome

    private func buildChrome() {
        for (button, symbol, label, action) in [
            (backButton, "chevron.left", FilesStrings.back, #selector(goBack)),
            (forwardButton, "chevron.right", FilesStrings.forward, #selector(goForward)),
            (upButton, "arrow.up", FilesStrings.enclosingFolder, #selector(goUp)),
        ] {
            button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            button.bezelStyle = .accessoryBarAction
            button.isBordered = false
            button.setAccessibilityLabel(label)
            button.target = self
            button.action = action
        }
        // Back and forward are plain chevrons; only "up" says where it goes.
        upButton.themedToolTip = FilesStrings.enclosingFolder
        pathControl.pathStyle = .standard
        pathControl.target = self
        pathControl.action = #selector(pathClicked)
        pathControl.registerForDraggedTypes([.fileURL])
        pathControl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        layoutControl.segmentCount = FileViewMode.allCases.count
        for (index, mode) in FileViewMode.allCases.enumerated() {
            let (symbol, label) = switch mode {
            case .icons: ("square.grid.2x2", FilesStrings.viewIcons)
            case .list: ("list.bullet", FilesStrings.viewList)
            case .columns: ("rectangle.split.3x1", FilesStrings.viewColumns)
            }
            layoutControl.setImage(NSImage(systemSymbolName: symbol, accessibilityDescription: label), forSegment: index)
        }
        layoutControl.segmentStyle = .separated
        layoutControl.target = self
        layoutControl.action = #selector(layoutChanged)
        filterField.placeholderString = FilesStrings.filter
        filterField.focusRingType = .none
        filterField.target = self
        filterField.action = #selector(filterChanged)
        filterField.sendsSearchStringImmediately = true
        filterField.widthAnchor.constraint(equalToConstant: 180).isActive = true
        toolbar.orientation = .horizontal
        toolbar.spacing = Metrics.space2
        toolbar.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)
        for view in [backButton, forwardButton, upButton, pathControl, layoutControl, filterField] as [NSView] { toolbar.addArrangedSubview(view) }
        status.font = Typography.system(size: TypeScale.caption)
        status.textColor = .secondaryLabelColor
        status.alignment = .center
        zoomSlider.target = self
        zoomSlider.action = #selector(zoomChanged)
        zoomSlider.controlSize = .small
        zoomSlider.themedToolTip = FilesStrings.iconSize
        for view in [toolbar, sidebarView.view, content, status, zoomSlider] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            toolbar.topAnchor.constraint(equalTo: topAnchor),
            toolbar.leadingAnchor.constraint(equalTo: leadingAnchor),
            toolbar.trailingAnchor.constraint(equalTo: trailingAnchor),
            sidebarView.view.topAnchor.constraint(equalTo: toolbar.bottomAnchor),
            sidebarView.view.leadingAnchor.constraint(equalTo: leadingAnchor),
            sidebarView.view.bottomAnchor.constraint(equalTo: bottomAnchor),
            content.topAnchor.constraint(equalTo: toolbar.bottomAnchor),
            content.leadingAnchor.constraint(equalTo: sidebarView.view.trailingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
            status.topAnchor.constraint(equalTo: content.bottomAnchor, constant: 2),
            status.leadingAnchor.constraint(equalTo: sidebarView.view.trailingAnchor, constant: 8),
            status.trailingAnchor.constraint(equalTo: zoomSlider.leadingAnchor, constant: -8),
            zoomSlider.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            zoomSlider.centerYAnchor.constraint(equalTo: status.centerYAnchor),
            zoomSlider.widthAnchor.constraint(equalToConstant: 100),
            status.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),
        ])
        let width = sidebarView.view.widthAnchor.constraint(equalToConstant: 170)
        width.isActive = true
        sidebarWidth = width
    }

    @objc private func goBack() { Task { await model.goBack() } }
    @objc private func goForward() { Task { await model.goForward() } }
    @objc private func goUp() { Task { await model.goUp() } }
    @objc private func pathClicked() {
        guard let url = pathControl.clickedPathItem?.url else { return }
        Task { await model.open(url) }
    }
    @objc private func layoutChanged() {
        let modes = FileViewMode.allCases
        if layoutControl.selectedSegment >= 0, layoutControl.selectedSegment < modes.count {
            model.viewMode = modes[layoutControl.selectedSegment]
            FocusRoute(.system, "the files pane's layout changed").moveKeyboard(in: window, to: focusTarget)
        }
    }
    @objc private func zoomChanged() { setIconSize(CGFloat(zoomSlider.doubleValue)) }

    private func formattedAvailableBytes(_ bytes: Int64) -> String {
        if let cached = cachedAvailableText, cached.bytes == bytes { return cached.text }
        let formatted = Self.byteFormatter.string(fromByteCount: bytes)
        cachedAvailableText = (bytes, formatted)
        byteFormatCount += 1
        return formatted
    }

    internal func renderForTesting() { render() }
    internal func formattedAvailableBytesForTesting(_ bytes: Int64) -> String { formattedAvailableBytes(bytes) }

    /// Sets the icon layout's tile size (slider, Cmd+= / Cmd+-), 32 to 256 points.
    func setIconSize(_ size: CGFloat) {
        let clamped = min(256, max(32, size))
        let target = Double(clamped)
        if zoomSlider.doubleValue != target { zoomSlider.doubleValue = target }
        (views[.icons] as? FileIconGridView)?.tileSize = clamped
    }

    @objc private func filterChanged() { model.filterText = filterField.stringValue }

    // MARK: Quick Look (responder chain)

    override nonisolated public func acceptsPreviewPanelControl(_ panel: QLPreviewPanel?) -> Bool { true }

    // QLPreviewPanel calls these on the main thread (it is an AppKit panel); off main (never
    // seen) the change hops there instead of trapping.
    override nonisolated public func beginPreviewPanelControl(_ panel: QLPreviewPanel?) {
        guard let panel else { return }
        guard Thread.isMainThread else { Task { @MainActor in attachQuickLook(panel, true) }; return }
        MainActor.assumeIsolated { attachQuickLook(panel, true) } // main-proof: checked Thread.isMainThread above
    }

    override nonisolated public func endPreviewPanelControl(_ panel: QLPreviewPanel?) {
        guard let panel else { return }
        guard Thread.isMainThread else { Task { @MainActor in attachQuickLook(panel, false) }; return }
        MainActor.assumeIsolated { attachQuickLook(panel, false) } // main-proof: checked Thread.isMainThread above
    }

    private func attachQuickLook(_ panel: QLPreviewPanel, _ on: Bool) {
        panel.dataSource = on ? quickLook : nil
        panel.delegate = on ? quickLook : nil
        if on { quickLook.onKey = { [weak self] event in self?.handleQuickLookKey(event) ?? false } }
    }
}
