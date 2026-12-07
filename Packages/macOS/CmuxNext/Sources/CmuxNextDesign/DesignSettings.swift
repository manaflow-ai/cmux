public import CoreGraphics
public import Observation
import Foundation
public import CmuxNextDesignTokens

/// Metrics a user may override individually on top of a density preset.
/// Raw values are the cmux.json keys under `appearance.metrics`.
public enum MetricKey: String, Sendable, CaseIterable, Codable {
    case sidebarWidth
    case sidebarRowHeight
    case spaceButtonSpacing
    case tabStripHeight
    case tabMaxWidth
    /// Chrome's tab minimums (design-tokens.json `motion.tabStrip`): crowding shrinks every tab
    /// evenly to the active minimum, then the inactive tabs to theirs; pinned tabs are always one width.
    case tabMinActiveWidth
    case tabMinInactiveWidth
    case tabPinnedWidth
    case paletteRowHeight
    case columnGap
    /// The visible line and draggable hit area between split panes.
    case dividerThickness
    case dividerHitWidth
    case panelCornerRadius
    case chromeFontSize
    /// Tab titles' text size, apart from `chromeFontSize` (which sizes all chrome); unset follows it.
    case tabFontSize
    /// The unified titlebar height (cmux-browser's header height reads the same key).
    case titlebarHeight
    /// A look's proportions (Leo 2026-11-19: "the layout and proportions as well"); unset, each is the density's.
    /// The gap between a sidebar row's fill and the sidebar's edges (`SidebarRowTuning.outerInset`).
    case sidebarRowInset
    /// The room between a sidebar row's fill and its content (`SidebarRowTuning.contentInset`).
    case sidebarRowPadding
    /// The gap between two sidebar rows (`SidebarRowTuning.rowGap`).
    case sidebarRowGap
    /// A sidebar row with a detail line (`SidebarDensityTokens.rowHeightWithSubtitle`), such as a two-line card.
    case sidebarRowHeightWithSubtitle
    /// The side of the chrome's icon buttons (`TopRowSpacing.buttonSide`).
    case toolbarButtonSize
    /// The gap between neighboring top-row buttons (`TopRowSpacing.groupGap`).
    case toolbarButtonGap
    /// The corner of a toolbar button's hover, pressed and active fill (`Metrics.toolbarButtonCornerRadius(side:)`).
    case toolbarButtonCornerRadius
    /// A share (not points) of the text color under a toolbar button that is on (`ChromeHover` lit).
    case toolbarButtonActiveFill
    /// A share (not points): the tab row's divider strength under the header (`Metrics.tabRowDividerStrength`).
    case headerDivider
    /// A multiplier (not points) on the spacing grid, `Metrics.space1`...`space6`.
    case spacingScale
    /// The chat composer's inner padding (`--cmux-composer-inset`).
    case composerPadding
    /// The chat composer's one-line box height (`--cmux-composer-box`).
    case composerMinHeight
}

/// Live, user-configurable design settings. The App fills this from
/// cmux.json (`appearance.density`, `appearance.metrics.*`) and from the
/// Settings window / palette; every Metrics and Typography read goes through
/// it, so changes apply to all surfaces without relaunch.
@Observable
public final class DesignSettings {
    public static let shared = DesignSettings()
    /// Every motion-setting change, for hosts outside Observation (``Motion/changes``).
    public let motionChanges = MotionChanges()
    /// The composite tokens a layout reads many times a frame, kept until an input changes (``TokenMemo``).
    let tokenMemos = TokenMemos(); @ObservationIgnored public private(set) var chromeTokenEpoch: UInt64 = 0

    /// Intentional Command/Control hold hints (`shortcuts.showModifierHoldHints`).
    public var showModifierHoldHints = true
    /// `appearance.density`: the active density's token set (plans/cmux-next/density-DESIGN.md).
    public var densityTokens: DensityTokens = .compact { didSet { if densityTokens != oldValue { chromeTokenEpoch &+= 1 } } }
    /// `appearance.customDensities`: the user's own densities, in file order.
    public var customDensities: [DensityTokens] = []
    /// Whether `densityTokens` is the active theme file's own density (its `"density"` block): then a change to it
    /// shows but is not saved, since the file would put it back.
    public var densityFromThemeFile = false
    /// Every density the user can pick: the built-ins, densest first, then the custom ones.
    public var availableDensities: [DensityTokens] { DensityPreset.allCases.map(\.tokens) + customDensities }
    /// The density with `id` among `availableDensities`.
    public func density(id: String) -> DensityTokens? { availableDensities.first { $0.id == id } }
    /// The two-way family of the active density (`DensityTokens.family`). Setting it picks that
    /// built-in (Compact or Comfortable).
    public var density: Density {
        get { densityTokens.family }
        set { densityTokens = newValue == .compact ? .compact : DensityPreset.comfortable.tokens }
    }
    /// `app.uiScale`, the content/page scale. Chrome uses `interfaceScale`.
    /// Terminal content deliberately remains owned by Ghostty's font size.
    public var uiScale: CGFloat = 1 { didSet { if uiScale != oldValue { chromeTokenEpoch &+= 1 } } }
    /// `app.language`: the code cmux's own text is in, nil for System; pages get it on every document.
    public var appLanguage: String?
    /// `appearance.interfaceScale`: the opt-in multiplier for the app chrome. A single token
    /// multiplier drives type, spacing and control heights across native surfaces.
    public var interfaceScale: CGFloat = 1 { didSet { if interfaceScale != oldValue { chromeTokenEpoch &+= 1 } } }
    /// Whether `interfaceScale` applies: the Debug Settings toggle `chrome.interfaceSize`, off by
    /// default (and always off in Release, where the tunable store is inert).
    public var interfaceScaleEnabled: Bool { ChromeTunables.interfaceSize.override ?? false }
    /// Sets the chrome multiplier and the effective page zoom used by web column sizing. The latter
    /// is passed explicitly by page hosts so Agent Chat Zoom is included without making generic pages
    /// depend on the agent setting; a change event lets chat row measurement follow CSS immediately.
    public func interfaceScaleScript(pageZoom: Double? = nil) -> String {
        let effectivePageZoom = max(pageZoom ?? Double(uiScale), 0.01)
        return "document.documentElement.style.setProperty('--cmux-interface-scale', '\(Typography.pageScale)');"
            + "document.documentElement.style.setProperty('--cmux-density-scale', '\(Typography.pageDensityScale)');"
            + "document.documentElement.style.setProperty('--cmux-density-text-scale', '\(Typography.pageDensityTextScale)');"
            + "document.documentElement.style.setProperty('--cmux-chat-text-scale', '\(Typography.pageChatTextScale)');"
            + "if (window.__cmuxSyncPageZoom) { window.__cmuxSyncPageZoom(); } else { document.documentElement.style.setProperty('--cmux-ui-scale', '\(effectivePageZoom)'); }"
            + composerScript
            + "document.documentElement.style.setProperty('--cmux-row-text-scale', '\(Typography.pageRowTextScale)');"
            + "document.documentElement.style.setProperty('--cmux-row-icon-scale', '\(Typography.pageRowIconScale)');"
            + "window.dispatchEvent(new Event('cmux-ui-scale-change'))"
    }
    /// New Tab scales its Default page values together with one zoom.
    /// The `appearance.metrics.*` values the page script carries (a look's composer padding and height): read in a page
    /// host's observation, a look applied or removed re-sends the script, live.
    public var pageMetrics: [CGFloat?] { [overrides[.composerPadding], overrides[.composerMinHeight]] }
    private var composerScript: String {
        let tokens = Metrics.tokens.tokens
        let values: [(String, String?)] = [
            ("--cmux-composer-zoom", tokens["composerZoom"].map { Self.cssNumber($0) }),
            ("--cmux-composer-column", tokens["composerMaxWidth"].map { "min(\(Self.cssNumber($0))px, 100%)" }),
            ("--cmux-composer-pad-block", nil),
            // A look's composer padding (`appearance.metrics.composerPadding`); unset keeps the density's.
            ("--cmux-composer-inset", overrides[.composerPadding].map { "\(Self.cssNumber(Double($0)))px" }),
            ("--cmux-composer-text-size", nil),
            ("--cmux-composer-icon-size", nil),
            ("--cmux-composer-chip-text-size", nil),
            ("--cmux-composer-row-radius-extra", nil),
            ("--cmux-chat-editor-min", tokens["chatEditorMin"].map { "\(Self.cssNumber($0))px" }),
            // A look's one-line composer height (`appearance.metrics.composerMinHeight`); unset keeps the density's.
            ("--cmux-composer-box", overrides[.composerMinHeight].map { "\(Self.cssNumber(Double($0)))px" }),
        ]
        return values.map { name, value in
            "document.documentElement.style.setProperty('\(name)', '\(value ?? "")');"
        }.joined()
    }
    private static func cssNumber(_ value: Double) -> String { String(format: "%g", value) }
    /// `agentPane.zoom`, the focused agent chat's own display scale.
    public var agentPaneZoom: CGFloat = 1 { didSet { if agentPaneZoom != oldValue { chromeTokenEpoch &+= 1 } } }
    /// `ui.animationSpeed`: how fast chrome animates (see `Motion`). A change posts
    /// `Motion.speedDidChange` and tells `motionChanges`, for hosts outside Observation (a video
    /// wallpaper's player).
    public var animationSpeed: MotionSpeed = .fast {
        didSet { guard animationSpeed != oldValue else { return }; chromeTokenEpoch &+= 1; motionChanges.post(.speed) }
    }
    /// `ui.animations.enabled`, the master motion switch: false makes every
    /// animation in the app instant, whatever the category switches say
    /// (``MotionGate``). Posts `Motion.speedDidChange` like the speed.
    public var animationsEnabled = true {
        didSet { guard animationsEnabled != oldValue else { return }; chromeTokenEpoch &+= 1; motionChanges.post(.speed) }
    }
    /// The categories whose `ui.animations.<category>` is false: their
    /// animations are instant (``MotionCategory``). Posts `Motion.speedDidChange`.
    public var disabledAnimationCategories: Set<MotionCategory> = [] {
        didSet { guard disabledAnimationCategories != oldValue else { return }; chromeTokenEpoch &+= 1; motionChanges.post(.speed) }
    }
    /// `appearance.colorTransition.*`: how theme and color changes animate (``ColorTransition``;
    /// read it resolved through `ColorTransition.current`). Web pages take a new value with their
    /// next theme payload.
    public var colorTransition = ColorTransition()
    /// `appearance.inactiveWindowDim`: how much more of the theme color covers a window that is
    /// not key (``WindowMaterialView``); 0, the default, keeps its look. Posts
    /// `WindowMaterialView.inactiveDimDidChange`.
    public var inactiveWindowDim = 0.0 {
        didSet {
            guard inactiveWindowDim != oldValue else { return }
            NotificationCenter.default.post(name: WindowMaterialView.inactiveDimDidChange, object: nil)
        }
    }
    /// `appearance.agentGlow`: the backdrop answers the agents (``BackdropAgentGlow``). Off by
    /// default: it changes the default look. The App's ``agentGlow`` reader starts and stops with it.
    public var agentGlowEnabled = false
    /// `appearance.previousGlass`: web pages draw the glass numbers from before the one glass system
    /// (``WebTheme/glassLevels`` is `previous`). Off by default.
    public var previousGlass = false
    /// What every window's backdrop shows of the agents now; ``BackdropAgentGlow/calm`` while
    /// ``agentGlowEnabled`` is off. Each window backdrop observes it (``BackdropAgentGlowView``).
    public var agentGlow = BackdropAgentGlow.calm
    /// `appearance.wallpaperTint`: where the desktop shows through the window, its tint takes the
    /// desktop picture's hue (``WallpaperTint``), as macOS tints its own windows. Off until the
    /// setting reaches it (``SettingsApplier``).
    public var wallpaperTint = false {
        didSet {
            guard wallpaperTint != oldValue else { return }
            BackdropImageStore.shared.desktop.tintEnabled = wallpaperTint
        }
    }
    /// `appearance.wallpaperLighting`: treats the desktop wallpaper as a light source (glass edges
    /// facing its brightest part catch its color, the composer glows with it, the glass leans toward
    /// its hue). Off by default and until the setting reaches it (``SettingsApplier``).
    public var wallpaperLighting = false {
        didSet {
            guard wallpaperLighting != oldValue else { return }
            BackdropImageStore.shared.light.enabled = wallpaperLighting
            BackdropImageStore.shared.desktop.lightingEnabled = wallpaperLighting
        }
    }
    /// `appearance.liveWallpaperFrameRate`: the most frames per second a live wallpaper draws (15, 30 or
    /// 60; ``BackdropLiveView``). A running wallpaper reads it on its next frame; a held one when it runs again.
    public var liveWallpaperFrameRate = 30
    /// `appearance.agentSignature`: sidebar agent rows and the agent pane's running line draw
    /// each agent's dot glyph (acpmux `session/signature`). Off until the setting reaches it
    /// (``SettingsApplier``); off, no glyph draws and no request goes out. A change repaints, so open
    /// agent pages get it with the theme (`AgentPaneTheme`) and the sidebar rows redraw (`SidebarTunablesWatch`).
    public var agentSignature = false {
        didSet { if agentSignature != oldValue { ThemeScope.app.store.repaintAll() } }
    }
    /// `appearance.backgroundPlacement`: where each picture lies, by picture id; a picture with no
    /// entry is centered and fills (today's look). Every window and pane backdrop observes it
    /// (`WindowMaterialView.observePlacement`).
    public var backgroundPlacements: [String: BackdropPlacement] = [:]
    /// The `ui.animations.{newTab,newWorkspace}` kinds on: new tabs by default
    /// (`AnimationKindsSetting.defaultEnabled`), new workspaces off.
    public var enabledAnimations: Set<MotionKind> = [.newTab]
    /// `ui.paneAnimations`: pane layout changes spring when true (see
    /// `Motion.animatesPaneLayout`); on by default.
    public var paneAnimations = true
    /// Snapshot-first right split (goal instant-splits, prototype): a split to the right opens as a retained picture
    /// that slides in from the screen's right edge on the compositor, to its final place fixed at the key press, while
    /// the live panes mount underneath; the live view takes over once it showed. Off by default (flipping it is Leo's
    /// call): the `CmuxNextSplitSnapshotOpen` user default (`-CmuxNextSplitSnapshotOpen YES` at launch) or
    /// `debug.motion {"kind":"splitSnapshotOpen","on":true}` turns it on.
    public var splitSnapshotOpen = UserDefaults.standard.bool(forKey: "CmuxNextSplitSnapshotOpen")
    /// Sidebar slide page hold: while the sidebar's width animation resizes the content area, each Chromium page
    /// keeps its pre-slide size (top-left on its pane, clipped, its backdrop beside it) and lays out once at landing
    /// instead of relayouting every slide frame. On by default; set `CmuxNextSideSlidePageHold` to `false` or
    /// `debug.motion {"kind":"sideSlidePageHold","on":false}` to disable.
    public var sideSlidePageHold = (UserDefaults.standard.object(forKey: "CmuxNextSideSlidePageHold") as? Bool) ?? true
    /// `home.channelsEnabled`: the sidebar shows the Channels entry after Home (cx-frn2y); off by default.
    public var homeChannelsEnabled = false
    /// `home.chiefBubbleStyle` is `theme`: the Chief chat's bubbles take the theme's colours; false (the
    /// default) keeps iMessage's blue and grey. The Home transcript follows it (`HomeNativeTranscriptView.bubbleStyle`).
    public var homeChiefBubblesThemed = false
    /// `home.bubbleColors.*`: the bubble colours every Home chat starts with, `#RRGGBB` by role (`sent`,
    /// `sentText`, `received`, `receivedText`); empty keeps the bubble style's. A chat's own Chat Colors… go over it.
    public var homeBubbleColors: [String: String] = [:]
    /// `home.chiefPetEnabled`: the floating Chief pet shows; the empty Chief conversation's pet row follows it.
    public var homeChiefPetEnabled = false
    /// Per-metric overrides in points, clamped by `setOverride`.
    public private(set) var overrides: [MetricKey: CGFloat] = [:] {
        didSet { if overrides != oldValue { chromeTokenEpoch &+= 1 }
            // A look's active fill and header divider are paint: a change repaints, as the tab shape does.
            let painted: [MetricKey] = [.toolbarButtonActiveFill, .headerDivider]
            if painted.contains(where: { overrides[$0] != oldValue[$0] }) { ThemeScope.app.store.repaintAll() }
        }
    }
    /// Pane padding, corner radius and border from cmux.json `layout.*`,
    /// clamped by `setPaneChrome`.
    public private(set) var paneChrome = PaneChromeOverrides() { didSet { if paneChrome != oldValue { chromeTokenEpoch &+= 1 } } }
    /// `layout.centerFocusedColumn`.
    public var centerFocusedColumn: CenterFocusedColumn = .never
    /// `tabs.overflow`: crowded tab strips shrink their tabs (default) or scroll sooner.
    public var tabOverflow: TabOverflow = .shrink { didSet { if tabOverflow != oldValue { chromeTokenEpoch &+= 1 } } }
    /// `tabs.shellIconTheme`: shell tabs draw the `>_` glyph (default) or their machine's icon.
    public var tabShellIconTheme: TabShellIconTheme = .default { didSet { if tabShellIconTheme != oldValue { chromeTokenEpoch &+= 1 } } }
    /// `tabs.verticalTabs`: every workspace shows its tabs as a vertical list unless it turned them off.
    public var verticalTabs = false
    /// `tabs.verticalTabsExpandOnHover`: a collapsed vertical tab list widens while the pointer is over it.
    public var verticalTabsExpandOnHover = true
    /// `tabs.hideLoneChatTab`: a chat alone in its pane hides its one tab, so the page takes the tab row (off by default).
    public var hideLoneChatTab = false { didSet { if hideLoneChatTab != oldValue { chromeTokenEpoch &+= 1 } } }
    /// `layout.stripScrollbar`: the column strip's scrollbar.
    public var stripScrollbar: StripScrollbarMode = .system
    /// `sidebar.*`: section look and pinned band caps.
    public var sidebarSections = SidebarSectionsPreferences.defaults {
        didSet { if sidebarSections != oldValue { chromeTokenEpoch &+= 1 }
            // The Wallpaper and Pictorial group palettes need the desktop picture (`DesktopWallpaperWatch.samplesForGroups`).
            let follows = sidebarSections.groupPalette.followsWallpaper
            if follows != oldValue.groupPalette.followsWallpaper { BackdropImageStore.shared.desktop.samplesForGroups = follows }
        }
    }
    /// `experiments.agentBadges` and `experiments.agentBadgesBeam` (Settings > Advanced > Experiments): count pills on
    /// tabs, a status pill (and, `beam`, a running edge light) on sidebar rows; off is the shipped tabs and rows.
    public var agentBadges: AgentBadgesExperiment = .off { didSet { if agentBadges != oldValue { chromeTokenEpoch &+= 1 } } }
    /// `experiments.terminalAgentMark` (Settings > Advanced > Experiments, off by default): an agent running in a terminal
    /// tab draws its mark on a soft rounded square of its tint, so it is told from a GUI agent chat's bare mark.
    public var terminalAgentMarks = false { didSet { if terminalAgentMarks != oldValue { chromeTokenEpoch &+= 1 } } }
    /// The desktop picture's color (and its bands) while the Wallpaper or Pictorial group palette is chosen; nil under
    /// any other palette or until the first sample lands. Observed, so the sidebar's groups repaint when the picture changes.
    public var groupWallpaperTint: WallpaperTint?
    /// `sidebar.hoverCards.enabled`: off, no hover card opens on hover (sidebar rows, tabs, and a
    /// user's custom card). A change posts `hoverCardsDidChange` so a shown card goes at once.
    public var hoverCardsEnabled = true {
        didSet {
            guard hoverCardsEnabled != oldValue else { return }
            NotificationCenter.default.post(name: Self.hoverCardsDidChange, object: nil)
        }
    }
    /// `developerTools.appPages`: cmux's own pages (an agent chat, Home, Markdown, Settings) offer
    /// Inspect Element and open developer tools. On by default; browser tabs keep theirs either way.
    public var pageDeveloperTools = true
    /// `ui.calm` (``CalmMode``): Reduce Motion behavior, no hover cards and no hover fills, and
    /// with `still` no animation at all. A change posts the motion, Reduce Motion and hover-card
    /// notifications, so cached motion values re-read and a shown card goes at once.
    public var calmMode: CalmMode = .off {
        didSet {
            guard calmMode != oldValue else { return }; chromeTokenEpoch &+= 1
            motionChanges.post(.speed)
            motionChanges.post(.reduceMotion)
            NotificationCenter.default.post(name: Self.hoverCardsDidChange, object: nil)
            ThemeScope.app.store.repaintAll()
        }
    }
    /// Hover cards open on hover: `sidebar.hoverCards.enabled` and not calm mode.
    public var showsHoverCards: Bool { hoverCardsEnabled && calmMode.showsHoverEffects }
    /// The pointer paints a hover fill on tabs, sidebar rows and chrome buttons (off in calm mode).
    public var showsHoverFills: Bool { calmMode.showsHoverEffects }
    /// `sidebar.hoverCards.delay`: pointer rest before any hover card opens (rows, rail, tabs, the
    /// Update Ready card, Home link chips). Defaults to `HoverCardTiming.showDelay`, Chrome's 1300 ms.
    public var hoverCardDelay: Duration = HoverCardTiming.showDelay
    /// `sidebar.hoverCards.layout`, `.sections.*` and `.maxRows`: what a workspace card shows (u3320).
    public var workspaceHoverCard = WorkspaceHoverCardOptions()
    /// `sidebar.hoverCards.groups.*`: whether group headers and tab group chips open a card, after
    /// how long, and what it shows (Lawrence 2026-10-20).
    public var groupHoverCard = GroupHoverCardOptions()
    /// `layout.closeFocus`: who gets focus when the focused pane closes.
    public var closeFocus: CloseFocusPolicy = .mostRecent
    /// `layout.defaultColumnWidth`: new column width, a viewport fraction.
    public var defaultColumnWidth: Double = 2.0 / 3.0
    /// `layout.newColumnWidth`: how a new column's width is chosen.
    public var newColumnWidth: NewColumnWidthMode = .fixed
    /// `layout.splitSizing`: what a split does to its column.
    public var splitSizing: SplitSizing = .even
    /// `layout.dockColumnEdge`, `layout.dockColumnMode`.
    public var dockColumnEdge: DockDefaultEdge = .nearest
    public var dockColumnMode: DockDefaultMode = .docked
    /// `layout.frameOrientation`: column-major (side docks full height) or
    /// row-major (top and bottom docks full width), plans/cmux-next/layout-model.md.
    public var frameOrientation: FrameOrientation = .columnMajor
    /// `layout.rows`: off hides every row entry point and fits existing
    /// rows into their column (plans/cmux-next/rows.md O1 to O3).
    public var layoutRows = true
    /// `layout.focusFollowsMouse`: hovering or scrolling an unfocused pane focuses it (default off).
    public var focusFollowsMouse = false
    /// `layout.fadeInactivePanes`: panes without the focus fade under the pane fill and fade back
    /// when they take it (default off).
    public var fadeInactivePanes = false
    /// `layout.scrollAreas`: a split that cannot fit scrolls instead of squashing its panes
    /// (plans/cmux-next/scroll-areas-DESIGN.md). Off by default.
    public var layoutScrollAreas = false
    /// `layout.scrollModifier`: Command + scroll moves the layout and a plain scroll goes to the
    /// pane under the pointer (`command`, default), or the rule before it (`none`).
    public var layoutScrollModifier: LayoutScrollModifier = .command
    /// `layout.pagesHandleCommandScroll`: a web page that cancels Command + wheel (Figma,
    /// Excalidraw zoom) keeps a Command scroll that starts over it; on by default.
    public var pagesHandleCommandScroll = true
    /// `layout.minimumPaneWidth`, `layout.minimumPaneHeight`: the smallest
    /// content area a pane keeps below its chrome, in points.
    public var minimumPaneContentSize = CGSize(width: 200, height: 64)
    /// `focusRing.*`: the focused pane's ring or glow.
    public var focusRing = FocusRingSettings()
    /// Theme Flourishes: the accent glow, tab close colors, sidebar header and pane art.
    public var flourishes = ThemeFlourishes.none { didSet { if flourishes != oldValue { chromeTokenEpoch &+= 1 } } }
    /// `sidebar.border` and `sidebar.borderWidth`.
    public var sidebarBorder = SidebarBorder()
    /// `notifications.attention.*`: the unread pane's attention ring.
    public var attention = AttentionSettings() { didSet { if attention != oldValue { chromeTokenEpoch &+= 1 } } }
    /// `appearance.statusIndicator.*`: loading and status indicators on
    /// sidebar rows, tabs, sections and pane headers.
    public var statusIndicator = StatusIndicatorSettings()
    /// cmux's terminal font override (`terminal.fontFamily` in cmux.json),
    /// so chrome that imitates the terminal (the braille status indicator)
    /// draws in it. Nil (no override) uses the system monospaced font there;
    /// pages use `effectiveTerminalFontFamily`, which also reads the Ghostty config.
    public var terminalFontFamily: String? {
        didSet { repaintIfTerminalFaceChanged(from: oldValue ?? terminalConfigFontFamily) }
    }
    /// The Ghostty config files' own `font-family` (`GhosttyConfigFontFamily`), the terminal's
    /// face when cmux.json sets none.
    public var terminalConfigFontFamily: String? {
        didSet { repaintIfTerminalFaceChanged(from: terminalFontFamily ?? oldValue) }
    }
    /// The full Ghostty `font-family` fallback chain, in config precedence order.
    public var terminalConfigFontFamilies: [String] = [] {
        didSet { if terminalConfigFontFamilies != oldValue { ThemeScope.app.store.repaintAll() } }
    }
    /// The active theme file's `slots` (slot id to variant id), as the daemon resolved them
    /// (`theme.slots.resolve`). Pages get them with the theme as is (``WebTheme/slots``).
    public var themeSlots: [String: String] = [:] {
        didSet { if themeSlots != oldValue { ThemeScope.app.store.repaintAll() } }
    }
    /// The family the terminal draws in: cmux.json's, else the Ghostty config's; nil when
    /// neither names one (Ghostty's built-in face). Pages that show code follow it (`WebTheme`).
    public var effectiveTerminalFontFamily: String? { terminalFontFamily ?? terminalConfigFontFamily }
    /// The size in points the terminals draw at (the loaded config's `font-size`, `terminal.fontSize`
    /// over the Ghostty config's), as last loaded (`GhosttyConfigFontFamily.recordLoad`); nil before.
    /// The iPhone gets it (`ThemePhone`); nothing here repaints on it.
    public var terminalFontSize: Double?
    /// Pages that show code draw in the terminal's face (`WebTheme.Terminal`): a change of it
    /// repaints, so every page resends its theme.
    private func repaintIfTerminalFaceChanged(from before: String?) {
        if effectiveTerminalFontFamily != before { ThemeScope.app.store.repaintAll() }
    }
    /// `status.*`: inferred command busy and run notifications.
    public var statusBehavior = StatusBehaviorSettings()
    /// `appearance.borders`: default, or none (no border, hairline or
    /// separator anywhere; `Borders`).
    public var borders: BorderMode = .default { didSet { if borders != oldValue { chromeTokenEpoch &+= 1 } } }
    /// `sidebar.drawnMenus`: the sidebar's right-click and more-button menus open as ``GlassMenu``s, which
    /// the menu look styles; off keeps the system menu. Read as a menu opens.
    public var sidebarDrawnMenus = false
    /// `appearance.liquidGlass`: whether web pages draw their glass. Off (the default, Lawrence
    /// 2026-11-19), every web glass surface is solid with a hairline rim (``WebTheme/glass`` is `off`).
    public var liquidGlass = false
    /// `appearance.fontSmoothing`: what web pages draw with now (``WebTheme``). Chrome text cmux draws
    /// itself follows it too (``ProcessFontSmoothing/chrome``); stock AppKit text keeps the launch's
    /// value (``ProcessFontSmoothing/current``).
    public var fontSmoothing: FontSmoothing = .auto
    /// `appearance.appFont`: the family cmux's interface draws in, nil for the system font. Every web
    /// page takes it as its `--font-ui` live (``WebTheme/appFontStack(_:)``); native chrome text made
    /// through ``Typography/system(_:size:weight:)`` takes it too while the `experiments.appFontChrome`
    /// switch is on (``CheckedFont``), as each view makes its font again.
    public var appFont: String? { didSet { if appFont != oldValue { chromeTokenEpoch &+= 1 } } }
    /// `experiments.*` (Settings > Experimental > Experiments, schemas/settings/source/experiments.json):
    /// each boolean key by its name (`menuStyleV2`), only the ones turned on. ``WebTheme`` sends it to
    /// every cmux page (`window.cmuxExperimentSettings`; webviews/src/experiments/hostSettings.ts maps
    /// a name to its experiment's arm); native code reads ``experiment(_:)``. A change repaints, so
    /// every page gets its theme, and with it the switches, again.
    public var experiments: [String: Bool] = [:] {
        didSet {
            guard experiments != oldValue else { return }
            chromeTokenEpoch &+= 1
            // cmux Remote's prompts read the theme the app leaves for them only while Themed Floating Prompts is on.
            if experiments["themedPrompts"] != oldValue["themedPrompts"] {
                PromptThemeFile.publish(ThemeScope.app.store.tokens, enabled: themedPrompts)
            }
            ThemeScope.app.store.repaintAll()
        }
    }

    /// Whether the `experiments.<name>` switch is on (`DesignSettings.shared.experiment("menuStyleV2")`).
    public func experiment(_ name: String) -> Bool { experiments[name] == true }
    /// `experiments.themedPrompts` (Settings > Experiments > Themed Floating Prompts, off by default: Leo's UI merge
    /// hold, 2026-11-24): prompts that float over every app draw the ``SurfaceRole/prompt`` look
    /// (``CmuxDialogView/overApps``), and cmux Remote's wear the app's theme (``PromptThemeFile``). Off keeps the
    /// system-glass prompts as they were. A test turns it on for its own task only (``themedPromptsOverride``).
    public var themedPrompts: Bool { Self.themedPromptsOverride ?? experiment("themedPrompts") }
    /// A test's answer for ``themedPrompts`` in its own task, so tests in parallel never see each other's switch.
    @TaskLocal public static var themedPromptsOverride: Bool?
    /// `appearance.sidebarSurface`: the sidebar on the main pane's surface,
    /// or shaded apart from it.
    public var sidebarSurface: SidebarSurface = .same
    /// `appearance.chromeStyle`: the window look whose defaults the finer
    /// keys refine (`ChromeStyle`).
    public var chromeStyle: ChromeStyle = .default { didSet { if chromeStyle != oldValue { chromeTokenEpoch &+= 1 } } }
    /// `appearance.toolbarButtonStyle`: how a pane's top right buttons and the tab bar's + draw (`ToolbarButtonStyle`).
    public var toolbarButtonStyle: ToolbarButtonStyle = .standard { didSet { if toolbarButtonStyle != oldValue { chromeTokenEpoch &+= 1 } } }
    /// `appearance.titleAreaContrast`: how strongly the chrome around the content (the titlebar, the tab
    /// row and the sidebar) is shaded, as a share of the theme's shade
    /// (``Metrics/mainPaneChromeShade(isDark:)``). 1, the default, is the shade as it was; lower is softer.
    /// The shade follows through `WindowRootView.observeMainPane`; a change repaints the themed views too, so a
    /// selected folder tab takes the selection fill where the softer shade no longer sets it apart
    /// (``Palette/folderTabFill``).
    public var titleAreaContrast: CGFloat = 1 {
        didSet { if titleAreaContrast != oldValue { ThemeScope.app.store.repaintAll() } }
    }
    /// `appearance.titleAreaTone`: one colour (the default) or a subtle tone (``TitleAreaTone``,
    /// ``Metrics/titleAreaShadeScale``); a change repaints, as the contrast does.
    public var titleAreaTone: TitleAreaTone = .oneColor {
        didSet { if titleAreaTone != oldValue { ThemeScope.app.store.repaintAll() } }
    }
    /// `appearance.menu.*` and `appearance.popover.*` (``MenuLook``): the menu and popover look a theme file
    /// sets; ``MenuLook/standard`` (every key unset) is today's. The App's menus read it at each open, and
    /// pages get it through ``WebTheme`` (``WebTheme/pushInputs`` carries it, so a save repaints every page).
    public var menuLook = MenuLook.standard
    /// `appearance.cornerFlush`: how the selected tab meets the content card (``CornerFlush``); nil while the key is
    /// unset, so the default (`flush`, no goo) draws only over the stock chrome (``CornerFlush/current``). A Debug
    /// Settings pick of `chrome.cornerFlush` still overrides it. A change repaints, as the tone does.
    public var cornerFlush: CornerFlush? {
        didSet { if cornerFlush != oldValue { chromeTokenEpoch &+= 1; ThemeScope.app.store.repaintAll() } }
    }
    /// `appearance.tabShape`: how blocky the tabs of every tab bar and the sidebar's rows are (``TabShape``): block (the
    /// default) or rounded; a change repaints, as the tone does. The gooey look is `appearance.cornerFlush` flush-goo.
    public var tabShape: TabShape = .block {
        didSet { if tabShape != oldValue { chromeTokenEpoch &+= 1; ThemeScope.app.store.repaintAll() } }
    }
    /// `appearance.homeCardStyle`: how the cards on Home and the New Tab page draw (``HomeCardStyle``). The cards are
    /// web: open pages follow through the pane's theme push, which observes this property (`AgentPaneView.observeMotion`).
    public var homeCardStyle: HomeCardStyle = .standard
    /// `appearance.gooeyTabs`: off (the default), subtle or full goo (``GooeyTabs``). Under subtle and full the corner
    /// resolves to flush-goo (``CornerFlush/current``) and the tone to Subtle Tone (``effectiveTitleAreaTone``)
    /// without writing either setting. A change repaints, as the corner does.
    public var gooeyTabs: GooeyTabs = .off {
        didSet { if gooeyTabs != oldValue { chromeTokenEpoch &+= 1; ThemeScope.app.store.repaintAll() } }
    }
    /// The title area's tone in effect: Subtle Tone under gooey tabs (subtle or full), else `titleAreaTone`.
    public var effectiveTitleAreaTone: TitleAreaTone { gooeyTabs.isOn ? .subtleTone : titleAreaTone }
    /// `appearance.focusIndicator`: what marks the focused pane.
    public var focusIndicator: FocusIndicator = .tabs { didSet { if focusIndicator != oldValue { chromeTokenEpoch &+= 1 } } }
    /// `focus.inactiveTabStyle`: how an unfocused pane's tabs draw subtler
    /// when `focusIndicator` marks tabs.
    public var inactiveTabStyle: InactiveTabStyle = .fade { didSet { if inactiveTabStyle != oldValue { chromeTokenEpoch &+= 1 } } }
    /// The Ghostty config's `unfocused-split-opacity` and
    /// `unfocused-split-fill`; no dim unless the config sets one.
    public var unfocusedPaneDim = UnfocusedPaneDim()

    /// `focusIndicator` unless Debug Settings overrides it.
    public var effectiveFocusIndicator: FocusIndicator { FocusIndicatorTunables.indicator.override ?? focusIndicator }
    /// `inactiveTabStyle` unless Debug Settings overrides it.
    public var effectiveInactiveTabStyle: InactiveTabStyle { FocusIndicatorTunables.inactiveTabStyle.override ?? inactiveTabStyle }
    /// `window.titlebar`: minimal (no titlebar strip) or standard.
    public var titlebar: TitlebarStyle = .minimal { didSet { if titlebar != oldValue { chromeTokenEpoch &+= 1 } } }
    /// `window.titlebarButtons`.
    public var titlebarButtons: TitlebarButtonsMode = .hover { didSet { if titlebarButtons != oldValue { chromeTokenEpoch &+= 1 } } }
    /// `tabs.plusButton`.
    public var plusButton: PlusButtonMode = .hover { didSet { if plusButton != oldValue { chromeTokenEpoch &+= 1 } } }
    /// `sidebar.side` (R109).
    public var sidebarSide: SidebarSide = .left
    /// `sidebar.spacesPosition` (R109).
    public var spacesPosition: SpacesPosition = .bottom
    /// `sidebar.spacesVisibility` (cx-5k3r).
    public var spacesVisibility: SpacesVisibilityMode = .hover
    /// `tabs.barPosition` (R109).
    public var tabBarPosition: TabBarPosition = .top { didSet { if tabBarPosition != oldValue { chromeTokenEpoch &+= 1 } } }
    /// `tabs.barOrder` (R109).
    public var tabBarOrder: TabBarOrder = .aboveToolbar { didSet { if tabBarOrder != oldValue { chromeTokenEpoch &+= 1 } } }
    /// `browser.toolbarPosition`: the omnibar row above or below the page.
    public var browserToolbarPosition: ToolbarPosition = .top { didSet { if browserToolbarPosition != oldValue { chromeTokenEpoch &+= 1 } } }
    public var browserAddressBarLayout: OmnibarPlacement = .separate { didSet { if browserAddressBarLayout != oldValue { chromeTokenEpoch &+= 1 } } } // `browser.addressBarLayout`: the address field in that row, or in the tab row
    public var browserShowsLoadingBar = false // `browser.showLoadingBar`: the progress line under a loading page's toolbar. Off by default.
    /// `appearance.paneBackgrounds`: one background for the window or a copy per pane.
    public var paneBackgrounds: PaneBackgroundMode = .shared { didSet { if paneBackgrounds != oldValue { chromeTokenEpoch &+= 1 } } }

    public init() {}

    public func setOverride(_ key: MetricKey, _ value: CGFloat?) {
        guard let value else {
            overrides[key] = nil
            return
        }
        let range = Self.allowedRange(key)
        overrides[key] = min(max(value, range.lowerBound), range.upperBound)
    }

    public func setPaneChrome(_ value: PaneChromeOverrides) {
        let clamped = value.clamped
        if paneChrome != clamped { paneChrome = clamped }
    }

    public static func allowedRange(_ key: MetricKey) -> ClosedRange<CGFloat> {
        switch key {
        case .sidebarWidth: 160...420
        case .sidebarRowHeight: 20...48
        case .spaceButtonSpacing: 18...48
        case .tabStripHeight: 22...44
        case .tabMaxWidth: 120...320
        case .tabMinActiveWidth: 32...200
        case .tabMinInactiveWidth: 16...120
        case .tabPinnedWidth: 24...120
        case .paletteRowHeight: 26...48
        case .columnGap: 0...24
        case .dividerThickness: 0...6
        case .dividerHitWidth: 1...24
        case .panelCornerRadius: 0...20
        case .chromeFontSize: 10...20
        case .tabFontSize: 10...18
        case .titlebarHeight: 24...56
        case .sidebarRowInset, .sidebarRowPadding: 0...24
        case .sidebarRowGap: 0...12
        case .sidebarRowHeightWithSubtitle: 28...96
        case .toolbarButtonActiveFill: 0...0.4
        case .headerDivider: 0...1
        case .toolbarButtonSize: 16...40
        case .toolbarButtonGap: 0...16
        case .toolbarButtonCornerRadius: 0...20
        case .spacingScale: 0.5...2
        case .composerPadding: 0...24
        case .composerMinHeight: 32...160
        }
    }

    /// Clamps the app-wide interface scale to the supported range.
    public static func clampedUIScale(_ value: CGFloat) -> CGFloat {
        min(max(value, 0.25), 5)
    }

    public static func clampedInterfaceScale(_ value: CGFloat) -> CGFloat {
        min(max(value, 0.9), 1.25)
    }
}
