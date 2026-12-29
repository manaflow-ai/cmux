public import AppKit
public import CmuxNextActions
public import CmuxNextDesign
import Foundation

/// The dynamic sources the palette can use. Every source is optional; a nil
/// source removes its provider and nested page.
public struct PaletteSources {
    public var workspaces: (any PaletteWorkspaceSource)?
    public var tabs: (any PaletteTabSource)?
    /// The groups, panes and tabs Go to Workspace (Cmd-P) also searches.
    public var navigation: (any PaletteNavigationSource)?
    public var openIn: (any PaletteOpenInSource)?
    /// Opens a path or web address typed into Cmd-P or Cmd-Shift-P, or asks
    /// an agent about it (`GoToPaletteRows`). Nil: no such rows.
    public var goTo: (any PaletteGoToSource)?
    public var settings: (any PaletteSettingsSource)?
    public var recentDirectories: (any PaletteRecentDirectorySource)?
    /// Lists objects for target arguments (tab groups, windows, ...).
    public var targets: (any PaletteTargetSource)?
    /// Makes a new target of a kind from the typed name when an argument page lists none
    /// matching it (Create Browser Profile “austin”). A kind with no creator offers no such row.
    public var targetCreators: [ActionTargetKind: PaletteTargetCreator] = [:]
    /// Extra root providers (custom `cmux.json` actions, extensions).
    public var extraProviders: [any PaletteProvider]
    /// The objects the user acts on, captured when the palette opens (the
    /// focused tab, its group, pane, screen, workspace and window). An
    /// action that asks for input runs on these, not on whatever has focus
    /// once the palette closes.
    public var context: (@MainActor () -> [ActionTargetRef])?
    /// Live preview of an enumeration argument page (theme pickers): called
    /// with the highlighted option's value as the selection or hover moves,
    /// and with nil when the page is left without choosing. Choosing runs the
    /// action, which commits; no nil follows it.
    public var argumentPreview: PaletteArgumentPreview?
    /// Highlighted navigation target (open workspace or tab, nil on leave/other rows) for dwell-gated prewarm.
    public var onHighlightTarget: (@MainActor (ActionTargetRef?, NSWindow?) -> Void)?
    /// Colors for a suggested argument value (a theme's swatch strip, R98),
    /// drawn in its row's icon place; empty draws the action's symbol.
    public var argumentSwatches: PaletteArgumentSwatches?
    /// Actions the palette serves as a nested page of the App's making
    /// (history pages): choosing the action pushes the page in place.
    public var actionPages: [ActionID: @MainActor () -> PalettePageSpec?] = [:]
    /// Scopes beyond the built-in ones (browser history, app scopes): each
    /// joins the scope graph and makes its page on entry.
    public var scopes: [PaletteScopeContribution] = []
    /// The App's pages whose rows join Search (scope `search`, the sidebar's
    /// Search button): browser history, agent chats. Each page's rows keep
    /// their own section, or take the contribution's.
    public var searchContributions: [PaletteSearchContribution] = []
    /// Prefixes the user assigned (cmux.json `palette.scopes.<id>.prefix`):
    /// a character, or nil to turn a scope's prefix off. Read on every open.
    public var scopePrefixes: (@MainActor () -> [PaletteScopeID: String?])?
    /// The user's aliases and pins (cmux.json `palette.aliases`, `palette.pins`). Read on every open.
    public var rankSettings: (@MainActor () -> PaletteRankSettings)?
    /// The palette experiments the person turned on (`experiments.paletteV2`, `experiments.palettePreview`). Read on every open.
    public var experiments: (@MainActor () -> PaletteExperiments)?

    public init(
        workspaces: (any PaletteWorkspaceSource)? = nil,
        tabs: (any PaletteTabSource)? = nil,
        navigation: (any PaletteNavigationSource)? = nil,
        openIn: (any PaletteOpenInSource)? = nil,
        settings: (any PaletteSettingsSource)? = nil,
        recentDirectories: (any PaletteRecentDirectorySource)? = nil,
        targets: (any PaletteTargetSource)? = nil,
        extraProviders: [any PaletteProvider] = [],
        context: (@MainActor () -> [ActionTargetRef])? = nil,
        argumentPreview: PaletteArgumentPreview? = nil
    ) {
        self.workspaces = workspaces
        self.tabs = tabs
        self.navigation = navigation
        self.openIn = openIn
        self.settings = settings
        self.recentDirectories = recentDirectories
        self.targets = targets
        self.extraProviders = extraProviders
        self.context = context
        self.argumentPreview = argumentPreview
    }
}

/// A scope from the App or an app: its catalog entry and its page.
public struct PaletteScopeContribution {
    public var descriptor: PaletteScopeDescriptor
    /// The page, given the row a drill came from.
    public var page: @MainActor (PaletteItem?) -> PalettePageSpec?

    public init(descriptor: PaletteScopeDescriptor, page: @escaping @MainActor (PaletteItem?) -> PalettePageSpec?) {
        self.descriptor = descriptor
        self.page = page
    }
}

/// `(action, argument name, highlighted value or nil to revert, target)`.
public typealias PaletteArgumentPreview = @MainActor (ActionID, String, String?, ActionTargetRef?) -> Void

/// `(suggestion source, value)` to the colors drawn for that value.
public typealias PaletteArgumentSwatches = @MainActor (String, String) -> [ThemeRGB]

// MARK: - Providers over the sources

/// Shortens a home-relative path to `~/…`.
nonisolated func abbreviatePath(_ path: String) -> String {
    let home = NSHomeDirectory()
    if path == home { return "~" }
    if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
    return path
}
