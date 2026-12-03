import CmuxDesignSystem
import SwiftUI
import UIKit

/// Puts the team drawer under a page: the drawer's view underneath, `content` (the tabs) as the
/// card that is pushed aside to show it. The bridge from SwiftUI to `TeamDrawerController`.
///
/// Each side lives in its own hosting controller, so the card can move as one layer. Both get
/// their view again on every update: the tabs keep their state in `MainTabs`, outside the card.
struct TeamDrawerHost<Drawer: View, Content: View>: UIViewControllerRepresentable {
    let model: TeamDrawerModel
    let drawer: Drawer
    let content: Content

    init(model: TeamDrawerModel, @ViewBuilder drawer: () -> Drawer, @ViewBuilder content: () -> Content) {
        self.model = model
        self.drawer = drawer()
        self.content = content()
    }

    /// Keeps the two hosting controllers, typed, so an update can hand each its new view.
    @MainActor
    final class Coordinator {
        var drawerHost: UIHostingController<Drawer>?
        var contentHost: UIHostingController<Content>?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> TeamDrawerController {
        let drawerHost = UIHostingController(rootView: drawer)
        let contentHost = UIHostingController(rootView: content)
        drawerHost.view.backgroundColor = .clear
        context.coordinator.drawerHost = drawerHost
        context.coordinator.contentHost = contentHost
        return TeamDrawerController(model: model, drawer: drawerHost, content: contentHost)
    }

    func updateUIViewController(_ controller: TeamDrawerController, context: Context) {
        context.coordinator.drawerHost?.rootView = drawer
        context.coordinator.contentHost?.rootView = content
    }
}

/// The leading bar item every tab's root shares: the menu button that opens the team drawer.
struct TeamsBarItem: ToolbarContent {
    let drawer: TeamDrawerModel

    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Button("Teams", systemImage: "line.3.horizontal") { drawer.open() }
                .accessibilityLabel("Teams")
                .accessibilityIdentifier("shell.teams")
        }
    }
}

extension View {
    /// Adds bar items that are meant to come before this screen's own in the bar (the Chiefs
    /// root's Mac button sits before compose, as in the bar it was made for).
    ///
    /// The shell cannot reach into a screen's own `.toolbar`, and an outer `.toolbar` adds its
    /// items after the screen's. So the items are declared on a sibling placed before the screen:
    /// bar items are collected in the order of the views that declare them.
    func barItemsBefore(@ToolbarContentBuilder _ items: () -> some ToolbarContent) -> some View {
        ZStack {
            Color.clear
                .frame(width: 0, height: 0)
                .toolbar(content: items)
            self
        }
    }
}
