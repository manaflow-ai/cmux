#if os(iOS)
import SwiftUI

/// The symbols a toast leads with (T64, Aziz 2026-12-07: "the symbol next to the top toast
/// notification is better off being a triangle /!\ as it's simpler and more familiar").
///
/// Every toast that says something went wrong or can't be done leads with ``warning``: the
/// app's top toast (``CmuxMobileToast``), the connection banner's failures, a page's notice
/// (``PageNotice``) and the workspace's own toast. A toast that names a state the person can
/// read at a glance keeps that state's own symbol (`wifi.slash` with no network, the moon for a
/// Mac asleep, `stop.circle` for a shell that ended), and a success or a pointer to a next step
/// keeps its own (`checkmark`, `desktopcomputer`).
public enum ToastSymbol {
    /// The warning triangle, outline: the app's other toast symbols are outline glyphs in the
    /// label color, and its list errors ("Couldn't load chats") already use this one.
    public static let warning = "exclamationmark.triangle"
    /// Something the person asked for was done ("Moved “zsh” to “cmux”.").
    public static let done = "checkmark"
    /// A plain fact, nothing went wrong ("The splits are already equal.").
    public static let info = "info.circle"

    /// What VoiceOver reads for ``warning``, instead of the symbol's name.
    public static var warningLabel: String {
        String(localized: "toast.warning", defaultValue: "Warning", bundle: .module)
    }
}

/// A toast's leading symbol. The warning triangle reads "Warning" to VoiceOver (a toast that
/// combines its children reads "Warning, “server” was closed on Mac Studio"), never the symbol's
/// name; any other symbol keeps the system's own label.
public struct ToastSymbolImage: View {
    let name: String

    public init(_ name: String) {
        self.name = name
    }

    public var body: some View {
        if name == ToastSymbol.warning {
            Image(systemName: name).accessibilityLabel(Text(ToastSymbol.warningLabel))
        } else {
            Image(systemName: name)
        }
    }
}
#endif
