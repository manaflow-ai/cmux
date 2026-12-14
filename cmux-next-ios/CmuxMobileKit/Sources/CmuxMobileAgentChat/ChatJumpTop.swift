#if os(iOS)
import CmuxMobileModel
import Foundation

/// Which way Jump to top reaches the chat's first turn (`devswitch.chat.jumpTop`).
///
/// `pages` is how it has always gone: the list scrolls to its first row and goes on through each
/// older page. `swap` reads the chat's first page ahead and keeps it, and the jump is one bounded
/// motion onto it. Only developer builds have the switch (release builds remove every stored
/// switch at launch) and only cmux INTERNAL has the Settings > Internal choice, so every other
/// build is always on `pages`. A bench's launch environment says it with `CMUX_MOBILE_CHAT_JUMPTOP`.
enum ChatJumpTop {
    static let switchName = "chat.jumpTop"

    /// `pages`: through each older page. The rest read the first page ahead and put the list on it in
    /// one short motion; they differ in the motion. `swap`: the rows left travel one screen down as the
    /// first page arrives from one screen up. `fade`: the rows left dissolve where they are as the page
    /// settles in from a third of a screen above. `cut`: a cut onto the first page, which settles in
    /// from a fifth of a screen above.
    enum Route: String {
        case pages, swap, fade, cut
    }

    /// The route a test runs its chat on (nil: the build's own). The default is `pages`, so a test
    /// of a chosen route says which, for its own task only: tests beside it keep theirs. A chat
    /// screen takes its route once when it opens (`ChatTranscriptList.jumpRoute`), so one made
    /// inside the test's task keeps it in the callbacks UIKit makes outside any task.
    @TaskLocal static var routeInThisTest: Route?

    static var route: Route {
        if let routeInThisTest { return routeInThisTest }
        #if DEBUG
        if let asked = ProcessInfo.processInfo.environment["CMUX_MOBILE_CHAT_JUMPTOP"] { return Route(rawValue: asked) ?? .pages }
        #endif
        // A developer switch, where a build has one, wins; else cmux INTERNAL's choice in Settings > Internal.
        if let set = UserDefaults.standard.string(forKey: DevSwitches.key(switchName)) { return Route(rawValue: set) ?? .pages }
        return InternalSettings.chatJumpTop().flatMap(Route.init(rawValue:)) ?? .pages
    }

    static var swaps: Bool { route != .pages }
}
#endif
