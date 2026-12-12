#if canImport(SwiftUI)
public import SwiftUI

public extension View {
    /// The app's pull to refresh on a SwiftUI list or scroll view: SwiftUI's `.refreshable` paced by
    /// ``RefreshPacer``, so a reload that answers at once still shows its refresh for
    /// ``RefreshPacer/minimumVisible``, and a pull while one runs starts no second reload. Use it in
    /// place of `.refreshable` everywhere in the app.
    ///
    /// No haptic of its own: the `UIRefreshControl` under SwiftUI's `.refreshable` plays the system's
    /// arm haptic as the pull crosses its distance (a second one here would play two).
    func cmuxRefreshable(_ action: @escaping @MainActor @Sendable () async -> Void) -> some View {
        modifier(CmuxRefreshable(action: action))
    }
}

/// One pacer per list, kept across the view's updates.
private struct CmuxRefreshable: ViewModifier {
    let action: @MainActor @Sendable () async -> Void
    @State private var pacer = RefreshPacer()

    func body(content: Content) -> some View {
        let pacer = pacer
        let action = action
        return content.refreshable { await pacer.run(action) }
    }
}
#endif
