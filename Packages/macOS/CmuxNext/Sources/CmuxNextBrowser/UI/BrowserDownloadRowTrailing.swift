import CmuxNextDesign
public import Foundation
public import SwiftUI

/// Trailing action view for a download row: shows Discard / Keep Anyway buttons
/// for dangerous or insecure downloads (CMUX-2530), or the Show in Finder folder
/// button on hover for finished safe downloads.
public struct BrowserDownloadRowTrailing: View {
    let download: BrowserDownload
    let hovered: Bool
    let draggableFile: URL?
    let colors: PopupCardColors
    let discardTitle: String
    let keepAnywayTitle: String
    let showInFinderTitle: String
    let onReveal: (URL) -> Void

    public init(
        download: BrowserDownload,
        hovered: Bool,
        draggableFile: URL?,
        colors: PopupCardColors,
        discardTitle: String,
        keepAnywayTitle: String,
        showInFinderTitle: String,
        onReveal: @escaping (URL) -> Void
    ) {
        self.download = download
        self.hovered = hovered
        self.draggableFile = draggableFile
        self.colors = colors
        self.discardTitle = discardTitle
        self.keepAnywayTitle = keepAnywayTitle
        self.showInFinderTitle = showInFinderTitle
        self.onReveal = onReveal
    }

    public var body: some View {
        if download.canKeepOrDiscardWarning {
            HStack(spacing: 4) {
                Button(discardTitle) { download.discardWarning() }
                    .buttonStyle(.cmuxPressFill)
                    .font(Font(Typography.caption))
                    .foregroundStyle(colors.danger)
                Button(keepAnywayTitle) { download.keepAnyway() }
                    .buttonStyle(.cmuxPressFill)
                    .font(Font(Typography.caption))
                    .foregroundStyle(colors.secondary)
            }
        } else {
            ZStack {
                if hovered, let file = draggableFile {
                    Button { onReveal(file) } label: {
                        Image(systemName: "folder")
                            .font(Font(Typography.body))
                            .foregroundStyle(colors.secondary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.cmuxPressFill)
                    .themedHelp(showInFinderTitle)
                    .accessibilityLabel(showInFinderTitle)
                }
            }
            .frame(width: 24, height: 24)
        }
    }
}
