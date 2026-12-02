#if os(iOS)
import SwiftUI

// cmux: `visibilityPriority`, `toolbarVerticalEdge` and `toolbarMinimizationBehavior` are in the
// iOS 27 SDK only (Xcode 27, Swift 6.4). The fleet also builds with Xcode 26 (Swift 6.2/6.3),
// so each use is behind `#if compiler(>=6.4)` as well as `#available`. A build from an older SDK
// shows the iOS 26 toolbar on every iOS version.
#if compiler(>=6.4)
@available(iOS 27, *)
struct FeatureThreadToolsToolbar: ToolbarContent {
    let open: (FeatureThreadToolSurface) -> Void

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            Button("Terminal", systemImage: "terminal") { open(.terminal(nil)) }
            Button("Source control", systemImage: "point.topleft.down.to.point.bottomright.curvepath") {
                open(.sourceControl(.git))
            }
            Button("Files", systemImage: "folder") { open(.files) }
        }
        .visibilityPriority(.low)
    }
}
#endif

struct FeatureThreadNavigationChrome: ViewModifier {
    let title: String
    let header: AnyView
    let actions: AnyView
    let showsDirectTools: Bool
    let open: (FeatureThreadToolSurface) -> Void

    func body(content: Content) -> some View {
        content
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden(false)
            .toolbar(.visible, for: .navigationBar)
            .toolbarRole(.editor)
            .engineNavigationChrome()
            .toolbar {
                ToolbarItem(placement: .principal) { header }
                #if compiler(>=6.4)
                if #available(iOS 27, *), showsDirectTools {
                    FeatureThreadToolsToolbar(open: open)
                }
                #endif
                ToolbarItem(placement: .topBarTrailing) { actions }
            }
            .modifier(FeatureThreadToolbarBehavior())
    }
}

struct FeatureWorkspaceTabBarVisibility: ViewModifier {
    @SwiftUI.Environment(\.horizontalSizeClass) private var horizontalSizeClass
    let showsThread: Bool

    func body(content: Content) -> some View {
        #if compiler(>=6.4)
        if #available(iOS 27.1, *) {
            content.modifier(FeatureThreadDuoTabBarVisibility(isCompact: showsThread && horizontalSizeClass == .compact))
        } else {
            content.toolbar(showsThread && horizontalSizeClass == .compact ? .hidden : .visible, for: .tabBar)
        }
        #else
        content.toolbar(showsThread && horizontalSizeClass == .compact ? .hidden : .visible, for: .tabBar)
        #endif
    }
}

#if compiler(>=6.4)
@available(iOS 27.1, *)
private struct FeatureThreadDuoTabBarVisibility: ViewModifier {
    @SwiftUI.Environment(\.toolbarVerticalEdge) private var verticalEdge
    let isCompact: Bool

    func body(content: Content) -> some View {
        content.toolbar(isCompact && verticalEdge == nil ? .hidden : .visible, for: .tabBar)
    }
}
#endif

private struct FeatureThreadToolbarBehavior: ViewModifier {
    func body(content: Content) -> some View {
        #if compiler(>=6.4)
        if #available(iOS 27, *) {
            content.toolbarMinimizationBehavior(.never, for: .navigationBar)
        } else {
            content
        }
        #else
        content
        #endif
    }
}

#endif
