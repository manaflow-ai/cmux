/// A workspace surface kind, identified by its frozen wire/persistence string.
///
/// The ``rawValue`` strings are the wire/persistence identifiers carried on a
/// bonsplit tab's `kind` and serialized into session snapshots, so they are
/// frozen. Formerly `Workspace.SurfaceKind` (a case-less namespace enum), then
/// a case-less static-constant struct; modeled here as an instantiable value
/// type whose static members are named ``SurfaceKind`` values. Call sites that
/// need the persisted string read ``rawValue``; the string values are unchanged.
public struct SurfaceKind: RawRepresentable, Hashable, Sendable {
    /// The frozen wire/persistence identifier for this surface kind.
    public let rawValue: String

    /// Creates a surface kind from its frozen wire/persistence identifier.
    public init(rawValue: String) {
        self.rawValue = rawValue
    }

    /// A Ghostty terminal surface.
    public static let terminal = SurfaceKind(rawValue: "terminal")
    /// A browser pane.
    public static let browser = SurfaceKind(rawValue: "browser")
    /// A markdown preview pane.
    public static let markdown = SurfaceKind(rawValue: "markdown")
    /// A file (Quick Look style) preview pane.
    public static let filePreview = SurfaceKind(rawValue: "filePreview")
    /// A right-sidebar tool pane hosted as a surface.
    public static let rightSidebarTool = SurfaceKind(rawValue: "rightSidebarTool")
    /// A custom sidebar hosted as a Bonsplit pane.
    public static let customSidebar = SurfaceKind(rawValue: "customSidebar")
    /// A native Apple Simulator pane.
    public static let simulator = SurfaceKind(rawValue: "simulator")
    /// An Android Emulator pane.
    public static let androidEmulator = SurfaceKind(rawValue: "androidEmulator")
    /// An agent-session pane.
    public static let agentSession = SurfaceKind(rawValue: "agentSession")
    /// A project pane.
    public static let project = SurfaceKind(rawValue: "project")
    /// A browser pane owned by a sidebar extension.
    public static let extensionBrowser = SurfaceKind(rawValue: "extensionBrowser")
    /// A workspace todo pane.
    public static let todo = SurfaceKind(rawValue: "todo")
    /// A CodeRouter guide pane.
    public static let coderouterGuide = SurfaceKind(rawValue: "coderouterGuide")
    /// A notifications pane.
    public static let notifications = SurfaceKind(rawValue: "notifications")
    /// A transient Cloud VM loading pane.
    public static let cloudVMLoading = SurfaceKind(rawValue: "cloudVMLoading")
    /// A transient iPhone pairing pane.
    public static let mobilePairing = SurfaceKind(rawValue: "mobilePairing")
    /// A transient Stack account sign-in pane.
    public static let accountSignIn = SurfaceKind(rawValue: "accountSignIn")
    /// A transient Cloud VPN setup pane.
    public static let cloudVPNSetup = SurfaceKind(rawValue: "cloudVPNSetup")
    /// A Chief conversation pane.
    public static let chief = SurfaceKind(rawValue: "chief")
}
