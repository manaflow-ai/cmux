#if os(iOS)
import SwiftUI

/// What the tabs screen leaves alone while nobody sees it.
enum TabsKitRest {
    /// `devswitch.tabs.overviewRest` at `frozen` (read once a launch; a DEBUG launch forces it with
    /// `CMUX_MOBILE_REST_FIX=overview` or `all`): the grid of cards, while it is hidden under the
    /// page, is the view it made last. `DormantGate` already holds back the parent's updates, but
    /// the grid reads the tabs itself, so each change of any tab (a title a program sets, an
    /// agent starting or stopping) re-ran the hidden grid and every card in it under the page on
    /// screen (a chat at rest on a real phone, 2026-12-11: `TabOverview.body` in the holds).
    static let freezesOverview: Bool = {
        #if DEBUG
        let forced = (ProcessInfo.processInfo.environment["CMUX_MOBILE_REST_FIX"] ?? "").split(separator: ",")
        if forced.contains("overview") || forced.contains("all") { return true }
        #endif
        return UserDefaults.standard.string(forKey: "devswitch.tabs.overviewRest") == "frozen"
    }()
}

/// A view that, while `frozen`, is the view it made last: its body then reads nothing, so no
/// change of what `content` read re-runs it. The first body after `frozen` ends makes it anew.
struct RestFreeze<Content: View>: View {
    let frozen: Bool
    let content: () -> Content
    @State private var kept = Kept()

    init(frozen: Bool, content: @escaping () -> Content) {
        self.frozen = frozen
        self.content = content
    }

    /// Plain storage: writing it invalidates nothing.
    final class Kept {
        var value: Content?
    }

    var body: Content {
        if frozen, let last = kept.value { return last }
        let made = content()
        kept.value = made
        return made
    }
}
#endif
