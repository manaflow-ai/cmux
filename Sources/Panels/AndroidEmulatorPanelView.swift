import AppKit
import CmuxAndroidEmulatorUI
import SwiftUI

struct AndroidEmulatorPanelView: View {
    let panel: AndroidEmulatorPanel
    let isFocused: Bool
    let isVisibleInUI: Bool
    let allowsPointerInput: Bool
    let appearance: PanelAppearance
    let onRequestPanelFocus: () -> Void
    @State private var visibilityHostID = UUID()

    var body: some View {
        AndroidEmulatorPaneView(
            coordinator: panel.coordinator,
            backgroundColor: Color(nsColor: appearance.contentBackgroundColor),
            allowsPointerInput: allowsPointerInput,
            onRequestPanelFocus: onRequestPanelFocus
        )
        .environment(\.colorScheme, cmuxReadableColorScheme(for: appearance.backgroundColor))
        .onAppear {
            panel.coordinator.setActive(isFocused)
            panel.setVisibleInUI(isVisibleInUI, hostID: visibilityHostID)
        }
        .onChange(of: isFocused) { _, focused in
            panel.coordinator.setActive(focused)
        }
        .onChange(of: isVisibleInUI) { _, visible in
            panel.setVisibleInUI(visible, hostID: visibilityHostID)
        }
        .onDisappear {
            panel.setVisibleInUI(false, hostID: visibilityHostID)
        }
    }
}
