#if os(iOS)
import Observation

/// The workspace on screen's way to open its command palette, for controls drawn by other modules
/// (the agent composer's ⌘ button under the Thumb palette style). A shared object rather than an
/// environment value: a tab's page can be hosted apart from the workspace's view tree.
@MainActor @Observable
public final class CommandPaletteEntry {
    public static let shared = CommandPaletteEntry()

    /// Opens the palette of the workspace on screen; nil when no workspace offers a button.
    public private(set) var open: (@MainActor () -> Void)?
    @ObservationIgnored private var owner: ObjectIdentifier?

    /// `owner`'s workspace is on screen: controls that open the palette call `open`.
    public func offer(_ owner: AnyObject, open: @escaping @MainActor () -> Void) {
        self.owner = ObjectIdentifier(owner)
        self.open = open
    }

    /// `owner` left the screen (or stopped offering the button): only its own offer is taken back.
    public func withdraw(_ owner: AnyObject) {
        guard self.owner == ObjectIdentifier(owner) else { return }
        self.owner = nil
        open = nil
    }
}
#endif
