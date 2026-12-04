#if os(iOS)
import CmuxTabsKit
import CmuxMobileAgentChat
import CmuxMobileBrowserStream
import CmuxMobileDesign
import CmuxMobileLinkFFI
import CmuxMobileModel
import CmuxMobileScreenSharing
import Observation
import QuartzCore
import OSLog
import SwiftUI
import UIKit

/// A browser tab's address at the bottom of the page while the top bar shows the paged strip
/// of tabs: the host (or "Search or enter website"), the load progress, and a tap opens the
/// address field with the page's URL and suggestions.
struct BrowserBottomSearchField: View {
    let tab: TabsKitTab
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").font(.system(size: 15, weight: .medium)).foregroundStyle(.secondary)
                Text(label).font(.system(size: 16)).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(isPlaceholder ? .secondary : .primary)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .frame(height: 48)
            .frame(maxWidth: .infinity)
            .overlay(alignment: .bottomLeading) {
                if let progress {
                    GeometryReader { geo in
                        Capsule().fill(Color.accentColor).frame(width: geo.size.width * progress, height: 2)
                            .frame(maxHeight: .infinity, alignment: .bottom)
                    }
                    .padding(.horizontal, 20)
                    .allowsHitTesting(false)
                }
            }
            .contentShape(.capsule)
        }
        .buttonStyle(.cmuxPressGlass)
        .glassEffect(.regular.interactive(), in: .capsule)
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .accessibilityIdentifier("browser.bottomSearch")
        .accessibilityLabel(isPlaceholder ? "Search or enter website" : "Address, \(label)")
    }

    private var isPlaceholder: Bool {
        if case .url = tab.address { return false }
        return true
    }

    private var label: String {
        switch tab.address {
        case .url(let display, _, _): display
        case .placeholder(let text): text
        case .title: "Search or enter website"
        }
    }

    private var progress: Double? {
        tab.navigation.isLoading ? tab.navigation.progress : nil
    }
}
#endif
