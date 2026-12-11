public import AppKit
import CmuxNextDesign

extension TerminalHostView {
    /// The width a surface gets in a host `hostWidth` points wide (less the scroller's strip), for working out a
    /// terminal's grid before its host exists. The strip is the host's own (``TerminalScroller/reservedWidth``): the
    /// terminal's scroller is pinned to ``SystemScrollers/nativeStyle`` whatever the system's "Show scroll bars"
    /// setting, so a Mac set to legacy scrollers (a mini with no trackpad) reserves nothing either.
    public static func surfaceWidth(hostWidth: CGFloat) -> CGFloat {
        max(0, hostWidth - TerminalScroller.reservedWidth(for: SystemScrollers.nativeStyle))
    }
}
